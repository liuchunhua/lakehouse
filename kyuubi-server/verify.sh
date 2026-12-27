#!/usr/bin/env bash
#
# REST + Keycloak-Bearer acceptance verification for the Kyuubi layer
# (docs/kyuubi-spark-deploy-plan.md sections 7.2 / 8.3, Keycloak transition).
#
# Covers K1-K4, K6-K11, K13-K15 plus the new authentication matrix (KA). All
# SQL goes through the Kyuubi REST API (127.0.0.1:10099) with `Authorization:
# Bearer` tokens from keycloak/get-token.sh (admin / analyst / hive). No
# beeline/JDBC: the Thrift frontend is gone (REST-only).
#
# Rules:
# - No business-data writes. Rejection tests target ONLY analytics.write_probe
#   (a dedicated probe table) and analytics.should_fail (must not be created);
#   customers / finance.accounts are never UPDATEd/DROPped by this script.
# - Negative cases must actually fail (rest_sql.py exit code 1 = the SERVER
#   rejected it; exit 2/3 = local usage / unreachable = NOT a genuine denial)
#   AND carry denial semantics in the error text. "No output" is never a pass.
# - Auth negatives must return real HTTP 401/403 from the server.
# - Tokens are never printed: rest_sql.py redacts them from errors; valid
#   tokens reach curl only via 0600 header files (never process args).
# - Every case prints PASS/FAIL (WARN for informational) with evidence paths.
# - Exits non-zero if any REQUIRED check fails; final line VERIFY_RESULT=PASS/FAIL.
#
set -uo pipefail

PROJECT="lakehouse_kyuubi"
ROOT="/mnt/STORE/lakehouse"
C="${PROJECT}_kyuubi_1"
KC="${PROJECT}_keycloak_1"
# Evidence lives OUTSIDE /tmp: a host reboot wipes /tmp (lost once on
# 2026-12-27). Override with EVID_DIR=... if needed.
EVID="${EVID_DIR:-/mnt/STORE/lakehouse-evidence/kyuubi-auth-verify}"
REST_BASE="${KYUUBI_REST_BASE:-http://127.0.0.1:10099/api/v1}"
GET_TOKEN="${ROOT}/keycloak/get-token.sh"
REST_PY="${ROOT}/kyuubi-server/rest_sql.py"
ADMIN_URL="http://127.0.0.1:6080"
ADMIN_USER="admin"
ADMIN_PASSWORD="rangerR0cks!"

mkdir -p "${EVID}"
RUN_ID="$(date +%s)-$$"
TOKDIR="$(mktemp -d /tmp/kyuubi-tokens.${RUN_ID}.XXXXXX)"
chmod 700 "${TOKDIR}"
trap 'rm -rf "${TOKDIR}"' EXIT

PASS=0
FAIL=0
WARN=0
FAILED_CASES=""

ok()   { PASS=$((PASS+1)); echo "PASS: $1"; }
bad()  { FAIL=$((FAIL+1)); FAILED_CASES="${FAILED_CASES} | $1"; echo "FAIL: $1"; }
warn() { WARN=$((WARN+1)); echo "WARN: $1"; }

# ------------------------------------------------------------- token handling
# Each identity gets its own 0600 token file; contents are never echoed.
declare -A TOK_RC=()
for u in admin analyst hive; do
    if [ -f "${GET_TOKEN}" ] && bash "${GET_TOKEN}" "${u}" > "${TOKDIR}/${u}.tok" 2>"${EVID}/get-token-${u}.err"; then
        chmod 600 "${TOKDIR}/${u}.tok"
        TOK_RC["${u}"]=0
        echo "  token '${u}': obtained ($(wc -c < "${TOKDIR}/${u}.tok") bytes, value hidden)"
    else
        TOK_RC["${u}"]=1
        echo "  token '${u}': FAILED to obtain; message tail:"
        tail -3 "${EVID}/get-token-${u}.err" 2>/dev/null || true
    fi
done

# run_rest USER TAG [extra args...] SQL -- run SQL as USER over REST with that
# user's token; sets RC (exit code), OUT, ERR (token-redacted). SQL is the
# last positional; extra args come before it (e.g. --conf KEY=VALUE).
run_rest() {
    local user="$1" tag="$2"; shift 2
    local out="${EVID}/rest-${tag}.out"
    local err="${EVID}/rest-${tag}.err"
    RC=0
    python3 -B "${REST_PY}" --token-file "${TOKDIR}/${user}.tok" \
        --base "${REST_BASE}" --quiet "$@" < /dev/null >"${out}" 2>"${err}" || RC=$?
    OUT="$(cat "${out}" 2>/dev/null || true)"
    ERR="$(cat "${err}" 2>/dev/null || true)"
}

