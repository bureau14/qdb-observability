#!/usr/bin/env python3
"""Prometheus collector for the statistics of one QuasarDB node.

qdbd has no HTTP metrics endpoint. It publishes its statistics as entries
under the reserved prefix "$qdb.statistics." in the node's local storage,
each with a ".type" and a ".unit" sibling. This program reads them from ONE
node through the QuasarDB C API (libqdb_api.so, loaded with ctypes) and
serves them in the Prometheus text format.

It uses the Python standard library only, so the footprint on a database
node is this file plus the C API shared library.

A node that cannot be reached is reported as "qdb_up 0", never as an empty
response.
"""

import argparse
import ctypes
import fcntl
import http.server
import json
import os
import re
import socket
import struct
import sys
import threading
import time
from ctypes import POINTER, byref, c_char_p, c_int, c_int64, c_size_t, c_uint32, c_void_p

STATISTICS_PREFIX = "$qdb.statistics."
MAX_STATISTICS = 100000
DEFAULT_LISTEN_ON = "127.0.0.1:2836"

E_OK = 0
E_ALIAS_NOT_FOUND = 0xB1000008
E_INCOMPATIBLE_TYPE = 0xB1000022
E_OK_CREATED = 0xB0000032

PROBE_ALIAS = "qdb-observability.write-probe"
PROBE_TTL_MS = 60000
# How long a statistic without a declared type keeps that answer.
META_RECHECK_S = 600


class QdbError(Exception):
    pass


def log(msg):
    print(msg, file=sys.stderr, flush=True)


# --- C API binding -----------------------------------------------------------


def load_api(path):
    a = ctypes.CDLL(path)
    a.qdb_open_tcp.restype = c_void_p
    a.qdb_open_tcp.argtypes = []
    a.qdb_close.restype = c_uint32
    a.qdb_close.argtypes = [c_void_p]
    a.qdb_connect.restype = c_uint32
    a.qdb_connect.argtypes = [c_void_p, c_char_p]
    a.qdb_error.restype = c_char_p
    a.qdb_error.argtypes = [c_uint32]
    a.qdb_release.restype = None
    a.qdb_release.argtypes = [c_void_p, c_void_p]
    a.qdb_option_set_timeout.restype = c_uint32
    a.qdb_option_set_timeout.argtypes = [c_void_p, c_int]
    a.qdb_option_load_security_files.restype = c_uint32
    a.qdb_option_load_security_files.argtypes = [c_void_p, c_char_p, c_char_p]
    a.qdb_direct_connect.restype = c_void_p
    a.qdb_direct_connect.argtypes = [c_void_p, c_char_p]
    a.qdb_direct_close.restype = None
    a.qdb_direct_close.argtypes = [c_void_p]
    a.qdb_direct_prefix_get.restype = c_uint32
    a.qdb_direct_prefix_get.argtypes = [
        c_void_p,
        c_char_p,
        c_int64,
        POINTER(POINTER(c_char_p)),
        POINTER(c_size_t),
    ]
    a.qdb_direct_int_get.restype = c_uint32
    a.qdb_direct_int_get.argtypes = [c_void_p, c_char_p, POINTER(c_int64)]
    a.qdb_direct_blob_get.restype = c_uint32
    a.qdb_direct_blob_get.argtypes = [c_void_p, c_char_p, POINTER(c_void_p), POINTER(c_size_t)]
    a.qdb_direct_blob_update.restype = c_uint32
    a.qdb_direct_blob_update.argtypes = [c_void_p, c_char_p, c_void_p, c_size_t, c_int64]
    a.qdb_direct_remove.restype = c_uint32
    a.qdb_direct_remove.argtypes = [c_void_p, c_char_p]
    return a


def error_text(api, code):
    return (api.qdb_error(code) or b"unknown error").decode("utf-8", "replace")


