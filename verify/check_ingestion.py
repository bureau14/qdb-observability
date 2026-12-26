#!/usr/bin/env python3
"""Checks, from a node, what the push port of the monitoring server lets it do.

    sudo python3 check_ingestion.py [--all-ports]

Runs on a host with the node component, as root, because only root and Alloy
can read the push token. The address of the server, the token and the CA are
those that Alloy uses, so there is nothing to pass on. The file needs no
other file of the repository; the README shows how to run it on a node.

An empty push with the token must reach the stores. One without a token or
with a wrong one must be refused, and so must a GET with the token of each path
in a sample. That data arrives is what check_server.py shows.

The pushes are empty, so no series and no log line of the node is stored. The
server logs the refused requests in the journal of nginx and sends these lines
to Loki, where they count as warnings of the monitoring server.

With --all-ports it also checks that Grafana's port serves no plain HTTP and
that the ports of the programs behind nginx are closed. For that the security
group of the server must admit this node to these ports for the time of the
check, and a group of this node must let it out to them. The groups would
otherwise answer in place of the server. The README lists the ports.

Prints one line per check, and never the token.

Exit status: 0 when every check passed, 1 when a check failed, 2 when the
checks could not run.
"""

import argparse
import http.client
import pathlib
import re
import secrets
import socket
import ssl
import sys
import urllib.parse
from typing import NamedTuple

# Written by node-configure. Alloy gets its environment from it.
ALLOY_ENV = pathlib.Path("/run/qdb-observability/alloy.env")

UI_PORT = 443
# Grafana, Loki, the gossip port of Mimir, Mimir, Prometheus, which earlier
# images had, the gRPC ports of Mimir and Loki, Alloy. The README opens these
# and UI_PORT for the time of the check.
CLOSED_PORTS = [3000, 3100, 7946, 9009, 9090, 9095, 9096, 12345]

TIMEOUT_S = 10

# Prometheus remote write requires that the sender names itself.
USER_AGENT = "qdb-observability-check-ingestion/1"


class CannotRun(Exception):
    """A reason why the checks say nothing about the server."""


# --- what is sent ----------------------------------------------------------------


class Push(NamedTuple):
    """An empty push, and how the store behind the proxy answers it."""

    path: str
    headers: dict
    body: bytes
    answers: tuple
    encoded_path: str


METRICS_PUSH = Push(
    path="/api/v1/push",
    headers={
        "Content-Type": "application/x-protobuf",
        "Content-Encoding": "snappy",
        "X-Prometheus-Remote-Write-Version": "0.1.0",
    },
    # No bytes, compressed with snappy: the length 0.
    body=b"\x00",
    answers=(200,),
    encoded_path="/api%2Fv1/pu%73h",
)

LOGS_PUSH = Push(
    path="/loki/api/v1/push",
    headers={"Content-Type": "application/json"},
    body=b'{"streams": []}',
    # Loki wants at least one stream. nginx never answers with this status, so
    # it proves that the push got through.
    answers=(422,),
    encoded_path="/loki%2Fapi/v1/pu%73h",
)

PUSHES = [METRICS_PUSH, LOGS_PUSH]

# Behind a "#" nginx takes nothing for a part of the path. A store that was
# handed the whole text could resolve it to the path at its end.
FRAGMENT = "#/../../../../metrics"

# What the stores serve besides the pushes: queries, a remote read, another
# way to push, their settings and state, and their own metrics. Two are paths of
# Prometheus, which nothing here serves any more.
#
# A GET of each of these must only read. The stores also take a GET as the
# order to flush or to shut down, and a proxy that lets it through is what this
# script looks for.
CLOSED_PATHS = [
    "/prometheus/api/v1/query?query=up",
    "/prometheus/api/v1/read",
    "/api/v1/query?query=up",
    "/api/v1/write",
    "/otlp/v1/metrics",
    "/loki/api/v1/query_range?query=%7Bsource%3D%22qdbd%22%7D",
    "/config",
    "/services",
    "/ingester/ring",
    "/metrics",
]


# --- the server, as Alloy knows it -----------------------------------------------


class Server(NamedTuple):
    host: str
    push_port: int
    context: ssl.SSLContext
    token: str


