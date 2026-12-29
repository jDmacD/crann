"""Build-time tests. CLAUDE_OBSIDIAN_SRC is the plugin source tree: keyword
search and index building run its real scripts. Ollama is faked (in process,
or by a small HTTP server on loopback). bwrap isn't run: see sandbox_argv."""

import hashlib
import http.server
import io
import json
import os
import socket
import sqlite3
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest import mock

import vault_search as vs

PLUGIN = os.environ["CLAUDE_OBSIDIAN_SRC"]

SOLAR = """---
title: Solar Panels
---

# Solar Panels

## Inverter

The solar inverter turns direct current into alternating current.
"""
BREAD = """---
title: Bread
---

# Bread

Sourdough bread needs a starter, flour, water and salt.
"""
TYRES = "# Tyres\n\nWinter tyres grip better below seven degrees.\n"


class FakeOllama:
    """Embeds by topic word, so "nearest" is predictable."""

    def __init__(self, digest="digest-a"):
        self.model_digest = digest
        self.embedded = []
        self.on_embed = None

    def digest(self):
        return self.model_digest

    def embed(self, texts, timeout):
        if self.on_embed:
            self.on_embed()
        self.embedded += texts
        return [
            vs.normalise([0.01 + t.lower().count(w) for w in ("solar", "bread", "tyres")])
            for t in texts
        ]


def closed_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def snapshot(root):
    files = {}
    for folder, _, names in os.walk(root):
        for name in names:
            path = os.path.join(folder, name)
            with open(path, "rb") as handle:
                files[path] = hashlib.sha256(handle.read()).hexdigest()
    return files


