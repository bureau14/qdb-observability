#!/usr/bin/env python3
"""Checks a deployed monitoring server through the Grafana HTTP API.

    python3 verify/check_server.py --grafana https://ADDRESS --ca-file FILE \
        --password-file FILE [--expect-sns] [--expect-qdbd-nodes N] [--expect-rest] \
        [--expect-cluster NAME]

The password is read from its file or from the environment variable
GRAFANA_PASSWORD. The CA file is the certificate in the push secret; leave it
out for a server whose certificate this host trusts by itself. Only the
Grafana port has to be reachable: Mimir and Loki are queried through
Grafana's datasource proxy.

Prints one line per check. The same command is run against a server deployed
with Terraform and one deployed with CloudFormation. The dashboards and alert
rules that it expects are those of the repository that this file is in.

Exit status: 0 when every check passed, 1 when a check failed, 2 when the
checks could not run.
"""

import argparse
import calendar
import json
import pathlib
import re
import sys
import time

from check_dashboards import (
    UNEXPECTED_RESPONSE,
    CheckError,
    add_connection_arguments,
    clip,
    connect,
    not_negative_int,
    opener,
    read_password,
    wait_for_grafana,
    with_params,
)

IMAGE_FILES = pathlib.Path(__file__).resolve().parent.parent / "packer/monitoring-server/files"
RULES_FILE = IMAGE_FILES / "etc/grafana/provisioning/alerting/rules.yaml"
DASHBOARD_FILES = IMAGE_FILES / "usr/local/share/qdb-observability/dashboards"

# The datasource "prometheus" is Mimir.
DATASOURCE_UIDS = ["prometheus", "loki"]
SERVER_JOBS = ["node", "mimir", "loki", "grafana"]
SERVER_LOG_SOURCE = "monitoring"
QDBD_LOG_SOURCES = ["qdbd", "rocksdb"]
REST_LOG_SOURCE = "qdb_rest"
SNS_CONTACT_POINT_UID = "qdb-observability-sns"
SNS_TOPIC_ARN = re.compile(r"arn:aws[a-z-]*:sns:[a-z0-9-]+:\d{12}:(?P<topic>[\w-]+)")

# The scrape intervals in the Alloy configuration of a node and of the server.
NODE_SCRAPE_S = 15
SERVER_SCRAPE_S = 30
# A sender that missed this many scrapes in a row counts as stopped.
# A plain query would show its last sample for five minutes.
MISSED_SCRAPES = 4

# A line whose time was not parsed gets the time of its arrival, which is
# later by far more than this.
TIMESTAMP_TOLERANCE_NS = 1_000_000
# The other sampled lines may be ones that were cut off or never had a time.
LEAST_TIMED_SHARE = 0.75

# --- what the repository provisions ----------------------------------------------


def expected_rule_uids():
    """The uids in the rules file, read as text: Python has no YAML parser."""
    uids = re.findall(r"^\s*- uid:\s*[\"']?([\w-]+)", RULES_FILE.read_text(encoding="utf-8"), re.M)
    if not uids:
        raise CheckError(f"no rule found in {RULES_FILE}")
    return uids


def expected_dashboard_uids():
    uids = [json.loads(f.read_text(encoding="utf-8"))["uid"] for f in sorted(DASHBOARD_FILES.glob("*.json"))]
    if not uids:
        raise CheckError(f"no dashboard found in {DASHBOARD_FILES}")
    return uids


# --- queries ---------------------------------------------------------------------


def getter(request):
    """A function that GETs a path of the Grafana API and returns the JSON."""

    def get(path, **query):
        return request(with_params(path, query) if query else path)

    return get


def selector(**labels):
    """{name="value", ...} without the labels that are None."""
    return "{%s}" % ", ".join(f"{k}={json.dumps(v)}" for k, v in labels.items() if v is not None)


def fresh(series, scrape_s):
    """The newest sample of each series, unless its sender stopped."""
    return f"last_over_time({series}[{MISSED_SCRAPES * scrape_s}s])"


def prometheus(get, query):
    """Label sets and values of an instant query."""
    d = get("/api/datasources/proxy/uid/prometheus/api/v1/query", query=query)
    return [(r["metric"], float(r["value"][1])) for r in d["data"]["result"]]


