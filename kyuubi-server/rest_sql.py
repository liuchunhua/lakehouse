#!/usr/bin/env python3
"""rest_sql.py — repo-local stdlib-only Kyuubi REST client (no beeline/JDBC).

Talks to the Kyuubi 1.13.0 REST API (http://127.0.0.1:10099/api/v1) with
`Authorization: Bearer <Keycloak access token>`.  Used by kyuubi-server/up.sh
and kyuubi-server/verify.sh; deliberately standalone (no dependency on the
/home/lch kyuubi-query skill).

Protocol (verified against Kyuubi 1.13.0 source and the live stack):
  POST   /sessions                              {"configs": {...}} -> {"identifier": sid}
  POST   /sessions/{sid}/operations/statement   {"statement", "runAsync", "queryTimeout"(s)}
  GET    /operations/{opid}/event               {"state", "exception", ...}
  GET    /operations/{opid}/rowset?maxrows=N    {"rows": [{"fields": [{"value"}]}], "rowCount"}
  GET    /operations/{opid}/resultsetmetadata   {"columns": [{"columnName"}]}
  PUT    /operations/{opid}                     {"action": "cancel"|"close"}
  DELETE /sessions/{sid}

Token sources (never printed, never written to evidence):
  --token-file FILE  >  $KYUUBI_TOKEN_FILE  >  $KYUUBI_TOKEN  >  --token-stdin
  --allow-anon sends requests WITHOUT an Authorization header; only for
  negative authentication tests (the server must reject them).

Multi-statement input is split on top-level semicolons (quotes and comments
are respected) and executed sequentially on ONE session — that is how
seed.sql is applied through REST.  A statement fails the run if the server
rejects it; the cleaned error (Java stack frames stripped, token redacted)
goes to stderr.

Exit codes:
  0  every statement finished (rows fetched for read statements)
  1  the server rejected something (SQL error, Ranger denial, HTTP 4xx/5xx,
     auth failure).  Negative acceptance tests require this code.
  2  local usage error (no token given, bad arguments, empty SQL) — the
     request was NOT sent; never counts as a genuine server rejection.
  3  could not reach the server / network or poll timeout.

Output: rows go to stdout (tsv by default when piped, table on a TTY;
json/csv available).  Logs and errors go to stderr.  The token value is
redacted from every message.
"""

import argparse
import json
import os
import re
import socket
import sys
import time
import urllib.error
import urllib.request

DEFAULT_BASE = "http://127.0.0.1:10099/api/v1"
MAX_ROWS = 5000
POLL_INTERVAL_S = 2.0
DEFAULT_TIMEOUT_S = 300
TERMINAL_STATES = {"FINISHED_STATE", "ERROR_STATE", "CANCELED_STATE",
                   "CLOSED_STATE", "TIMEDOUT_STATE"}
# Leading keywords whose statements produce a result set we fetch.
READ_LEAD_KEYWORDS = {"SELECT", "WITH", "TABLE", "VALUES", "SHOW", "DESCRIBE",
                      "DESC", "EXPLAIN"}

EXIT_OK = 0
EXIT_SERVER_ERROR = 1
EXIT_USAGE = 2
EXIT_UNREACHABLE = 3


class UsageError(Exception):
    """Local problem: bad input or missing token; no request was sent."""


class UnreachableError(Exception):
    """The REST endpoint could not be reached or polling timed out."""


class ServerError(Exception):
    """The server answered with a failure (SQL error, denial, HTTP 4xx/5xx)."""

    def __init__(self, message, http_status=None):
        super().__init__(message)
        self.http_status = http_status


# --------------------------------------------------------------------- SQL text

_JAVA_FRAME = re.compile(r"\s+at\s+[A-Za-z_$][\w.$]*\([^)]*\)")


def clean_message(text, limit=900, secret=None):
    """Collapse whitespace, drop Java stack frames, cap length, redact secret."""
    text = " ".join(str(text).split())
    frame = _JAVA_FRAME.search(text)
    if frame:
        text = text[:frame.start()]
    if len(text) > limit:
        text = text[:limit].rstrip() + " ..."
    if secret:
        text = text.replace(secret, "[REDACTED]")
    return text