def check(api, code, what):
    if code != E_OK:
        raise QdbError("%s: %s (0x%08x)" % (what, error_text(api, code), code))


# --- one connection to one node ----------------------------------------------


class Session:
    """A cluster handle and a direct handle to the node this program watches."""

    def __init__(self, handle, direct):
        self.handle = handle
        self.direct = direct


def node_address(uri):
    """'qdb://10.0.0.1:2836' -> '10.0.0.1:2836', the form the direct API takes."""
    return uri.split("://", 1)[-1].split(",")[0]


def open_session(api, conf):
    # Read again for every session: qdbd.conf can appear or change after
    # this program started.
    uri = node_uri(conf.node_uri, conf.qdbd_config)
    h = api.qdb_open_tcp()
    if not h:
        raise QdbError("qdb_open_tcp returned no handle")
    try:
        check(api, api.qdb_option_set_timeout(h, conf.timeout_ms), "set timeout")
        # A cluster counts as secured when the user's key is there. The file
        # is looked for at every session: it can arrive after this program.
        if conf.cluster_public_key_file and os.path.isfile(conf.user_security_file):
            check(
                api,
                api.qdb_option_load_security_files(
                    h,
                    conf.cluster_public_key_file.encode(),
                    conf.user_security_file.encode(),
                ),
                "load security files",
            )
        check(api, api.qdb_connect(h, uri.encode()), "connect to " + uri)
        d = api.qdb_direct_connect(h, node_address(uri).encode())
        if not d:
            raise QdbError("direct connect to %s failed" % uri)
        return Session(h, d)
    except Exception:
        api.qdb_close(h)
        raise


def close_session(api, s):
    api.qdb_direct_close(s.direct)
    api.qdb_close(s.handle)


def prefix_get(api, s, prefix):
    res = POINTER(c_char_p)()
    n = c_size_t(0)
    code = api.qdb_direct_prefix_get(s.direct, prefix.encode(), MAX_STATISTICS, byref(res), byref(n))
    if code == E_ALIAS_NOT_FOUND:
        return []
    check(api, code, "prefix_get " + prefix)
    try:
        return [res[i].decode("utf-8", "replace") for i in range(n.value)]
    finally:
        api.qdb_release(s.handle, ctypes.cast(res, c_void_p))


def int_get(api, s, alias):
    """Returns (code, value). The caller decides what a non-zero code means."""
    v = c_int64(0)
    code = api.qdb_direct_int_get(s.direct, alias.encode(), byref(v))
    return code, v.value


def blob_get(api, s, alias):
    buf = c_void_p()
    n = c_size_t(0)
    code = api.qdb_direct_blob_get(s.direct, alias.encode(), byref(buf), byref(n))
    if code != E_OK:
        return code, ""
    try:
        return code, ctypes.string_at(buf, n.value).decode("utf-8", "replace").strip("\x00 \t\r\n")
    finally:
        api.qdb_release(s.handle, buf)


# --- reading statistics --------------------------------------------------------


def split_keys(keys):
    """Separates statistic names from their ".type" and ".unit" siblings."""
    ks = set(keys)

    def is_meta(k):
        return (k.endswith(".type") and k[:-5] in ks) or (k.endswith(".unit") and k[:-5] in ks)

    return sorted(k for k in ks if not is_meta(k))


def meta_get(api, s, alias):
    """The text of a ".type" or ".unit" entry, or "" when there is none."""
    code, v = blob_get(api, s, alias)
    if code in (E_ALIAS_NOT_FOUND, E_INCOMPATIBLE_TYPE):
        return ""
    check(api, code, "read " + alias)
    return v


def read_meta(api, s, key, cache):
    """Returns (type, unit) of a statistic.

    A statistic without a declared type counts as a gauge and is asked again
    later, because a node that starts can list a value before its type.
    """
    t, u, asked = cache.get(key, ("", "", None))
    if asked is None or (not t and time.monotonic() - asked > META_RECHECK_S):
        t, u = meta_get(api, s, key + ".type"), meta_get(api, s, key + ".unit")
        cache[key] = (t, u, time.monotonic())
    return t or "gauge", u or "none"