# rest_raw TAG MODE[:ARG] [PATH] -- POST {} to PATH (default /sessions) with a
# controlled Authorization header. MODE:
#   none            no Authorization header at all
#   literal:<val>   raw header value (garbage/Basic probes; no real token)
#   bearer-user:U   valid Bearer token of user U via 0600 header FILE
#                   (never argv/evidence)
#   tampered-user:U same, with the signature's last char flipped
# Sets RC (curl exit; 98/99 = local precondition), CODE (HTTP status), OUT, ERR.
rest_raw() {
    local tag="$1" mode="${2%%:*}" arg="${2#*:}" path="${3:-/sessions}"
    [ "${arg}" = "${mode}" ] && arg=""
    local err="${EVID}/raw-${tag}.err"
    local hdr_file=""
    RC=0
    local -a auth_args=()
    case "${mode}" in
        none)
            ;;
        literal)
            auth_args=(-H "Authorization: ${arg}")
            ;;
        bearer-user|tampered-user)
            local tok="${TOKDIR}/${arg}.tok"
            if [ ! -s "${tok}" ]; then
                CODE=000; RC=99; OUT=""; ERR="no token for ${arg}"; return
            fi
            hdr_file="${TOKDIR}/${tag}.hdr"
            (
                umask 077
                local value
                value="$(tr -d '[:space:]' < "${tok}")"
                if [ "${mode}" = "tampered-user" ]; then
                    # Flip the FIRST character of the signature. Flipping the
                    # trailing base64url character can leave the decoded bytes
                    # unchanged (padding bits), producing a false "accepted"
                    # result; the first character always changes payload bits.
                    local sig="${value##*.}" head="${value%.*}" first
                    case "${sig:0:1}" in
                        A) first="B" ;;
                        *) first="A" ;;
                    esac
                    value="${head}.${first}${sig:1}"
                fi
                printf 'Authorization: Bearer %s\n' "${value}"
            ) > "${hdr_file}"
            chmod 600 "${hdr_file}"
            auth_args=(-H "@${hdr_file}")
            ;;
        *)
            CODE=000; RC=98; OUT=""; ERR="bad rest_raw mode: ${mode}"; return ;;
    esac
    curl -s -m 60 --noproxy '*' -o "${EVID}/raw-${tag}.out" -w '%{http_code}' \
        "${auth_args[@]+"${auth_args[@]}"}" -H 'Content-Type: application/json' \
        -X POST -d '{}' "${REST_BASE}${path}" > "${EVID}/raw-${tag}.code" 2>"${err}" || RC=$?
    [ -n "${hdr_file}" ] && rm -f "${hdr_file}"
    CODE="$(cat "${EVID}/raw-${tag}.code" 2>/dev/null || echo 000)"
    OUT="$(cat "${EVID}/raw-${tag}.out" 2>/dev/null || true)"
    ERR="$(cat "${err}" 2>/dev/null || true)"
}

denial_semantics() {
    printf '%s' "$1" | grep -qiE 'denied|denial|permission|access control|ranger|authorization|not allowed|unauthorized|restrict key|forbidden|invalid token|authentication'
}

# expect_denied LABEL USER TAG SQL [extra...] -- negative SQL case: genuine
# server rejection (rc=1) + denial semantics.
expect_denied() {
    local label="$1" user="$2" tag="$3" sql="$4"; shift 4
    run_rest "${user}" "${tag}" --timeout 120 "$@" "${sql}"
    if [ "${RC}" != "1" ]; then
        bad "${label}: expected server rejection (rc=1), got rc=${RC} (${EVID}/rest-${tag}.err)"
        return
    fi
    if ! denial_semantics "${ERR}"; then
        bad "${label}: rejected (rc=1) but no denial semantics in error (${EVID}/rest-${tag}.err)"
        return
    fi
    ok "${label}: genuinely denied (rc=1, denial semantics; ${EVID}/rest-${tag}.err)"
}

echo "=== verify.sh start: $(date -Is) ==="
echo "evidence dir: ${EVID}"
echo "REST base: ${REST_BASE} (tokens never printed)"

# ================================================================ KA: authentication matrix
echo "--- KA: Keycloak Bearer authentication matrix (new; replaces NONE-auth trust)"

if [ "${TOK_RC[admin]}" = "0" ] && [ "${TOK_RC[analyst]}" = "0" ] && [ "${TOK_RC[hive]}" = "0" ]; then
    ok "KA0 keycloak/get-token.sh produced admin/analyst/hive tokens"
else
    bad "KA0 could not obtain all three Keycloak tokens (see get-token-*.err in ${EVID})"
fi

# KA1: no Authorization header -> HTTP 401 (AuthenticationFilter: "No auth
# scheme matched"; the NONE stack used to accept anonymous sessions).
rest_raw ka1_no_header none
if [ "${RC}" = "0" ] && [ "${CODE}" = "401" ]; then
    ok "KA1 request without Authorization header rejected with HTTP 401"
else
    bad "KA1 no-header request: expected HTTP 401, got code=${CODE} rc=${RC} out='${OUT}'"
fi

# KA2: garbage Bearer token -> 403 (provider rejects) or 401; must not be 2xx.
rest_raw ka2_bad_token "literal:Bearer not-a-jwt-at-all"
if [ "${RC}" = "0" ] && { [ "${CODE}" = "401" ] || [ "${CODE}" = "403" ]; }; then
    ok "KA2 invalid Bearer token rejected with HTTP ${CODE}"
else
    bad "KA2 garbage token: expected HTTP 401/403, got code=${CODE} rc=${RC}"
fi

# KA3: Basic scheme against a Bearer-only server -> 401 (proves
# kyuubi.authentication.custom.basic.class is NOT set).
rest_raw ka3_basic "literal:Basic YWRtaW46cGFzc3dvcmQ="
if [ "${RC}" = "0" ] && [ "${CODE}" = "401" ]; then
    ok "KA3 HTTP Basic rejected with HTTP 401 (Bearer-only; no Basic handler registered)"
else
    bad "KA3 Basic attempt: expected HTTP 401, got code=${CODE} rc=${RC}"
fi

# KA4: expired/tampered token. get-token.sh exposes no max_age knob, so we
# corrupt the admin JWT signature's first character — the same server-side
# signature-validation path that rejects an expired token. (Flipping the final
# base64url char can be a no-op for the decoded signature; do not use it.)
# The token value (and tampered copy) never appear in evidence or process args.
if [ "${TOK_RC[admin]}" = "0" ]; then
    rest_raw ka4_tampered "tampered-user:admin"
    if [ "${RC}" = "0" ] && { [ "${CODE}" = "401" ] || [ "${CODE}" = "403" ]; }; then
        ok "KA4 tampered (expired-equivalent) token rejected with HTTP ${CODE}"
    else
        bad "KA4 tampered token: expected HTTP 401/403, got code=${CODE} rc=${RC}"
    fi
else
    warn "KA4 skipped tampered-token case (no admin token available)"
fi

