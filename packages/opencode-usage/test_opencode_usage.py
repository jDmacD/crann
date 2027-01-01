import contextlib
import io
import json
import os
import re
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

import opencode_usage as ou

HERE = os.path.dirname(os.path.abspath(__file__))
PRICES = ou.load_prices(os.path.join(HERE, "prices.json"))
NOW = 1_798_200_000  # 2026-12-25
NOW_MS = NOW * 1000
SECRET = "do-not-emit-this-text"

ECB = b"""<?xml version="1.0" encoding="UTF-8"?>
<gesmes:Envelope xmlns:gesmes="http://www.gesmes.org/xml/2002-08-01" xmlns="http://www.ecb.int/vocabulary/2002-08-01/eurofxref">
<Cube><Cube time='2026-12-24'><Cube currency='USD' rate='1.25'/></Cube></Cube></gesmes:Envelope>"""


def fetch_ecb(url):
    return ECB


def offline(url):
    raise OSError("offline")


def data(
    provider="claude-agent",
    model="sonnet",
    agent="engineering",
    tokens=(1000, 500, 100, 20000, 2000),
    cost=0.5,
    completed=True,
    error=False,
    caps=False,
):
    d = {"agent": agent, "model": {"id": model, "providerID": provider}, "cost": cost, "time": {"created": 1}}
    d["content"] = [{"type": "text", "text": SECRET}]
    if tokens is not None:
        i, o, r, cr, cw = tokens
        d["tokens"] = {"input": i, "output": o, "reasoning": r, "cache": {"read": cr, "write": cw}}
    if completed:
        d["time"]["completed"] = 2
    if error:
        d["error"] = {"message": SECRET}
    if caps:
        window = {"utilization": 0.25, "resetsAt": NOW + 3600, "status": "allowed"}
        d["native"] = {"rateLimit": {"unifiedWindows": {"five_hour": window, "seven_day": window}}}
    return d