def read_statistic(api, s, key, cache):
    """Returns (key, type, unit, value), or None for an entry to leave out.

    The declared type decides which call reads the value. Guessing with an
    integer read first would add one failed request per label to the node's
    own requests.failures_count.
    """
    t, u = read_meta(api, s, key, cache)
    code, v = blob_get(api, s, key) if t == "label" else int_get(api, s, key)
    if code in (E_ALIAS_NOT_FOUND, E_INCOMPATIBLE_TYPE):
        return None
    check(api, code, "read " + key)
    return key, t, u, v


def read_statistics(api, s, cache):
    keys = split_keys(prefix_get(api, s, STATISTICS_PREFIX))
    return [x for x in (read_statistic(api, s, k, cache) for k in keys) if x is not None]


def probe_writable(api, s):
    """Writes and removes one small entry in the node's local storage.

    The entry expires by itself, so a failed removal cannot leave it behind.
    """
    payload = b"probe"
    buf = ctypes.create_string_buffer(payload, len(payload))
    expiry_ms = int(time.time() * 1000) + PROBE_TTL_MS
    code = api.qdb_direct_blob_update(s.direct, PROBE_ALIAS.encode(), buf, len(payload), expiry_ms)
    if code not in (E_OK, E_OK_CREATED):
        return False, error_text(api, code)
    api.qdb_direct_remove(s.direct, PROBE_ALIAS.encode())
    return True, ""


# --- statistic name -> Prometheus sample ---------------------------------------

# Segments of a statistic name that identify an instance of something, not a
# kind of measurement. They become labels so that queries can aggregate.
LABEL_SEGMENTS = (
    (re.compile(r"^uid_(\d+)$"), "uid"),
    (re.compile(r"^pipe_(\d+)$"), "pipe"),
)


def segment_label(seg):
    for rx, name in LABEL_SEGMENTS:
        m = rx.match(seg)
        if m:
            return name, m.group(1)
    return None


def metric_name(segments):
    return "qdb_" + re.sub(r"[^a-zA-Z0-9_]", "_", "_".join(segments))


def parse_key(key):
    """'$qdb.statistics.requests.total_count.uid_3' -> ('qdb_requests_total_count', {'uid': '3'})"""
    segs = key[len(STATISTICS_PREFIX):].split(".")
    labels = dict(l for l in map(segment_label, segs) if l)
    return metric_name([x for x in segs if not segment_label(x)]), labels


def to_sample(stat):
    """Returns (metric, prom_type, help, labels, value)."""
    key, t, u, v = stat
    name, labels = parse_key(key)
    doc = "QuasarDB statistic %s (unit: %s)" % (key[len(STATISTICS_PREFIX):], u)
    if t == "label":
        return name + "_info", "gauge", doc, dict(labels, value=str(v)), 1
    return name, ("counter" if t == "accumulator" else "gauge"), doc, labels, v


# --- Prometheus text format ------------------------------------------------------


def escape_label(v):
    return v.replace("\\", "\\\\").replace("\n", "\\n").replace('"', '\\"')


def format_labels(labels):
    if not labels:
        return ""
    return "{" + ",".join('%s="%s"' % (k, escape_label(v)) for k, v in sorted(labels.items())) + "}"


def render(samples):
    by_metric = {}
    for name, t, doc, labels, v in samples:
        by_metric.setdefault(name, (t, doc, []))[2].append((labels, v))
    out = []
    for name in sorted(by_metric):
        t, doc, rows = by_metric[name]
        out.append("# HELP %s %s" % (name, doc))
        out.append("# TYPE %s %s" % (name, t))
        out.extend("%s%s %s" % (name, format_labels(l), v) for l, v in rows)
    return "\n".join(out) + "\n"


