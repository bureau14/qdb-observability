#!/usr/bin/env python3
"""Checks a deployed monitoring server through the Grafana HTTP API.

    python3 verify/check_server.py --grafana http://ADDRESS:3000 \
        --password-file FILE [--expect-sns] [--expect-qdbd-nodes N] [--expect-rest]

The password is read from FILE or from the environment variable
GRAFANA_PASSWORD. Only the Grafana port has to be reachable: Prometheus and
Loki are queried through Grafana's datasource proxy.

Prints one line per check and exits with 0 only when every check passed.
The same command is run against a server deployed with Terraform and one
deployed with CloudFormation.
"""

import argparse
import base64
import calendar
import http.client
import json
import os
import pathlib
import re
import sys
import time
import urllib.parse
import urllib.request

DASHBOARD_UIDS = ["qdb-cluster-overview", "qdb-node", "qdb-rest-api", "qdb-logs"]
DATASOURCE_UIDS = ["prometheus", "loki"]
SERVER_JOBS = ["node", "prometheus", "loki", "grafana"]
SERVER_LOG_SOURCE = "monitoring"
QDBD_LOG_SOURCES = ["qdbd", "rocksdb"]
REST_LOG_SOURCE = "qdb_rest"
SNS_CONTACT_POINT_UID = "qdb-observability-sns"
# A line whose time was not parsed gets the time of its arrival, which is
# later by far more than this.
TIMESTAMP_TOLERANCE_NS = 1_000_000

# --- HTTP ------------------------------------------------------------------------


def password(args):
    if args.password_file:
        return pathlib.Path(args.password_file).read_text().strip()
    return os.environ["GRAFANA_PASSWORD"]


def client(base, user, secret):
    """A function that GETs a path of the Grafana API and returns the JSON."""
    token = base64.b64encode(f"{user}:{secret}".encode()).decode()

    def get(path, **query):
        url = base.rstrip("/") + path
        if query:
            url += "?" + urllib.parse.urlencode(query)
        r = urllib.request.Request(url, headers={"Authorization": f"Basic {token}"})
        with urllib.request.urlopen(r, timeout=30) as response:
            return json.load(response)

    return get


def prometheus(get, query):
    """Label sets and values of an instant query."""
    d = get("/api/datasources/proxy/uid/prometheus/api/v1/query", query=query)
    return [(r["metric"], float(r["value"][1])) for r in d["data"]["result"]]


def loki_label_values(get, label):
    d = get(f"/api/datasources/proxy/uid/loki/loki/api/v1/label/{label}/values")
    return d.get("data") or []


def loki(get, query):
    """Label sets and values of an instant metric query."""
    d = get("/api/datasources/proxy/uid/loki/loki/api/v1/query", query=query)
    return [(r["metric"], float(r["value"][1])) for r in d["data"]["result"]]


def loki_newest_lines(get, selector, limit=20):
    """(time in ns that Loki holds, line) for the newest lines of a selector."""
    d = get(
        "/api/datasources/proxy/uid/loki/loki/api/v1/query_range",
        query=selector,
        limit=limit,
        since="1h",
        direction="backward",
    )
    return [(int(ts), line) for s in d["data"]["result"] for ts, line in s["values"]]


# --- log lines -------------------------------------------------------------------

# How each log writes the time of a line: pattern with (seconds, fraction),
# layout, and whether the time is UTC. RocksDB writes the local time of its
# host without a zone.
LINE_TIMES = [
    # qdbd, text
    (re.compile(r"^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)\.(\d+)Z"), "%Y-%m-%dT%H:%M:%S", True),
    # qdbd, JSON ("timestamp") and qdb_rest ("time")
    (re.compile(r'"time(?:stamp)?":"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)\.(\d+)Z"'), "%Y-%m-%dT%H:%M:%S", True),
    # RocksDB
    (re.compile(r"^(\d{4}/\d\d/\d\d-\d\d:\d\d:\d\d)\.(\d+)"), "%Y/%m/%d-%H:%M:%S", False),
]

# Every time zone is a whole number of quarter hours away from UTC.
ZONE_STEP_NS = 15 * 60 * 10**9


