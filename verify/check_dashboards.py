#!/usr/bin/env python3
"""Check that every panel of every dashboard in a Grafana folder returns data.

The dashboards are read from the Grafana HTTP API, so the check covers what
Grafana serves and not the files on disk. The template variables are resolved,
and every query of every panel runs through Grafana's own query endpoint.

    check_dashboards.py --grafana https://ADDRESS --ca-file FILE --password-file FILE

The password comes from --password-file or from GRAFANA_PASSWORD. The CA file
is the certificate in the push secret. Leave it out for a server whose
certificate this host trusts by itself.

A panel passes when every query it shows returns a value that is not null.
The panels in MAY_BE_EMPTY may also return nothing. A query or a template
variable that fails always counts.

Exit status: 0 when every panel of every dashboard passed, 1 when something
did not pass or there was nothing to check, 2 when the check could not run.
"""

import argparse
import base64
import http.client
import ipaddress
import itertools
import json
import os
import re
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from typing import Any, Callable, Dict, Iterator, List, NamedTuple, Optional, Tuple

PASS, EMPTY, NO_DATA, ERROR, SKIPPED = "PASS", "EMPTY", "NO DATA", "ERROR", "SKIPPED"

# Panels without data on a healthy cluster that logged no warning and no
# error: uid of the dashboard, title of the panel. They are reported as EMPTY.
MAY_BE_EMPTY = {
    ("qdb-cluster-overview", "QuasarDB errors and warnings"),
    ("qdb-logs", "Hosts and sources with the most warnings and errors"),
    ("qdb-logs", "Warnings and errors"),
    ("qdb-rest-api", "Warnings, errors and failed queries"),
}

# Panel types that never run a query, with the reason that is printed.
QUERYLESS_PANELS = {
    "row": "row, its panels are checked on their own",
    "text": "text panel, has no query",
    "alertlist": "alert list, has no query",
    "dashlist": "dashboard list, has no query",
}

DEFAULT_MAX_DATA_POINTS = 1000
DEFAULT_MIN_INTERVAL_S = {"prometheus": 15.0, "loki": 1.0}
EXPRESSION_UID = "__expr__"


class CheckError(Exception):
    """A reason why a request, a variable or a query cannot be evaluated."""


class Unavailable(CheckError):
    """The server does not answer, which can pass, as while it starts."""


# What reading a decoded response raises when it does not have the expected form.
UNEXPECTED_RESPONSE = (KeyError, IndexError, TypeError, AttributeError, ValueError)


# --- Grafana HTTP API --------------------------------------------------------

# request(path, body=None) -> decoded JSON. The body turns it into a POST.
Request = Callable[..., Any]

RETRY_DELAYS_S = (1, 2, 4, 8, 15)
RETRY_STATUS = (502, 503, 504)


def clip(text: Any, limit: int = 300) -> str:
    """Text of the server on one printable line of bounded length."""
    printable = "".join(c if c.isprintable() else " " for c in str(text)[: 10 * limit])
    line = " ".join(printable.split())
    return line if len(line) <= limit else line[:limit] + "..."


def error_text(body: bytes) -> str:
    try:
        d = json.loads(body)
        return clip(d.get("message") or d.get("error") or d)
    except (ValueError, AttributeError):
        return clip(body.decode("utf-8", "replace"))


def has_query_results(body: bytes) -> bool:
    """Whether a failed /api/ds/query response still explains each query."""
    try:
        return bool(json.loads(body).get("results"))
    except (ValueError, AttributeError):
        return False


class RefuseRedirects(urllib.request.HTTPRedirectHandler):
    """urllib would send the password along to wherever a redirect points."""

    def redirect_request(self, *_: Any) -> None:
        return None


def opener(ca_file: Optional[str]) -> urllib.request.OpenerDirector:
    """Trusts the certificates in the file and no others, or without a file those that this host trusts."""
    try:
        context = ssl.create_default_context(cafile=os.path.expanduser(ca_file) if ca_file else None)
    except OSError as e:
        raise CheckError(f"cannot use the CA file: {e}")
    # Python 3.13 refuses private CAs without a key usage, which Alloy and browsers accept.
    context.verify_flags &= ~ssl.VERIFY_X509_STRICT
    # The CA can be one that another CA signed. Alloy does not ask for the root
    # behind it. Python does before 3.13, and before 3.10 has no name for the flag.
    context.verify_flags |= getattr(ssl, "VERIFY_X509_PARTIAL_CHAIN", 0x80000)
    return urllib.request.build_opener(RefuseRedirects, urllib.request.HTTPSHandler(context=context))


def is_untrusted(e: Exception) -> bool:
    return isinstance(getattr(e, "reason", None), ssl.SSLCertVerificationError)


def fetch_once(o: urllib.request.OpenerDirector, r: urllib.request.Request, timeout_s: float) -> bytes:
    try:
        with o.open(r, timeout=timeout_s) as response:
            return response.read()
    except urllib.error.HTTPError as e:
        if 300 <= e.code < 400:
            target = clip(e.headers.get("Location"))
            raise CheckError(f"HTTP {e.code}: redirects are not followed, this one leads to {target}")
        body = e.read()
        if has_query_results(body):
            return body
        kind = Unavailable if e.code in RETRY_STATUS else CheckError
        raise kind(f"HTTP {e.code}: {error_text(body)}")
    except (OSError, http.client.HTTPException) as e:
        if is_untrusted(e):
            raise CheckError(f"the certificate of the server is not trusted, see --ca-file: {clip(e)}")
        # HTTPException: an answer that was cut off, as at a restart.
        raise Unavailable(clip(e) or type(e).__name__)