def loki_label_values(get, label, **query):
    d = get(f"/api/datasources/proxy/uid/loki/loki/api/v1/label/{label}/values", **query)
    return d.get("data") or []


def loki(get, query):
    """Label sets and values of an instant metric query."""
    d = get("/api/datasources/proxy/uid/loki/loki/api/v1/query", query=query)
    return [(r["metric"], float(r["value"][1])) for r in d["data"]["result"]]


def loki_newest_lines(get, streams, limit=20):
    """(time in ns that Loki holds, line) for the newest lines of a selector."""
    d = get(
        "/api/datasources/proxy/uid/loki/loki/api/v1/query_range",
        query=streams,
        limit=limit,
        since="1h",
        direction="backward",
    )
    return [(int(ts), line) for s in d["data"]["result"] for ts, line in s["values"]]


# --- log lines -------------------------------------------------------------------

RFC3339 = r"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.(\d+))?(Z|[+-]\d\d:\d\d)"

# How each log writes the time of a line: pattern with (seconds, fraction,
# zone) and layout. RocksDB writes the local time of its host without a zone.
LINE_TIMES = [
    # qdbd, text
    (re.compile("^" + RFC3339), "%Y-%m-%dT%H:%M:%S"),
    # qdbd, JSON ("timestamp") and qdb_rest ("time")
    (re.compile(r'"time(?:stamp)?"\s*:\s*"' + RFC3339 + '"'), "%Y-%m-%dT%H:%M:%S"),
    # RocksDB
    (re.compile(r"^(\d{4}/\d\d/\d\d-\d\d:\d\d:\d\d)\.(\d+)()"), "%Y/%m/%d-%H:%M:%S"),
]

# Every time zone is a whole number of quarter hours away from UTC.
ZONE_STEP_NS = 15 * 60 * 10**9


def zone_offset_s(zone):
    """Seconds that Z, +hh:mm or -hh:mm is ahead of UTC."""
    if zone in ("", "Z"):
        return 0
    s = int(zone[1:3]) * 3600 + int(zone[4:6]) * 60
    return -s if zone[0] == "-" else s


def line_time(line):
    """Returns (ns, zoned) for the time that a log line carries, or None.

    ns counts from the epoch, as if a time without a zone were UTC.
    """
    for pattern, layout in LINE_TIMES:
        m = pattern.search(line)
        if m:
            seconds = calendar.timegm(time.strptime(m[1], layout)) - zone_offset_s(m[3])
            return seconds * 10**9 + int((m[2] or "").ljust(9, "0")[:9]), bool(m[3])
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
# Each check returns (passed, detail). A cluster of None means any cluster.


def check_health(get):
    d = get("/api/health")
    return d.get("database") == "ok", f"Grafana {d.get('version')}, database {d.get('database')}"


def check_login(get):
    d = get("/api/user")
    admin = d["isGrafanaAdmin"] is True
    return admin, f"signed in as {d['login']!r}, {'a' if admin else 'not a'} server administrator"


def check_datasource(get, uid):
    d = get(f"/api/datasources/uid/{uid}/health")
    return d.get("status") == "OK", d.get("message", "")


def check_dashboards(get):
    expected = expected_dashboard_uids()
    found = {d["uid"] for d in get("/api/search", type="dash-db", limit=5000)}
    missing = [u for u in expected if u not in found]
    return not missing, f"missing {missing}" if missing else f"{len(expected)} dashboards provisioned"


def rule_problem(rule):
    """Why a rule that Grafana reports does not count, or None.

    A rule that never ran has the health "ok" and the year 1 as its time.
    """
    if rule is None:
        return "missing"
    if rule.get("isPaused"):
        return "paused"
    if rule["health"] not in ("ok", "nodata"):
        return rule["health"]
    return "not evaluated yet" if rule["lastEvaluation"].startswith("0001-") else None


def check_alert_rules(get):
    expected = expected_rule_uids()
    groups = get("/api/prometheus/grafana/api/v1/rules")["data"]["groups"]
    found = {r.get("uid"): r for g in groups for r in g["rules"]}
    problems = {u: rule_problem(found.get(u)) for u in expected}
    bad = {u: p for u, p in problems.items() if p}
    return not bad, f"{bad}" if bad else f"{len(expected)} rules, all evaluate"