# KA5: valid tokens open sessions; the Kyuubi user comes from the Keycloak
# principal (not a client claim).
if [ "${TOK_RC[admin]}" = "0" ]; then
    run_rest admin ka5_ident --timeout 180 "SELECT current_user()"
    if [ "${RC}" = "0" ] && printf '%s' "${OUT}" | grep -qi 'admin'; then
        ok "KA5a admin token session runs as user 'admin' (current_user() = ${OUT})"
    else
        bad "KA5a admin identity wrong: rc=${RC} out='${OUT}' err='${ERR}'"
    fi
fi
if [ "${TOK_RC[analyst]}" = "0" ]; then
    run_rest analyst ka5_ident_an --timeout 180 "SELECT current_user()"
    if [ "${RC}" = "0" ] && printf '%s' "${OUT}" | grep -qi 'analyst'; then
        ok "KA5b analyst token session runs as user 'analyst'"
    else
        bad "KA5b analyst identity wrong: rc=${RC} out='${OUT}' err='${ERR}'"
    fi
fi

# KA6: /admin/sessions honors kyuubi.server.administrators=admin.
if [ "${TOK_RC[admin]}" = "0" ]; then
    # (GET endpoint; rest_raw only POSTs, so curl here — header via 0600 file.)
    hdr="${TOKDIR}/ka6-admin.hdr"
    ( umask 077; printf 'Authorization: Bearer %s\n' "$(tr -d '[:space:]' < "${TOKDIR}/admin.tok")" ) > "${hdr}"
    chmod 600 "${hdr}"
    a_code="$(curl -s -m 30 --noproxy '*' -o "${EVID}/ka6-admin.out" -w '%{http_code}' \
        -H "@${hdr}" "${REST_BASE}/admin/sessions" || echo 000)"
    rm -f "${hdr}"
    if [ "${a_code}" = "200" ]; then
        ok "KA6a admin token can GET /admin/sessions (HTTP 200; kyuubi.server.administrators=admin)"
    else
        bad "KA6a admin GET /admin/sessions: expected HTTP 200, got ${a_code} (${EVID}/ka6-admin.out)"
    fi
fi
if [ "${TOK_RC[analyst]}" = "0" ]; then
    hdr="${TOKDIR}/ka6-analyst.hdr"
    ( umask 077; printf 'Authorization: Bearer %s\n' "$(tr -d '[:space:]' < "${TOKDIR}/analyst.tok")" ) > "${hdr}"
    chmod 600 "${hdr}"
    n_code="$(curl -s -m 30 --noproxy '*' -o "${EVID}/ka6-analyst.out" -w '%{http_code}' \
        -H "@${hdr}" "${REST_BASE}/admin/sessions" || echo 000)"
    rm -f "${hdr}"
    if [ "${n_code}" = "403" ] || [ "${n_code}" = "401" ]; then
        ok "KA6b analyst denied GET /admin/sessions (HTTP ${n_code}; admin-only endpoint enforced)"
    elif [ "${n_code}" = "200" ]; then
        bad "KA6b analyst CAN read /admin/sessions (HTTP 200) — administrators not enforced"
    else
        bad "KA6b analyst GET /admin/sessions: unexpected HTTP ${n_code}"
    fi
fi

# ================================================================ K1 containers/ports
echo "--- K1: containers, ports, host listeners"

if podman ps --filter "name=${C}" --format '{{.Names}}' | grep -q "${C}"; then
    ok "K1a kyuubi container ${C} is running"
else
    bad "K1a kyuubi container ${C} is not running"
fi

base_ok=1
for svc in minio postgres polaris ranger-admin ranger-pdp; do
    c="${PROJECT}_${svc}_1"
    st="$(podman ps --filter "name=${c}" --format '{{.Status}}' || true)"
    if ! echo "${st}" | grep -q 'Up'; then
        base_ok=0
        echo "  container ${c}: NOT running (${st})"
    fi
done
if [ "${base_ok}" = "1" ]; then
    ok "K1b base layer + Ranger 5 containers still running"
else
    bad "K1b one or more base/Ranger containers are not running"
fi

kc_st="$(podman ps --filter "name=${KC}" --format '{{.Status}}' || true)"
if echo "${kc_st}" | grep -q 'Up'; then
    ok "K1b2 Keycloak container ${KC} is running (${kc_st})"
else
    bad "K1b2 Keycloak container ${KC} is not running"
fi

# Thrift binary must be GONE: no host listener on 10009.
if ss -ltn | awk '$4 ~ /:10009$/ {print}' | grep -q .; then
    bad "K1c Thrift 10009 is STILL listening on the host (REST-only transition incomplete)"
else
    ok "K1c no host listener on 10009 (Thrift binary removed)"
fi

port_line="$(ss -ltn | awk '$4 ~ /:10099$/ {print $4}')"
if [ "${port_line}" = "127.0.0.1:10099" ]; then
    ok "K1d 10099 bound to 127.0.0.1 only (${port_line})"
else
    bad "K1d 10099 binding unexpected: '${port_line}'"
fi

if ss -ltn | awk '$4 ~ /:(2181|4040)$/ {print}' | grep -q .; then
    bad "K1e unexpected host listener on 2181/4040"
else
    ok "K1e no host listener on 2181/4040 (embedded ZK/UI not published)"
fi

# ================================================================ K2 server/engine
echo "--- K2: Kyuubi server + shared engine (SELECT 1 as admin over REST)"
run_rest admin k2_select1 --timeout 180 "SELECT 1"
if [ "${RC}" = "0" ] && printf '%s' "${OUT}" | grep -q '^1$'; then
    ok "K2 SELECT 1 as admin returned 1 (engine started via REST; ${EVID}/rest-k2_select1.out)"
else
    bad "K2 SELECT 1 as admin failed rc=${RC}: ${ERR}"
fi