# --- one scrape --------------------------------------------------------------------


def own(name, doc, v):
    """A sample about the collector itself, not a QuasarDB statistic."""
    return name, "gauge", doc, {}, v


class Collector:
    """Keeps one session open between scrapes and reopens it after a failure."""

    def __init__(self, api, conf):
        self.api = api
        self.conf = conf
        self.session = None
        self.meta = {}
        self.failures = 0
        self.lock = threading.Lock()

    def gave_up(self):
        """True when so many scrapes in a row failed that a restart is due.

        The user's key is handed to this program when it starts. A key that
        was wrong, missing or replaced since then is read again only by a
        restart, which systemd does after this program exits.
        """
        c = self.conf
        return bool(c.user_security_file) and 0 < c.restart_after_failures <= self.failures

    def drop_session(self):
        # What was learned about the statistics goes with the session: the
        # node may have restarted as another version.
        self.meta.clear()
        if self.session is not None:
            close_session(self.api, self.session)
            self.session = None

    def read(self):
        if self.session is None:
            self.session = open_session(self.api, self.conf)
        stats = read_statistics(self.api, self.session, self.meta)
        writable = probe_writable(self.api, self.session) if self.conf.write_probe else None
        return stats, writable

    def scrape(self):
        with self.lock:
            t0 = time.monotonic()
            samples = []
            n = 0
            try:
                stats, writable = self.read()
                samples = [to_sample(x) for x in stats]
                n = len(samples)
                up = 1
                self.failures = 0
                if writable is not None:
                    samples.append(own("qdb_node_writable", "1 if a write probe on the node succeeded", int(writable[0])))
                    if not writable[0]:
                        log("write probe failed: " + writable[1])
            except Exception as e:  # noqa: BLE001 - any failure means "down"
                log("scrape failed: %s" % e)
                self.drop_session()
                up = 0
                self.failures += 1
            samples.append(own("qdb_up", "1 if the statistics of the node were read", up))
            samples.append(own("qdb_collector_statistics", "Number of statistics read in this scrape", n if up else 0))
            samples.append(
                own("qdb_collector_scrape_duration_seconds", "Time spent reading from the node", round(time.monotonic() - t0, 6))
            )
            return render(samples)


# --- HTTP ------------------------------------------------------------------------


def make_handler(collector):
    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):  # noqa: N802 - name fixed by http.server
            if self.path.split("?")[0] != "/metrics":
                self.send_error(404)
                return
            body = collector.scrape().encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            if collector.gave_up():
                # shutdown() waits for the serving thread, so it cannot run here.
                threading.Thread(target=self.server.shutdown, daemon=True).start()

        def log_message(self, *a):
            pass

    return Handler


# --- configuration -----------------------------------------------------------------


def interface_ipv4(name):
    """The IPv4 address of a network interface, as qdbd resolves 'ens5:2836'."""
    if len(name) > 15:
        raise OSError("%s is too long for the name of an interface" % name)
    siocgifaddr = 0x8915
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        req = struct.pack("256s", name.encode())
        return socket.inet_ntoa(fcntl.ioctl(s.fileno(), siocgifaddr, req)[20:24])
    finally:
        s.close()


def is_ip(host):
    for family in (socket.AF_INET, socket.AF_INET6):
        try:
            socket.inet_pton(family, host.strip("[]"))
            return True
        except OSError:
            pass
    return False


def hostname_ip(name):
    """The address of a hostname, IPv4 when it has one."""
    found = socket.getaddrinfo(name, None, type=socket.SOCK_STREAM)
    family, _, _, _, addr = min(found, key=lambda x: x[0] != socket.AF_INET)
    return addr[0] if family == socket.AF_INET else "[%s]" % addr[0]