def split_statements(sql):
    """Split SQL on top-level semicolons; honour quotes and comments.

    Comments are dropped from the statement text; quoted spans (single quote,
    double quote, backtick; doubled quote = escape) are kept verbatim and never
    split on.  Returns the list of non-empty statements.
    """
    statements, current = [], []
    i, n = 0, len(sql)
    while i < n:
        ch = sql[i]
        if ch in "'\"`":
            close = ch
            j = i + 1
            while j < n:
                if sql[j] == close:
                    if sql.startswith(close * 2, j):
                        j += 2
                        continue
                    break
                j += 1
            j = min(j + 1, n)
            current.append(sql[i:j])
            i = j
        elif sql.startswith("--", i):
            end = sql.find("\n", i)
            i = n if end == -1 else end + 1
        elif sql.startswith("/*", i):
            end = sql.find("*/", i + 2)
            i = n if end == -1 else end + 2
        elif ch == ";":
            stmt = "".join(current).strip()
            if stmt:
                statements.append(stmt)
            current = []
            i += 1
        else:
            current.append(ch)
            i += 1
    tail = "".join(current).strip()
    if tail:
        statements.append(tail)
    return statements


def is_read_statement(sql):
    """Cheap leading-keyword read classification (enough for rowset fetching)."""
    text = sql.lstrip().lstrip("(").lstrip()
    first = re.split(r"[\s(]", text, maxsplit=1)[0].upper() if text else ""
    return first in READ_LEAD_KEYWORDS


# ------------------------------------------------------------------------ token

def resolve_token(args):
    """Resolve the Bearer token from file/env/stdin; never prints it."""
    path = args.token_file or os.environ.get("KYUUBI_TOKEN_FILE")
    if path:
        try:
            with open(path, encoding="utf-8") as handle:
                token = handle.read().strip()
        except OSError as exc:
            raise UsageError("cannot read token file: %s" % exc)
        if token:
            return token
        raise UsageError("token file %s is empty" % path)
    if args.token_stdin:
        token = sys.stdin.readline().strip()
        if token:
            return token
        raise UsageError("no token on stdin")
    token = os.environ.get("KYUUBI_TOKEN", "").strip()
    if token:
        return token
    raise UsageError(
        "no Kyuubi token provided: set $KYUUBI_TOKEN, $KYUUBI_TOKEN_FILE, "
        "pass --token-file FILE, --token-stdin, or (negative tests only) "
        "--allow-anon")


# ----------------------------------------------------------------------- HTTP