class Case(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.db = os.path.join(self.tmp.name, "opencode.db")
        self.state = os.path.join(self.tmp.name, "state")
        with self.connect() as c:
            c.execute(
                "CREATE TABLE session_message (id text PRIMARY KEY, session_id text, type text, seq integer,"
                " time_created integer, time_updated integer, data text)"
            )
            c.execute(
                "CREATE TABLE session_v2 (id text PRIMARY KEY, parent_id text, version text, title text, metadata text)"
            )
            c.execute("INSERT INTO session_v2 VALUES ('ses_1', NULL, '2.5.1', ?, NULL)", (SECRET,))
            c.execute("INSERT INTO session_v2 VALUES ('ses_2', 'ses_1', '2.5.1', ?, NULL)", (SECRET,))

    @contextlib.contextmanager
    def connect(self):
        c = sqlite3.connect(self.db)
        try:
            with c:
                yield c
        finally:
            c.close()

    def add(self, mid, payload, age_s=60, updated_age_s=None, session="ses_1", kind="assistant"):
        created = NOW_MS - age_s * 1000
        updated = created if updated_age_s is None else NOW_MS - updated_age_s * 1000
        with self.connect() as c:
            c.execute(
                "INSERT INTO session_message VALUES (?, ?, ?, 0, ?, ?, ?)",
                (mid, session, kind, created, updated, payload if isinstance(payload, str) else json.dumps(payload)),
            )

    def export(self, now=NOW, fetch=fetch_ecb):
        lines, state = ou.export([self.db], PRICES, self.state, now, fetch)
        ou.save_json(os.path.join(self.state, "state.json"), state)
        return lines


def of(lines, measurement):
    return [x for x in lines if x.startswith(measurement + ",")]


class Export(Case):
    def test_usage_line(self):
        self.add("msg_1", data(), session="ses_2")
        [line] = of(self.export(), "opencode_usage")
        self.assertTrue(
            line.startswith("opencode_usage,agent=engineering,billing=subscription,db=opencode.db,model=sonnet,provider=claude-agent ")
        )
        for part in (
            'message_id="msg_1"',
            'session_id="ses_2"',
            'parent_session_id="ses_1"',
            "input_tokens=1000i",
            "output_tokens=500i",
            "reasoning_tokens=100i",
            "cache_read_tokens=20000i",
            "cache_write_tokens=2000i",
            'rate_date="2026-12-24"',
            "eur_per_usd=0.8",
            "price_known=true",
            "has_tokens=true",
            "failed=false",
            'opencode_version="2.5.1"',
        ):
            self.assertIn(part, line)
        # 1000*2 + 600*10 + 20000*0.1 + 2000*2.5 per million
        self.assertIn("usd=0.015,list_usd=0.015,", line)
        self.assertTrue(line.endswith(f" {(NOW_MS - 60000) * 1_000_000}"))

    def test_no_free_text_is_emitted(self):
        self.add("msg_1", data(error=True, caps=True))
        self.add("msg_u", {"text": SECRET}, kind="user")
        text = "\n".join(self.export())
        self.assertNotIn(SECRET, text)
        self.assertIn("failed=true", text)
        report = ou.report([self.db], PRICES, self.state, 7, NOW, fetch_ecb)
        self.assertNotIn(SECRET, json.dumps(report))

    def test_only_finished_messages(self):
        self.add("msg_running", data(completed=False))
        self.add("msg_failed", data(completed=False, error=True, tokens=None))
        self.add("msg_bad", "{not json")
        [line] = of(self.export(), "opencode_usage")
        self.assertIn('message_id="msg_failed"', line)
        self.assertIn("has_tokens=false", line)
        self.assertIn("input_tokens=0i,output_tokens=0i,reasoning_tokens=0i,cache_read_tokens=0i,cache_write_tokens=0i", line)
        self.assertIn("usd=0.0,list_usd=0.0,eur=0.0,", line)
        self.assertIn('parent_session_id=""', line)

    def test_prices_by_provider(self):
        self.add("m1", data(provider="mistral", model="mistral-large-4", cost=0.125), age_s=40)
        self.add("m2", data(provider="ollama", model="qwen"), age_s=30)
        self.add("m3", data(provider="mistral", model="new-model"), age_s=20)
        self.add("m4", data(provider="elsewhere", model="x"), age_s=10)
        mistral, ollama, unknown, other = of(self.export(), "opencode_usage")
        self.assertIn("usd=0.125,", mistral)
        self.assertIn("billing=payg", mistral)
        self.assertIn("eur=0.1,", mistral)
        self.assertIn("usd=0.0,list_usd=0.0,eur=0.0,", ollama)
        self.assertIn("billing=local", ollama)
        for line in (unknown, other):
            self.assertIn("price_known=false", line)
            self.assertNotIn(",usd=", line)
            self.assertNotIn("list_usd=", line)
            self.assertNotIn(",eur=", line)
            # The rate is known even when the price isn't.
            self.assertIn('eur_per_usd=0.8,rate_date="2026-12-24"', line)
        self.assertIn("billing=unknown", other)

    def test_vercel_is_prepaid_and_priced_by_model(self):
        self.add("m1", data(provider="vercel", model="deepseek/deepseek-v4.1-flash-1214"), age_s=30)
        self.add("m2", data(provider="vercel", model="moonshotai/kimi-k3.1-pro"), age_s=20)
        # The unpinned ID isn't in the price list.
        self.add("m3", data(provider="vercel", model="deepseek/deepseek-v4.1-flash"), age_s=10)
        lines = self.export()
        deepseek, kimi, unknown = of(lines, "opencode_usage")
        for line in (deepseek, kimi, unknown):
            self.assertIn("billing=prepaid", line)
        # 1000 in, 600 out, 20000 cache read, 2000 cache write (at the input rate)
        prices = [float(x.split(",list_usd=")[1].split(",")[0]) for x in (deepseek, kimi)]
        self.assertAlmostEqual(prices[0], 0.00087)
        self.assertAlmostEqual(prices[1], 0.016)
        self.assertIn("price_known=false", unknown)
        self.assertNotIn("usd=", unknown.replace("eur_per_usd=", ""))
        [health] = of(lines, "opencode_exporter")
        self.assertIn("unknown_price_messages_24h=1i", health)

    def test_haiku_tiers_and_backdated_price(self):
        short = {"provider": "claude-agent", "model": "haiku", "has_tokens": True, "cost": None,
                 "input_tokens": 100_000, "output_tokens": 0, "reasoning_tokens": 0,
                 "cache_read_tokens": 0, "cache_write_tokens": 0, "time_created": NOW_MS - 20 * ou.DAY_MS}
        self.assertAlmostEqual(ou.cost(PRICES, short)[1], 0.01)
        self.assertAlmostEqual(ou.cost(PRICES, {**short, "cache_read_tokens": 1})[1], 0.05000005)

    def test_caps(self):
        self.add("msg_1", data(caps=True))
        self.add("msg_2", data(provider="mistral", model="mistral-large-4", caps=True))
        caps = of(self.export(), "opencode_cap")
        self.assertEqual(len(caps), 2)
        self.assertTrue(caps[0].startswith("opencode_cap,db=opencode.db,window=five_hour utilization=0.25,"))
        self.assertIn(f'resets_at={NOW + 3600}i,status="allowed",message_id="msg_1"', caps[0])

    def test_health_line(self):
        self.add("msg_1", data(caps=True), age_s=7200)
        self.add("msg_2", data(provider="mistral", model="new", tokens=None), age_s=100)
        [health] = of(self.export(), "opencode_exporter")
        self.assertEqual(
            health,
            "opencode_exporter,db=opencode.db last_message_age_s=100i,last_claude_message_age_s=7200i,"
            "last_cap_age_s=7200i,no_token_messages_24h=1i,unknown_price_messages_24h=1i,rate_age_days=1i "
            f"{NOW_MS * 1_000_000}",
        )

    def test_health_omits_what_has_no_value_and_remembers_the_rest(self):
        [health] = of(self.export(fetch=offline), "opencode_exporter")
        self.assertNotIn("_age_", health)
        self.add("msg_1", data(), age_s=60)
        self.export()
        [health] = of(self.export(now=NOW + 40 * 86400), "opencode_exporter")
        self.assertIn(f"last_message_age_s={40 * 86400 + 60}i", health)

    def test_backfill_then_watermark(self):
        self.add("msg_old", data(), age_s=28 * 86400)
        self.add("msg_backfill", data(), age_s=26 * 86400)
        self.add("msg_recent", data(), age_s=60)
        first = of(self.export(), "opencode_usage")
        self.assertEqual(len(first), 2)
        self.assertNotIn("msg_old", "".join(first))
        # Within the overlap the same message is sent again, same time and tags.
        [again] = of(self.export(), "opencode_usage")
        self.assertEqual(again, first[1])
        self.assertEqual(of(self.export(now=NOW + 600), "opencode_usage"), [again])
        self.assertEqual(of(self.export(now=NOW + 7200), "opencode_usage"), [])

    def test_downtime_is_caught_up(self):
        self.export()
        self.add("msg_gap", data(), age_s=-600)
        [line] = of(self.export(now=NOW + 3 * 86400), "opencode_usage")
        self.assertIn("msg_gap", line)

    def test_a_late_update_is_sent(self):
        self.export()
        self.add("msg_long", data(), age_s=3600, updated_age_s=-30)
        self.assertEqual(len(of(self.export(now=NOW + 60), "opencode_usage")), 1)

    def test_the_last_48_hours_are_sent_again_every_6_hours(self):
        self.export()
        # 40 and 50 hours old at the pass, both updated before the watermark.
        self.add("msg_40h", data(), age_s=34 * 3600)
        self.add("msg_50h", data(), age_s=44 * 3600)
        self.assertEqual(of(self.export(now=NOW + 6 * 3600 - 60), "opencode_usage"), [])
        # A pass whose lines never got out saves nothing, so it stays due.
        ou.export([self.db], PRICES, self.state, NOW + 6 * 3600, fetch_ecb)
        [line] = of(self.export(now=NOW + 6 * 3600), "opencode_usage")
        self.assertIn('message_id="msg_40h"', line)
        self.assertEqual(of(self.export(now=NOW + 6 * 3600 + 60), "opencode_usage"), [])

    def test_the_backfill_counts_as_a_pass(self):
        self.export()
        self.add("msg_40h", data(), age_s=40 * 3600)
        self.assertEqual(of(self.export(now=NOW + 60), "opencode_usage"), [])

    def test_a_missing_or_invalid_pass_time_means_due(self):
        self.add("msg_40h", data(), age_s=40 * 3600)
        old = {"watermark": NOW_MS - 60_000, "last": {}}
        path = os.path.join(self.state, "state.json")
        for extra in ({}, {"resent": None}, {"resent": "x"}, {"resent": True}, {"resent": NOW_MS + ou.DAY_MS}):
            ou.save_json(path, {os.path.abspath(self.db): {**old, **extra}})
            self.assertEqual(len(of(self.export(), "opencode_usage")), 1, extra)
            self.assertEqual(ou.load_json(path)[os.path.abspath(self.db)]["resent"], NOW_MS)

    def test_database_errors_exit_non_zero_and_keep_the_watermark(self):
        missing = os.path.join(self.tmp.name, "missing.db")
        ou.save_json(os.path.join(self.state, "rate.json"), {"attempted": 10**11})
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = ou.main(["export", "--db", missing, "--state-dir", self.state])
        self.assertEqual(code, 1)
        self.assertEqual(out.getvalue(), "")
        self.assertIn("missing.db", err.getvalue())
        self.assertFalse(os.path.exists(missing))
        self.assertFalse(os.path.exists(os.path.join(self.state, "state.json")))

    def test_the_database_is_not_written(self):
        self.add("msg_1", data())
        with open(self.db, "rb") as f:
            before = f.read()
        self.export()
        with open(self.db, "rb") as f:
            self.assertEqual(f.read(), before)

    def test_escaping(self):
        self.add("msg_1", data(agent="a b,c=d\\", model='x"y\nz'))
        [line] = of(self.export(), "opencode_usage")
        self.assertIn("agent=a\\ b\\,c\\=d/,", line)
        self.assertIn('model=x"y\\ z,', line)
        self.assertEqual(ou.field_value('a"b\\c\n'), '"a\\"b\\\\c "')


def typed_fields(text):
    """{field: type} as Telegraf would read them (no spaces or commas in test strings)."""
    out = {}
    for pair in text.split(" ")[1].split(","):
        key, value = pair.split("=", 1)
        if value.startswith('"'):
            out[key] = str
        elif value in ("true", "false"):
            out[key] = bool
        elif value.endswith("i"):
            int(value[:-1])
            out[key] = int
        else:
            assert "." in value or "e" in value, f"{key}={value} is written as an integer"
            float(value)
            out[key] = float
    return out


USAGE_TYPES = {
    "message_id": str,
    "session_id": str,
    "parent_session_id": str,
    **{f: int for f in ou.TOKEN_FIELDS},
    "usd": float,
    "list_usd": float,
    "eur": float,
    "eur_per_usd": float,
    "rate_date": str,
    "price_known": bool,
    "has_tokens": bool,
    "failed": bool,
    "opencode_version": str,
}
CAP_TYPES = {"utilization": float, "resets_at": int, "status": str, "message_id": str, "opencode_version": str}


class Contract(Case):
    """The catalogue's views are skipped until every column exists."""

    def test_every_usage_field_on_every_kind_of_row(self):
        # Integer costs and counts must not change a column's type.
        self.add("m1", data(cost=0), age_s=50)
        self.add("m2", data(provider="mistral", model="mistral-large-4", cost=1), age_s=40)
        self.add("m3", data(provider="ollama", model="qwen", tokens=None, cost=None), age_s=30)
        self.add("m4", data(tokens=None, error=True), age_s=20, session="ses_no_row")
        self.add("m5", data(provider="mistral", model="mistral-small-2603", tokens=None, cost=None), age_s=10)
        lines = of(self.export(), "opencode_usage")
        self.assertEqual(len(lines), 5)
        for line in lines:
            self.assertEqual(typed_fields(line), USAGE_TYPES, line)
        self.assertIn('parent_session_id=""', lines[0])
        self.assertIn('opencode_version=""', lines[3])

    def test_only_money_is_ever_missing(self):
        self.add("m1", data(provider="mistral", model="new"), age_s=20)
        self.add("m2", data(provider="mistral", model="mistral-large-4", cost=None), age_s=10)
        unknown, unrecorded = of(self.export(), "opencode_usage")
        self.assertEqual(set(USAGE_TYPES) - set(typed_fields(unknown)), {"usd", "list_usd", "eur"})
        self.assertEqual(set(USAGE_TYPES) - set(typed_fields(unrecorded)), {"usd", "eur"})

    def test_cap_fields(self):
        d = data()
        d["native"] = {"rateLimit": {"unifiedWindows": {"five_hour": {"utilization": 1}, "seven_day": {"status": "x"}}}}
        self.add("m1", d, session="ses_no_row")
        [cap] = of(self.export(), "opencode_cap")
        self.assertIn("window=five_hour ", cap)
        self.assertEqual(typed_fields(cap), CAP_TYPES)
        self.assertIn('utilization=1.0,resets_at=0i,status="",message_id="m1",opencode_version=""', cap)
        [reading] = ou.report([self.db], PRICES, self.state, 1, NOW, fetch_ecb)["caps"]
        self.assertNotIn("resets_at", reading)

    def test_billing_values(self):
        self.assertEqual(
            set(ou.BILLING.values()) | {"unknown"}, {"subscription", "payg", "prepaid", "local", "unknown"}
        )


class Rate(Case):
    def test_one_fetch_a_day_and_the_last_good_rate(self):
        calls = []

        def fetch(url):
            calls.append(url)
            return ECB

        self.assertEqual(ou.exchange_rate(self.state, NOW, fetch)["eur_per_usd"], 0.8)
        ou.exchange_rate(self.state, NOW + 60, fetch)
        self.assertEqual(len(calls), 1)
        with contextlib.redirect_stderr(io.StringIO()):
            kept = ou.exchange_rate(self.state, NOW + 86400, offline)
        self.assertEqual(kept["rate_date"], "2026-12-24")
        # A failure isn't retried every minute.
        ou.exchange_rate(self.state, NOW + 86460, fetch)
        self.assertEqual(len(calls), 1)

    def test_fallback(self):
        def fetch(url):
            if url == ou.ECB_URL:
                raise OSError("down")
            return b'{"base":"USD","date":"2026-12-24","rates":{"EUR":0.9}}'

        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(ou.exchange_rate(self.state, NOW, fetch)["eur_per_usd"], 0.9)

    def test_no_rate_at_all(self):
        self.add("msg_1", data())
        with contextlib.redirect_stderr(io.StringIO()):
            [line] = of(self.export(fetch=offline), "opencode_usage")
        self.assertIn("usd=0.015", line)
        self.assertNotIn("eur", line)


class Report(Case):
    def test_summary(self):
        self.add("m1", data(caps=True), age_s=60)
        self.add("m2", data(error=True), age_s=120, session="ses_2")
        self.add("m3", data(provider="mistral", model="mistral-large-4", agent="xo", cost=0.5))
        self.add("m4", data(provider="mistral", model="new", agent="xo"))
        self.add("m5", data(), age_s=3 * 86400)
        r = ou.report([self.db], PRICES, self.state, 1, NOW, fetch_ecb)
        claude = next(x for x in r["rows"] if x["agent"] == "engineering")
        self.assertEqual((claude["messages"], claude["sessions"], claude["failed"]), (2, 2, 1))
        self.assertEqual(claude["cache_read_tokens"], 40000)
        self.assertEqual(claude["cache_read_share"], round(20000 / 23000, 3))
        self.assertEqual(claude["eur"], 0.024)
        unknown = next(x for x in r["rows"] if x["model"] == "mistral/new")
        self.assertNotIn("eur", unknown)
        self.assertEqual(unknown["unpriced_messages"], 1)
        self.assertEqual(
            r["totals"],
            {"claude_api_equivalent_eur": 0.024, "mistral_spend_eur": 0.4, "vercel_allowance_used_eur": 0.0},
        )
        self.assertEqual([c["window"] for c in r["caps"]], ["five_hour", "seven_day"])
        self.assertEqual(r["caps"][0]["age_s"], 60)
        self.assertFalse(r["caps"][0]["reset_passed"])
        self.assertFalse(os.path.exists(os.path.join(self.state, "state.json")))

    def test_vercel_has_a_total_of_its_own(self):
        self.add("m1", data())
        self.add("m2", data(provider="mistral", model="mistral-large-4", cost=0.5))
        before = ou.report([self.db], PRICES, self.state, 1, NOW, fetch_ecb)["totals"]
        self.add("m3", data(provider="vercel", model="deepseek/deepseek-v4.1-flash-1214"))
        self.add("m4", data(provider="vercel", model="moonshotai/kimi-k3.1-pro"))
        self.add("m5", data(provider="vercel", model="moonshotai/new"))
        r = ou.report([self.db], PRICES, self.state, 1, NOW, fetch_ecb)
        # (0.00087 + 0.016) USD at 0.8; Claude's and Mistral's are as they were.
        self.assertEqual(r["totals"], before | {"vercel_allowance_used_eur": 0.0135})
        self.assertEqual((before["claude_api_equivalent_eur"], before["mistral_spend_eur"]), (0.012, 0.4))
        unknown = next(x for x in r["rows"] if x["model"] == "vercel/moonshotai/new")
        self.assertEqual((unknown["billing"], unknown["unpriced_messages"]), ("prepaid", 1))
        self.assertNotIn("eur", unknown)

    def test_without_a_rate_amounts_are_labelled_usd(self):
        self.add("m1", data())
        with contextlib.redirect_stderr(io.StringIO()):
            r = ou.report([self.db], PRICES, self.state, 7, NOW, offline)
        self.assertIsNone(r["rate"])
        self.assertEqual(r["rows"][0]["usd"], 0.015)
        self.assertEqual(r["totals"]["claude_api_equivalent_usd"], 0.015)

    def test_days_are_bounded(self):
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            ou.main(["report", "--days", "32"])


class Labels(Case):
    AFTER = ou.LABELS_SINCE_MS // 1000 + 3600

    def session(self, sid, metadata, parent=None):
        if isinstance(metadata, dict):
            metadata = json.dumps(metadata)
        with self.connect() as c:
            c.execute("INSERT INTO session_v2 VALUES (?, ?, '2.5.1', ?, ?)", (sid, parent, SECRET, metadata))

    def watch(self, sid, group, parent=None):
        self.session(sid, {"starship": "watch", "group": group}, parent)

    def message(self, sid, agent="build", at=AFTER):
        payload = data(agent=agent)
        if agent is None:
            del payload["agent"]
        self.add(f"msg_{sid}", payload, age_s=NOW - at, session=sid)

    def sent(self, now=AFTER + 60):
        """{session: agent tag} of an export."""
        out = {}
        for text in of(self.export(now=now), "opencode_usage"):
            tags, rest = text.split(" ", 1)
            sid = rest.split('session_id="')[1].split('"')[0]
            out[sid] = dict(t.split("=") for t in tags.split(",")[1:])["agent"]
        return out

    def test_each_patrol(self):
        names = ("cluster", "media", "backups", "security-news", "a" * 40)
        for i, name in enumerate(names):
            self.watch(f"ses_p{i}", f"patrol/{name}-20261225T1830")
            self.message(f"ses_p{i}")
        self.watch("ses_seconds", "patrol/cluster-20261225T183059Z")
        self.message("ses_seconds")
        got = self.sent()
        self.assertEqual([got[f"ses_p{i}"] for i in range(len(names))], [f"patrol-{n}" for n in names])
        self.assertEqual(got["ses_seconds"], "patrol-cluster")

    def test_alerts_bridge_and_other_sessions(self):
        self.watch("ses_alert", 'grafana/{}:{alertname="x"}')
        self.watch("ses_event", "homeassistant/patrol/cluster-20261225T1830")
        self.session("ses_bridge", {"starship": "bridge"})
        self.session("ses_mine", {})
        for sid in ("ses_alert", "ses_event", "ses_bridge", "ses_mine"):
            self.message(sid)
        self.assertEqual(
            self.sent(),
            {"ses_alert": "watch", "ses_event": "watch", "ses_bridge": "build", "ses_mine": "build"},
        )

    def test_only_the_default_agents_are_replaced(self):
        for sid, agent in (("ses_w", "watch"), ("ses_none", None), ("ses_switched", "captain")):
            self.watch(sid, "patrol/media-20261225T1830")
            self.message(sid, agent)
        self.watch("ses_child", "patrol/media-20261225T1830", parent="ses_w")
        self.message("ses_child", "build")
        self.assertEqual(
            self.sent(),
            {"ses_w": "patrol-media", "ses_none": "patrol-media", "ses_switched": "captain", "ses_child": "build"},
        )

    def test_missing_and_invalid_metadata(self):
        values = [None, "", "{not json", "[1]", '"watch"', "null", '{"group":"patrol/media"}', b"\xff\x00"]
        for i, value in enumerate(values):
            self.session(f"ses_m{i}", value)
            self.message(f"ses_m{i}")
        self.message("ses_no_row")
        got = self.sent()
        self.assertEqual(len(got), len(values) + 1)
        self.assertEqual(set(got.values()), {"build"})

    def test_hostile_groups_are_never_emitted(self):
        groups = [
            f"patrol/{SECRET} now-20261225T1830",
            f"patrol/{SECRET},agent=x\ny-20261225T1830",
            f"patrol/{SECRET * 3}",
            f"patrol/{SECRET.upper()}",
            "patrol/media\n",
            "patrol/",
            f"grafana/{SECRET}",
            # Half a surrogate pair, as a cut-off group can hold.
            f"grafana/{SECRET}\ud83d",
            None,
            7,
            [f"patrol/{SECRET}"],
            {"patrol": SECRET},
        ]
        for i, group in enumerate(groups):
            self.watch(f"ses_h{i}", group)
            self.message(f"ses_h{i}")
        got = self.sent()
        self.assertEqual(len(got), len(groups))
        self.assertEqual(set(got.values()), {"watch"})
        text = "\n".join(self.export(now=self.AFTER + 60))
        text += json.dumps(ou.report([self.db], PRICES, self.state, 7, self.AFTER + 60, fetch_ecb))
        self.assertNotIn(SECRET, text)
        self.assertNotIn(SECRET.upper(), text)

    def test_the_cutoff(self):
        cutoff = ou.LABELS_SINCE_MS // 1000
        self.assertEqual(ou._iso(cutoff), "2026-12-25T18:00:00Z")
        for sid, at in (("ses_before", cutoff - 1), ("ses_at", cutoff)):
            self.watch(sid, "patrol/media-20261225T1700")
            self.message(sid, at=at)
        self.assertEqual(self.sent(now=cutoff + 1), {"ses_before": "build", "ses_at": "patrol-media"})

    def test_resends_across_the_cutoff_are_identical(self):
        cutoff = ou.LABELS_SINCE_MS // 1000
        self.watch("ses_p", "patrol/media-20261225T1700")
        self.message("ses_p", at=cutoff - 60)
        first = of(self.export(now=cutoff - 30), "opencode_usage")
        self.assertIn(",agent=build,", first[0])
        self.assertEqual(of(self.export(now=cutoff + 60), "opencode_usage"), first)
        # The 6-hourly pass, and a backfill after losing the state.
        self.assertEqual(of(self.export(now=cutoff + 7 * 3600), "opencode_usage"), first)
        os.remove(os.path.join(self.state, "state.json"))
        self.assertEqual(of(self.export(now=cutoff + 86400), "opencode_usage"), first)

    def test_the_report_labels_old_messages(self):
        self.watch("ses_p", "patrol/media-20261225T0900")
        self.watch("ses_a", "grafana/x")
        self.message("ses_p", at=NOW - 3 * 3600)
        self.message("ses_a", at=NOW - 3600)
        rows = ou.report([self.db], PRICES, self.state, 1, NOW, fetch_ecb)["rows"]
        self.assertEqual(sorted(r["agent"] for r in rows), ["patrol-media", "watch"])
        self.assertEqual(set(self.sent(now=NOW).values()), {"build"})


class Unchanged(Case):
    """Telegraf's route: the exact bytes, as before `--to postgres`."""

    def test_the_line_protocol(self):
        self.add("msg_1", data(caps=True))
        t = (NOW_MS - 60000) * 1_000_000
        cap = (
            f'utilization=0.25,resets_at={NOW + 3600}i,status="allowed",message_id="msg_1",'
            f'opencode_version="2.5.1" {t}'
        )
        self.assertEqual(
            self.export(),
            [
                "opencode_usage,agent=engineering,billing=subscription,db=opencode.db,model=sonnet,"
                'provider=claude-agent message_id="msg_1",session_id="ses_1",parent_session_id="",'
                "input_tokens=1000i,output_tokens=500i,reasoning_tokens=100i,cache_read_tokens=20000i,"
                f"cache_write_tokens=2000i,usd=0.015,list_usd=0.015,eur={0.015 * 0.8!r},eur_per_usd=0.8,"
                'rate_date="2026-12-24",price_known=true,has_tokens=true,failed=false,'
                f'opencode_version="2.5.1" {t}',
                f"opencode_cap,db=opencode.db,window=five_hour {cap}",
                f"opencode_cap,db=opencode.db,window=seven_day {cap}",
                "opencode_exporter,db=opencode.db last_message_age_s=60i,last_claude_message_age_s=60i,"
                "last_cap_age_s=60i,no_token_messages_24h=0i,unknown_price_messages_24h=0i,rate_age_days=1i "
                f"{NOW_MS * 1_000_000}",
            ],
        )


class FakeDatabase:
    """Just enough of a psycopg connection. Holds what was committed."""

    def __init__(self):
        self.tags = {}  # table -> {tag_id: values}
        self.rows = {}  # table -> [values]
        self.statements = []
        self.fail = None  # a db name whose writes fail
        self.has_kinds = True  # opencode_session_kind exists
        self.kinds = {}  # session_id -> kind
        self.fail_kinds = False

    def connect(self):
        return FakeConnection(self)


class FakeConnection:
    def __init__(self, database):
        self.database = database
        self.tags = {t: dict(v) for t, v in database.tags.items()}
        self.rows = []
        self.names = set()
        self.kinds = {}

    def cursor(self):
        return contextlib.nullcontext(self)

    # As psycopg's: a statement without placeholders takes no params.
    def execute(self, sql, params=None):
        self.database.statements.append(sql)
        if sql == ou.SESSION_KIND_EXISTS:
            self.found = [(self.database.has_kinds,)]
            return
        if sql == ou.SESSION_KIND_INSERT:
            if self.database.fail_kinds:
                raise OSError("permission denied")
            self.kinds.setdefault(*params)
            return
        table = re.search(r'(?:INTO|FROM) "(\w+)"', sql).group(1)
        stored = self.tags.setdefault(table, {})
        ident, *values = params
        if sql.startswith("INSERT"):
            stored.setdefault(ident, tuple(values))
            self.names.add(values[1])  # host, db, ...
        else:
            self.found = [(i, *v) for i, v in stored.items() if i == ident or v == tuple(values)]

    def fetchall(self):
        return self.found

    def fetchone(self):
        return self.found[0]

    def executemany(self, sql, rows):
        self.database.statements.append(sql)
        if self.database.fail in self.names:
            raise OSError("connection lost")
        self.rows.append((re.search(r'INTO "(\w+)"', sql).group(1), rows))

    def commit(self):
        self.database.tags = self.tags
        for table, rows in self.rows:
            self.database.rows.setdefault(table, []).extend(rows)
        self.rows = []
        for session, kind in self.kinds.items():
            self.database.kinds.setdefault(session, kind)

    def close(self):
        pass


class TagId(unittest.TestCase):
    def test_published_fnv_vectors(self):
        self.assertEqual(ou.fnv1a64(b""), 0xCBF29CE484222325)
        self.assertEqual(ou.fnv1a64(b"a"), 0xAF63DC4C8601EC8C)
        self.assertEqual(ou.fnv1a64(b"foobar"), 0x85944171F73967E8)

    def test_a_known_tag_id(self):
        # FNV-1a over "a\0b\0": above 2**63, so negative as an int64.
        self.assertEqual(ou.tag_id({"a": "b"}), -0x54BF287DF2BF7F8A)

    def test_keys_are_sorted_and_host_is_included(self):
        u = ou.fnv1a64(b"db\x00opencode.db\x00host\x00troi\x00")
        self.assertEqual(
            ou.tag_id({"host": "troi", "db": "opencode.db"}),
            int.from_bytes(u.to_bytes(8, "big"), "big", signed=True),
        )

    def test_values_are_normalised_but_not_escaped(self):
        record = ("opencode_cap", {"db": "a b,c=d\\", "window": "x\ny"}, {}, 0)
        self.assertEqual(ou.db_row("troi", record)[1], {"host": "troi", "db": "a b,c=d/", "window": "x y"})


class TwoDatabases(Case):
    """decks and bridge: two files, both named opencode.db."""

    def setUp(self):
        super().setUp()
        self.add("msg_bridge", data(caps=True))
        first = self.db
        os.mkdir(os.path.join(self.tmp.name, "decks"))
        self.db = os.path.join(self.tmp.name, "decks", "opencode.db")
        with contextlib.closing(sqlite3.connect(first)) as source, contextlib.closing(sqlite3.connect(self.db)) as copy:
            source.backup(copy)
            with copy:
                copy.execute("UPDATE session_message SET id = 'msg_decks'")
        self.specs = [f"opencode.db={first}", f"decks.db={self.db}"]
        self.database = FakeDatabase()

    def send(self, now=NOW):
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            ok = ou.export_postgres(self.specs, PRICES, self.state, "troi", now, self.database.connect, fetch_ecb)
        return ok, err.getvalue()

    def saved(self):
        return sorted(ou.load_json(os.path.join(self.state, "state.json")))

    def stored_dbs(self, table="opencode_usage"):
        tags = self.database.tags[f"{table}_tag"]
        return sorted(tags[row[1]][1] for row in self.database.rows[table])

    def main(self, *argv):
        ou.save_json(os.path.join(self.state, "rate.json"), {"attempted": 10**11})
        out, err = io.StringIO(), io.StringIO()
        with mock.patch.object(ou.time, "time", return_value=NOW):
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                code = ou.main([*argv, "--state-dir", self.state])
        return code, out.getvalue()

    def test_export_and_report_take_both(self):
        flags = ["--db", self.specs[0], "--db", self.specs[1]]
        code, out = self.main("export", *flags)
        self.assertEqual(code, 0)
        self.assertEqual(
            [x.split("db=")[1].split(",")[0].split(" ")[0] for x in of(out.splitlines(), "opencode_usage")],
            ["opencode.db", "decks.db"],
        )
        code, out = self.main("report", *flags)
        self.assertEqual((code, json.loads(out)["rows"][0]["messages"]), (0, 2))

    def test_names_must_differ_and_series_host_is_required(self):
        paths = [spec.split("=", 1)[1] for spec in self.specs]
        for argv in (
            ["export", "--db", paths[0], "--db", paths[1]],
            ["report", "--db", paths[0], "--db", paths[1]],
            ["export", "--to", "postgres", "--db", paths[0]],
            ["export", "--dry-run", "--db", paths[0]],
        ):
            with self.assertRaises(SystemExit, msg=argv):
                self.main(*argv)

    def test_rows_and_state(self):
        self.assertEqual(self.send(), (True, ""))
        self.assertEqual(self.stored_dbs(), ["decks.db", "opencode.db"])
        self.assertEqual(self.stored_dbs("opencode_exporter"), ["decks.db", "opencode.db"])
        self.assertEqual(len(self.saved()), 2)
        for table, tags in self.database.tags.items():
            columns = ou.TABLES[table.removesuffix("_tag")][0]
            for ident, values in tags.items():
                self.assertEqual(ident, ou.tag_id(dict(zip(columns, values))))
                self.assertEqual(values[0], "troi")

    def test_a_failed_write_keeps_the_state(self):
        self.send()
        path = os.path.join(self.state, "state.json")
        before = ou.load_json(path)

        def down():
            raise OSError("timeout")

        with contextlib.redirect_stderr(io.StringIO()):
            self.assertFalse(ou.export_postgres(self.specs, PRICES, self.state, "troi", NOW + 60, down, fetch_ecb))
        self.assertEqual(ou.load_json(path), before)

    def test_a_failed_insert_commits_nothing_for_that_database(self):
        self.database.fail = "decks.db"
        ok, err = self.send()
        self.assertFalse(ok)
        self.assertIn("decks.db", err)
        self.assertEqual(self.stored_dbs(), ["opencode.db"])
        self.assertEqual(self.saved(), [os.path.abspath(self.specs[0].split("=", 1)[1])])
        # The next run delivers it.
        self.database.fail = None
        self.assertTrue(self.send(NOW + 60)[0])
        self.assertIn("decks.db", self.stored_dbs())

    def test_a_broken_database_does_not_stop_the_other(self):
        self.specs[0] = "opencode.db=" + os.path.join(self.tmp.name, "missing.db")
        ok, err = self.send()
        self.assertFalse(ok)
        self.assertIn("opencode.db", err)
        self.assertEqual(self.stored_dbs(), ["decks.db"])
        self.assertEqual(self.saved(), [os.path.abspath(self.db)])

    def test_other_tags_under_the_tag_id_fail_loudly(self):
        tags = {"host": "troi", "db": "opencode.db"}
        self.database.tags["opencode_exporter_tag"] = {ou.tag_id(tags): ("other", "opencode.db")}
        ok, err = self.send()
        self.assertFalse(ok)
        self.assertIn("does not match", err)
        self.assertEqual(self.stored_dbs(), ["decks.db"])

    def test_the_same_tags_under_another_tag_id_fail_loudly(self):
        self.database.tags["opencode_exporter_tag"] = {1: ("troi", "opencode.db")}
        ok, err = self.send()
        self.assertFalse(ok)
        self.assertIn("does not match", err)

    def test_dry_run_only_reads(self):
        def run():
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                ok = ou.dry_run(self.specs, PRICES, "troi", NOW, self.database.connect)
            return ok, out.getvalue()

        ok, out = run()
        self.assertTrue(ok)
        self.assertIn("opencode.db: 0 match, 4 new, 0 mismatch", out)
        self.send()
        del self.database.statements[:]
        ok, out = run()
        self.assertTrue(ok)
        self.assertIn("decks.db: 4 match, 0 new, 0 mismatch", out)
        self.assertTrue(all(s.startswith("SELECT") and '_tag"' in s for s in self.database.statements))
        self.database.tags["opencode_exporter_tag"] = {1: ("troi", "opencode.db")}
        ok, out = run()
        self.assertFalse(ok)
        self.assertIn("opencode.db: 3 match, 0 new, 1 mismatch", out)


class BridgeSessions(Case):
    """opencode_session_kind: the relay's bridge session."""

    def setUp(self):
        super().setUp()
        sessions = (
            ("ses_bridge", None, {"starship": "bridge"}),
            ("ses_child", "ses_bridge", {"starship": "bridge"}),
            ("ses_watch", None, {"starship": "watch", "group": "grafana/x"}),
            ("ses_broken", None, None),
        )
        with self.connect() as c:
            for sid, parent, metadata in sessions:
                text = "{not json" if metadata is None else json.dumps(metadata)
                c.execute("INSERT INTO session_v2 VALUES (?, ?, '2.5.1', ?, ?)", (sid, parent, SECRET, text))
        self.add("msg_1", data(agent="captain"), session="ses_bridge")
        self.database = FakeDatabase()

    def send(self, now=NOW, databases=None):
        err = io.StringIO()
        specs = databases or [self.db]
        with contextlib.redirect_stderr(err):
            ok = ou.export_postgres(specs, PRICES, self.state, "troi", now, self.database.connect, fetch_ecb)
        return ok, err.getvalue()

    def stored(self):
        """(usage rows, heartbeats) committed."""
        return tuple(len(self.database.rows[t]) for t in ("opencode_usage", "opencode_exporter"))

    def test_only_the_bridge_session_is_marked_once(self):
        self.assertEqual(self.send(), (True, ""))
        self.assertEqual(self.send(NOW + 60), (True, ""))
        self.assertEqual(self.database.kinds, {"ses_bridge": "bridge"})
        # The agent name is as before.
        agents = [values[4] for values in self.database.tags["opencode_usage_tag"].values()]
        self.assertEqual(agents, ["captain"])

    def test_a_missing_table_is_skipped_and_caught_up(self):
        self.database.has_kinds = False
        self.assertEqual(self.send(), (True, ""))
        self.assertEqual(self.database.kinds, {})
        self.assertEqual(self.stored(), (1, 1))
        self.database.has_kinds = True
        # The session has nothing new to send by now.
        self.assertEqual(self.send(NOW + 3600), (True, ""))
        self.assertEqual(self.database.kinds, {"ses_bridge": "bridge"})
        self.assertEqual(self.stored(), (1, 2))

    def test_a_failed_mark_keeps_the_usage_rows_and_state(self):
        self.database.fail_kinds = True
        ok, err = self.send()
        self.assertTrue(ok)
        self.assertIn("permission denied", err)
        self.assertEqual(self.database.kinds, {})
        self.assertEqual(self.stored(), (1, 1))
        self.assertEqual(len(ou.load_json(os.path.join(self.state, "state.json"))), 1)
        # The state was kept, so the message isn't sent twice.
        self.assertTrue(self.send(NOW + 3600)[0])
        self.assertEqual(self.stored(), (1, 2))

    def test_every_database_is_written_before_any_session_is_marked(self):
        other = os.path.join(self.tmp.name, "decks.db")
        with contextlib.closing(sqlite3.connect(self.db)) as source, contextlib.closing(sqlite3.connect(other)) as copy:
            source.backup(copy)
        self.database.fail_kinds = True
        ok, err = self.send(databases=[self.db, f"decks.db={other}"])
        self.assertTrue(ok)
        self.assertEqual(err.count("permission denied"), 2)
        self.assertEqual(self.stored(), (2, 2))
        statements = self.database.statements
        last_write = max(i for i, s in enumerate(statements) if s.startswith('INSERT INTO "opencode_exporter"'))
        self.assertLess(last_write, statements.index(ou.SESSION_KIND_EXISTS))


class Runs(Case):
    """`--to postgres` as a whole run: the lock, the cap and the dry run."""

    FLAGS = ["export", "--to", "postgres", "--series-host", "troi"]
    # The second database's connection never comes; the cap is shortened.
    HANGS = """
import sys, time
import test_opencode_usage as t

database, calls = t.FakeDatabase(), []

def connect(password_file):
    calls.append(1)
    if len(calls) == 2:
        time.sleep(60)
    return database.connect()

t.ou.pg_connect = connect
t.ou.RUN_CAP_S = 3
time.time = lambda: t.NOW
sys.exit(t.ou.main(sys.argv[1:]))
"""

    def setUp(self):
        super().setUp()
        # No exchange rate is fetched from a test.
        ou.save_json(os.path.join(self.state, "rate.json"), {"attempted": 10**11})

    def main(self, *flags):
        out, err = io.StringIO(), io.StringIO()
        with mock.patch.object(ou.time, "time", return_value=NOW):
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                code = ou.main([*self.FLAGS, *flags, "--db", self.db, "--state-dir", self.state])
        return code, out.getvalue(), err.getvalue()

    def test_an_overlapping_run_does_nothing(self):
        self.add("msg_1", data())
        database = FakeDatabase()
        with mock.patch.object(ou, "pg_connect", return_value=database.connect()) as connect:
            with ou.run_lock(self.state) as locked:
                self.assertTrue(locked)
                code, _, err = self.main()
            self.assertEqual(code, 0)
            self.assertIn("another run is still going", err)
            connect.assert_not_called()
            self.assertFalse(os.path.exists(os.path.join(self.state, "state.json")))
            # The lock is free again.
            self.assertEqual(self.main()[0], 0)
            connect.assert_called_once()

    def test_a_hanging_run_is_stopped_and_keeps_what_it_committed(self):
        self.add("msg_1", data())
        other = os.path.join(self.tmp.name, "other.db")
        with contextlib.closing(sqlite3.connect(self.db)) as source, contextlib.closing(sqlite3.connect(other)) as copy:
            source.backup(copy)
        flags = [*self.FLAGS, "--db", self.db, "--db", other, "--state-dir", self.state]
        run = subprocess.run(
            [sys.executable, "-B", "-c", self.HANGS, *flags], cwd=HERE, capture_output=True, text=True, timeout=30
        )
        self.assertEqual(run.returncode, 1, run.stderr)
        self.assertIn("stopped after 3 s", run.stderr)
        self.assertEqual(list(ou.load_json(os.path.join(self.state, "state.json"))), [os.path.abspath(self.db)])
        with ou.run_lock(self.state) as locked:
            self.assertTrue(locked)

    def test_the_dry_run_covers_the_backfill_window(self):
        self.add("msg_26d", data(model="old-model"), age_s=26 * 86400)
        self.add("msg_28d", data(model="gone-model"), age_s=28 * 86400)
        # State from earlier runs must not narrow it.
        ou.save_json(os.path.join(self.state, "state.json"), {os.path.abspath(self.db): {"watermark": NOW_MS}})
        with mock.patch.object(ou, "pg_connect", return_value=FakeDatabase().connect()):
            code, out, err = self.main("--dry-run")
        self.assertEqual(code, 0, err)
        self.assertIn("old-model", out)
        self.assertNotIn("gone-model", out)
        self.assertFalse(os.path.exists(os.path.join(self.state, "postgres.lock")))

    def test_only_a_name_before_the_equals_sign_is_a_name(self):
        for spec, expected in (
            ("decks.db=/data/opencode.db", ("decks.db", "/data/opencode.db")),
            ("decks.db=/data/a=b.db", ("decks.db", "/data/a=b.db")),
            ("/data/a=b/opencode.db", ("opencode.db", "/data/a=b/opencode.db")),
            ("./a=b.db", ("a=b.db", "./a=b.db")),
            ("my data=1.db", ("my data=1.db", "my data=1.db")),
            ("=x.db", ("=x.db", "=x.db")),
        ):
            self.assertEqual(ou.parse_db(spec), expected)


class Columns(Case):
    """The role can't add columns, so a new tag or field must fail here."""

    def test_the_exporter_sends_exactly_the_frozen_columns(self):
        self.add("msg_1", data(caps=True))
        records, _ = ou.export_database("opencode.db", self.db, {}, PRICES, {"eur_per_usd": 0.8, "rate_date": "2026-12-24"}, NOW)
        seen = {}
        for record in records:
            table, tags, fields, _ = ou.db_row("troi", record)
            self.assertEqual(set(tags), set(ou.TABLES[table][0]))
            seen.setdefault(table, set()).update(fields)
        self.assertEqual(seen, {table: set(types) for table, (_, types) in ou.TABLES.items()})

    def test_unknown_columns_and_types_are_refused(self):
        for tags, fields in (({}, {"new": 1}), ({}, {"resets_at": 1.0}), ({"new": "x"}, {})):
            with self.assertRaises(ou.UsageError):
                ou.db_row("troi", ("opencode_cap", {"db": "a", "window": "w", **tags}, fields, 0))


@unittest.skipUnless(os.environ.get("OPENCODE_USAGE_SCRATCH") == "1", "needs a scratch PostgreSQL")
class Scratch(Case):
    """The SQL and the grants on a real server, as PG* says. Never `metrics`.

    A throwaway server: `initdb -E UTF8` (in SQL_ASCII, text comes back as
    bytes), a superuser, OPENCODE_USAGE_SCRATCH=1. PGHOST as a socket folder
    must be short: a socket's path may be at most 107 bytes.
    """

    SQL_TYPES = {int: "bigint", float: "double precision", bool: "boolean", str: "text"}
    ROLE = "opencode_usage_scratch"

    def setUp(self):
        super().setUp()
        import psycopg

        self.admin = psycopg.connect(autocommit=True)
        self.addCleanup(self.admin.close)
        # First: in another encoding the name below wouldn't compare as text.
        [encoding] = self.admin.execute("SHOW server_encoding").fetchone()
        self.assertEqual(encoding, "UTF8")
        [name] = self.admin.execute("SELECT current_database()").fetchone()
        self.assertNotEqual(name, "metrics")
        tables = []
        with self.admin.transaction():
            self.admin.execute(f"CREATE ROLE {self.ROLE}")
            for table, (tags, fields) in ou.TABLES.items():
                columns = ", ".join(f'"{c}" {self.SQL_TYPES[t]}' for c, t in fields.items())
                tag_columns = ", ".join(f'"{c}" text' for c in tags)
                # Fails on an existing table, so nothing of anyone's is dropped.
                self.admin.execute(f"CREATE TABLE {table} (time timestamptz, tag_id bigint, {columns})")
                self.admin.execute(f"CREATE TABLE {table}_tag (tag_id bigint PRIMARY KEY, {tag_columns})")
                self.admin.execute(f"GRANT INSERT ON {table} TO {self.ROLE}")
                self.admin.execute(f"GRANT SELECT, INSERT ON {table}_tag TO {self.ROLE}")
                tables += [table, f"{table}_tag"]
        self.addCleanup(self.admin.execute, f"DROP ROLE {self.ROLE}")
        self.addCleanup(self.admin.execute, f"DROP TABLE {', '.join(tables)}")

    # Not `connect`: that is Case's SQLite connection, which setUp and add() use.
    def role_connection(self):
        connection = ou.pg_connect(None)
        try:
            connection.execute(f"SET ROLE {self.ROLE}")
            connection.commit()
        except BaseException:
            connection.close()
            raise
        return connection

    def send(self, now):
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            ok = ou.export_postgres([self.db], PRICES, self.state, "troi", now, self.role_connection, fetch_ecb)
        return ok, err.getvalue()

    def compare(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            ok = ou.dry_run([self.db], PRICES, "troi", NOW, self.role_connection)
        return ok, out.getvalue()

    def counts(self, suffix=""):
        return [
            self.admin.execute(f"SELECT count(*) FROM {table}{suffix}").fetchone()[0]
            for table in ("opencode_usage", "opencode_cap", "opencode_exporter")
        ]

    def test_export_grants_dry_run_and_conflicts(self):
        import psycopg

        self.add("msg_1", data(caps=True))

        # One usage row, a cap row per window, one heartbeat.
        self.assertEqual(self.send(NOW), (True, ""))
        self.assertEqual(self.counts(), [1, 2, 1])
        self.assertEqual(self.counts("_tag"), [1, 2, 1])
        # Again: every tag insert conflicts and adds nothing, the data is sent.
        self.assertEqual(self.send(NOW + 60), (True, ""))
        self.assertEqual(self.counts(), [2, 4, 2])
        self.assertEqual(self.counts("_tag"), [1, 2, 1])
        [stored] = self.admin.execute("SELECT tag_id FROM opencode_exporter_tag").fetchone()
        self.assertEqual(stored, ou.tag_id({"host": "troi", "db": "opencode.db"}))

        with contextlib.closing(self.role_connection()) as connection:
            for sql in (
                "SELECT * FROM opencode_usage",
                "DELETE FROM opencode_usage",
                "DELETE FROM opencode_usage_tag",
                "UPDATE opencode_usage_tag SET host = 'x'",
            ):
                with self.assertRaises(psycopg.errors.InsufficientPrivilege, msg=sql):
                    connection.execute(sql)
                connection.rollback()

        # The dry run needs no more than SELECT on the tag tables.
        data_tables = ", ".join(ou.TABLES)
        tag_tables = ", ".join(f"{table}_tag" for table in ou.TABLES)
        self.admin.execute(f"REVOKE INSERT ON {data_tables}, {tag_tables} FROM {self.ROLE}")
        ok, out = self.compare()
        self.assertTrue(ok, out)
        self.assertIn("4 match, 0 new, 0 mismatch", out)
        self.admin.execute(f"GRANT INSERT ON {data_tables}, {tag_tables} TO {self.ROLE}")

        # Other tags under a tag_id: fail, and roll back the tag added before it.
        self.admin.execute("DELETE FROM opencode_usage_tag")
        self.admin.execute("UPDATE opencode_exporter_tag SET host = 'other'")
        ok, out = self.compare()
        self.assertFalse(ok)
        self.assertIn("2 match, 1 new, 1 mismatch", out)
        state = ou.load_json(os.path.join(self.state, "state.json"))
        ok, err = self.send(NOW + 120)
        self.assertFalse(ok)
        self.assertIn("does not match", err)
        self.assertEqual(self.counts(), [2, 4, 2])
        self.assertEqual(self.counts("_tag"), [0, 2, 1])
        self.assertEqual(ou.load_json(os.path.join(self.state, "state.json")), state)


if __name__ == "__main__":
    unittest.main()