def resolve_host(host):
    """An interface or a hostname, whichever qdbd was given, to an address."""
    try:
        return interface_ipv4(host)
    except OSError:
        pass
    try:
        return hostname_ip(host)
    except OSError as e:
        raise QdbError("%s is neither an interface with an IPv4 address nor a known hostname: %s" % (host, e))


def resolve_listen_on(listen_on):
    """'ens5:2836' -> '10.0.0.5:2836'. An address is returned unchanged."""
    host, _, port = listen_on.rpartition(":")
    if not host or not port.isdigit():
        raise QdbError("the listen address %r is not HOST:PORT" % listen_on)
    return listen_on if is_ip(host) else "%s:%s" % (resolve_host(host), port)


def listen_on_of(qdbd_config):
    """The address qdbd listens on: its configuration file, else its default.

    Only a missing file or setting means the default. A file that cannot be
    read or understood is an error, because the default could be another node.
    """
    try:
        with open(qdbd_config) as f:
            c = json.load(f)
        return c.get("local", {}).get("network", {}).get("listen_on", DEFAULT_LISTEN_ON)
    except FileNotFoundError:
        log("%s does not exist, using the default address %s" % (qdbd_config, DEFAULT_LISTEN_ON))
        return DEFAULT_LISTEN_ON
    except (OSError, ValueError, AttributeError) as e:
        raise QdbError("cannot read the listen address from %s: %s" % (qdbd_config, e))


def node_uri(setting, qdbd_config):
    """'auto' means: the address that qdbd is configured to listen on."""
    if setting == "auto":
        return "qdb://" + resolve_listen_on(listen_on_of(qdbd_config))
    if "," in setting:
        raise QdbError("the node URI %s names more than one node" % setting)
    return setting


def env(name, default):
    return os.environ.get("QDB_OBS_" + name, default)


def parse_args(argv):
    p = argparse.ArgumentParser(
        description=__doc__.splitlines()[0],
        epilog="Each option defaults to the environment variable QDB_OBS_<OPTION>.",
    )
    p.add_argument("--node-uri", default=env("NODE_URI", "auto"), help="URI of the one node to read, or 'auto'")
    p.add_argument("--qdbd-config", default=env("QDBD_CONFIG", "/etc/qdb/qdbd.conf"), help="read by --node-uri auto")
    p.add_argument("--cluster-public-key-file", default=env("CLUSTER_PUBLIC_KEY_FILE", ""), help="for a secured cluster")
    p.add_argument("--user-security-file", default=env("USER_SECURITY_FILE", ""), help="for a secured cluster")
    p.add_argument("--collector-address", default=env("COLLECTOR_ADDRESS", "127.0.0.1:9471"), help="address to serve /metrics on")
    p.add_argument("--api-library", default=env("API_LIBRARY", "libqdb_api.so"), help="path of the QuasarDB C API library")
    p.add_argument("--timeout-ms", type=int, default=int(env("TIMEOUT_MS", "3000")))
    p.add_argument(
        "--write-probe",
        action="store_true",
        default=env("WRITE_PROBE", "false") == "true",
        help="also write and remove one entry per scrape",
    )
    p.add_argument(
        "--restart-after-failures",
        type=int,
        default=int(env("RESTART_AFTER_FAILURES", "20")),
        help="with a user security file: exit after this many failed scrapes in a row, 0 for never",
    )
    p.add_argument("--once", action="store_true", help="print one scrape and exit")
    return p.parse_args(argv)


def main(argv):
    conf = parse_args(argv)
    collector = Collector(load_api(conf.api_library), conf)
    if conf.once:
        sys.stdout.write(collector.scrape())
        return 0
    host, _, port = conf.collector_address.rpartition(":")
    srv = http.server.ThreadingHTTPServer((host, int(port)), make_handler(collector))
    log("serving statistics of the node at %s on %s" % (conf.node_uri, conf.collector_address))
    srv.serve_forever()
    log("%d scrapes failed in a row: exiting, so that a restart reads the user's key again" % collector.failures)
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