def line_time(line):
    """Returns (ns, utc) for the time that a log line carries, or None.

    ns counts from the epoch as if the time were UTC.
    """
    for pattern, layout, utc in LINE_TIMES:
        m = pattern.search(line)
        if m:
            seconds = calendar.timegm(time.strptime(m.group(1), layout))
            return seconds * 10**9 + int(m.group(2).ljust(9, "0")[:9]), utc
    return None


def time_difference_ns(stored, line):
    """How far the time Loki holds is from the time in the line, or None.

    For a line without a zone, the zone of its host is not part of the
    difference.
    """
    t = line_time(line)
    if t is None:
        return None
    d = abs(stored - t[0])
    return d if t[1] else min(d % ZONE_STEP_NS, ZONE_STEP_NS - d % ZONE_STEP_NS)


# --- checks ----------------------------------------------------------------------
#
# Each check returns (passed, detail).


def check_health(get):
    d = get("/api/health")
    return d.get("database") == "ok", f"Grafana {d.get('version')}, database {d.get('database')}"


def check_login(get):
    d = get("/api/org")
    return "name" in d, f"signed in to organisation {d.get('name')!r}"


def check_datasource(get, uid):
    d = get(f"/api/datasources/uid/{uid}/health")
    return d.get("status") == "OK", d.get("message", "")


def check_dashboards(get):
    found = {d["uid"] for d in get("/api/search", type="dash-db")}
    missing = [u for u in DASHBOARD_UIDS if u not in found]
    return not missing, f"missing {missing}" if missing else f"{len(DASHBOARD_UIDS)} dashboards provisioned"


def check_alert_rules(get):
    groups = get("/api/prometheus/grafana/api/v1/rules")["data"]["groups"]
    rules = [r for g in groups for r in g["rules"]]
    broken = [r["name"] for r in rules if r.get("health") not in ("ok", "nodata")]
    if not rules:
        return False, "no rules"
    return not broken, f"unhealthy {broken}" if broken else f"{len(rules)} rules, all evaluate"


def check_sns_contact_point(get):
    points = [c for c in get("/api/v1/provisioning/contact-points") if c.get("uid") == SNS_CONTACT_POINT_UID]
    routed = get("/api/v1/provisioning/policies").get("receiver")
    ok = bool(points) and routed == points[0]["name"]
    return ok, f"contact point {'present' if points else 'absent'}, default route to {routed!r}"


def check_server_jobs(get):
    up = {m["job"] for m, v in prometheus(get, "up == 1")}
    missing = [j for j in SERVER_JOBS if j not in up]
    return not missing, f"missing {missing}" if missing else f"up: {sorted(up)}"


def check_qdbd_nodes(get, expected):
    up = sorted(f"{m['cluster']}/{m['instance']}" for m, v in prometheus(get, "qdb_up == 1"))
    statistics = prometheus(get, "min(qdb_collector_statistics)")
    host = sorted(f"{m['cluster']}/{m['instance']}" for m, v in prometheus(get, 'up{job="node"} == 1'))
    without_host_metrics = [n for n in up if n not in host]
    ok = len(up) == expected and not without_host_metrics and bool(statistics) and statistics[0][1] > 50
    return ok, f"qdb_up == 1 for {up}; fewest statistics per node: {statistics[0][1] if statistics else 'none'}"


def check_rest(get):
    up = sorted(f"{m['cluster']}/{m['instance']}" for m, v in prometheus(get, 'up{job="qdb_rest"} == 1'))
    requests = prometheus(get, "sum(qdb_rest_http_request_duration_seconds_count)")
    ok = bool(up) and bool(requests) and requests[0][1] > 0
    return ok, f"up for {up}; requests counted: {requests[0][1] if requests else 'none'}"


def check_log_sources(get, expected):
    found = loki_label_values(get, "source")
    missing = [s for s in expected if s not in found]
    return not missing, f"missing {missing}" if missing else f"sources: {sorted(found)}"


def check_log_levels(get):
    found = loki_label_values(get, "level")
    return "info" in found, f"levels: {sorted(found)}"