def fetch(o: urllib.request.OpenerDirector, r: urllib.request.Request) -> bytes:
    """Send a request. A Grafana that is restarting is retried."""
    for delay in RETRY_DELAYS_S:
        try:
            return fetch_once(o, r, timeout_s=60)
        except Unavailable:
            time.sleep(delay)
    return fetch_once(o, r, timeout_s=60)


def wait_for_grafana(o: urllib.request.OpenerDirector, url: str, seconds: float) -> None:
    """Return once Grafana answers. The request carries no password."""
    deadline = time.monotonic() + seconds
    while True:
        try:
            fetch_once(o, urllib.request.Request(f"{url}/api/health"), timeout_s=10)
            return
        except Unavailable as e:
            left = deadline - time.monotonic()
            if left <= 0:
                raise Unavailable(f"Grafana does not answer: {e}")
            time.sleep(min(left, 3))


def connect(o: urllib.request.OpenerDirector, url: str, user: str, password: str) -> Request:
    token = base64.b64encode(f"{user}:{password}".encode()).decode()
    headers = {"Authorization": f"Basic {token}", "Content-Type": "application/json"}

    def request(path: str, body: Any = None) -> Any:
        data = None if body is None else json.dumps(body).encode()
        raw = fetch(o, urllib.request.Request(url + path, data, headers))
        try:
            return json.loads(raw)
        except ValueError:
            raise CheckError(f"{path}: the response is not JSON")

    return request


def with_params(path: str, params: Dict[str, Any]) -> str:
    return f"{path}?{urllib.parse.urlencode(params)}"


def find_dashboards(request: Request, folder: str) -> List[Dict[str, Any]]:
    folders = request(with_params("/api/search", {"type": "dash-folder", "limit": 5000}))
    uids = [f["uid"] for f in folders if f["title"] == folder]
    return [
        d
        for uid in uids
        for d in request(
            with_params("/api/search", {"type": "dash-db", "folderUIDs": uid, "limit": 5000})
        )
    ]


# --- Durations and the time range --------------------------------------------

UNIT_S = {"ms": 0.001, "s": 1, "m": 60, "h": 3600, "d": 86400, "w": 604800}

# roundInterval() of Grafana 13.4.1 in milliseconds: below the first number
# the interval becomes the second.
ROUNDED_INTERVALS_MS = (
    (10, 1), (15, 10), (35, 20), (75, 50), (150, 100), (350, 200), (750, 500),
    (1_500, 1_000), (3_500, 2_000), (7_500, 5_000), (12_500, 10_000), (17_500, 15_000),
    (25_000, 20_000), (45_000, 30_000), (90_000, 60_000), (210_000, 120_000),
    (450_000, 300_000), (750_000, 600_000), (1_050_000, 900_000), (1_500_000, 1_200_000),
    (2_700_000, 1_800_000), (5_400_000, 3_600_000), (9_000_000, 7_200_000),
    (16_200_000, 10_800_000), (32_400_000, 21_600_000), (86_400_000, 43_200_000),
    (604_800_000, 86_400_000), (1_814_400_000, 604_800_000), (3_628_800_000, 2_592_000_000),
)
LONGEST_INTERVAL_MS = 31_536_000_000


def parse_duration(text: str) -> float:
    """Seconds of a Grafana duration such as 15s, >30s or 1h30m."""
    t = text.strip().lstrip(">")
    if not re.fullmatch(r"(?:\d+(?:ms|[smhdw]))+", t):
        raise CheckError(f"duration not understood: {text!r}")
    return sum(int(n) * UNIT_S[u] for n, u in re.findall(r"(\d+)(ms|[smhdw])", t))


def format_duration(seconds: float) -> str:
    return f"{int(seconds)}s" if seconds >= 1 else f"{int(seconds * 1000)}ms"


def round_interval(seconds: float) -> float:
    ms = seconds * 1000
    return next((n for below, n in ROUNDED_INTERVALS_MS if ms < below), LONGEST_INTERVAL_MS) / 1000


class TimeRange(NamedTuple):
    start_ms: int
    end_ms: int

    @property
    def seconds(self) -> int:
        return (self.end_ms - self.start_ms) // 1000


def panel_time_range(panel: Dict[str, Any], t: TimeRange) -> TimeRange:
    """The dashboard's range with the panel's own timeFrom and timeShift."""
    length = panel.get("timeFrom")
    shift = panel.get("timeShift")
    start = t.end_ms - int(parse_duration(length) * 1000) if length else t.start_ms
    offset = int(parse_duration(shift) * 1000) if shift else 0
    return TimeRange(start - offset, t.end_ms - offset)


# --- Variables and their substitution ----------------------------------------


class Variable(NamedTuple):
    """A resolved variable. `form` says how it is written without a format:

    verbatim  as it is
    plain     one value inside a quoted string
    regex     one value of a multi-value variable
    group     several values as (a|b)

    A variable with an error still has a value when it has an "All" value.
    """

    values: Tuple[str, ...] = ()
    form: str = "plain"
    error: str = ""


Env = Dict[str, Variable]