def check_sns_contact_point(get):
    points = [c for c in get("/api/v1/provisioning/contact-points") if c.get("uid") == SNS_CONTACT_POINT_UID]
    if not points:
        return False, "contact point absent"
    kind = points[0]["type"]
    arn = SNS_TOPIC_ARN.fullmatch(str(points[0]["settings"].get("topic_arn")))
    routed = get("/api/v1/provisioning/policies").get("receiver")
    ok = kind == "sns" and arn is not None and routed == points[0]["name"]
    topic = f"topic {arn['topic']!r}" if arn else "no valid topic ARN"
    return ok, f"contact point of type {kind!r} with {topic}, default route to {routed!r}"


def check_server_jobs(get):
    up = {m["job"] for m, v in prometheus(get, f"{fresh('up', SERVER_SCRAPE_S)} == 1")}
    missing = [j for j in SERVER_JOBS if j not in up]
    return not missing, f"missing {missing}" if missing else f"up: {sorted(up)}"


def nodes_up(get, metric, **labels):
    """cluster/instance of every fresh series of a metric that is 1."""
    series = fresh(metric + selector(**labels), NODE_SCRAPE_S)
    return sorted(f"{m['cluster']}/{m['instance']}" for m, v in prometheus(get, f"{series} == 1"))


def check_qdbd_nodes(get, expected, cluster):
    up = nodes_up(get, "qdb_up", cluster=cluster)
    host = nodes_up(get, "up", job="node", cluster=cluster)
    counts = fresh("qdb_collector_statistics" + selector(cluster=cluster), NODE_SCRAPE_S)
    statistics = prometheus(get, f"min({counts})")
    without_host_metrics = [n for n in up if n not in host]
    ok = len(up) == expected and not without_host_metrics and bool(statistics) and statistics[0][1] > 50
    detail = f"qdb_up == 1 for {up}; fewest statistics per node: {statistics[0][1] if statistics else 'none'}"
    return ok, detail + (f"; no host metrics from {without_host_metrics}" if without_host_metrics else "")


def check_rest(get, cluster):
    up = nodes_up(get, "up", job="qdb_rest", cluster=cluster)
    metric = "qdb_rest_http_request_duration_seconds_count"
    counts = fresh(metric + selector(cluster=cluster), NODE_SCRAPE_S)
    # Only answered requests count: a workload whose every query fails is no proof.
    answered = fresh(metric + '{code=~"2.."}', NODE_SCRAPE_S)
    requests = prometheus(get, f"sum({counts} and {answered})")
    ok = bool(up) and bool(requests) and requests[0][1] > 0
    return ok, f"up for {up}; successful requests counted: {requests[0][1] if requests else 'none'}"


def cluster_of_source(source, cluster):
    """The server's own log is in the cluster "monitoring", whichever one is checked."""
    return None if source == SERVER_LOG_SOURCE else cluster


def check_log_sources(get, expected, cluster):
    streams = {s: selector(source=s, cluster=cluster_of_source(s, cluster)) for s in expected}
    missing = [s for s in expected if s not in loki_label_values(get, "source", query=streams[s])]
    return not missing, f"missing {missing}" if missing else f"sources: {sorted(expected)}"


def check_log_levels(get, cluster):
    found = loki_label_values(get, "level", **({"query": selector(cluster=cluster)} if cluster else {}))
    return "info" in found, f"levels: {sorted(found)}"


def check_logs_by_host(get, hosts_per_source, cluster):
    """Every source has lines from as many hosts as expected, in the last 15 minutes."""
    series = [m for m, v in loki(get, 'sum by (cluster, host, source) (count_over_time({source=~".+"}[15m]))')]
    hosts = {
        s: sorted(
            f"{m.get('cluster')}/{m.get('host')}"
            for m in series
            if m["source"] == s and cluster_of_source(s, cluster) in (None, m.get("cluster"))
        )
        for s in hosts_per_source
    }
    short = {s: hosts[s] for s, n in hosts_per_source.items() if len(hosts[s]) < n}
    return not short, f"too few hosts: {short}" if short else f"hosts per source: {hosts}"


