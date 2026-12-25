import contextlib
import io
import json
import os
import sqlite3
import tempfile
import unittest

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
        self.assertEqual(set(ou.BILLING.values()) | {"unknown"}, {"subscription", "payg", "local", "unknown"})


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
        self.assertEqual(r["totals"], {"claude_api_equivalent_eur": 0.024, "mistral_spend_eur": 0.4})
        self.assertEqual([c["window"] for c in r["caps"]], ["five_hour", "seven_day"])
        self.assertEqual(r["caps"][0]["age_s"], 60)
        self.assertFalse(r["caps"][0]["reset_passed"])
        self.assertFalse(os.path.exists(os.path.join(self.state, "state.json")))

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


if __name__ == "__main__":
    unittest.main()
