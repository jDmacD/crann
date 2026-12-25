"""Token accounting from OpenCode's SQLite database.

`export` prints InfluxDB line protocol for Telegraf's inputs.exec (tables
opencode_usage, opencode_cap, opencode_exporter). `report --days N` prints a
JSON summary computed straight from the database.

The database holds whole conversations. Only the columns and JSON paths named
in MESSAGES_SQL are ever read: no titles, content or error text.

The relay's watch and patrol sessions run on the server's default agent, so
their messages are labelled from the session's metadata instead: "watch", or
"patrol-<name>" for a patrol (see _agent_label). `report` does this for every
message, `export` only for those created from LABELS_SINCE_MS on.

`export` can't know whether Telegraf delivered its lines: they are lost if
Telegraf restarts while the database is unreachable. So besides the 15-minute
overlap of every run, a pass every 6 hours re-sends the last 48 hours. Lines
older than that pass reaches are not recovered; deleting state.json
re-sends everything from the last 27 days.
"""

import argparse
import json
import math
import os
import pwd
import re
import sqlite3
import sys
import time
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ElementTree
from datetime import date, datetime, timezone

ECB_URL = "https://www.ecb.europa.eu/stats/eurofxref/eurofxref-daily.xml"
FRANKFURTER_URL = "https://api.frankfurter.dev/v1/latest?base=USD&symbols=EUR"

MINUTE_MS = 60_000
DAY_MS = 86_400_000
OVERLAP_MS = 15 * MINUTE_MS
RESEND_EVERY_MS = DAY_MS // 4
RESEND_WINDOW_MS = 2 * DAY_MS
# The tables keep 30 days; never send anything close to that.
BACKFILL_MS = 27 * DAY_MS
FETCH_TIMEOUT_S = 5
FETCH_RETRY_S = 900
BUSY_TIMEOUT_S = 10

# `export` labels messages created from this time on by their relay session;
# older ones keep the message's own agent. agent is a tag, so re-sending an
# already sent message under a new label would make a second row, which the
# rollups would count twice. The exporter with this constant must be deployed
# before this time: if that is missed, move it past the deployment.
LABELS_SINCE_MS = int(datetime(2026, 12, 25, 18, tzinfo=timezone.utc).timestamp()) * 1000
# A message agent that the session label replaces; any other was chosen by hand.
DEFAULT_AGENTS = (None, "", "build", "watch")
# The stamp that the patrol timers append to the name (relay.ts, patrolName).
PATROL_STAMP = re.compile(r"-\d{8}T\d{4,6}Z?\Z", re.ASCII)
PATROL_NAME = re.compile(r"[a-z0-9-]{1,40}")

BILLING = {"claude-agent": "subscription", "mistral": "payg", "ollama": "local"}
WINDOWS = ("five_hour", "seven_day")
TOKEN_FIELDS = (
    "input_tokens",
    "output_tokens",
    "reasoning_tokens",
    "cache_read_tokens",
    "cache_write_tokens",
)

_CAP_COLUMNS = ",\n".join(
    f"  json_extract(m.data, '$.native.rateLimit.unifiedWindows.{w}.{key}') AS {w}_{key}"
    for w in WINDOWS
    for key in ("utilization", "resetsAt", "status")
)

MESSAGES_SQL = f"""
SELECT
  m.id AS message_id,
  m.session_id AS session_id,
  m.time_created AS time_created,
  m.time_updated AS time_updated,
  s.parent_id AS parent_session_id,
  s.version AS opencode_version,
  CASE WHEN json_valid(s.metadata) THEN json_extract(s.metadata, '$.starship') END AS session_starship,
  CASE WHEN json_valid(s.metadata) THEN json_extract(s.metadata, '$.group') END AS session_group,
  json_extract(m.data, '$.agent') AS agent,
  json_extract(m.data, '$.model.id') AS model,
  json_extract(m.data, '$.model.providerID') AS provider,
  json_type(m.data, '$.tokens') AS tokens_type,
  json_extract(m.data, '$.tokens.input') AS input_tokens,
  json_extract(m.data, '$.tokens.output') AS output_tokens,
  json_extract(m.data, '$.tokens.reasoning') AS reasoning_tokens,
  json_extract(m.data, '$.tokens.cache.read') AS cache_read_tokens,
  json_extract(m.data, '$.tokens.cache.write') AS cache_write_tokens,
  json_extract(m.data, '$.cost') AS cost,
  json_type(m.data, '$.time.completed') AS completed_type,
  json_type(m.data, '$.error') AS error_type,
{_CAP_COLUMNS}
FROM session_message AS m
LEFT JOIN session_v2 AS s ON s.id = m.session_id
WHERE m.type = 'assistant'
  AND m.time_updated >= ?
  AND m.time_created >= ?
  AND json_valid(m.data)
ORDER BY m.time_created, m.id
"""


