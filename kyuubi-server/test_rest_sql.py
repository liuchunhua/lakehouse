#!/usr/bin/env python3
"""Unit tests for rest_sql.py (stdlib unittest + mock; no network, no cluster).

Run:  python3 -B kyuubi-server/test_rest_sql.py   (-B: no __pycache__ left)
Covers: statement splitting, read classification, token resolution (incl. the
missing-token usage error), error cleaning/redaction, and the full
session->submit->rowset->close flow against a mocked urllib, plus the
HTTP 401/403 auth-failure path used by verify.sh negative cases.
"""

import io
import json
import os
import sys
import tempfile
import unittest
from unittest import mock
import urllib.error

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import rest_sql


def _http_error(code, message):
    body = json.dumps({"message": message}).encode()
    return urllib.error.HTTPError("http://x", code, "err", {}, io.BytesIO(body))


class _FakeResponse:
    def __init__(self, payload):
        # Real urlopen().read() returns bytes; accept str for test convenience.
        self._payload = payload.encode() if isinstance(payload, str) else payload

    def read(self):
        return self._payload

    def __enter__(self):
        return self

    def __exit__(self, *args):
        return False


class TestSplitStatements(unittest.TestCase):
    def test_simple(self):
        self.assertEqual(rest_sql.split_statements("SELECT 1; SELECT 2;"),
                         ["SELECT 1", "SELECT 2"])

    def test_no_trailing_semicolon(self):
        self.assertEqual(rest_sql.split_statements("CREATE TABLE t (id INT)"),
                         ["CREATE TABLE t (id INT)"])

    def test_comments_dropped_and_not_split(self):
        sql = ("-- seed comment; with a semicolon\n"
               "CREATE NAMESPACE IF NOT EXISTS polaris.analytics;\n"
               "/* block; comment */ INSERT INTO t VALUES (1, 'a;b');")
        stmts = rest_sql.split_statements(sql)
        self.assertEqual(len(stmts), 2)
        self.assertTrue(stmts[0].startswith("CREATE NAMESPACE"))
        self.assertIn("'a;b'", stmts[1])
        self.assertNotIn("--", stmts[0])
        self.assertNotIn("/*", stmts[1])

    def test_quoted_semicolons_not_split(self):
        sql = "INSERT INTO t VALUES (1, 'a;b'), (2, \"c;d\"); SELECT 1;"
        stmts = rest_sql.split_statements(sql)
        self.assertEqual(len(stmts), 2)
        self.assertIn("'a;b'", stmts[0])
        self.assertIn('"c;d"', stmts[0])

    def test_escaped_quote(self):
        sql = "INSERT INTO t VALUES ('it''s; fine'); SELECT 2;"
        stmts = rest_sql.split_statements(sql)
        self.assertEqual(len(stmts), 2)
        self.assertIn("it''s; fine", stmts[0])

    def test_seed_sql_file_shape(self):
        # Mirrors kyuubi-server/seed.sql: comments + 8 statements.
        sql = (
            "-- Seed data.\n"
            "CREATE NAMESPACE IF NOT EXISTS polaris.analytics;\n"
            "CREATE NAMESPACE IF NOT EXISTS polaris.finance;\n"
            "CREATE TABLE IF NOT EXISTS polaris.analytics.customers (\n"
            "  id INT, name STRING, email STRING\n"
            ") USING iceberg;\n"
            "INSERT OVERWRITE polaris.analytics.customers VALUES\n"
            "  (1, 'Alice', 'alice@example.com'),\n"
            "  (2, 'Bob', 'bob@example.com');\n")
        stmts = rest_sql.split_statements(sql)
        self.assertEqual(len(stmts), 4)
        self.assertTrue(stmts[3].startswith("INSERT OVERWRITE"))


class TestReadClassification(unittest.TestCase):
    def test_reads(self):
        for sql in ("SELECT 1", "  select 1", "WITH a AS (SELECT 1) SELECT * FROM a",
                    "SHOW TABLES", "DESCRIBE t", "EXPLAIN SELECT 1"):
            self.assertTrue(rest_sql.is_read_statement(sql), sql)

    def test_writes(self):
        for sql in ("CREATE TABLE t (id INT)", "INSERT INTO t VALUES (1)",
                    "USE analytics", "SET spark.x=1", "DROP TABLE t"):
            self.assertFalse(rest_sql.is_read_statement(sql), sql)


