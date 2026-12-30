#!/usr/bin/env python3
"""Prometheus collector for the statistics of one QuasarDB node.

qdbd has no HTTP metrics endpoint. It publishes its statistics as entries
under the reserved prefix "$qdb.statistics." in the node's local storage,
each with a ".type" and a ".unit" sibling. This program reads them from ONE
node through the QuasarDB C API (libqdb_api.so, loaded with ctypes) and
serves them in the Prometheus text format.

It uses the Python standard library only, so the footprint on a database
node is this file plus the C API shared library.

A node that cannot be reached, that answers too slowly or that lists no
statistics is reported as "qdb_up 0", never as an empty response.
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
import uuid
from concurrent import futures
from ctypes import POINTER, byref, c_char_p, c_int, c_int64, c_size_t, c_uint32, c_void_p

STATISTICS_PREFIX = "$qdb.statistics."
MAX_STATISTICS = 100000
DEFAULT_LISTEN_ON = "127.0.0.1:2836"

E_OK = 0
E_ALIAS_NOT_FOUND = 0xB1000008
E_ALIAS_ALREADY_EXISTS = 0xB1000009
E_INCOMPATIBLE_TYPE = 0xB1000022
E_OK_CREATED = 0xB0000032

NEVER_EXPIRES = 0
# Random, so that an entry of this name can only come from this process.
PROBE_ALIAS = "qdb-observability.write-probe.%s" % uuid.uuid4()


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
    a.qdb_direct_blob_put.restype = c_uint32
    a.qdb_direct_blob_put.argtypes = [c_void_p, c_char_p, c_void_p, c_size_t, c_int64]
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
        # The time.monotonic() after which no further call may start.
        self.deadline = float("inf")


def check_deadline(s):
    """The C API limits the time of one call. A scrape makes hundreds."""
    if time.monotonic() > s.deadline:
        raise QdbError("the node answers too slowly to finish the scrape in time")


def node_address(uri):
    """'qdb://10.0.0.1:2836' -> '10.0.0.1:2836', the form the direct API takes."""
    return uri.split("://", 1)[-1]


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
    check_deadline(s)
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
    check_deadline(s)
    code = api.qdb_direct_int_get(s.direct, alias.encode(), byref(v))
    return code, v.value


def blob_get(api, s, alias):
    buf = c_void_p()
    n = c_size_t(0)
    check_deadline(s)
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


def cached_meta(api, s, alias, listed, cache):
    """The text of a ".type" or ".unit" entry, read from the node once.

    A node that starts can list a value before its type. Only an entry that
    is listed is asked for, so waiting for it costs no failed request, and
    only an answer is kept, so it is seen at the first scrape that lists it.
    """
    if alias in listed and alias not in cache:
        v = meta_get(api, s, alias)
        if v:
            cache[alias] = v
    return cache.get(alias, "")


def read_statistic(api, s, key, listed, cache):
    """Returns (key, type, unit, value), or None for an entry to leave out.

    The declared type decides which call reads the value. Guessing with an
    integer read first would add one failed request per label to the node's
    own requests.failures_count. Without a declared type it counts as a gauge.
    """
    t = cached_meta(api, s, key + ".type", listed, cache) or "gauge"
    u = cached_meta(api, s, key + ".unit", listed, cache) or "none"
    code, v = blob_get(api, s, key) if t == "label" else int_get(api, s, key)
    if code in (E_ALIAS_NOT_FOUND, E_INCOMPATIBLE_TYPE):
        # The type may have changed since it was read.
        cache.pop(key + ".type", None)
        return None
    check(api, code, "read " + key)
    return key, t, u, v


def forget_unlisted(cache, listed):
    for alias in cache.keys() - listed:
        del cache[alias]


def read_statistics(api, s, cache):
    """Returns (statistics, names of unreadable entries, whether the list was cut off)."""
    aliases = prefix_get(api, s, STATISTICS_PREFIX)
    listed = set(aliases)
    forget_unlisted(cache, listed)
    keys = split_keys(aliases)
    stats = [read_statistic(api, s, k, listed, cache) for k in keys]
    unreadable = [k for k, x in zip(keys, stats) if x is None]
    return [x for x in stats if x is not None], unreadable, len(aliases) >= MAX_STATISTICS


def probe_writable(api, s):
    """Writes and removes one small entry in the node's local storage.

    Returns (writable, reason). The write only creates, so it can never
    replace an entry. The direct API ignores an expiry, so an entry that
    could not be removed stays: that counts as a failed probe, and the next
    probe finds the entry and removes it.
    """
    payload = b"probe"
    buf = ctypes.create_string_buffer(payload, len(payload))
    check_deadline(s)
    code = api.qdb_direct_blob_put(s.direct, PROBE_ALIAS.encode(), buf, len(payload), NEVER_EXPIRES)
    if code not in (E_OK, E_OK_CREATED, E_ALIAS_ALREADY_EXISTS):
        return False, "write %s: %s" % (PROBE_ALIAS, error_text(api, code))
    check_deadline(s)
    code = api.qdb_direct_remove(s.direct, PROBE_ALIAS.encode())
    if code != E_OK:
        return False, "remove %s: %s" % (PROBE_ALIAS, error_text(api, code))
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
    """'$qdb.statistics.requests.total_count.uid_3' -> (['requests', 'total_count'], {'uid': '3'})"""
    segs = key[len(STATISTICS_PREFIX):].split(".")
    labels = dict(l for l in map(segment_label, segs) if l)
    return [x for x in segs if not segment_label(x)], labels


def to_sample(stat):
    """Returns (metric, prom_type, help, labels, value)."""
    key, t, u, v = stat
    segs, labels = parse_key(key)
    name = metric_name(segs)
    doc = "QuasarDB statistic %s (unit: %s)" % (".".join(segs), u)
    if t == "label":
        return name + "_info", "gauge", doc, dict(labels, value=str(v)), 1
    return name, ("counter" if t == "accumulator" else "gauge"), doc, labels, v


def is_own_name(name):
    return name in ("qdb_up", "qdb_node_writable") or name.startswith("qdb_collector_")


def split_collisions(samples):
    """Returns (samples to serve, names of the samples to leave out).

    Different statistic names can map to one series, such as "a.b" and "a_b".
    Prometheus refuses a duplicate, so the first one is kept. A statistic also
    cannot take the name of a metric of the collector itself.
    """
    seen = set()
    kept, collided = [], []
    for x in samples:
        name, labels = x[0], x[3]
        series = name, tuple(sorted(labels.items()))
        if series in seen or is_own_name(name):
            collided.append(name)
        else:
            seen.add(series)
            kept.append(x)
    return kept, collided


# --- Prometheus text format ------------------------------------------------------


def escape_label(v):
    return v.replace("\\", "\\\\").replace("\n", "\\n").replace('"', '\\"')


def escape_help(v):
    return v.replace("\\", "\\\\").replace("\n", "\\n")


def format_labels(labels):
    if not labels:
        return ""
    return "{" + ",".join('%s="%s"' % (k, escape_label(v)) for k, v in sorted(labels.items())) + "}"


def common_type(types):
    """A metric has one type. When its samples disagree, none is claimed."""
    return types.pop() if len(types) == 1 else "untyped"


def render(samples):
    by_metric = {}
    for name, t, doc, labels, v in samples:
        types, _, rows = by_metric.setdefault(name, (set(), doc, []))
        types.add(t)
        rows.append((labels, v))
    out = []
    for name in sorted(by_metric):
        types, doc, rows = by_metric[name]
        out.append("# HELP %s %s" % (name, escape_help(doc)))
        out.append("# TYPE %s %s" % (name, common_type(types)))
        out.extend("%s%s %s" % (name, format_labels(l), v) for l, v in rows)
    return "\n".join(out) + "\n"


# --- one scrape --------------------------------------------------------------------


def own(name, doc, v):
    """A sample about the collector itself, not a QuasarDB statistic."""
    return name, "gauge", doc, {}, v


def reading_samples(stats, unreadable, truncated, writable):
    """The samples of a successful reading, and the names that were left out."""
    samples, collided = split_collisions([to_sample(x) for x in stats])
    left_out = unreadable + collided
    about = [
        own("qdb_collector_statistics", "Number of statistics read in this scrape", len(samples)),
        own("qdb_collector_skipped_statistics", "Number of listed statistics left out of this scrape", len(left_out)),
        own("qdb_collector_statistics_truncated", "1 if the node lists more entries than the collector reads", int(truncated)),
    ]
    if writable is not None:
        about.append(own("qdb_node_writable", "1 if a write probe on the node succeeded", int(writable)))
    return samples + about, left_out


def in_background(fn):
    """Runs fn in a thread that cannot keep the process alive."""
    f = futures.Future()

    def run():
        try:
            f.set_result(fn())
        except Exception as e:  # noqa: BLE001 - handed to whoever waits for the result
            f.set_exception(e)

    threading.Thread(target=run, daemon=True).start()
    return f


class Collector:
    """Keeps one session open between scrapes and reopens it after a failure.

    The node is read in a background thread, and only by one at a time. A
    scrape waits for it no longer than the scrape deadline, so a call that
    hangs in the C API still gives "qdb_up 0" in time, and more scrapes do
    not pile up more work behind it.
    """

    def __init__(self, api, conf):
        self.api = api
        self.conf = conf
        # Used by the reading thread only.
        self.session = None
        self.meta = {}
        self.left_out = []
        # Shared by the scrapes, under the lock.
        self.reading = None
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

    def deadline_s(self):
        return self.conf.scrape_deadline_ms / 1000

    def log_left_out(self, left_out):
        """Once per change, not once per scrape."""
        if left_out != self.left_out:
            log("statistics left out: %d %s" % (len(left_out), " ".join(left_out[:10])))
            self.left_out = left_out

    def probe(self):
        if not self.conf.write_probe:
            return None
        writable, reason = probe_writable(self.api, self.session)
        if not writable:
            log("write probe failed: " + reason)
        return writable

    def read(self):
        deadline = time.monotonic() + self.deadline_s()
        if self.session is None:
            self.session = open_session(self.api, self.conf)
        self.session.deadline = deadline
        stats, unreadable, truncated = read_statistics(self.api, self.session, self.meta)
        if not stats:
            raise QdbError("the node has no readable statistics (%d entries listed)" % len(unreadable))
        samples, left_out = reading_samples(stats, unreadable, truncated, self.probe())
        self.log_left_out(left_out)
        return samples

    def read_or_drop_session(self):
        try:
            return self.read()
        except Exception:
            self.drop_session()
            raise

    def current_reading(self):
        """The reading that still runs, else a new one."""
        with self.lock:
            if self.reading is None or self.reading.done():
                self.reading = in_background(self.read_or_drop_session)
            return self.reading

    def count(self, up):
        with self.lock:
            self.failures = 0 if up else self.failures + 1

    def scrape(self):
        t0 = time.monotonic()
        try:
            samples = self.current_reading().result(timeout=self.deadline_s())
            up = 1
        except futures.TimeoutError:
            log("scrape failed: no result within %d ms" % self.conf.scrape_deadline_ms)
            up = 0
        except Exception as e:  # noqa: BLE001 - any failure means "down"
            log("scrape failed: %s" % e)
            up = 0
        if not up:
            samples = [own("qdb_collector_statistics", "Number of statistics read in this scrape", 0)]
        self.count(up)
        return render(
            samples
            + [
                own("qdb_up", "1 if the statistics of the node were read", up),
                own("qdb_collector_scrape_duration_seconds", "Time spent reading from the node", round(time.monotonic() - t0, 6)),
            ]
        )


# --- HTTP ------------------------------------------------------------------------


def make_handler(collector):
    class Handler(http.server.BaseHTTPRequestHandler):
        # Seconds for one read or write on the connection.
        timeout = 10

        def send_metrics(self, body):
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):  # noqa: N802 - name fixed by http.server
            if self.path.split("?")[0] != "/metrics":
                self.send_error(404)
                return
            body = collector.scrape().encode()
            try:
                self.send_metrics(body)
            finally:
                # Also when the client is gone and the response was not sent.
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
    p.add_argument("--timeout-ms", type=int, default=int(env("TIMEOUT_MS", "3000")), help="limit of one C API call")
    p.add_argument(
        "--scrape-deadline-ms",
        type=int,
        default=int(env("SCRAPE_DEADLINE_MS", "8000")),
        help="limit of one scrape, below the scrape timeout of Alloy (10 s in qdbd.alloy)",
    )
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