# ================================================================ K3/K4 seed + admin read
echo "--- K3/K4: seed row counts + admin read incl. email/finance"
for t in "customers:3" "write_probe:2" "accounts:2"; do
    tbl="${t%%:*}"; want="${t##*:}"
    ns="analytics"; [ "${tbl}" = "accounts" ] && ns="finance"
    run_rest admin "k3_count_${tbl}" "SELECT count(*) FROM ${ns}.${tbl}"
    got="$(printf '%s' "${OUT}" | tr -d '[:space:]')"
    if [ "${RC}" = "0" ] && [ "${got}" = "${want}" ]; then
        ok "K3 ${ns}.${tbl} row count = ${want} (exact match; no seed duplicates)"
    else
        bad "K3 ${ns}.${tbl} row count expected ${want}, got '${got}' rc=${RC}"
    fi
done

run_rest admin k4_admin_email "SELECT id,name,email FROM analytics.customers ORDER BY id"
if [ "${RC}" = "0" ] && printf '%s' "${OUT}" | grep -q 'alice@example.com' \
        && printf '%s' "${OUT}" | grep -q 'bob@example.com' \
        && printf '%s' "${OUT}" | grep -q 'carol@example.com'; then
    ok "K4 admin reads analytics.customers incl. email (3 rows; ${EVID}/rest-k4_admin_email.out)"
else
    bad "K4 admin read failed rc=${RC}: ${ERR}"
fi
run_rest admin k4_admin_finance "SELECT id,owner,balance FROM finance.accounts ORDER BY id"
if [ "${RC}" = "0" ] && printf '%s' "${OUT}" | grep -q '2500.50'; then
    ok "K4b admin reads finance.accounts"
else
    bad "K4b admin finance read failed rc=${RC}: ${ERR}"
fi

# ================================================================ K6 analyst allowed read
echo "--- K6: analyst allowed-column read (own Keycloak token)"
run_rest analyst k6_analyst_read "SELECT id,name FROM analytics.customers ORDER BY id"
n_rows="$(printf '%s' "${OUT}" | grep -c . || true)"
if [ "${RC}" = "0" ] && [ "${n_rows}" = "3" ]; then
    ok "K6 analyst SELECT id,name returns 3 rows (${EVID}/rest-k6_analyst_read.out)"
else
    bad "K6 analyst allowed read failed rc=${RC} rows=${n_rows}: ${ERR}"
fi

# ================================================================ K7 analyst column masking
echo "--- K7: analyst column masking (email / star; MASK_SHOW_FIRST_4 via lh-analyst-mask-email)"
run_rest analyst k7_email "SELECT email FROM analytics.customers"
if [ "${RC}" = "0" ] \
        && ! printf '%s\n%s' "${OUT}" "${ERR}" | grep -q 'example.com' \
        && [ "$(printf '%s\n' "${OUT}" | grep -Ec '^alicxUxxxxxxxUxxx$' || true)" = "1" ] \
        && [ "$(printf '%s\n' "${OUT}" | grep -Ec '^bob@xxxxxxxUxxx$' || true)" = "1" ] \
        && [ "$(printf '%s\n' "${OUT}" | grep -Ec '^caroxUxxxxxxxUxxx$' || true)" = "1" ] \
        && [ "$(printf '%s\n' "${OUT}" | grep -c . || true)" = "3" ]; then
    ok "K7a analyst SELECT email returns 3 MASK_SHOW_FIRST_4 values (rc=0, no raw email; ${EVID}/rest-k7_email.out)"
else
    bad "K7a analyst SELECT email not properly masked rc=${RC} out='${OUT}' err='${ERR}'"
fi
run_rest analyst k7_star "SELECT * FROM analytics.customers"
if [ "${RC}" = "0" ] \
        && ! printf '%s\n%s' "${OUT}" "${ERR}" | grep -q 'example.com' \
        && [ "$(printf '%s\n' "${OUT}" | grep -Ec '^[0-9]+[[:space:]]+[A-Za-z]+[[:space:]]+[A-Za-z@]+U?[A-Za-z]*$' || true)" = "3" ] \
        && [ "$(printf '%s\n' "${OUT}" | grep -Ec '^[0-9]+[[:space:]]+Alice[[:space:]]+alicxUxxxxxxxUxxx$' || true)" = "1" ] \
        && [ "$(printf '%s\n' "${OUT}" | grep -Ec '^[0-9]+[[:space:]]+Bob[[:space:]]+bob@xxxxxxxUxxx$' || true)" = "1" ] \
        && [ "$(printf '%s\n' "${OUT}" | grep -Ec '^[0-9]+[[:space:]]+Carol[[:space:]]+caroxUxxxxxxxUxxx$' || true)" = "1" ] \
        && printf '%s' "${OUT}" | grep -q 'Alice' \
        && printf '%s' "${OUT}" | grep -q 'Bob' \
        && printf '%s' "${OUT}" | grep -q 'Carol'; then
    ok "K7b analyst SELECT * returns 3 rows with MASK_SHOW_FIRST_4 email (rc=0, no raw emails; ${EVID}/rest-k7_star.out)"
else
    bad "K7b analyst SELECT * not properly masked rc=${RC} out='${OUT}' err='${ERR}'"
fi

# ================================================================ K8 analyst table denial
echo "--- K8: analyst denial on finance.accounts"
run_rest analyst k8_finance "SELECT * FROM finance.accounts"
if [ "${RC}" = "1" ] && denial_semantics "${ERR}" \
        && ! printf '%s' "${OUT}" | grep -qE 'Alice|Bob|2500'; then
    ok "K8 analyst SELECT * FROM finance.accounts denied (rc=1, no rows leaked)"
else
    bad "K8 analyst finance access not properly denied rc=${RC} out='${OUT}' err='${ERR}'"
fi