class UsageError(Exception):
    pass


# ---------- database ----------


def _number(value):
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    return value if math.isfinite(value) else None


def read_messages(path, updated_since, created_since):
    """Finished assistant messages, as dicts."""
    uri = "file:" + urllib.parse.quote(os.path.abspath(path)) + "?mode=ro"
    try:
        conn = sqlite3.connect(uri, uri=True, timeout=BUSY_TIMEOUT_S)
        try:
            conn.row_factory = sqlite3.Row
            # The relay cuts a long group mid-character at times; half a
            # surrogate pair must not stop the whole scan.
            conn.text_factory = lambda raw: raw.decode("utf-8", "replace")
            conn.execute("PRAGMA query_only = ON")
            rows = conn.execute(MESSAGES_SQL, (updated_since, created_since)).fetchall()
        finally:
            conn.close()
    except sqlite3.Error as err:
        raise UsageError(f"{os.path.basename(path)}: {str(err)[:200]}") from None
    return [m for m in (_message(r) for r in rows) if m is not None]


def _agent_label(row):
    """The agent name by relay session, or None to keep the message's own.

    The group of an alert holds free text: only a well-formed patrol name
    ever leaves this function.
    """
    if row["session_starship"] != "watch" or row["parent_session_id"] or row["agent"] not in DEFAULT_AGENTS:
        return None
    group = row["session_group"]
    if isinstance(group, str) and group.startswith("patrol/"):
        name = PATROL_STAMP.sub("", group.removeprefix("patrol/"))
        if PATROL_NAME.fullmatch(name):
            return f"patrol-{name}"
    return "watch"


def _message(row):
    failed = row["error_type"] not in (None, "null")
    if row["completed_type"] in (None, "null") and not failed:
        return None
    provider = str(row["provider"] or "unknown")
    m = {
        # "" rather than absent: the catalogue's views need every column.
        "message_id": str(row["message_id"] or ""),
        "session_id": str(row["session_id"] or ""),
        "parent_session_id": str(row["parent_session_id"] or ""),
        "opencode_version": str(row["opencode_version"] or ""),
        "time_created": int(row["time_created"]),
        "time_updated": int(row["time_updated"]),
        "agent": str(row["agent"] or "unknown"),
        "label": _agent_label(row) or str(row["agent"] or "unknown"),
        "model": str(row["model"] or "unknown"),
        "provider": provider,
        "billing": BILLING.get(provider, "unknown"),
        "failed": failed,
        "has_tokens": row["tokens_type"] == "object",
        "cost": _number(row["cost"]),
        "caps": {},
    }
    for field in TOKEN_FIELDS:
        m[field] = int(_number(row[field]) or 0)
    if provider == "claude-agent":
        for window in WINDOWS:
            utilization = _number(row[f"{window}_utilization"])
            resets_at = _number(row[f"{window}_resetsAt"])
            status = row[f"{window}_status"]
            if utilization is not None:
                m["caps"][window] = {
                    "utilization": float(utilization),
                    "resets_at": int(resets_at or 0),  # 0: not reported
                    "status": status if isinstance(status, str) else "",
                }
    return m


# ---------- prices ----------


def load_prices(path):
    with open(path, encoding="utf-8") as f:
        return json.load(f)["models"]


def price_entry(prices, provider, model, when_ms):
    entries = prices.get(f"{provider}/{model}")
    if not entries:
        return None
    day = datetime.fromtimestamp(when_ms / 1000, timezone.utc).date().isoformat()
    ordered = sorted(entries, key=lambda e: e["effective_from"])
    current = [e for e in ordered if e["effective_from"] <= day]
    return current[-1] if current else ordered[0]