class Rest:
    """Thin Kyuubi REST wrapper; every request carries the Bearer header."""

    def __init__(self, base, token):
        self.base = base.rstrip("/")
        self.token = token  # None => --allow-anon (no Authorization header)
        self.headers = {}
        if token:
            self.headers["Authorization"] = "Bearer %s" % token

    def _redact(self, text):
        return clean_message(text, secret=self.token)

    def request(self, method, path, body=None, timeout=120):
        data = json.dumps(body).encode() if body is not None else None
        headers = dict(self.headers)
        if data is not None:
            headers["Content-Type"] = "application/json"
        req = urllib.request.Request(self.base + path, data=data,
                                     headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                payload = resp.read().decode()
                return json.loads(payload) if payload.strip() else {}
        except urllib.error.HTTPError as exc:
            raw = exc.read().decode(errors="replace")
            try:
                message = json.loads(raw).get("message")
            except (ValueError, AttributeError):
                message = None
            detail = self._redact(message if message is not None else raw)
            raise ServerError("HTTP %d on %s %s: %s" % (exc.code, method, path, detail),
                              http_status=exc.code)
        except urllib.error.URLError as exc:
            raise UnreachableError("request failed on %s %s: %s"
                                   % (method, path, exc.reason))
        except (socket.timeout, TimeoutError, OSError) as exc:
            raise UnreachableError("request failed on %s %s: %s" % (method, path, exc))

    # ---- sessions ----

    def open_session(self, configs):
        result = self.request("POST", "/sessions", {"configs": configs})
        sid = result.get("identifier")
        if not sid:
            raise ServerError("session creation returned no identifier: %s" % result)
        return sid

    def close_session(self, sid):
        try:
            self.request("DELETE", "/sessions/%s" % sid, timeout=30)
        except Exception as exc:  # cleanup must never mask the real result
            print("Warning: failed to close session %s: %s" % (sid, exc),
                  file=sys.stderr)

    # ---- operations ----

    def submit(self, sid, sql, run_async, timeout_s):
        body = {"statement": sql, "runAsync": run_async,
                "queryTimeout": int(timeout_s)}
        http_timeout = timeout_s + 120 if not run_async else 120
        result = self.request("POST", "/sessions/%s/operations/statement" % sid,
                              body, timeout=http_timeout)
        opid = result.get("identifier")
        if not opid:
            raise ServerError("statement submission returned no identifier: %s" % result)
        return opid

    def event(self, opid):
        return self.request("GET", "/operations/%s/event" % opid)

    def cancel(self, opid):
        return self.request("PUT", "/operations/%s" % opid, {"action": "cancel"},
                            timeout=30)

    def rowset(self, opid, max_rows):
        if not 1 <= int(max_rows) <= MAX_ROWS:
            raise UsageError("max-rows must be between 1 and %d" % MAX_ROWS)
        return self.request("GET", "/operations/%s/rowset?maxrows=%d"
                            % (opid, max_rows))

    def metadata(self, opid):
        return self.request("GET", "/operations/%s/resultsetmetadata" % opid)


def wait_for_terminal(rest, opid, timeout_s):
    """Poll the operation event until a terminal state (bounded loop)."""
    deadline = time.monotonic() + timeout_s
    while True:
        event = rest.event(opid)
        state = event.get("state")
        if state in TERMINAL_STATES:
            return event
        if time.monotonic() >= deadline:
            try:
                rest.cancel(opid)
            except Exception as exc:
                print("Warning: could not cancel operation %s: %s" % (opid, exc),
                      file=sys.stderr)
            raise UnreachableError("timed out after %ss waiting for operation %s "
                                   "(last state=%s)" % (timeout_s, opid, state))
        time.sleep(POLL_INTERVAL_S)


def extract_rows(rest, opid, max_rows):
    """Fetch column names then the rowset once; returns (columns, rows, count)."""
    try:
        columns = [c.get("columnName")
                   for c in rest.metadata(opid).get("columns", [])]
    except ServerError as exc:
        print("Warning: could not fetch resultset metadata: %s" % exc,
              file=sys.stderr)
        columns = []
    rowset = rest.rowset(opid, max_rows)
    rows = [[field.get("value") for field in row["fields"]]
            for row in rowset.get("rows", [])]
    if not columns and rows:
        columns = ["col%d" % i for i in range(len(rows[0]))]
    return columns, rows, int(rowset.get("rowCount", len(rows)))


# ------------------------------------------------------------------- rendering

def _fmt_value(value):
    return "" if value is None else str(value)


def render(columns, rows, fmt, stream, header=False):
    if fmt == "json":
        json.dump({"columns": columns,
                   "rows": [[_fmt_value(v) for v in row] for row in rows]},
                  stream, ensure_ascii=False)
        stream.write("\n")
        return
    if fmt == "csv":
        import csv
        writer = csv.writer(stream)
        if header and columns:
            writer.writerow(columns)
        for row in rows:
            writer.writerow([_fmt_value(v) for v in row])
        return
    if fmt == "tsv":
        if header and columns:
            stream.write("\t".join(columns) + "\n")
        for row in rows:
            stream.write("\t".join(_fmt_value(v) for v in row) + "\n")
        return
    # table (markdown-ish, for TTY humans)
    if header and columns:
        stream.write(" | ".join(columns) + "\n")
    for row in rows:
        stream.write(" | ".join(_fmt_value(v) for v in row) + "\n")


# ------------------------------------------------------------------------ main

def build_parser():
    parser = argparse.ArgumentParser(
        description="Execute SQL on the local Kyuubi REST API with a Keycloak "
                    "Bearer token (stdlib only; used by up.sh/verify.sh).")
    parser.add_argument("sql", nargs="?", help="SQL statement(s); ';' separates "
                        "statements (split client-side, run sequentially)")
    parser.add_argument("-f", "--file", help="read SQL from a FILE (e.g. seed.sql)")
    parser.add_argument("--base", help="REST base (default $KYUUBI_REST_BASE or "
                        "%s)" % DEFAULT_BASE)
    parser.add_argument("--token-file", help="file containing the Bearer token")
    parser.add_argument("--token-stdin", action="store_true",
                        help="read the token from the first stdin line")
    parser.add_argument("--allow-anon", action="store_true",
                        help="send requests WITHOUT Authorization (negative auth "
                             "tests only; the server must reject them)")
    parser.add_argument("--conf", action="append", metavar="KEY=VALUE",
                        help="session config for POST /sessions (repeatable)")
    parser.add_argument("--max-rows", type=int, default=MAX_ROWS,
                        help="rowset cap 1..%d (default %d)" % (MAX_ROWS, MAX_ROWS))
    parser.add_argument("--timeout", type=int, default=DEFAULT_TIMEOUT_S,
                        help="per-statement queryTimeout in seconds (default %d)"
                        % DEFAULT_TIMEOUT_S)
    parser.add_argument("--async", dest="run_async", action="store_true",
                        help="submit async and poll (default: sync execution)")
    parser.add_argument("--format", choices=("tsv", "table", "json", "csv"),
                        default=None, help="output format (default: table on a "
                        "TTY, tsv when piped)")
    parser.add_argument("--header", action="store_true",
                        help="include a column header row (tsv/csv/table)")
    parser.add_argument("--keep-session", action="store_true",
                        help="do not close the session at the end")
    parser.add_argument("--quiet", action="store_true",
                        help="suppress stderr progress logs (errors still print)")
    return parser


def log(args, message):
    if not args.quiet:
        print(message, file=sys.stderr)


def get_sql(args):
    if args.file:
        with open(args.file, encoding="utf-8") as handle:
            return handle.read()
    if args.sql:
        return args.sql
    if not sys.stdin.isatty():
        return sys.stdin.read()
    raise UsageError("no SQL given: pass a statement, -f FILE, or pipe via stdin")


def main(argv=None):
    args = build_parser().parse_args(argv)
    if args.timeout <= 0:
        print("ERROR: --timeout must be positive", file=sys.stderr)
        return EXIT_USAGE
    if not 1 <= args.max_rows <= MAX_ROWS:
        print("ERROR: --max-rows must be between 1 and %d" % MAX_ROWS,
              file=sys.stderr)
        return EXIT_USAGE

    try:
        token = None if args.allow_anon else resolve_token(args)
        base = (args.base or os.environ.get("KYUUBI_REST_BASE")
                or DEFAULT_BASE).strip().rstrip("/")
        sql = get_sql(args).strip()
        if not sql:
            raise UsageError("SQL is empty")
        statements = split_statements(sql)
        if not statements:
            raise UsageError("SQL contains no statements")

        configs = {}
        for item in args.conf or []:
            if "=" not in item:
                raise UsageError("--conf must be KEY=VALUE, got: %s" % item)
            key, value = item.split("=", 1)
            configs[key.strip()] = value.strip()

        fmt = args.format or ("table" if sys.stdout.isatty() else "tsv")
        rest = Rest(base, token)
        log(args, "REST base: %s | auth: %s | statements: %d"
            % (base, "bearer" if token else "anonymous", len(statements)))

        sid = rest.open_session(configs)
        log(args, "Session: %s" % sid)
        exit_code = EXIT_OK
        try:
            for index, stmt in enumerate(statements, 1):
                kind = "read" if is_read_statement(stmt) else "write/ddl"
                started = time.monotonic()
                if args.run_async:
                    opid = rest.submit(sid, stmt, True, args.timeout)
                    event = wait_for_terminal(rest, opid, args.timeout)
                else:
                    opid = rest.submit(sid, stmt, False, args.timeout)
                    event = {"state": "FINISHED_STATE"}
                state = event.get("state")
                if state == "TIMEDOUT_STATE":
                    raise UnreachableError("statement %d timed out after %ss "
                                           "(operation %s)"
                                           % (index, args.timeout, opid))
                if state != "FINISHED_STATE":
                    exception = event.get("exception")
                    detail = ""
                    if isinstance(exception, dict):
                        detail = exception.get("message") or \
                            exception.get("localizedMessage") or ""
                    elif exception:
                        detail = str(exception)
                    raise ServerError("statement %d ended in %s: %s"
                                      % (index, state,
                                         clean_message(detail or "(no message)",
                                                       secret=token)))
                elapsed = time.monotonic() - started
                log(args, "statement %d/%d: %s (%s) FINISHED in %.1fs"
                    % (index, len(statements), opid, kind, elapsed))
                if kind == "read":
                    columns, rows, row_count = extract_rows(rest, opid,
                                                            args.max_rows)
                    render(columns, rows, fmt, sys.stdout, header=args.header)
                    if row_count >= args.max_rows:
                        log(args, "Warning: statement %d reached the %d-row cap; "
                            "result may be truncated" % (index, args.max_rows))
        finally:
            if not args.keep_session:
                rest.close_session(sid)
        return exit_code
    except UsageError as exc:
        print("ERROR: %s" % exc, file=sys.stderr)
        return EXIT_USAGE
    except ServerError as exc:
        print("ERROR: %s" % exc, file=sys.stderr)
        return EXIT_SERVER_ERROR
    except UnreachableError as exc:
        print("ERROR: %s" % exc, file=sys.stderr)
        return EXIT_UNREACHABLE
    except (OSError, ValueError) as exc:
        print("ERROR: %s" % exc, file=sys.stderr)
        return EXIT_USAGE


if __name__ == "__main__":
    sys.exit(main())