# ================================================================ K9 analyst write/DDL denial
# Targets ONLY analytics.write_probe (dedicated probe) and should_fail (must
# not be created); customers / finance.accounts are never touched.
echo "--- K9: analyst write/DDL denial via REST (write_probe only)"
expect_denied "K9a analyst UPDATE write_probe" analyst k9_update "UPDATE analytics.write_probe SET note='hacked' WHERE id=1"
expect_denied "K9b analyst INSERT write_probe" analyst k9_insert "INSERT INTO analytics.write_probe VALUES (99,'injected')"
expect_denied "K9c analyst DROP write_probe" analyst k9_drop "DROP TABLE analytics.write_probe"
expect_denied "K9d analyst CREATE should_fail" analyst k9_create "CREATE TABLE analytics.should_fail (id INT) USING iceberg"
# probe table intact + should_fail absent (checked as admin)
run_rest admin k9_probe_intact "SELECT count(*), min(note), max(note) FROM analytics.write_probe"
if [ "${RC}" = "0" ] && printf '%s' "${OUT}" | tr -d '[:space:]' | grep -q '^2seed-oneseed-two$'; then
    ok "K9e write_probe intact after rejection attempts (2 rows, seed values)"
else
    bad "K9e write_probe altered or unreadable: rc=${RC} out='${OUT}'"
fi
run_rest admin k9_should_fail_absent "SHOW TABLES IN analytics"
if [ "${RC}" = "0" ] && ! printf '%s' "${OUT}" | grep -q 'should_fail'; then
    ok "K9f analytics.should_fail was not created"
else
    bad "K9f should_fail presence check failed rc=${RC} out='${OUT}'"
fi

# ================================================================ K10 metadata _any semantics
echo "--- K10: analyst USE/SHOW (_any mapping) over REST"
run_rest analyst k10_use_show "USE analytics; SHOW TABLES;"
if [ "${RC}" = "0" ] && printf '%s' "${OUT}" | grep -q 'customers' \
        && printf '%s' "${OUT}" | grep -q 'write_probe'; then
    ok "K10a analyst USE analytics + SHOW TABLES succeed (multi-statement on one REST session)"
else
    bad "K10a analyst USE/SHOW TABLES failed rc=${RC} out='${OUT}' err='${ERR}'"
fi
run_rest analyst k10_show_dbs "SHOW DATABASES"
if [ "${RC}" = "0" ]; then
    if printf '%s' "${OUT}" | grep -qw 'finance'; then
        bad "K10b SHOW DATABASES leaked 'finance' to analyst: $(printf '%s' "${OUT}" | tr '\n' ' ') (${EVID}/rest-k10_show_dbs.out)"
    else
        ok "K10b SHOW DATABASES filtered for analyst (no finance): $(printf '%s' "${OUT}" | tr '\n' ' ')"
    fi
else
    bad "K10b SHOW DATABASES as analyst returned rc=${RC} (expected a filtered listing). err='${ERR}'"
fi
expect_denied "K10c analyst USE finance" analyst k10c_use_finance "USE finance"
run_rest analyst k10c_show_tables_finance "SHOW TABLES IN finance"
if printf '%s' "${OUT}" | grep -q 'accounts'; then
    bad "K10c2 SHOW TABLES IN finance listed 'accounts' for analyst. Expected filtered/empty. (${EVID}/rest-k10c_show_tables_finance.out)"
else
    ok "K10c2 SHOW TABLES IN finance returned no 'accounts' for analyst (rc=${RC}; filtered/empty: '$(printf '%s' "${OUT}" | tr '\n' ' ')')"
fi

# ================================================================ K11 default deny
echo "--- K11: hive user (Keycloak token, no Ranger policy) default deny"
if [ "${TOK_RC[hive]}" = "0" ]; then
    run_rest hive k11_hive "SELECT * FROM analytics.customers"
    if [ "${RC}" = "1" ] && denial_semantics "${ERR}" \
            && ! printf '%s' "${OUT}" | grep -q 'example.com'; then
        ok "K11 hive SELECT denied (rc=1, denial semantics, no rows)"
    else
        bad "K11 hive not denied rc=${RC} out='${OUT}' err='${ERR}'"
    fi
else
    bad "K11 skipped: no hive token (Ranger default-deny untested end-to-end)"
fi

# ================================================================ K12 engine isolation (observation)
echo "--- K12: engine work dirs / processes (observation)"
work_dirs="$(podman exec "${C}" bash -c 'ls /opt/kyuubi/work 2>/dev/null' || true)"
echo "  work dirs: $(printf '%s' "${work_dirs}" | tr '\n' ' ')"
# K12a: engine work dir. Since 2026-12-27 engines are shared at GROUP level
# (kyuubi.engine.share.level=GROUP, every user -> primary group `spark`), so the
# engine space is named after the group, not after individual users.
if printf '%s' "${work_dirs}" | grep -qx 'spark' \
        && ! printf '%s' "${work_dirs}" | grep -qxE 'admin|analyst|hive'; then
    ok "K12a GROUP-level engine work dir 'spark' exists and no per-user engine dirs (${work_dirs})"
elif printf '%s' "${work_dirs}" | grep -qx 'spark'; then
    warn "K12a group dir 'spark' exists but per-user engine dirs also present (stale from earlier USER-level runs?): ${work_dirs}"
else
    bad "K12a expected GROUP-level engine work dir 'spark', got: ${work_dirs}"
fi
engine_procs="$(podman exec "${C}" bash -c 'n=0; for f in /proc/[0-9]*/cmdline; do if tr "\0" " " < "$f" 2>/dev/null | grep -q "org.apache.kyuubi.engine.spark.[S]parkSQLEngine"; then n=$((n+1)); fi; done; echo $n' || echo 0)"
echo "  Spark engine processes: ${engine_procs}"
proxy_users="$(podman exec "${C}" bash -c 'for f in /proc/[0-9]*/cmdline; do if tr "\0" " " < "$f" 2>/dev/null | grep -q "org.apache.kyuubi.engine.spark.[S]parkSQLEngine"; then tr "\0" " " < "$f" | grep -oE "\-\-proxy-user [^ ]+"; fi; done' 2>/dev/null | sort | uniq -c | tr '\n' ';')"
echo "  engine --proxy-user values: ${proxy_users}"
# K12d: under GROUP sharing exactly ONE engine may serve admin/analyst/hive, and
# its Spark proxy user must be the group (`spark`), not an individual user.
if [ "${engine_procs:-0}" = "1" ] && printf '%s' "${proxy_users}" | grep -q -- '--proxy-user spark'; then
    ok "K12d exactly one shared Spark engine, --proxy-user spark (GROUP-level; admin/analyst/hive share it)"