def check_log_timestamps(get, sources, cluster):
    """The time Loki holds for a line is the time that the line itself carries."""
    worst = {}
    for s in sources:
        lines = loki_newest_lines(get, selector(source=s, cluster=cluster))
        deltas = [d for d in (time_difference_ns(ts, line) for ts, line in lines) if d is not None]
        if not deltas or len(deltas) < LEAST_TIMED_SHARE * len(lines):
            return False, f"only {len(deltas)} of {len(lines)} lines of source {s} carry a time that is understood"
        worst[s] = max(deltas)
    late = {s: f"{d / 1e6:.3f} ms" for s, d in worst.items() if d > TIMESTAMP_TOLERANCE_NS}
    detail = f"off by {late}" if late else f"largest difference in ns: {worst}"
    return not late, detail


# --- main ------------------------------------------------------------------------


def checks(args):
    """(name, function of get) for every check after the login that the arguments ask for."""
    nodes, cluster = args.expect_qdbd_nodes, args.expect_cluster
    node_sources = {s: nodes for s in QDBD_LOG_SOURCES} if nodes else {}
    rest_sources = {REST_LOG_SOURCE: 1} if args.expect_rest else {}
    hosts_per_source = {SERVER_LOG_SOURCE: 1, **node_sources, **rest_sources}
    sources = list(hosts_per_source)
    timed = [*node_sources, *rest_sources]
    return [
        *[(f"datasource {u} is healthy", lambda get, u=u: check_datasource(get, u)) for u in DATASOURCE_UIDS],
        ("dashboards are provisioned", check_dashboards),
        ("alert rules are provisioned and evaluate", check_alert_rules),
        *([("alerts are routed to SNS", check_sns_contact_point)] if args.expect_sns else []),
        ("the server reports its own metrics", check_server_jobs),
        *(
            [("qdbd nodes report statistics and host metrics", lambda get: check_qdbd_nodes(get, nodes, cluster))]
            if nodes
            else []
        ),
        *([("the REST API reports metrics", lambda get: check_rest(get, cluster))] if args.expect_rest else []),
        ("logs arrive from every source", lambda get: check_log_sources(get, sources, cluster)),
        ("logs are queryable by host and source", lambda get: check_logs_by_host(get, hosts_per_source, cluster)),
        ("log levels are parsed", lambda get: check_log_levels(get, cluster)),
        *([("log lines keep their own time", lambda get: check_log_timestamps(get, timed, cluster))] if timed else []),
    ]


def run(name, check, get):
    try:
        passed, detail = check(get)
    except CheckError as e:
        passed, detail = False, str(e)
    except (OSError, *UNEXPECTED_RESPONSE) as e:
        passed, detail = False, f"{type(e).__name__}: {e}"
    print(f"{'PASS' if passed else 'FAIL'}  {name}: {clip(detail, 2000)}")
    return passed


def run_all(args, get):
    """Without a login every other check would fail, and Grafana locks a user after a few refused ones."""
    first = [run("grafana is healthy", check_health, get), run("admin credential works", check_login, get)]
    if not first[-1]:
        print("the other checks need an administrator and were not run")
        return first
    return first + [run(name, check, get) for name, check in checks(args)]


def parse_arguments():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    add_connection_arguments(p)
    p.add_argument("--expect-sns", action="store_true", help="the deployment has an SNS topic")
    p.add_argument(
        "--expect-qdbd-nodes",
        type=not_negative_int,
        default=0,
        metavar="N",
        help="number of qdbd nodes that push to the server",
    )
    p.add_argument("--expect-rest", action="store_true", help="a qdb_rest host pushes to the server")
    p.add_argument(
        "--expect-cluster",
        metavar="NAME",
        help="count only the nodes, REST hosts and logs of this cluster (default: of all clusters)",
    )
    return p.parse_args()


def main():
    args = parse_arguments()
    try:
        grafana = opener(args.ca_file)
        request = connect(grafana, args.grafana, args.user, read_password(args.password_file))
        wait_for_grafana(grafana, args.grafana, args.wait)
    except CheckError as e:
        print(f"check_server: {e}", file=sys.stderr)
        return 2
    results = run_all(args, getter(request))
    print(f"{sum(results)} of {len(results)} checks passed")
    return 0 if all(results) else 1


if __name__ == "__main__":
    sys.exit(main())