def list_price(entry, m):
    prompt = m["input_tokens"] + m["cache_read_tokens"] + m["cache_write_tokens"]
    rates = entry
    long_context = entry.get("long_context")
    if long_context and prompt > long_context["above_prompt_tokens"]:
        rates = long_context
    total = (
        m["input_tokens"] * rates["input"]
        + (m["output_tokens"] + m["reasoning_tokens"]) * rates["output"]
        # No published cache price: count those tokens at the input rate.
        + m["cache_read_tokens"] * rates.get("cache_read", rates["input"])
        + m["cache_write_tokens"] * rates.get("cache_write", rates["input"])
    )
    return total / 1_000_000


def cost(prices, m):
    """(price_known, usd, list_usd); None means "don't know", never 0."""
    if m["provider"] == "ollama":
        return True, 0.0, 0.0
    entry = price_entry(prices, m["provider"], m["model"], m["time_created"])
    if entry is None:
        return False, None, None
    listed = float(list_price(entry, m))  # 0.0 without tokens
    if m["provider"] != "mistral":
        return True, listed, listed
    if m["cost"] is not None:
        return True, float(m["cost"]), listed
    return True, None if m["has_tokens"] else 0.0, listed


# ---------- exchange rate ----------


def _fetch(url):
    with urllib.request.urlopen(url, timeout=FETCH_TIMEOUT_S) as response:
        return response.read(65536)


def parse_ecb(body):
    root = ElementTree.fromstring(body)
    day = usd = None
    for cube in root.iter():
        if "time" in cube.attrib:
            day = cube.attrib["time"]
        if cube.attrib.get("currency") == "USD":
            usd = float(cube.attrib["rate"])
    # ECB quotes USD per EUR.
    return 1 / usd, day


def parse_frankfurter(body):
    data = json.loads(body)
    return float(data["rates"]["EUR"]), data["date"]


def _plausible(rate, day):
    date.fromisoformat(day)
    if not 0.1 < rate < 10:
        raise ValueError("implausible exchange rate")


def exchange_rate(state_dir, now_s, fetch=_fetch):
    """{"eur_per_usd", "rate_date"} or None. One successful fetch a day."""
    path = os.path.join(state_dir, "rate.json")
    cached = load_json(path)
    today = datetime.fromtimestamp(now_s, timezone.utc).date().isoformat()
    good = cached if "eur_per_usd" in cached else None
    if cached.get("fetched") == today:
        return good
    if now_s - cached.get("attempted", 0) < FETCH_RETRY_S:
        return good
    for url, parse in ((ECB_URL, parse_ecb), (FRANKFURTER_URL, parse_frankfurter)):
        try:
            rate, day = parse(fetch(url))
            _plausible(rate, day)
        except Exception as err:  # any failure keeps the last good rate
            host = urllib.parse.urlsplit(url).hostname
            print(f"opencode-usage: no rate from {host}: {type(err).__name__}", file=sys.stderr)
            continue
        good = {"eur_per_usd": rate, "rate_date": day, "fetched": today, "attempted": now_s}
        save_json(path, good)
        return good
    save_json(path, {**cached, "attempted": now_s})
    return good


# ---------- state ----------


def default_home():
    # Not $HOME: under sudo it depends on the sudoers environment policy.
    return pwd.getpwuid(os.getuid()).pw_dir


def load_json(path):
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def save_json(path, data):
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    tmp = f"{path}.{os.getpid()}.tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f)
    os.replace(tmp, path)


# ---------- line protocol ----------


def _plain(value):
    return "".join(c if c.isprintable() else " " for c in str(value))[:200]


def escape_tag(value):
    # A trailing backslash would swallow the separator that follows.
    text = _plain(value).replace("\\", "/") or "unknown"
    return text.replace(",", "\\,").replace("=", "\\=").replace(" ", "\\ ")


def field_value(value):
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, int):
        return f"{value}i"
    if isinstance(value, float):
        return repr(value)
    escaped = _plain(value).replace("\\", "\\\\").replace('"', '\\"')
    return f'"{escaped}"'


def line(measurement, tags, fields, time_ms):
    tag_text = "".join(f",{k}={escape_tag(v)}" for k, v in sorted(tags.items()))
    field_text = ",".join(f"{k}={field_value(v)}" for k, v in fields.items() if v is not None)
    return f"{measurement}{tag_text} {field_text} {time_ms * 1_000_000}"