class VaultCase(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = os.path.realpath(temporary.name)
        self.vault = os.path.join(self.root, "vault")
        self.cache = os.path.join(self.root, "cache")
        os.makedirs(os.path.join(self.vault, ".obsidian"))
        os.makedirs(os.path.join(self.vault, ".vault-meta", "bm25"))
        self.write("wiki/concepts/Solar-Panels.md", SOLAR)
        self.write("wiki/concepts/Bread.md", BREAD)
        self.write("wiki/concepts/Winter-Tyres.md", TYRES)
        self.write("wiki/log.md", "# Log\n\nsolar solar solar\n")
        self.write("wiki/folds/old.md", "# Fold\n\nsolar solar solar\n")
        self.ollama = FakeOllama()

    def write(self, relative, text):
        path = os.path.join(self.vault, relative)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(text)

    def build_keyword_index(self):
        for script, arguments in (
            ("contextual-prefix.py", ["--all", "--no-llm"]),
            ("bm25-index.py", ["build"]),
        ):
            argv = [sys.executable, os.path.join(PLUGIN, "scripts", script)]
            result = subprocess.run(
                argv + ["--vault", self.vault] + arguments, capture_output=True, text=True
            )
            self.assertEqual(result.returncode, 0, result.stderr)

    def config(self, **options):
        options.setdefault("ollama", self.ollama)
        return vs.Config(self.vault, self.cache, PLUGIN, **options)

    def paths(self, response):
        return [r["path"] for r in response["results"]]

    def index(self):
        return vs.build_index(self.vault, self.cache, self.ollama)


class InputTest(unittest.TestCase):
    def test_length(self):
        self.assertEqual(vs.parse_arguments({"query": "a" * 500}), ("a" * 500, 5))
        for query in ("", "   ", "\u202e", "a" * 501):
            with self.assertRaises(vs.BadInput):
                vs.parse_arguments({"query": query})

    def test_control_and_bidi_characters_are_removed(self):
        query, _ = vs.parse_arguments({"query": "so\u202el\u2066ar\x00in\nverter\ud800"})
        self.assertEqual(query, "solar in verter")

    def test_top(self):
        for top in (0, 11, "5", True, 2.0):
            with self.assertRaises(vs.BadInput):
                vs.parse_arguments({"query": "x", "top": top})

    def test_unknown_key(self):
        with self.assertRaises(vs.BadInput):
            vs.parse_arguments({"query": "x", "vault": "/"})


class MergeTest(unittest.TestCase):
    def test_order(self):
        keywords = [(p, p) for p in ("a", "b", "c")]
        semantic = [(p, p) for p in ("c", "d", "a")]
        merged = vs.merge(keywords, semantic, k=3, depth=50)
        # a: 1/3 + 1/5, c: 1/5 + 1/3 (tie, keywords first), then b and d: 1/4.
        self.assertEqual(
            [(page, by) for page, _, by in merged],
            [("a", "both"), ("c", "both"), ("b", "keywords"), ("d", "semantic")],
        )

    def test_depth(self):
        merged = vs.merge([("a", 1), ("b", 2)], [], k=3, depth=1)
        self.assertEqual([page for page, _, _ in merged], ["a"])


class PluginTest(VaultCase):
    """Against the plugin's real chunker, index and retrieve.py."""

    def test_keywords_scope_and_lines(self):
        self.build_keyword_index()
        response = vs.search(self.config(mode="keywords"), "solar inverter", 5)
        self.assertEqual(response["mode"], "keywords")
        self.assertEqual(self.paths(response), ["wiki/concepts/Solar-Panels.md"])
        result = response["results"][0]
        self.assertEqual(result["heading"], "Solar Panels")
        self.assertEqual(result["lines"], "5-9")
        self.assertLessEqual(len(result["excerpt"]), 200)
        self.assertNotIn("score", result)

    def test_query_starting_with_dashes(self):
        self.build_keyword_index()
        for query in ("--vault=/nonexistent solar", "--allow-remote-ollama solar", "-- solar"):
            response = vs.search(self.config(mode="keywords"), query, 5)
            self.assertEqual(self.paths(response), ["wiki/concepts/Solar-Panels.md"], query)

    def test_search_writes_nothing_in_the_vault(self):
        self.build_keyword_index()
        self.index()
        before = snapshot(self.vault), snapshot(self.cache)
        vs.search(self.config(), "solar", 5)
        self.assertEqual((snapshot(self.vault), snapshot(self.cache)), before)

    def test_hybrid(self):
        self.build_keyword_index()
        self.index()
        response = vs.search(self.config(), "solar", 2)
        self.assertEqual(response["mode"], "hybrid")
        self.assertEqual(self.paths(response)[0], "wiki/concepts/Solar-Panels.md")
        self.assertEqual(response["results"][0]["found_by"], "both")

    def test_missing_index(self):
        with self.assertRaises(vs.SearchError):
            vs.search(self.config(mode="keywords"), "solar", 5)

    def test_changed_page_is_not_returned(self):
        self.build_keyword_index()
        self.index()
        self.write("wiki/concepts/Solar-Panels.md", SOLAR + "\nA new line.\n")
        for mode in vs.MODES:
            response = vs.search(self.config(mode=mode), "solar", 10)
            self.assertNotIn("wiki/concepts/Solar-Panels.md", self.paths(response), mode)

    def test_ollama_down(self):
        self.build_keyword_index()
        down = vs.Ollama(f"http://127.0.0.1:{closed_port()}", "nomic-embed-text-v2-moe")
        response = vs.search(self.config(ollama=down), "solar", 5)
        self.assertEqual(response["mode"], "keywords only: Ollama unavailable")
        self.assertEqual(self.paths(response), ["wiki/concepts/Solar-Panels.md"])
        with self.assertRaises(vs.SemanticUnavailable):
            vs.build_index(self.vault, self.cache, down)


class StoreTest(VaultCase):
    """Chunk records written by hand, so no keyword index is involved."""

    def setUp(self):
        super().setUp()
        for number, (page, text) in enumerate(
            (
                ("wiki/concepts/Solar-Panels.md", SOLAR),
                ("wiki/concepts/Bread.md", BREAD),
                ("wiki/concepts/Winter-Tyres.md", TYRES),
                ("wiki/log.md", "# Log\n\nsolar solar solar\n"),
                ("wiki/folds/old.md", "# Fold\n\nsolar solar solar\n"),
            )
        ):
            with open(os.path.join(self.vault, page), encoding="utf-8") as handle:
                self.assertEqual(handle.read(), text)
            self.chunk(number, page, text)

    def chunk(self, number, page, text):
        record = {
            "page_path": page,
            "chunk_index": 0,
            "raw_text": text,
            "body_hash": vs.sha256(text.encode()),
            "page_body_hash": vs.sha256(text.encode()),
        }
        self.write(f".vault-meta/chunks/c-{number:06d}/chunk-000.json", json.dumps(record))

    def rows(self):
        connection = sqlite3.connect(os.path.join(self.cache, vs.DB_NAME))
        try:
            return connection.execute("SELECT digest, hash FROM vectors").fetchall()
        finally:
            connection.close()

    def semantic(self, query="solar"):
        return vs.search(self.config(mode="semantic"), query, 10)

    def test_embedded_text_and_scope(self):
        self.index()
        self.assertEqual(len(self.ollama.embedded), 3)
        self.assertIn(f"search_document: Solar Panels: {SOLAR}", self.ollama.embedded)
        self.assertEqual(os.stat(os.path.join(self.cache, vs.DB_NAME)).st_mode & 0o777, 0o600)
        response = self.semantic()
        self.assertEqual(self.ollama.embedded[-1], "search_query: solar")
        self.assertEqual(len(response["results"]), 3)
        self.assertEqual(self.paths(response)[0], "wiki/concepts/Solar-Panels.md")

    def test_missing_keyword_index(self):
        self.index()
        response = vs.search(self.config(), "solar", 5)
        self.assertEqual(response["mode"], "semantic only: keyword index unavailable")

    def test_unchanged_chunks_are_not_embedded_again_and_old_rows_go(self):
        self.index()
        os.unlink(os.path.join(self.vault, "wiki/concepts/Bread.md"))
        self.ollama.embedded.clear()
        self.index()
        self.assertEqual(self.ollama.embedded, [])
        self.assertEqual(len(self.rows()), 2)

    def test_corrupt_row(self):
        self.index()
        connection = sqlite3.connect(os.path.join(self.cache, vs.DB_NAME))
        with connection:
            connection.execute(
                "UPDATE vectors SET vec = x'00' WHERE rowid = (SELECT min(rowid) FROM vectors)"
            )
        connection.close()
        response = self.semantic()
        self.assertEqual(response["chunks_not_yet_embedded"], 1)
        self.ollama.embedded.clear()
        self.index()
        self.assertEqual(len(self.ollama.embedded), 1)

    def test_corrupt_file(self):
        os.makedirs(self.cache)
        with open(os.path.join(self.cache, vs.DB_NAME), "wb") as handle:
            handle.write(b"not a database")
        self.assertEqual(vs.load_vectors(self.cache, "digest-a"), {})
        self.index()
        self.assertEqual(len(self.rows()), 3)

    def test_model_digest_change(self):
        self.index()
        self.ollama.model_digest = "digest-b"
        with self.assertRaises(vs.SearchError):
            self.semantic()
        self.ollama.embedded.clear()
        self.index()
        self.assertEqual(len(self.ollama.embedded), 3)
        self.assertEqual({digest for digest, _ in self.rows()}, {"digest-b"})

    def test_two_indexers_at_once(self):
        second = []

        def start_another():
            self.ollama.on_embed = None
            other = FakeOllama()
            second.append(vs.build_index(self.vault, self.cache, other))
            self.assertEqual(other.embedded, [])

        self.ollama.on_embed = start_another
        self.index()
        self.assertEqual(second, ["another indexer is running"])
        self.assertEqual(len(self.rows()), 3)

    def test_symlinked_page_is_skipped(self):
        outside = os.path.join(self.root, "secret.md")
        with open(outside, "w", encoding="utf-8") as handle:
            handle.write("solar secret\n")
        os.symlink(outside, os.path.join(self.vault, "wiki/concepts/Secret.md"))
        self.chunk(9, "wiki/concepts/Secret.md", "solar secret\n")
        os.symlink(self.root, os.path.join(self.vault, "wiki/linked"))
        self.chunk(10, "wiki/linked/secret.md", "solar secret\n")
        self.index()
        self.assertEqual(len(self.ollama.embedded), 3)
        self.assertNotIn("secret", json.dumps(self.semantic()))

    def test_no_chunks_leaves_the_store_alone(self):
        self.index()
        for number in range(5):
            os.unlink(os.path.join(self.vault, f".vault-meta/chunks/c-{number:06d}/chunk-000.json"))
        self.index()
        self.assertEqual(len(self.rows()), 3)


class FakeOllamaServer(http.server.BaseHTTPRequestHandler):
    def reply(self, data):
        body = json.dumps(data).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.reply({"models": [{"name": "m:latest", "digest": "abc"}]})

    def do_POST(self):
        length = int(self.headers["Content-Length"])
        texts = json.loads(self.rfile.read(length))["input"]
        self.reply({"embeddings": [[3.0, 4.0] for _ in texts]})

    def log_message(self, *args):
        pass


class OllamaTest(unittest.TestCase):
    def test_client(self):
        server = http.server.HTTPServer(("127.0.0.1", 0), FakeOllamaServer)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        ollama = vs.Ollama(f"http://localhost:{server.server_port}", "m")
        self.assertEqual(ollama.digest(), "abc")
        [vector] = ollama.embed(["x"], 5)
        self.assertAlmostEqual(vector[0], 0.6, places=5)
        self.assertAlmostEqual(vector[1], 0.8, places=5)

    def test_only_loopback(self):
        for url in (
            "https://ollama.example.lan",
            "http://192.168.1.2:11434",
            "http://127.0.0.1.example.com",
            "http://user@127.0.0.1",
        ):
            with self.assertRaises(ValueError):
                vs.loopback_url(url)


class ProtocolTest(unittest.TestCase):
    def test_session(self):
        config = vs.Config("/nonexistent", "/nonexistent", PLUGIN, FakeOllama())
        requests = [
            b"not json",
            b"[1]",
            b'{"jsonrpc":"2.0","method":"notifications/initialized"}',
            b'{"jsonrpc":"2.0","id":1,"method":"tools/list"}',
            b'{"jsonrpc":"2.0","id":2,"method":"tools/call","params":'
            b'{"name":"search","arguments":{"query":"x","top":11}}}',
        ]
        output = io.BytesIO()
        vs.serve(config, io.BytesIO(b"\n".join(requests) + b"\n"), output)
        replies = [json.loads(line) for line in output.getvalue().splitlines()]
        self.assertEqual([r.get("error", {}).get("code") for r in replies[:2]], [-32700, -32600])
        self.assertEqual([t["name"] for t in replies[2]["result"]["tools"]], ["search"])
        self.assertTrue(replies[3]["result"]["isError"])
        self.assertNotIn("Traceback", output.getvalue().decode())


class SandboxTest(unittest.TestCase):
    def binds(self, writable):
        argv = vs.sandbox_argv("bwrap", "/v", "/c", writable, ["python"])
        flags = ("--bind", "--ro-bind", "--ro-bind-try")
        return {argv[i + 1]: flag for i, flag in enumerate(argv) if flag in flags}

    def test_binds(self):
        expected = {"/nix/store": "--ro-bind", "/v/wiki": "--ro-bind"}
        expected["/v/.vault-meta"] = "--ro-bind-try"
        self.assertEqual(self.binds(False), {**expected, "/c": "--ro-bind"})
        self.assertEqual(self.binds(True), {**expected, "/c": "--bind"})


class MainTest(unittest.TestCase):
    ARGS = ["--vault", "/v", "--plugin", "/p", "--cache"]

    def run_main(self, extra):
        with tempfile.TemporaryDirectory() as cache:
            with mock.patch.object(vs.os, "execv", side_effect=SystemExit) as execv:
                with mock.patch.object(vs, "serve") as serve:
                    try:
                        vs.main([*self.ARGS, cache, *extra, "serve"])
                    except SystemExit:
                        pass
        return execv, serve

    def test_with_bwrap_it_reruns_inside_the_sandbox(self):
        execv, serve = self.run_main(["--bwrap", "/x/bwrap"])
        self.assertEqual(execv.call_args.args[0], "/x/bwrap")
        serve.assert_not_called()

    def test_without_bwrap_it_serves_in_this_process(self):
        execv, serve = self.run_main([])
        execv.assert_not_called()
        serve.assert_called_once()


if __name__ == "__main__":
    unittest.main()