REFERENCE = re.compile(
    r"\$(?P<bare>\w+)"
    r"|\[\[(?P<square>\w+?)(?::(?P<square_format>\w+))?\]\]"
    r"|\$\{(?P<brace>\w+)(?P<path>\.[^:}]+)?(?::(?P<brace_format>[^}]+))?\}"
)


def escape_regex(v: str) -> str:
    return re.sub(r"[\\^$*+?.()|\[\]{}/]", r"\\\g<0>", v)


def escape_regex_in_string(v: str) -> str:
    """Escape for a regex inside a quoted PromQL or LogQL string."""
    return re.sub(r"[$^*{}\[\]'+?.()|]", r"\\\\\g<0>", v.replace("\\", "\\" * 4))


def group(values: List[str], form: str) -> str:
    # Grafana drops the parentheses around a single value. They stay here, so
    # that host="$host" on a multi-value variable fails already with one host
    # and not only once there are two.
    return f"({'|'.join(values)})" if form == "group" else values[0]


FORMATS: Dict[str, Callable[[Variable], str]] = {
    "regex": lambda v: group([escape_regex(x) for x in v.values], v.form),
    "pipe": lambda v: "|".join(v.values),
    "csv": lambda v: ",".join(v.values),
    "raw": lambda v: ",".join(v.values),
    "text": lambda v: " + ".join(v.values),
    "glob": lambda v: "{%s}" % ",".join(v.values) if len(v.values) > 1 else v.values[0],
    "json": lambda v: json.dumps(v.values if v.form == "group" else v.values[0]),
    "doublequote": lambda v: ",".join(json.dumps(x) for x in v.values),
}

FORMS: Dict[str, Callable[[Variable], str]] = {
    "plain": lambda v: v.values[0].replace("\\", "\\\\"),
    "regex": lambda v: escape_regex_in_string(v.values[0]),
    "group": lambda v: group([escape_regex_in_string(x) for x in v.values], v.form),
}


def render(v: Variable, fmt: Optional[str]) -> str:
    if v.form == "verbatim":
        return v.values[0]
    if fmt is None:
        return FORMS[v.form](v)
    if fmt not in FORMATS:
        raise CheckError(f"variable format not supported: {fmt}")
    return FORMATS[fmt](v)


def substitute(text: str, env: Env, keep: Tuple[str, ...] = ()) -> str:
    """Replace the variable references, except the names in `keep`.

    A name that starts with a digit is a regex group such as "$1" and stays.
    """

    def replace(m: "re.Match[str]") -> str:
        name = m["bare"] or m["square"] or m["brace"]
        if name in keep or name[0].isdigit():
            return m[0]
        if name not in env:
            raise CheckError(f"variable ${name} is not defined")
        if not env[name].values:
            raise CheckError(f"variable ${name}: {env[name].error}")
        if m["path"]:
            raise CheckError(f"variable field not supported: {m[0]}")
        fmt = m["square_format"] or m["brace_format"]
        if fmt and name.startswith("__"):
            raise CheckError(f"variable format not supported: {m[0]}")
        return render(env[name], fmt)

    return REFERENCE.sub(replace, text)


def substitute_all(value: Any, env: Env, keep: Tuple[str, ...] = ()) -> Any:
    if isinstance(value, str):
        return substitute(value, env, keep)
    if isinstance(value, list):
        return [substitute_all(v, env, keep) for v in value]
    if isinstance(value, dict):
        return {k: substitute_all(v, env, keep) for k, v in value.items()}
    return value


def display_title(title: str, env: Env) -> str:
    try:
        return substitute(title, {k: v._replace(form="verbatim", values=(FORMATS["text"](v),))
                                  if v.values else v for k, v in env.items()})
    except CheckError:
        return title


def builtin_variables(t: TimeRange, interval_s: float, scrape_s: float, instant: bool) -> Env:
    interval = format_duration(interval_s)
    rate_interval = format_duration(max(interval_s + scrape_s, 4 * scrape_s))
    values = {
        "__interval": interval,
        "__interval_ms": str(int(interval_s * 1000)),
        "__rate_interval": rate_interval,
        "__rate_interval_ms": str(int(parse_duration(rate_interval) * 1000)),
        "__range": f"{t.seconds}s",
        "__range_s": str(t.seconds),
        "__range_ms": str(t.seconds * 1000),
        "__auto": f"{t.seconds}s" if instant else interval,
        "__from": str(t.start_ms),
        "__to": str(t.end_ms),
    }
    return {k: Variable((v,), "verbatim") for k, v in values.items()}


# --- Data sources ------------------------------------------------------------

Source = Dict[str, Any]


def source_uid(reference: Any) -> Optional[str]:
    return reference.get("uid") if isinstance(reference, dict) else reference


def find_source(reference: Any, env: Env, sources: List[Source]) -> Source:
    uid = substitute(source_uid(reference) or "", env)
    if uid == EXPRESSION_UID:
        return {"uid": EXPRESSION_UID, "type": EXPRESSION_UID}
    matches = [
        s
        for s in sources
        if (uid in (s["uid"], s["name"]) if uid not in ("", "default") else s["isDefault"])
    ]
    if not matches:
        raise CheckError(f"data source does not exist: {uid or 'default'}")
    return matches[0]


def scrape_interval(s: Source) -> float:
    configured = (s.get("jsonData") or {}).get("timeInterval")
    return parse_duration(configured) if configured else DEFAULT_MIN_INTERVAL_S.get(s["type"], 1.0)