def read_text(path):
    try:
        return pathlib.Path(path).read_text(encoding="utf-8")
    except OSError as e:
        raise CannotRun(f"cannot read {path}: {e.strerror}. Run this as root on a node that pushes to the server")
    except ValueError:
        raise CannotRun(f"{path} is not text")


def alloy_settings():
    lines = read_text(ALLOY_ENV).splitlines()
    return dict(line.split("=", 1) for line in lines if "=" in line)


def push_address(settings, name, push):
    """(host, port) of a push URL that leads to the proxy of the monitoring server.

    A refused URL can hold a password and is not repeated.
    """
    url = settings.get(name, "")
    try:
        u = urllib.parse.urlsplit(url)
        # Reading the port and encoding the host is what validates them.
        valid = u.scheme == "https" and u.hostname and u.hostname.encode("idna") and u.port != 0 and u.path == push.path
    except ValueError:
        valid = False
    if not valid or re.search(r"[@?#\x00-\x20\x7f]", url):
        raise CannotRun(f"{name} of this node is not of the form https://ADDRESS:PORT{push.path}")
    return u.hostname, u.port or 443


def trust(ca_file):
    """Trusts what Alloy trusts: the certificates in the file and no others."""
    try:
        context = ssl.create_default_context(cafile=ca_file)
    except OSError as e:
        raise CannotRun(f"cannot use the CA file {ca_file}: {e}")
    # Python 3.13 refuses private CAs without a key usage, which Alloy accepts.
    context.verify_flags &= ~ssl.VERIFY_X509_STRICT
    # Python before 3.13 refuses an intermediate CA without its root, which
    # Alloy accepts. Python before 3.10 has no name for the flag.
    context.verify_flags |= getattr(ssl, "VERIFY_X509_PARTIAL_CHAIN", 0x80000)
    # Alloy takes no name from the common name of a certificate.
    context.hostname_checks_common_name = False
    return context


def push_token(token_file):
    """The token, in the only form that node-configure writes. A refused one is not repeated."""
    token = read_text(token_file).strip()
    if not re.fullmatch("[0-9a-fA-F]{64}", token):
        raise CannotRun(f"{token_file} does not hold a token of 64 hexadecimal digits")
    return token


def server_of_alloy():
    settings = alloy_settings()
    token_file, ca_file = settings.get("QDB_OBS_PUSH_TOKEN_FILE"), settings.get("QDB_OBS_PUSH_CA_FILE")
    if not token_file or not ca_file:
        raise CannotRun("this node has no push credential: QDB_OBS_PUSH_SECRET_ID is not set")
    metrics = push_address(settings, "QDB_OBS_REMOTE_WRITE_URL", METRICS_PUSH)
    logs = push_address(settings, "QDB_OBS_LOKI_URL", LOGS_PUSH)
    if metrics != logs:
        raise CannotRun("this node pushes metrics and logs to two different servers")
    return Server(*metrics, trust(ca_file), push_token(token_file))


# --- requests --------------------------------------------------------------------


class Answer(NamedTuple):
    status: int
    body: bytes


def ask(connection, method, path, headers=None, body=None):
    """Sends the path as it is written here: http.client does not normalize it."""
    try:
        connection.request(method, path, body, {"User-Agent": USER_AGENT, **(headers or {})})
        r = connection.getresponse()
        return Answer(r.status, r.read())
    finally:
        connection.close()


def push_connection(server):
    return http.client.HTTPSConnection(server.host, server.push_port, timeout=TIMEOUT_S, context=server.context)


def bearer(token):
    return {} if token is None else {"Authorization": f"Bearer {token}"}


def get(server, path):
    """A GET with the token of the node."""
    return ask(push_connection(server), "GET", path, bearer(server.token))


def post(server, push, token, path=None):
    """The empty push, to its own path or to another one."""
    return ask(push_connection(server), "POST", path or push.path, {**push.headers, **bearer(token)}, push.body)


def require_connection(server):
    """Without a connection to the push port every check would fail for the same reason."""
    where = f"{server.host}:{server.push_port}"
    connection = push_connection(server)
    try:
        connection.connect()
    except ssl.SSLCertVerificationError as e:
        raise CannotRun(f"the certificate of {where} is not the one that this node trusts: {e.verify_message}")
    except OSError as e:
        raise CannotRun(f"cannot connect to {where}: {e}")
    finally:
        connection.close()