def check_logs_by_host(get, hosts_per_source):
    """Every source has lines from as many hosts as expected, in the last 15 minutes."""
    pairs = loki(get, 'sum by (host, source) (count_over_time({source=~".+"}[15m]))')
    hosts = {s: sorted(m["host"] for m, v in pairs if m.get("source") == s) for s in hosts_per_source}
    short = {s: hosts[s] for s, n in hosts_per_source.items() if len(hosts[s]) < n}
    return not short, f"too few hosts: {short}" if short else f"hosts per source: {hosts}"


def check_log_timestamps(get, sources):
    """The time Loki holds for a line is the time that the line itself carries."""
    worst = {}
    for s in sources:
        lines = loki_newest_lines(get, f'{{source="{s}"}}')
        deltas = [d for d in (time_difference_ns(ts, line) for ts, line in lines) if d is not None]
        if not deltas:
            return False, f"no line of source {s} carries a time"
        worst[s] = max(deltas)
    late = {s: f"{d / 1e6:.3f} ms" for s, d in worst.items() if d > TIMESTAMP_TOLERANCE_NS}
    detail = f"off by {late}" if late else f"largest difference in ns: {worst}"
    return not late, detail


# --- main ------------------------------------------------------------------------


def checks(args):
    """(name, function of get) for every check that the arguments ask for."""
    node_sources = {s: args.expect_qdbd_nodes for s in QDBD_LOG_SOURCES} if args.expect_qdbd_nodes else {}
    rest_sources = {REST_LOG_SOURCE: 1} if args.expect_rest else {}
    hosts_per_source = {SERVER_LOG_SOURCE: 1, **node_sources, **rest_sources}
    sources = list(hosts_per_source)
    timed = [*node_sources, *rest_sources]
    return [
        ("grafana is healthy", check_health),
        ("admin credential of the secret works", check_login),
        *[(f"datasource {u} is healthy", lambda get, u=u: check_datasource(get, u)) for u in DATASOURCE_UIDS],
        ("dashboards are provisioned", check_dashboards),
        ("alert rules are provisioned and evaluate", check_alert_rules),
        *([("alerts are routed to SNS", check_sns_contact_point)] if args.expect_sns else []),
        ("the server reports its own metrics", check_server_jobs),
        *(
            [("qdbd nodes report statistics and host metrics", lambda get: check_qdbd_nodes(get, args.expect_qdbd_nodes))]
            if args.expect_qdbd_nodes
            else []
        ),
        *([("the REST API reports metrics", check_rest)] if args.expect_rest else []),
        ("logs arrive from every source", lambda get: check_log_sources(get, sources)),
        ("logs are queryable by host and source", lambda get: check_logs_by_host(get, hosts_per_source)),
        ("log levels are parsed", check_log_levels),
        *([("log lines keep their own time", lambda get: check_log_timestamps(get, timed))] if timed else []),
    ]


def run(name, check, get):
    try:
        passed, detail = check(get)
    # OSError covers a refused connection and a timeout, HTTPException an
    # answer that was cut off.
    except (OSError, http.client.HTTPException, KeyError, IndexError, ValueError) as e:
        passed, detail = False, f"{type(e).__name__}: {e}"
    print(f"{'PASS' if passed else 'FAIL'}  {name}: {detail}")
    return passed


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--grafana", required=True, help="base URL of Grafana")
    p.add_argument("--user", default="admin")
    p.add_argument("--password-file")
    p.add_argument("--expect-sns", action="store_true", help="the deployment has an SNS topic")
    p.add_argument("--expect-qdbd-nodes", type=int, default=0, help="number of qdbd nodes that push to the server")
    p.add_argument("--expect-rest", action="store_true", help="a qdb_rest host pushes to the server")
    args = p.parse_args()

    get = client(args.grafana, args.user, password(args))
    results = [run(name, check, get) for name, check in checks(args)]
    print(f"{sum(results)} of {len(results)} checks passed")
    return 0 if all(results) else 1


if __name__ == "__main__":
    sys.exit(main())