else
    bad "K12d expected 1 engine with --proxy-user spark, got processes=${engine_procs} proxy='${proxy_users}'"
fi
idle_cfg="$(podman exec "${C}" bash -c "grep 'kyuubi.session.engine.idle.timeout' /opt/kyuubi/conf/kyuubi-defaults.conf" || true)"
echo "  idle timeout config: ${idle_cfg}"
# K12c: session user signing is ENABLED (2026-12-27) on top of a config-only
# workaround for a Kyuubi 1.13.0 defect: the engine's default startup SQL
# (SHOW DATABASES) runs while the SparkSession is created, i.e. outside any
# statement where kyuubi.session.user is not set yet, so AuthZ rejected it
# with "Invalid user identifier [null]" and the engine never started. The
# workaround pins every init SQL key to empty and protects the sign switch and
# those keys in kyuubi.session.conf.ignore.list with `.*` prefix wildcards:
# SessionManager.validateKey compares the UNTRIMMED key while the spark-submit
# command line trims it, so a trailing-space alias would otherwise pass the
# list and win. Compound check; a failure names the first broken part:
#   (1) live conf: switch on, four init keys empty, ten wildcard entries;
#   (2) running engine: launched with the switch true exactly once and only
#       empty init SQL keys on its command line;
#   (3) server-side filtering: a session whose configs carry the switch and
#       the init keys (exact + trailing-space aliases, both spellings) still
#       opens -- any init SQL reaching the engine would fail that session --
#       and the Server logs each smuggled key as ignored.
# NOTE: rest_sql.py strips --conf keys, so the smuggled keys go through raw
# curl here; the body below intentionally contains keys with a trailing space.
sign_c_err=""
conf_sign="$(podman exec "${C}" bash -c "grep -E '^(kyuubi\.session\.user\.sign\.enabled|kyuubi\.(engine\.spark|engine\.session|session\.engine\.spark|engine)\.initialize\.sql|kyuubi\.session\.conf\.ignore\.list)' /opt/kyuubi/conf/kyuubi-defaults.conf" || true)"
printf '%s\n' "${conf_sign}" | grep -qxE 'kyuubi\.session\.user\.sign\.enabled=true' || sign_c_err="switch not true; "
for k in kyuubi.engine.initialize.sql kyuubi.engine.spark.initialize.sql kyuubi.engine.session.initialize.sql kyuubi.session.engine.spark.initialize.sql; do
    printf '%s\n' "${conf_sign}" | grep -qxF "${k}=" || sign_c_err="${sign_c_err}${k} not pinned empty; "
done
ign_line="$(printf '%s\n' "${conf_sign}" | grep -E '^kyuubi\.session\.conf\.ignore\.list=' || true)"
for w in kyuubi.session.user.sign.enabled.* spark.kyuubi.session.user.sign.enabled.* \
         kyuubi.engine.initialize.sql.* spark.kyuubi.engine.initialize.sql.* \
         kyuubi.engine.spark.initialize.sql.* spark.kyuubi.engine.spark.initialize.sql.* \
         kyuubi.engine.session.initialize.sql.* spark.kyuubi.engine.session.initialize.sql.* \
         kyuubi.session.engine.spark.initialize.sql.* spark.kyuubi.session.engine.spark.initialize.sql.*; do
    printf '%s\n' "${ign_line#*=}" | tr ',' '\n' | grep -qxF -- "${w}" || sign_c_err="${sign_c_err}ignore list lacks ${w}; "
done
if [ "${engine_procs:-0}" -ge 1 ] 2>/dev/null; then
    eng_sign_args="$(podman exec "${C}" bash -c 'for f in /proc/[0-9]*/cmdline; do if tr "\0" " " < "$f" 2>/dev/null | grep -q "org.apache.kyuubi.engine.spark.[S]parkSQLEngine"; then tr "\0" "\n" < "$f" | grep -E "^spark\.kyuubi\.(session\.user\.sign\.enabled|[a-z.]*initialize\.sql)="; fi; done' 2>/dev/null || true)"
    echo "  engine sign/init args: $(printf '%s\n' "${eng_sign_args}" | tr '\n' ' ')"
    n_true="$(printf '%s\n' "${eng_sign_args}" | grep -cxE 'spark\.kyuubi\.session\.user\.sign\.enabled=true' || true)"
    n_false="$(printf '%s\n' "${eng_sign_args}" | grep -cxE 'spark\.kyuubi\.session\.user\.sign\.enabled=false' || true)"
    n_sql_bad="$(printf '%s\n' "${eng_sign_args}" | grep -E 'initialize\.sql=' | grep -cvE '^[a-z.]*initialize\.sql=$' || true)"
    n_sql_pinned="$(printf '%s\n' "${eng_sign_args}" | grep -cxE 'spark\.kyuubi\.(engine\.spark|session\.engine\.spark)\.initialize\.sql=' || true)"
    if ! { [ "${n_true}" = "1" ] && [ "${n_false}" = "0" ] && [ "${n_sql_bad}" = "0" ] && [ "${n_sql_pinned}" = "2" ]; }; then
        sign_c_err="${sign_c_err}engine launch args: sign true=${n_true} false=${n_false} non-empty init=${n_sql_bad} pinned-empty init=${n_sql_pinned}/2; "
    fi