# --- checks ----------------------------------------------------------------------
#
# Each check returns (passed, detail).


def is_refusal(answer, status):
    """Whether nginx itself gave this answer. One of a store would mean that the request got through."""
    return answer.status == status and b"<center>nginx</center>" in answer.body


def describe(answer):
    return f"HTTP {answer.status} from {'nginx' if is_refusal(answer, answer.status) else 'the store'}"


def refused(answer, status):
    ok = is_refusal(answer, status)
    return ok, describe(answer) + ("" if ok else f", expected {status} from nginx")


def accepted(answer, push):
    ok = answer.status in push.answers and not is_refusal(answer, answer.status)
    expected = " or ".join(str(s) for s in push.answers)
    return ok, describe(answer) + ("" if ok else f", expected {expected} from the store")


def check_push_without_token(server, push):
    return refused(post(server, push, token=None), 503)


def check_push_with_wrong_token(server, push):
    return refused(post(server, push, token=secrets.token_hex(32)), 503)


def check_push(server, push):
    return accepted(post(server, push, server.token), push)


def check_push_to(server, push, path):
    return accepted(post(server, push, server.token, path), push)


def check_read(server, path, status):
    return refused(get(server, path), status)


def check_plain_http(server, port):
    connection = http.client.HTTPConnection(server.host, port, timeout=TIMEOUT_S)
    return refused(ask(connection, "GET", "/"), 400)


def check_closed(server, port):
    """Only a refused connection is an answer of the server. Silence is one of a security group."""
    try:
        socket.create_connection((server.host, port), timeout=TIMEOUT_S).close()
    except ConnectionRefusedError:
        return True, "connection refused"
    except socket.timeout:
        return False, "no answer: a security group of the server or of this node does not allow the connection"
    return False, "something listens there"


# --- main ------------------------------------------------------------------------


def push_checks(p):
    """(name, function of the server) for one of the two pushes."""
    return [
        (f"POST {p.path} without a token is refused", lambda s: check_push_without_token(s, p)),
        (f"POST {p.path} with a wrong token is refused", lambda s: check_push_with_wrong_token(s, p)),
        (f"POST {p.path} with the token reaches the store", lambda s: check_push(s, p)),
        (f"GET {p.path} is refused", lambda s: check_read(s, p.path, 403)),
        *[
            (f"POST {path} is a plain push", lambda s, path=path: check_push_to(s, p, path))
            for path in [p.encoded_path, p.path + FRAGMENT]
        ],
    ]


def plain_http_check(port):
    return f"port {port} serves no plain HTTP", lambda s: check_plain_http(s, port)


def checks(server, all_ports):
    return [
        *[check for p in PUSHES for check in push_checks(p)],
        *[(f"GET {path} is refused", lambda s, path=path: check_read(s, path, 404)) for path in CLOSED_PATHS],
        plain_http_check(server.push_port),
        *([plain_http_check(UI_PORT)] if all_ports else []),
        *[
            (f"port {port} is closed", lambda s, port=port: check_closed(s, port))
            for port in (CLOSED_PORTS if all_ports else [])
        ],
    ]


def run(name, check, server):
    try:
        passed, detail = check(server)
    except http.client.HTTPException as e:
        # Its text can repeat what the server sent, and so the token.
        passed, detail = False, type(e).__name__
    except OSError as e:
        passed, detail = False, f"{type(e).__name__}: {e}"
    print(f"{'PASS' if passed else 'FAIL'}  {name}: {detail}")
    return passed


def parse_arguments():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument(
        "--all-ports",
        action="store_true",
        help="also check the ports that a node need not reach; the security groups must allow them",
    )
    return p.parse_args()


def main():
    args = parse_arguments()
    try:
        server = server_of_alloy()
        require_connection(server)
    except CannotRun as e:
        print(f"check_ingestion: {e}", file=sys.stderr)
        return 2
    results = [run(name, check, server) for name, check in checks(server, args.all_ports)]
    print(f"{sum(results)} of {len(results)} checks passed")
    return 0 if all(results) else 1


if __name__ == "__main__":
    sys.exit(main())