def proxy_get(request: Request, s: Source, path: str, params: Dict[str, Any]) -> Any:
    given = {k: v for k, v in params.items() if v}
    return request(with_params(f"/api/datasources/proxy/uid/{s['uid']}{path}", given)).get("data")


# --- Values of query variables -----------------------------------------------

LABEL_VALUES = re.compile(r"label_values\((?:(?P<selector>.+),)?\s*(?P<label>\w+)\s*\)", re.S)
LABEL_NAMES = re.compile(r"label_names\(\s*\)")
QUERY_RESULT = re.compile(r"query_result\((?P<query>.+)\)", re.S)


def sample_text(sample: Dict[str, Any]) -> str:
    """One query_result() sample, as Grafana hands it to the variable's regex."""
    labels = ",".join(f'{k}="{v}"' for k, v in sample["metric"].items() if k != "__name__")
    at, value = sample["value"]
    return f"{sample['metric'].get('__name__', '')}{{{labels}}} {value} {int(at * 1000)}"


def prometheus_values(request: Request, s: Source, query: str, t: TimeRange) -> List[str]:
    window = {"start": t.start_ms // 1000, "end": t.end_ms // 1000}
    if LABEL_NAMES.fullmatch(query):
        return proxy_get(request, s, "/api/v1/labels", window)
    m = LABEL_VALUES.fullmatch(query)
    if m:
        path = f"/api/v1/label/{m['label']}/values"
        return proxy_get(request, s, path, {"match[]": m["selector"], **window})
    m = QUERY_RESULT.fullmatch(query)
    if m:
        params = {"query": m["query"], "time": window["end"]}
        data = proxy_get(request, s, "/api/v1/query", params)
        if data["resultType"] != "vector":
            raise CheckError("query_result() did not return a vector")
        return [sample_text(x) for x in data["result"]]
    raise CheckError(f"variable query not supported: {query}")


def loki_values(request: Request, s: Source, query: str, t: TimeRange) -> List[str]:
    window = {"start": t.start_ms * 10**6, "end": t.end_ms * 10**6}
    if LABEL_NAMES.fullmatch(query):
        return proxy_get(request, s, "/loki/api/v1/labels", window) or []
    m = LABEL_VALUES.fullmatch(query)
    if not m:
        raise CheckError(f"variable query not supported: {query}")
    path = f"/loki/api/v1/label/{m['label']}/values"
    return proxy_get(request, s, path, {"query": m["selector"], **window}) or []


def variable_query_text(query: Any) -> str:
    """The query as text. Loki's variable editor stores the parts instead."""
    if isinstance(query, str):
        return query.strip()
    if query.get("query"):
        return query["query"].strip()
    if query.get("label"):
        selector = query.get("stream")
        return f"label_values({selector + ', ' if selector else ''}{query['label']})"
    raise CheckError(f"variable query not supported: {json.dumps(query)}")


def compile_js_regex(text: str) -> "re.Pattern[str]":
    """Compile a variable's regex, given as /pattern/flags or as a pattern."""
    m = re.fullmatch(r"/(?P<pattern>.*)/(?P<flags>[a-z]*)", text, re.S)
    pattern, flags = (m["pattern"], m["flags"]) if m else (f"^{text}$", "")
    try:
        return re.compile(
            re.sub(r"\(\?<(?![=!])", "(?P<", pattern), re.I if "i" in flags else 0
        )
    except re.error as e:
        raise CheckError(f"variable regex not supported: {text}: {e}")


def match_value(m: "re.Match[str]") -> str:
    named = m.groupdict()
    captured = named.get("value") or named.get("text") or next(iter(m.groups()), None)
    return m[0] if captured is None else captured


def filter_values(values: List[str], regex: str) -> List[str]:
    if not regex:
        return values
    matches = (compile_js_regex(regex).search(v) for v in values)
    return [match_value(m) for m in matches if m]


def leading_number(v: str) -> float:
    m = re.search(r"-?\d+(?:\.\d+)?", v)
    return float(m[0]) if m else float("-inf")


def sort_values(values: List[str], order: Any) -> List[str]:
    """Sort as Grafana does: 1-2 by text, 3-4 by number, 5-8 ignoring case."""
    n = order if isinstance(order, int) else 0
    if n == 0:
        return values
    key = str if n <= 2 else leading_number if n <= 4 else str.lower
    return sorted(values, key=key, reverse=n % 2 == 0)


QUERY_BACKENDS = {"prometheus": prometheus_values, "loki": loki_values}


def query_values(
    request: Request, sources: List[Source], v: Dict[str, Any], env: Env, t: TimeRange
) -> List[str]:
    s = find_source(v.get("datasource"), env, sources)
    if s["type"] not in QUERY_BACKENDS:
        raise CheckError(f"variable queries on data source type {s['type']} are not supported")
    scrape_s = scrape_interval(s)
    scope = {**env, **builtin_variables(t, scrape_s, scrape_s, instant=True)}
    query = substitute(variable_query_text(v.get("query") or v.get("definition") or ""), scope)
    found = QUERY_BACKENDS[s["type"]](request, s, query, t)
    kept = filter_values(found, substitute(v.get("regex") or "", env))
    return sort_values(list(dict.fromkeys(x for x in kept if x)), v.get("sort"))


# --- Resolution of all variables of a dashboard ------------------------------

ALL = "$__all"


def as_list(value: Any) -> List[str]:
    items = value if isinstance(value, list) else [] if value is None else [value]
    return [str(x) for x in items]


def current_values(v: Dict[str, Any]) -> List[str]:
    return as_list((v.get("current") or {}).get("value"))


def custom_options(v: Dict[str, Any]) -> List[str]:
    """The values of "a, b" or "Name A : a, Name B : b"."""
    items = [x.strip() for x in str(v.get("query") or "").split(",")]
    return [x.split(" : ", 1)[-1].strip() for x in items if x]


def chosen(values: List[str], v: Dict[str, Any]) -> Variable:
    """Everything that was found if the variable can hold it, else the first."""
    several = bool(v.get("multi") or v.get("includeAll"))
    error = "" if values else "its query returned no value"
    if v.get("includeAll") and v.get("allValue"):
        # The panels work with this value also when the dropdown is broken.
        return Variable((v["allValue"],), "verbatim", error)
    if error:
        return Variable(error=error)
    return Variable(tuple(values), "group") if several else Variable((values[0],), "plain")


def resolve_custom(v: Dict[str, Any]) -> Variable:
    current = current_values(v)
    options = custom_options(v)
    if ALL in current:
        return chosen(options, v)
    return chosen(current or options[:1], {**v, "allValue": None})


def resolve_interval(v: Dict[str, Any]) -> Variable:
    current = current_values(v) or custom_options(v)[:1]
    if not current or current[0].startswith("$__auto"):
        return Variable(error="an automatic interval is not supported, use --set")
    return Variable((current[0],), "plain")


def resolve_text(v: Dict[str, Any]) -> Variable:
    # A current value of "" is a real value: an empty search box.
    return Variable(((current_values(v) or [str(v.get("query") or "")])[0],), "plain")


def resolve_source(v: Dict[str, Any], sources: List[Source]) -> Variable:
    uids = [s["uid"] for s in sources if s["type"] == v.get("query")]
    current = [x for x in current_values(v) if x in uids]
    return chosen(current or uids[:1], {})


def resolve_variable(
    request: Request, sources: List[Source], v: Dict[str, Any], env: Env, t: TimeRange
) -> Variable:
    kind = v.get("type")
    try:
        if kind == "query":
            return chosen(query_values(request, sources, v, env, t), v)
        if kind == "custom":
            return resolve_custom(v)
        if kind == "interval":
            return resolve_interval(v)
        if kind in ("textbox", "constant"):
            return resolve_text(v)
        if kind == "datasource":
            return resolve_source(v, sources)
        return Variable(error=f"variable type not supported: {kind}")
    except CheckError as e:
        return chosen([], v)._replace(error=str(e))


def variable_definitions(dashboard: Dict[str, Any]) -> List[Dict[str, Any]]:
    return (dashboard.get("templating") or {}).get("list") or []


def resolve_variables(
    request: Request,
    sources: List[Source],
    dashboard: Dict[str, Any],
    overrides: Dict[str, str],
    t: TimeRange,
) -> Env:
    env: Env = {}
    for v in variable_definitions(dashboard):
        name = v["name"]
        env[name] = (
            Variable((overrides[name],), "verbatim")
            if name in overrides
            else resolve_variable(request, sources, v, env, t)
        )
    return env


# --- Panels of a dashboard ---------------------------------------------------

Panel = Dict[str, Any]


def walk_panels(panels: List[Panel]) -> Iterator[Tuple[Panel, List[str]]]:
    """Every panel with the variables it repeats over, its row's included.

    A collapsed row holds its panels. An expanded row is followed by them.
    """
    row_repeat: List[str] = []
    for p in panels:
        own = [p["repeat"]] if p.get("repeat") else []
        if p.get("type") == "row":
            row_repeat = own
            yield p, []
            for nested in p.get("panels") or []:
                yield nested, own + ([nested["repeat"]] if nested.get("repeat") else [])
        else:
            yield p, row_repeat + own


def repeat_scopes(names: List[str], env: Env) -> List[Env]:
    """One environment per copy that Grafana draws of a repeated panel."""
    known = [n for n in dict.fromkeys(names) if n in env and env[n].form == "group"]
    return [
        {**env, **{n: Variable((x,), "regex") for n, x in zip(known, combination)}}
        for combination in itertools.product(*(env[n].values for n in known))
    ]


def with_shared_targets(panel: Panel, panels: List[Panel]) -> Panel:
    """Follow a panel that reuses the result of another one."""
    if source_uid(panel.get("datasource")) != "-- Dashboard --":
        return panel
    wanted = {t.get("panelId") for t in panel.get("targets") or []}
    shared = next((p for p in panels if p.get("id") in wanted), None)
    if shared is None or source_uid(shared.get("datasource")) == "-- Dashboard --":
        raise CheckError("the panel whose result is shared was not found")
    return {**panel, "datasource": shared.get("datasource"), "targets": shared.get("targets")}


# --- Queries of a panel ------------------------------------------------------


class Outcome(NamedTuple):
    ref: str
    status: str
    count: int = 0
    unit: str = ""
    message: str = ""


def target_source(panel: Panel, target: Dict[str, Any], env: Env, sources: List[Source]) -> Source:
    """The panel's data source, unless the panel mixes several or names none."""
    own, common = target.get("datasource"), panel.get("datasource")
    mixed = source_uid(common) in (None, "", "-- Mixed --")
    use_own = mixed or source_uid(own) == EXPRESSION_UID
    return find_source(own if use_own else common, env, sources)


def is_instant(target: Dict[str, Any], kind: str) -> bool:
    if kind == "loki":
        # Loki answers a log query only as a range query, and so does Grafana.
        selects_lines = str(target.get("expr") or "").lstrip().startswith("{")
        asked = target.get("queryType") == "instant" or bool(target.get("instant"))
        return asked and not selects_lines
    return bool(target.get("instant")) and not target.get("range")


def type_specific_fields(target: Dict[str, Any], kind: str, instant: bool) -> Dict[str, Any]:
    if kind == "loki":
        return {"queryType": "instant" if instant else "range"}
    if kind == "prometheus":
        both = bool(target.get("instant"))
        return {"instant": both, "range": not instant, "exemplar": False}
    return {}


def build_query(
    panel: Panel,
    target: Dict[str, Any],
    env: Env,
    sources: List[Source],
    t: TimeRange,
    refs: Tuple[str, ...],
) -> Dict[str, Any]:
    s = target_source(panel, target, env, sources)
    kind = s["type"]
    points = panel.get("maxDataPoints") or DEFAULT_MAX_DATA_POINTS
    own_step = substitute(target.get("interval") or "", env)
    panel_step = substitute(panel.get("interval") or "", env)
    scrape_s = parse_duration(own_step) if own_step else scrape_interval(s)
    least_s = max(scrape_s, parse_duration(panel_step) if panel_step else 0)
    interval_s = max(round_interval(t.seconds / points), least_s)
    instant = is_instant(target, kind)
    scope = {**env, **builtin_variables(t, interval_s, scrape_s, instant)}
    # In an expression "$A" is the result of query A.
    keep = refs if kind == EXPRESSION_UID else ()
    ignored = ("datasource", "legendFormat", "refId")
    return {
        **{k: substitute_all(v, scope, keep) for k, v in target.items() if k not in ignored},
        **type_specific_fields(target, kind, instant),
        "refId": target["refId"],
        "datasource": {"type": kind, "uid": s["uid"]},
        "intervalMs": int(interval_s * 1000),
        "maxDataPoints": points,
    }


def count_frame(frame: Dict[str, Any]) -> Tuple[int, str]:
    """How much a frame holds: series, rows of a table, or log lines.

    NaN and infinity arrive as null and do not count.
    """
    fields = frame.get("schema", {}).get("fields") or []
    columns = frame.get("data", {}).get("values") or []
    present = [
        (f.get("type"), sum(x is not None for x in column)) for f, column in zip(fields, columns)
    ]
    numbers = [n for kind, n in present if kind in ("number", "boolean")]
    strings = [n for kind, n in present if kind == "string"]
    if numbers and strings:
        return max(numbers), "rows"
    if numbers:
        return sum(n > 0 for n in numbers), "series"
    return max(strings, default=0), "lines"


def read_result(ref: str, result: Optional[Dict[str, Any]]) -> Outcome:
    if result is None:
        return Outcome(ref, ERROR, message="Grafana returned no result for this query")
    if result.get("error"):
        return Outcome(ref, ERROR, message=clip(result["error"]))
    counts = [c for c in map(count_frame, result.get("frames") or []) if c[0]]
    if not counts:
        return Outcome(ref, NO_DATA, message="no data")
    return Outcome(ref, PASS, sum(n for n, _ in counts), counts[0][1])


def run_queries(request: Request, queries: List[Dict[str, Any]], t: TimeRange) -> List[Outcome]:
    """Run the queries of a panel in one request, as Grafana does."""
    if not queries:
        return []
    body = {"from": str(t.start_ms), "to": str(t.end_ms), "queries": queries}
    try:
        results = request("/api/ds/query", body).get("results") or {}
    except CheckError as e:
        return [Outcome(q["refId"], ERROR, message=str(e)) for q in queries]
    return [read_result(q["refId"], results.get(q["refId"])) for q in queries]


def with_ref_ids(targets: List[Dict[str, Any]]) -> List[Dict[str, Any]]:
    return [{**x, "refId": x.get("refId") or f"Q{i}"} for i, x in enumerate(targets)]


def is_empty(target: Dict[str, Any]) -> bool:
    return "expr" in target and not str(target["expr"]).strip()


def check_targets(
    request: Request, sources: List[Source], panel: Panel, env: Env, dashboard_range: TimeRange
) -> List[Outcome]:
    """The outcome of every target that the panel shows."""
    t = panel_time_range(panel, dashboard_range)
    targets = with_ref_ids(panel.get("targets") or [])
    refs = tuple(x["refId"] for x in targets)
    hidden = {x["refId"] for x in targets if x.get("hide")}
    queries: List[Dict[str, Any]] = []
    failed: List[Outcome] = []
    for x in targets:
        try:
            if is_empty(x):
                raise CheckError("the query is empty")
            queries.append(build_query(panel, x, env, sources, t, refs))
        except CheckError as e:
            failed.append(Outcome(x["refId"], ERROR, message=str(e)))
    # Hidden queries run too, because an expression may read them.
    outcomes = failed + run_queries(request, queries, t)
    return sorted((o for o in outcomes if o.ref not in hidden), key=lambda o: refs.index(o.ref))


# --- Results -----------------------------------------------------------------


def panel_result(title: str, kind: str, status: str, message: str = "") -> Dict[str, Any]:
    return {
        "panel": title,
        "type": kind,
        "status": status,
        "count": 0,
        "unit": "",
        "message": message,
        "targets": [],
    }


def combine_status(outcomes: List[Outcome]) -> str:
    """The worst status of the queries. A panel that shows none has no data."""
    found = {o.status for o in outcomes}
    return next((s for s in (ERROR, NO_DATA, EMPTY, PASS) if s in found), NO_DATA)


def accept_empty(o: Outcome) -> Outcome:
    return o._replace(status=EMPTY, message="no data, as on a quiet cluster") if o.status == NO_DATA else o


def summarize_outcomes(title: str, kind: str, outcomes: List[Outcome]) -> Dict[str, Any]:
    passed = [o for o in outcomes if o.status == PASS]
    problems = [f"query {o.ref}: {o.message}" for o in outcomes if o.status != PASS]
    return {
        **panel_result(title, kind, combine_status(outcomes)),
        "count": sum(o.count for o in passed),
        "unit": passed[0].unit if passed else "",
        "message": "; ".join(problems) if outcomes else "the panel shows no query",
        "targets": [o._asdict() for o in outcomes],
    }


def check_panel(
    request: Request,
    sources: List[Source],
    panel: Panel,
    panels: List[Panel],
    env: Env,
    t: TimeRange,
    may_be_empty: bool,
) -> Dict[str, Any]:
    kind = panel.get("type") or "unknown"
    title = display_title(panel.get("title") or f"(untitled, id {panel.get('id')})", env)
    if kind in QUERYLESS_PANELS:
        return panel_result(title, kind, SKIPPED, QUERYLESS_PANELS[kind])
    if panel.get("libraryPanel"):
        return panel_result(title, kind, ERROR, "library panels are not supported")
    try:
        shown = with_shared_targets(panel, panels)
        outcomes = check_targets(request, sources, shown, env, t)
        accepted = [accept_empty(o) for o in outcomes] if may_be_empty else outcomes
        return summarize_outcomes(title, kind, accepted)
    except CheckError as e:
        return panel_result(title, kind, ERROR, str(e))


def fetch_dashboard(request: Request, uid: str) -> Dict[str, Any]:
    try:
        d = request(f"/api/dashboards/uid/{uid}")["dashboard"]
    except CheckError as e:
        raise CheckError(f"dashboard {uid}: {e}")
    if "elements" in d or "rows" in d:
        raise CheckError(f"dashboard {uid}: its model is not supported, only the classic one is")
    return d


def refuse_unknown_overrides(overrides: Dict[str, str], dashboards: List[Dict[str, Any]]) -> None:
    known = {v["name"] for d in dashboards for v in variable_definitions(d)}
    unknown = sorted(set(overrides) - known)
    if dashboards and unknown:
        raise CheckError(f"--set: no dashboard has a variable {', '.join(unknown)}")


def check_dashboard(
    request: Request,
    sources: List[Source],
    d: Dict[str, Any],
    overrides: Dict[str, str],
    t: TimeRange,
) -> Dict[str, Any]:
    env = resolve_variables(request, sources, d, overrides, t)
    walked = list(walk_panels(d.get("panels") or []))
    panels = [p for p, _ in walked]
    return {
        "dashboard": d["title"],
        "uid": d["uid"],
        "variables": {name: ", ".join(v.values) for name, v in env.items()},
        "variable_errors": {name: v.error for name, v in env.items() if v.error},
        "panels": [
            check_panel(
                request, sources, p, panels, scope, t, (d["uid"], p.get("title")) in MAY_BE_EMPTY
            )
            for p, repeats in walked
            for scope in repeat_scopes(repeats, env)
        ],
    }


def count_statuses(panels: List[Dict[str, Any]]) -> Dict[str, int]:
    statuses = (PASS, EMPTY, NO_DATA, ERROR, SKIPPED)
    counts = {s: sum(p["status"] == s for p in panels) for s in statuses}
    return {"checked": len(panels) - counts[SKIPPED], **counts}


def is_ok(d: Dict[str, Any]) -> bool:
    """A dashboard without a single passing panel is not ok."""
    c = count_statuses(d["panels"])
    return c[PASS] > 0 and c["checked"] == c[PASS] + c[EMPTY] and not d["variable_errors"]


def build_report(folder: str, dashboards: List[Dict[str, Any]]) -> Dict[str, Any]:
    total = count_statuses([p for d in dashboards for p in d["panels"]])
    return {
        "folder": folder,
        "dashboards": [{**d, "summary": count_statuses(d["panels"])} for d in dashboards],
        "total": {"dashboards": len(dashboards), **total},
        "ok": bool(dashboards) and all(is_ok(d) for d in dashboards),
    }


# --- Output ------------------------------------------------------------------


def format_counts(c: Dict[str, int]) -> str:
    return (
        f"{c['checked']} checked, {c[PASS]} passed, {c[EMPTY]} empty as allowed, "
        f"{c[NO_DATA]} without data, {c[ERROR]} with an error, {c[SKIPPED]} skipped"
    )


def format_panel(dashboard: str, p: Dict[str, Any]) -> str:
    amount = f"{p['count']} {p['unit']}" if p["count"] else ""
    detail = "; ".join(x for x in (amount, p["message"]) if x)
    return f"{p['status']:<8} {dashboard} | {p['panel']} | {p['type']} | {detail}"


def format_dashboard(d: Dict[str, Any]) -> List[str]:
    title = d["dashboard"]
    return [
        *(f"{'VARIABLE':<8} {title} | ${name} = {v}" for name, v in d["variables"].items()),
        *(f"{ERROR:<8} {title} | ${name} | {e}" for name, e in d["variable_errors"].items()),
        *(format_panel(title, p) for p in d["panels"]),
        f"{'SUMMARY':<8} {title}: {format_counts(d['summary'])}",
        "",
    ]


def format_report(r: Dict[str, Any]) -> str:
    total = r["total"]
    lines = [line for d in r["dashboards"] for line in format_dashboard(d)]
    verdict = "OK" if r["ok"] else "FAILED"
    empty = "" if total["dashboards"] else f' (no dashboard in a folder named "{r["folder"]}")'
    return "\n".join(
        [*lines, f"TOTAL    {total['dashboards']} dashboards: {format_counts(total)}",
         f"RESULT   {verdict}{empty}"]
    )


# --- Command line ------------------------------------------------------------


def parse_override(text: str) -> Tuple[str, str]:
    name, separator, value = text.partition("=")
    if not name or not separator:
        raise argparse.ArgumentTypeError(f"expected name=value, got {text!r}")
    return name, value


def positive_int(text: str) -> int:
    n = int(text)
    if n <= 0:
        raise argparse.ArgumentTypeError("must be greater than zero")
    return n


def not_negative_int(text: str) -> int:
    n = int(text)
    if n < 0:
        raise argparse.ArgumentTypeError("must not be negative")
    return n


def is_loopback(host: str) -> bool:
    try:
        return host == "localhost" or ipaddress.ip_address(host).is_loopback
    except ValueError:
        return False


def base_url(text: str) -> str:
    """The URL without a trailing slash. A refused one can hold a password and is not repeated.

    The password is sent with every request, so plain HTTP is only for a port forward.
    """
    try:
        u = urllib.parse.urlsplit(text)
        # Reading the port is what validates it.
        valid = u.hostname and u.port != 0 and (
            u.scheme == "https" or (u.scheme == "http" and is_loopback(u.hostname))
        )
    except ValueError:
        valid = False
    if not valid or "@" in text or "?" in text or "#" in text or re.search(r"\s", text):
        raise argparse.ArgumentTypeError(
            "expected a URL such as https://10.0.0.10; http:// is only for a loopback address"
        )
    return text.rstrip("/")


def add_connection_arguments(p: argparse.ArgumentParser) -> None:
    p.add_argument("--grafana", required=True, type=base_url, metavar="URL")
    p.add_argument(
        "--ca-file",
        metavar="FILE",
        help="CA certificate of the server in PEM form (default: the CAs that this host trusts)",
    )
    p.add_argument("--user", default="admin")
    p.add_argument(
        "--password-file", metavar="FILE", help="without it the password is read from GRAFANA_PASSWORD"
    )
    p.add_argument(
        "--wait",
        type=not_negative_int,
        default=30,
        metavar="SECONDS",
        help="how long to wait for Grafana to answer (default: %(default)s)",
    )


def parse_arguments(argv: List[str]) -> argparse.Namespace:
    p = argparse.ArgumentParser(
        description="Check that every panel of every dashboard in a Grafana folder returns data.",
        epilog="Exit status: 0 passed, 1 a check failed, 2 the check could not run.",
    )
    add_connection_arguments(p)
    p.add_argument("--folder", default="QuasarDB", help="folder title (default: %(default)s)")
    p.add_argument("--range-minutes", type=positive_int, default=60, metavar="N")
    p.add_argument(
        "--set",
        dest="overrides",
        action="append",
        type=parse_override,
        default=[],
        metavar="NAME=VALUE",
        help="use this value, unescaped, for a template variable; may be repeated",
    )
    p.add_argument("--json", action="store_true", help="print the result as JSON")
    return p.parse_args(argv)


def read_password(path: Optional[str]) -> str:
    if path:
        try:
            with open(os.path.expanduser(path), encoding="utf-8") as f:
                password = f.read().rstrip("\r\n")
        except OSError as e:
            raise CheckError(f"cannot read the password file: {e}")
        except ValueError:
            raise CheckError("the password file is not text")
        if not password:
            raise CheckError("the password file is empty")
        return password
    if os.environ.get("GRAFANA_PASSWORD"):
        return os.environ["GRAFANA_PASSWORD"]
    raise CheckError("no password: give --password-file or set GRAFANA_PASSWORD")


def last_minutes(n: int) -> TimeRange:
    now_ms = int(time.time() * 1000)
    return TimeRange(now_ms - n * 60000, now_ms)


def run_check(a: argparse.Namespace) -> Dict[str, Any]:
    o = opener(a.ca_file)
    request = connect(o, a.grafana, a.user, read_password(a.password_file))
    wait_for_grafana(o, a.grafana, a.wait)
    served = [fetch_dashboard(request, d["uid"]) for d in find_dashboards(request, a.folder)]
    overrides = dict(a.overrides)
    refuse_unknown_overrides(overrides, served)
    sources = request("/api/datasources")
    t = last_minutes(a.range_minutes)
    return build_report(a.folder, [check_dashboard(request, sources, d, overrides, t) for d in served])


def main(argv: List[str]) -> int:
    a = parse_arguments(argv)
    try:
        report = run_check(a)
    except CheckError as e:
        print(f"check_dashboards: {e}", file=sys.stderr)
        return 2
    except UNEXPECTED_RESPONSE as e:
        print(f"check_dashboards: unexpected response: {type(e).__name__}: {clip(e)}", file=sys.stderr)
        return 2
    print(json.dumps(report, indent=2) if a.json else format_report(report))
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