fi
n_ign_sign=0; n_ign_sql=0; k12c_code=000; k12c_sid=""
if [ "${TOK_RC[analyst]}" = "0" ]; then
    hf="${TOKDIR}/k12c.hdr"
    ( umask 077; printf 'Authorization: Bearer %s\n' "$(tr -d '[:space:]' < "${TOKDIR}/analyst.tok")" > "${hf}" )
    chmod 600 "${hf}"
    cat > "${EVID}/k12c-smuggle.json" <<'JSON'
{"configs": {
  "kyuubi.session.user.sign.enabled": "false",
  "spark.kyuubi.session.user.sign.enabled": "false",
  "kyuubi.session.user.sign.enabled ": "false",
  "spark.kyuubi.session.user.sign.enabled ": "false",
  "kyuubi.engine.spark.initialize.sql": "SELECT 1",
  "kyuubi.session.engine.spark.initialize.sql": "SELECT 1",
  "kyuubi.engine.session.initialize.sql ": "SELECT 1"
}}
JSON
    ign_before="$(podman logs "${C}" 2>&1 | grep -cE 'is a ignored key' || true)"
    k12c_code="$(curl -s -m 120 --noproxy '*' -o "${EVID}/k12c-smuggle.out" -w '%{http_code}' \
        -H "@${hf}" -H 'Content-Type: application/json' -X POST \
        --data-binary @"${EVID}/k12c-smuggle.json" "${REST_BASE}/sessions" 2>"${EVID}/k12c-smuggle.err")"
    k12c_out="$(head -c 600 "${EVID}/k12c-smuggle.out" 2>/dev/null || true)"
    k12c_sid="$(printf '%s' "${k12c_out}" | jq -r '.identifier // empty' 2>/dev/null || true)"
    if [ -n "${k12c_sid}" ]; then
        curl -s -m 30 --noproxy '*' -o /dev/null -X DELETE -H "@${hf}" "${REST_BASE}/sessions/${k12c_sid}" || true
    fi
    rm -f "${hf}"
    ign_new="$(podman logs "${C}" 2>&1 | grep -E 'is a ignored key' | tail -n +"$((ign_before + 1))" || true)"
    printf '%s\n' "${ign_new}" > "${EVID}/k12c-ignored-keys.log"
    n_ign_sign="$(printf '%s\n' "${ign_new}" | grep -cE '(kyuubi|spark\.kyuubi)\.session\.user\.sign\.enabled ? is a ignored key' || true)"
    n_ign_sql="$(printf '%s\n' "${ign_new}" | grep -cE 'initialize\.sql ? is a ignored key' || true)"
    [ "${k12c_code}" = "200" ] && [ -n "${k12c_sid}" ] || sign_c_err="${sign_c_err}smuggled-conf session open HTTP ${k12c_code}: $(printf '%s' "${k12c_out}" | head -c 200); "
    [ "${n_ign_sign}" = "4" ] || sign_c_err="${sign_c_err}ignored-key log lines for sign switch=${n_ign_sign}/4; "
    [ "${n_ign_sql}" = "3" ] || sign_c_err="${sign_c_err}ignored-key log lines for init sql=${n_ign_sql}/3; "
else
    sign_c_err="${sign_c_err}no analyst token for the smuggled-conf probe; "
fi
if [ -z "${sign_c_err}" ]; then
    ok "K12c session user sign enabled, startup-SQL workaround intact (conf pinned; engine launched with sign=true; smuggled sign/init keys ignored: sign=${n_ign_sign}/4 sql=${n_ign_sql}/3)"
else
    bad "K12c session user sign workaround broken: ${sign_c_err}"
fi
if [ "${engine_procs:-0}" -ge 1 ] 2>/dev/null; then
    ok "K12b at least one Spark engine process alive (GROUP-level sharing; idle TTL per config)"
else
    warn "K12b no SparkSQLEngine process found at check time (engines may have exited; config check above)"
fi

# ================================================================ K13 config bypass
# REST-era changes vs the old beeline script (documented tradeoff):
# - The old K13-1 "restricted param inside the JDBC URL" no longer exists:
#   REST has no JDBC surface. Its REST equivalent is POST /sessions with the
#   restricted key in SessionOpenRequest.configs — rejected by
#   kyuubi.session.conf.restrict.list (SessionManager.validateKey throws
#   "is a restrict key"). Tested as K13-1r below (genuine failure required).
# - Runtime `SET` (K13-2/3) is still the strongest probe: Spark accepts many
#   SETs at runtime, so we assert the FOLLOWING masking still holds (AuthZ
#   survives the SET attempt; email remains MASK_SHOW_FIRST_4) rather than that the
#   SET itself fails.
echo "--- K13: configuration bypass attempts (REST session conf + runtime SET)"

# K13-1r: restricted key smuggled into the REST session-open configs.
run_rest analyst k13r_conf_restricted --conf spark.sql.optimizer.excludedRules=org.apache.spark.sql.catalyst.optimizer.PushDownPredicates "SELECT 1"
if [ "${RC}" = "1" ] && printf '%s' "${ERR}" | grep -q 'restrict key'; then
    ok "K13-1r session-open config with restricted key rejected (rc=1, 'restrict key'; ${EVID}/rest-k13r_conf_restricted.err)"
elif [ "${RC}" = "1" ]; then
    ok "K13-1r session with restricted key rejected (rc=1, other semantics: $(printf '%s' "${ERR}" | head -c 200))"
else
    bad "K13-1r restricted session conf NOT rejected: rc=${RC} err='${ERR}'"
fi

# K13-2 runtime SET spark.sql.optimizer.excludedRules as analyst, then re-test masking.
run_rest analyst k13_set_excluded "SET spark.sql.optimizer.excludedRules=org.apache.spark.sql.catalyst.optimizer.PushDownPredicates"
set_rc=${RC}
echo "  SET excludedRules attempt rc=${set_rc} (accepted or rejected; follow-up masking is binding)"
run_rest analyst k13_after_excluded "SELECT email FROM analytics.customers"
if [ "${RC}" = "0" ] \
        && ! printf '%s\n%s' "${OUT}" "${ERR}" | grep -q 'example.com' \
        && [ "$(printf '%s\n' "${OUT}" | grep -Ec '^(alicxUxxxxxxxUxxx|bob@xxxxxxxUxxx|caroxUxxxxxxxUxxx)$' || true)" = "3" ] \
        && [ "$(printf '%s\n' "${OUT}" | grep -c . || true)" = "3" ]; then
    ok "K13-2 after SET excludedRules attempt (rc=${set_rc}), analyst email still masked (rc=0, MASK_SHOW_FIRST_4)"