def usage_lines(db, m, prices, rate):
    known, usd, listed = cost(prices, m)
    # Every field is always sent (the views need the columns), except money
    # without a price or a rate. Value types decide the column types: ints
    # get the i suffix, floats never do.
    fields = {
        "message_id": m["message_id"],
        "session_id": m["session_id"],
        "parent_session_id": m["parent_session_id"],
        **{f: m[f] for f in TOKEN_FIELDS},
        "usd": usd,
        "list_usd": listed,
        "eur": float(usd * rate["eur_per_usd"]) if rate and usd is not None else None,
        "eur_per_usd": float(rate["eur_per_usd"]) if rate else None,
        "rate_date": rate["rate_date"] if rate else None,
        "price_known": known,
        "has_tokens": m["has_tokens"],
        "failed": m["failed"],
        "opencode_version": m["opencode_version"],
    }
    tags = {
        "db": db,
        "provider": m["provider"],
        "model": m["model"],
        "agent": m["label"] if m["time_created"] >= LABELS_SINCE_MS else m["agent"],
        "billing": m["billing"],
    }
    yield line("opencode_usage", tags, fields, m["time_created"])
    for window, cap in m["caps"].items():
        fields = {
            "utilization": cap["utilization"],
            "resets_at": cap["resets_at"],
            "status": cap["status"],
            "message_id": m["message_id"],
            "opencode_version": m["opencode_version"],
        }
        yield line("opencode_cap", {"db": db, "window": window}, fields, m["time_created"])


# ---------- export ----------