class TestTokenResolution(unittest.TestCase):
    def _args(self, **kwargs):
        defaults = dict(token_file=None, token_stdin=False)
        defaults.update(kwargs)
        return mock.Mock(**defaults)

    def test_missing_token_is_usage_error(self):
        env = {k: v for k, v in os.environ.items()
               if k not in ("KYUUBI_TOKEN", "KYUUBI_TOKEN_FILE")}
        with mock.patch.dict(os.environ, env, clear=True):
            with self.assertRaises(rest_sql.UsageError) as ctx:
                rest_sql.resolve_token(self._args())
            self.assertIn("token", str(ctx.exception).lower())

    def test_token_from_env(self):
        with mock.patch.dict(os.environ, {"KYUUBI_TOKEN": " env-token "},
                             clear=True):
            self.assertEqual(rest_sql.resolve_token(self._args()), "env-token")

    def test_token_from_file_strips_whitespace(self):
        with tempfile.NamedTemporaryFile("w", suffix=".tok", delete=False) as fh:
            fh.write("file-token\n")
            path = fh.name
        try:
            with mock.patch.dict(os.environ, {}, clear=True):
                self.assertEqual(
                    rest_sql.resolve_token(self._args(token_file=path)),
                    "file-token")
        finally:
            os.unlink(path)

    def test_file_takes_precedence_over_env(self):
        with tempfile.NamedTemporaryFile("w", suffix=".tok", delete=False) as fh:
            fh.write("file-token")
            path = fh.name
        try:
            with mock.patch.dict(os.environ, {"KYUUBI_TOKEN": "env-token"},
                                 clear=True):
                self.assertEqual(
                    rest_sql.resolve_token(self._args(token_file=path)),
                    "file-token")
        finally:
            os.unlink(path)

    def test_token_from_stdin(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            with mock.patch.object(sys, "stdin", io.StringIO("stdin-token\n")):
                self.assertEqual(
                    rest_sql.resolve_token(self._args(token_stdin=True)),
                    "stdin-token")

    def test_empty_token_file_is_usage_error(self):
        with tempfile.NamedTemporaryFile("w", suffix=".tok", delete=False) as fh:
            fh.write("  \n")
            path = fh.name
        try:
            with mock.patch.dict(os.environ, {}, clear=True):
                with self.assertRaises(rest_sql.UsageError):
                    rest_sql.resolve_token(self._args(token_file=path))
        finally:
            os.unlink(path)


class TestErrorCleaning(unittest.TestCase):
    def test_stack_frames_stripped(self):
        text = ("Permission denied: user [analyst]\n"
                "\tat org.apache.spark.sql.ranger.Foo.check(Foo.scala:1)\n"
                "\tat bar.Baz.main(Baz.java:2)")
        cleaned = rest_sql.clean_message(text)
        self.assertIn("Permission denied", cleaned)
        self.assertNotIn("at org.apache", cleaned)

    def test_token_redacted(self):
        cleaned = rest_sql.clean_message("boom secret-jwt-xyz here",
                                         secret="secret-jwt-xyz")
        self.assertNotIn("secret-jwt-xyz", cleaned)
        self.assertIn("[REDACTED]", cleaned)

    def test_length_capped(self):
        self.assertTrue(rest_sql.clean_message("x" * 5000, limit=100).endswith("..."))


class TestMainFlow(unittest.TestCase):
    """Mocked end-to-end: session -> submit -> rowset -> close."""

    def setUp(self):
        self.token_file = tempfile.NamedTemporaryFile(
            "w", suffix=".tok", delete=False)
        self.token_file.write("test-jwt-token")
        self.token_file.close()
        self.addCleanup(os.unlink, self.token_file.name)

    def _run(self, argv, responses):
        """responses: list of (method-substring -> FakeResponse) consumed in
        order by the mocked urlopen; exceptions raised for HTTPError entries."""
        calls = []

        def fake_urlopen(req, timeout=None):
            calls.append((req.get_method(), req.full_url))
            item = responses.pop(0)
            if isinstance(item, Exception):
                raise item
            return _FakeResponse(item)

        with mock.patch("urllib.request.urlopen", side_effect=fake_urlopen):
            stdout, stderr = io.StringIO(), io.StringIO()
            with mock.patch.object(sys, "stdout", stdout), \
                    mock.patch.object(sys, "stderr", stderr):
                rc = rest_sql.main(argv)
        return rc, stdout.getvalue(), stderr.getvalue(), calls

    def test_select1_flow(self):
        responses = [
            json.dumps({"identifier": "sid-1"}),                       # open
            json.dumps({"identifier": "op-1"}),                        # submit
            json.dumps({"columns": [{"columnName": "1"}]}),            # metadata
            json.dumps({"rows": [{"fields": [{"value": "1"}]}],        # rowset
                        "rowCount": 1}),
            b"",                                                        # close
        ]
        rc, out, err, calls = self._run(
            ["--token-file", self.token_file.name, "--quiet", "SELECT 1"],
            responses)
        self.assertEqual(rc, 0)
        self.assertEqual(out.strip(), "1")
        self.assertEqual(len(calls), 5)
        self.assertEqual(calls[0][0], "POST")
        self.assertTrue(calls[0][1].endswith("/sessions"))
        self.assertEqual(calls[-1][0], "DELETE")  # session closed
        self.assertNotIn("test-jwt-token", err)

    def test_bearer_header_sent(self):
        seen = {}

        def fake_urlopen(req, timeout=None):
            seen["auth"] = req.get_header("Authorization")
            responses = [json.dumps({"identifier": "sid-1"}),
                         json.dumps({"identifier": "op-1"}),
                         json.dumps({"columns": []}),
                         json.dumps({"rows": [], "rowCount": 0}), b""]
            item = responses.pop(0)
            return _FakeResponse(item)

        with mock.patch("urllib.request.urlopen", side_effect=fake_urlopen):
            with mock.patch.object(sys, "stdout", io.StringIO()), \
                    mock.patch.object(sys, "stderr", io.StringIO()):
                rc = rest_sql.main(["--token-file", self.token_file.name,
                                    "--quiet", "SELECT 1"])
        self.assertEqual(rc, 0)
        self.assertEqual(seen["auth"], "Bearer test-jwt-token")

    def test_missing_token_exits_usage_before_request(self):
        env = {k: v for k, v in os.environ.items()
               if k not in ("KYUUBI_TOKEN", "KYUUBI_TOKEN_FILE")}
        with mock.patch.dict(os.environ, env, clear=True):
            rc, out, err, calls = self._run(["--quiet", "SELECT 1"], [])
        self.assertEqual(rc, rest_sql.EXIT_USAGE)
        self.assertEqual(calls, [])  # nothing sent
        self.assertIn("token", err.lower())

    def test_auth_401_is_server_error(self):
        responses = [_http_error(401, "No auth scheme matched for null")]
        rc, out, err, calls = self._run(
            ["--token-file", self.token_file.name, "--quiet", "SELECT 1"],
            responses)
        self.assertEqual(rc, rest_sql.EXIT_SERVER_ERROR)
        self.assertIn("HTTP 401", err)
        self.assertEqual(out, "")

    def test_auth_403_is_server_error(self):
        responses = [_http_error(403, "Invalid token: expired")]
        rc, out, err, calls = self._run(
            ["--token-file", self.token_file.name, "--quiet", "SELECT 1"],
            responses)
        self.assertEqual(rc, rest_sql.EXIT_SERVER_ERROR)
        self.assertIn("HTTP 403", err)

    def test_ranger_denial_surfaces_message(self):
        responses = [
            json.dumps({"identifier": "sid-1"}),
            _http_error(404, "Error executing statement: Permission denied: "
                             "user [analyst] does not have [select] privilege "
                             "on [analytics/customers/email]\n\tat Foo.bar(Foo.scala:1)"),
            b"",
        ]
        rc, out, err, calls = self._run(
            ["--token-file", self.token_file.name, "--quiet",
             "SELECT email FROM analytics.customers"], responses)
        self.assertEqual(rc, rest_sql.EXIT_SERVER_ERROR)
        self.assertIn("Permission denied", err)
        self.assertNotIn("at Foo.bar", err)  # stack frame stripped
        self.assertEqual(out, "")

    def test_restrict_key_session_open_rejected(self):
        responses = [_http_error(
            500, "spark.sql.optimizer.excludedRules is a restrict key according "
                 "to the server-side configuration, please remove it and retry")]
        rc, out, err, calls = self._run(
            ["--token-file", self.token_file.name, "--quiet",
             "--conf", "spark.sql.optimizer.excludedRules=x", "SELECT 1"],
            responses)
        self.assertEqual(rc, rest_sql.EXIT_SERVER_ERROR)
        self.assertIn("restrict key", err)

    def test_allow_anon_sends_no_auth_header(self):
        seen = {}

        def fake_urlopen2(req, timeout=None):
            seen["auth"] = req.get_header("Authorization")
            raise _http_error(401, "No auth scheme matched for null")

        with mock.patch("urllib.request.urlopen", side_effect=fake_urlopen2):
            with mock.patch.object(sys, "stdout", io.StringIO()), \
                    mock.patch.object(sys, "stderr", io.StringIO()):
                rc = rest_sql.main(["--allow-anon", "--quiet", "SELECT 1"])
        self.assertEqual(rc, rest_sql.EXIT_SERVER_ERROR)
        self.assertIsNone(seen["auth"])

    def test_multi_statement_seed_shape(self):
        # 3 statements on ONE session: open, submit x3, no rowsets (writes).
        responses = [
            json.dumps({"identifier": "sid-1"}),   # open
            json.dumps({"identifier": "op-1"}),    # stmt 1 submit (sync)
            json.dumps({"identifier": "op-2"}),    # stmt 2 submit
            json.dumps({"identifier": "op-3"}),    # stmt 3 submit
            b"",                                    # close
        ]
        sql = ("CREATE NAMESPACE IF NOT EXISTS polaris.analytics;\n"
               "CREATE TABLE IF NOT EXISTS polaris.analytics.t (id INT) "
               "USING iceberg;\n"
               "INSERT OVERWRITE polaris.analytics.t VALUES (1);")
        rc, out, err, calls = self._run(
            ["--token-file", self.token_file.name, "--quiet", sql], responses)
        self.assertEqual(rc, 0)
        submits = [c for c in calls if c[1].endswith("/operations/statement")]
        self.assertEqual(len(submits), 3)
        opens = [c for c in calls if c[1].endswith("/sessions") and c[0] == "POST"]
        self.assertEqual(len(opens), 1)  # one session for all statements

    def test_async_polls_until_terminal(self):
        responses = [
            json.dumps({"identifier": "sid-1"}),               # open
            json.dumps({"identifier": "op-1"}),                # submit async
            json.dumps({"state": "RUNNING_STATE"}),            # poll 1
            json.dumps({"state": "FINISHED_STATE"}),           # poll 2
            json.dumps({"columns": [{"columnName": "c"}]}),    # metadata
            json.dumps({"rows": [{"fields": [{"value": "v"}]}], "rowCount": 1}),
            b"",                                               # close
        ]
        with mock.patch.object(rest_sql.time, "sleep", return_value=None):
            rc, out, err, calls = self._run(
                ["--token-file", self.token_file.name, "--quiet", "--async",
                 "SELECT 1"], responses)
        self.assertEqual(rc, 0)
        self.assertEqual(out.strip(), "v")

    def test_json_format(self):
        responses = [
            json.dumps({"identifier": "sid-1"}),
            json.dumps({"identifier": "op-1"}),
            json.dumps({"columns": [{"columnName": "n"}]}),
            json.dumps({"rows": [{"fields": [{"value": None},
                                              {"value": "x"}]}], "rowCount": 1}),
            b"",
        ]
        rc, out, err, calls = self._run(
            ["--token-file", self.token_file.name, "--quiet", "--format",
             "json", "SELECT n FROM t"], responses)
        self.assertEqual(rc, 0)
        parsed = json.loads(out)
        self.assertEqual(parsed["columns"], ["n"])
        self.assertEqual(parsed["rows"], [["", "x"]])  # None -> empty string

    def test_unreachable_exits_3(self):
        import urllib.error as ue
        err = ue.URLError(ConnectionRefusedError("connection refused"))
        rc, out, stderr_text, calls = self._run(
            ["--token-file", self.token_file.name, "--quiet", "SELECT 1"],
            [err])
        self.assertEqual(rc, rest_sql.EXIT_UNREACHABLE)
        self.assertIn("request failed", stderr_text)


if __name__ == "__main__":
    unittest.main(verbosity=2)