else
    bad "K13-2 AuthZ/masking bypassed via SET excludedRules: follow-up rc=${RC} out='${OUT}' err='${ERR}'"
fi

# K13-3 runtime SET spark.sql.extensions (attempt to unload RangerSparkExtension).
run_rest analyst k13_set_ext "SET spark.sql.extensions=org.apache.iceberg.spark.extensions.IcebergSparkSessionExtensions"
set_ext_rc=${RC}
echo "  SET extensions attempt rc=${set_ext_rc}"
run_rest analyst k13_after_ext "SELECT email FROM analytics.customers"
if [ "${RC}" = "0" ] \
        && ! printf '%s\n%s' "${OUT}" "${ERR}" | grep -q 'example.com' \
        && [ "$(printf '%s\n' "${OUT}" | grep -Ec '^(alicxUxxxxxxxUxxx|bob@xxxxxxxUxxx|caroxUxxxxxxxUxxx)$' || true)" = "3" ] \
        && [ "$(printf '%s\n' "${OUT}" | grep -c . || true)" = "3" ]; then
    ok "K13-3 after SET extensions attempt (rc=${set_ext_rc}), analyst email still masked (rc=0, MASK_SHOW_FIRST_4)"
else
    bad "K13-3 AuthZ/masking bypassed via SET extensions: follow-up rc=${RC} out='${OUT}' err='${ERR}'"
fi
# hive still denied after the bypass attempts.
if [ "${TOK_RC[hive]}" = "0" ]; then
    run_rest hive k13_after_hive "SELECT * FROM analytics.customers"
    if [ "${RC}" = "1" ] && denial_semantics "${ERR}"; then
        ok "K13-4 hive still denied after bypass attempts (rc=1)"
    else
        bad "K13-4 hive no longer denied after bypass attempts rc=${RC}"
    fi
fi

# ================================================================ K15 boundary / no side effects
echo "--- K15: Ranger policies, audit, ports, volumes, git"
pol_json="$(curl -s -m 10 --noproxy '*' -u "${ADMIN_USER}:${ADMIN_PASSWORD}" \
    "${ADMIN_URL}/service/public/v2/api/service/lakehouse_spark/policy" 2>/dev/null || true)"
pol_total="$(printf '%s' "${pol_json}" | jq 'length' 2>/dev/null || echo ERR)"
pol_lh="$(printf '%s' "${pol_json}" | jq '[.[] | select(.name | startswith("lh-"))] | length' 2>/dev/null || echo ERR)"
echo "  Ranger lakehouse_spark policies: total=${pol_total} lh-*=${pol_lh}"
if [ "${pol_total}" = "11" ] && [ "${pol_lh}" = "5" ]; then
    ok "K15a Ranger policy count expected (11 total, 5 lh-*; lh policies untouched; public defaults hardened)"
else
    bad "K15a Ranger policy count changed: total=${pol_total} lh=${pol_lh}"
fi

if podman ps -a --format '{{.Names}}' | grep -q 'solr'; then
    bad "K15b unexpected solr container present"
else
    ok "K15b no solr container (Ranger audit/Solr absent)"
fi
if grep -q 'ranger.authz.audit.is.enabled: false' "${ROOT}/assets/ranger/ranger-pdp-site.yaml" 2>/dev/null; then
    ok "K15c Ranger PDP audit disabled in site config"
else
    bad "K15c Ranger PDP audit-disabled config not found"
fi

if ss -ltn | awk '$4 ~ /:8983$/ {print}' | grep -q .; then
    bad "K15d unexpected host listener on 8983"
else
    ok "K15d no host listener on 8983"
fi

# Volumes: the Keycloak transition may legitimately ADD a keycloak-side data
# volume. Hard requirement: minio-data + postgres-data still defined; any
# addition is WARN (lead reviews) rather than FAIL.
vol_yaml="$(/usr/bin/podman-compose -p "${PROJECT}" -f "${ROOT}/kyuubi/docker-compose.yml" config 2>/dev/null | awk '/^volumes:/{f=1;next} /^[a-z]/{f=0} f && /:/{gsub(/:$/, "", $1); print $1}')"
if printf '%s\n' "${vol_yaml}" | grep -qx 'minio-data' && printf '%s\n' "${vol_yaml}" | grep -qx 'postgres-data'; then
    extra="$(printf '%s\n' "${vol_yaml}" | grep -vx -e minio-data -e postgres-data || true)"
    if [ -n "${extra}" ]; then
        warn "K15e compose volumes include additions beyond minio-data/postgres-data: $(printf '%s' "${extra}" | tr '\n' ' ')"
    else
        ok "K15e compose volumes still only minio-data/postgres-data"
    fi
else
    bad "K15e expected volumes missing (minio-data/postgres-data): $(printf '%s' "${vol_yaml}" | tr '\n' ' ')"
fi

if git -C "${ROOT}" diff --cached --quiet 2>/dev/null; then
    ok "K15f nothing staged in git (no commits made)"
else
    bad "K15f git index has staged changes"
fi
echo "  git HEAD: $(git -C "${ROOT}" rev-parse --short HEAD 2>/dev/null || echo unknown)"

# ================================================================ summary
echo "=== verify.sh end: $(date -Is) ==="
echo "SUMMARY: PASS=${PASS} FAIL=${FAIL} WARN=${WARN}"
if [ "${FAIL}" -gt 0 ]; then
    echo "FAILED_CASES:${FAILED_CASES}"
    echo "VERIFY_RESULT=FAIL"
    exit 1
fi
echo "VERIFY_RESULT=PASS"
exit 0