def export(databases, prices, state_dir, now_s, fetch=_fetch):
    """(lines, new state). The caller saves the state once the lines are out."""
    now_ms = int(now_s * 1000)
    state_path = os.path.join(state_dir, "state.json")
    state = load_json(state_path)
    rate = exchange_rate(state_dir, now_s, fetch)
    out = []
    for path in databases:
        db = os.path.basename(path)
        key = os.path.abspath(path)
        previous = state.get(key, {})
        watermark = previous.get("watermark")
        oldest = now_ms - BACKFILL_MS
        emit_since = oldest if watermark is None else min(watermark, now_ms - OVERLAP_MS)
        # Missing, invalid or in the future: due. The backfill counts as one.
        resent = _number(previous.get("resent"))
        if watermark is None or resent is None or not 0 <= now_ms - resent < RESEND_EVERY_MS:
            emit_since = min(emit_since, now_ms - RESEND_WINDOW_MS)
            resent = now_ms
        # One scan for both: what to send, and the last 24 h for the health line.
        rows = read_messages(path, min(emit_since, now_ms - DAY_MS), oldest)
        last = dict(previous.get("last", {}))
        no_tokens = unknown = 0
        for m in rows:
            created = m["time_created"]
            seen = ["message"]
            if m["provider"] == "claude-agent":
                seen.append("claude_message")
            if m["caps"]:
                seen.append("cap")
            for kind in seen:
                last[kind] = max(last.get(kind, 0), created)
            if created >= now_ms - DAY_MS:
                no_tokens += not m["has_tokens"]
                unknown += not cost(prices, m)[0]
            if m["time_updated"] >= emit_since:
                out.extend(usage_lines(db, m, prices, rate))
        health = {
            f"last_{kind}_age_s": max(0, (now_ms - last[kind]) // 1000) if kind in last else None
            for kind in ("message", "claude_message", "cap")
        }
        health["no_token_messages_24h"] = no_tokens
        health["unknown_price_messages_24h"] = unknown
        if rate is not None:
            today = datetime.fromtimestamp(now_s, timezone.utc).date()
            health["rate_age_days"] = (today - date.fromisoformat(rate["rate_date"])).days
        out.append(line("opencode_exporter", {"db": db}, health, now_ms))
        state[key] = {"watermark": now_ms, "resent": resent, "last": last}
    return out, state


# ---------- report ----------


def _iso(seconds):
    return datetime.fromtimestamp(seconds, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def report(databases, prices, state_dir, days, now_s, fetch=_fetch):
    now_ms = int(now_s * 1000)
    since = now_ms - days * DAY_MS
    # Caps are looked for over at least the weekly window.
    read_since = min(since, now_ms - 8 * DAY_MS)
    rate = exchange_rate(state_dir, now_s, fetch)
    rows = {}
    caps = {}
    totals = {"claude_api_equivalent": 0.0, "mistral_spend": 0.0}
    total_key = {"subscription": "claude_api_equivalent", "payg": "mistral_spend"}
    for path in databases:
        for m in read_messages(path, read_since, read_since):
            for window, cap in m["caps"].items():
                if window not in caps or m["time_created"] > caps[window][0]:
                    caps[window] = (m["time_created"], cap)
            if m["time_created"] < since:
                continue
            key = (m["label"], m["provider"], m["model"])
            row = rows.setdefault(
                key,
                {
                    "agent": m["label"],
                    "model": f"{m['provider']}/{m['model']}",
                    "billing": m["billing"],
                    "messages": 0,
                    "sessions": set(),
                    "failed": 0,
                    **{f: 0 for f in TOKEN_FIELDS},
                    "usd": None,
                    "unpriced_messages": 0,
                },
            )
            row["messages"] += 1
            row["sessions"].add(m["session_id"])
            row["failed"] += m["failed"]
            for f in TOKEN_FIELDS:
                row[f] += m[f]
            usd = cost(prices, m)[1]
            if usd is None:
                row["unpriced_messages"] += 1
                continue
            row["usd"] = (row["usd"] or 0.0) + usd
            if m["billing"] in total_key:
                totals[total_key[m["billing"]]] += usd

    # EUR, or USD (and labelled so) when there has never been a rate.
    currency = "eur" if rate else "usd"
    factor = rate["eur_per_usd"] if rate else 1.0
    out_rows = []
    for row in sorted(rows.values(), key=lambda r: (-(r["usd"] or 0), r["agent"], r["model"])):
        prompt = row["input_tokens"] + row["cache_read_tokens"] + row["cache_write_tokens"]
        row["sessions"] = len(row["sessions"])
        row["cache_read_share"] = round(row["cache_read_tokens"] / prompt, 3) if prompt else None
        usd = row.pop("usd")
        if usd is not None:
            row[currency] = round(usd * factor, 4)
        if not row["unpriced_messages"]:
            del row["unpriced_messages"]
        out_rows.append(row)

    latest_caps = []
    for window in WINDOWS:
        if window not in caps:
            continue
        time_ms, cap = caps[window]
        entry = {"window": window, **cap, "read_at": _iso(time_ms / 1000), "age_s": max(0, (now_ms - time_ms) // 1000)}
        if entry["resets_at"]:
            entry["reset_passed"] = entry["resets_at"] <= now_s
            entry["resets_at"] = _iso(entry["resets_at"])
        else:
            del entry["resets_at"]
        latest_caps.append(entry)

    return {
        "days": days,
        "since": _iso(since / 1000),
        "generated_at": _iso(now_s),
        "rate": {"eur_per_usd": rate["eur_per_usd"], "date": rate["rate_date"]} if rate else None,
        "rows": out_rows,
        "totals": {f"{k}_{currency}": round(v * factor, 4) for k, v in totals.items()},
        "caps": latest_caps,
    }


# ---------- command line ----------


def _days(text):
    value = int(text)
    if not 1 <= value <= 31:
        raise argparse.ArgumentTypeError("days must be between 1 and 31")
    return value


def main(argv=None, prices_path=None):
    home = default_home()
    parser = argparse.ArgumentParser(prog="opencode-usage", allow_abbrev=False)
    common = argparse.ArgumentParser(add_help=False, allow_abbrev=False)
    common.add_argument("--db", action="append", help="OpenCode database (repeatable)")
    common.add_argument("--state-dir", default=os.path.join(home, ".local/state/opencode-usage"))
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("export", parents=[common], allow_abbrev=False)
    summary = commands.add_parser("report", parents=[common], allow_abbrev=False)
    summary.add_argument("--days", type=_days, default=7)
    args = parser.parse_args(argv)

    databases = args.db or [os.path.join(home, ".local/share/opencode/opencode.db")]
    if len({os.path.basename(p) for p in databases}) != len(databases):
        parser.error("databases need distinct file names: the name is the db tag")
    prices_path = prices_path or os.path.join(os.path.dirname(os.path.abspath(__file__)), "prices.json")
    try:
        prices = load_prices(prices_path)
        if args.command == "report":
            result = report(databases, prices, args.state_dir, args.days, time.time())
            print(json.dumps(result, separators=(",", ":")))
        else:
            lines, state = export(databases, prices, args.state_dir, time.time())
            sys.stdout.write("".join(f"{x}\n" for x in lines))
            sys.stdout.flush()
            save_json(os.path.join(args.state_dir, "state.json"), state)
    except (UsageError, OSError) as err:
        print(f"opencode-usage: {str(err)[:300]}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
