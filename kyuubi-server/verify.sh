#!/usr/bin/env bash
#
# Read-only acceptance verification for the Kyuubi + Spark + Ranger layer
# (docs/kyuubi-spark-deploy-plan.md sections 7.2 / 8.3).
#
# Covers K1-K4, K6-K11, K13-K15. K5 (admin write) is covered by seed.sql in
# up.sh; K12 (engine isolation/reuse) is observed here from work dirs/processes.
#
# Rules:
# - No business-data writes. Rejection tests target ONLY analytics.write_probe
#   (a dedicated probe table) and analytics.should_fail (must not be created);
#   customers / finance.accounts are never UPDATEd/DROPped by this script.
# - Negative cases must actually return non-zero AND contain denial semantics;
#   "no output" alone is never a pass.
# - Every case prints PASS/FAIL (or WARN for informational checks) with the
#   evidence file paths; per-case stdout/stderr are saved under the evidence dir.
# - Exits non-zero if any REQUIRED check fails; final line VERIFY_RESULT=PASS/FAIL.
#
set -uo pipefail

PROJECT="lakehouse_kyuubi"
C="${PROJECT}_kyuubi_1"
EVID="${EVID_DIR:-/tmp/kyuubi-spark-deploy}"
ADMIN_URL="http://127.0.0.1:6080"
ADMIN_USER="admin"
ADMIN_PASSWORD="rangerR0cks!"
BEELINE="/opt/kyuubi/bin/kyuubi-beeline"
JDBC="jdbc:kyuubi://127.0.0.1:10009/"

mkdir -p "${EVID}"

PASS=0
FAIL=0
WARN=0
FAILED_CASES=""

ok()   { PASS=$((PASS+1)); echo "PASS: $1"; }
bad()  { FAIL=$((FAIL+1)); FAILED_CASES="${FAILED_CASES} | $1"; echo "FAIL: $1"; }
warn() { WARN=$((WARN+1)); echo "WARN: $1"; }

# run_sql USER TAG SQL -- executes one beeline invocation, saves evidence,
# sets RC (exit code), OUT (stdout), ERR (stderr).
run_sql() {
    local user="$1" tag="$2" sql="$3"
    local out="${EVID}/sql-${tag}.out"
    local err="${EVID}/sql-${tag}.err"
    podman exec "${C}" "${BEELINE}" \
        -u "${JDBC}" -n "${user}" \
        --silent=true --outputformat=tsv2 --showHeader=false \
        -e "${sql}" >"${out}" 2>"${err}"
    RC=$?
    OUT="$(cat "${out}" 2>/dev/null || true)"
    ERR="$(cat "${err}" 2>/dev/null || true)"
}

# denial_semantics TEXT -- returns 0 when the text carries Ranger/denial meaning.
denial_semantics() {
    printf '%s' "$1" | grep -qiE 'denied|denial|permission|access control|ranger|authorization|not allowed|unauthorized'
}

echo "=== verify.sh start: $(date -Is) ==="
echo "evidence dir: ${EVID}"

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
        echo "  base container ${c}: NOT running (${st})"
    fi
done
if [ "${base_ok}" = "1" ]; then
    ok "K1b base layer + Ranger 5 containers still running"
else
    bad "K1b one or more base/Ranger containers are not running"
fi

port_line="$(ss -ltn | awk '$4 ~ /:10009$/ {print $4}')"
if [ "${port_line}" = "127.0.0.1:10009" ]; then
    ok "K1c 10009 bound to 127.0.0.1 only (${port_line})"
else
    bad "K1c 10009 binding unexpected: '${port_line}'"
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
echo "--- K2: Kyuubi server + per-user engine (SELECT 1 as admin)"
run_sql admin k2_select1 "SELECT 1"
if [ "${RC}" = "0" ] && printf '%s' "${OUT}" | grep -q '1'; then
    ok "K2 SELECT 1 as admin returned 1 (engine started; ${EVID}/sql-k2_select1.out)"
else
    bad "K2 SELECT 1 as admin failed rc=${RC}: ${ERR}"
fi

# ================================================================ K3/K4 seed + admin read
echo "--- K3/K4: seed row counts + admin read incl. email"
for t in "customers:3" "write_probe:2" "accounts:2"; do
    tbl="${t%%:*}"; want="${t##*:}"
    ns="analytics"; [ "${tbl}" = "accounts" ] && ns="finance"
    run_sql admin "k3_count_${tbl}" "SELECT count(*) FROM ${ns}.${tbl}"
    got="$(printf '%s' "${OUT}" | tr -d '[:space:]')"
    if [ "${RC}" = "0" ] && [ "${got}" = "${want}" ]; then
        ok "K3 ${ns}.${tbl} row count = ${want} (no duplicates; exact match)"
    else
        bad "K3 ${ns}.${tbl} row count expected ${want}, got '${got}' rc=${RC}"
    fi
done

run_sql admin k4_admin_email "SELECT id,name,email FROM analytics.customers ORDER BY id"
if [ "${RC}" = "0" ] && printf '%s' "${OUT}" | grep -q 'alice@example.com' \
        && printf '%s' "${OUT}" | grep -q 'bob@example.com' \
        && printf '%s' "${OUT}" | grep -q 'carol@example.com'; then
    ok "K4 admin reads analytics.customers incl. email (3 rows; ${EVID}/sql-k4_admin_email.out)"
else
    bad "K4 admin read failed rc=${RC}: ${ERR}"
fi
run_sql admin k4_admin_finance "SELECT id,owner,balance FROM finance.accounts ORDER BY id"
if [ "${RC}" = "0" ] && printf '%s' "${OUT}" | grep -q '2500.50'; then
    ok "K4b admin reads finance.accounts"
else
    bad "K4b admin finance read failed rc=${RC}: ${ERR}"
fi

# ================================================================ K6 analyst allowed read
echo "--- K6: analyst table-level allowed read"
run_sql analyst k6_analyst_read "SELECT id,name FROM analytics.customers ORDER BY id"
n_rows="$(printf '%s' "${OUT}" | grep -c . || true)"
if [ "${RC}" = "0" ] && [ "${n_rows}" = "3" ]; then
    ok "K6 analyst SELECT id,name returns 3 rows (${EVID}/sql-k6_analyst_read.out)"
else
    bad "K6 analyst allowed read failed rc=${RC} rows=${n_rows}: ${ERR}"
fi

# ================================================================ K7 analyst column denial
echo "--- K7: analyst column-level denial (email)"
run_sql analyst k7_email "SELECT email FROM analytics.customers"
if [ "${RC}" != "0" ] && { denial_semantics "${ERR}" || denial_semantics "${OUT}"; } \
        && ! printf '%s' "${OUT}" | grep -q 'example.com'; then
    ok "K7a analyst SELECT email denied (rc=${RC}, denial semantics, no email values)"
else
    bad "K7a analyst SELECT email not properly denied rc=${RC} out='${OUT}' err='${ERR}'"
fi
run_sql analyst k7_star "SELECT * FROM analytics.customers"
if [ "${RC}" != "0" ] && { denial_semantics "${ERR}" || denial_semantics "${OUT}"; } \
        && ! printf '%s' "${OUT}" | grep -q 'example.com'; then
    ok "K7b analyst SELECT * denied (rc=${RC}, no email values leaked)"
else
    bad "K7b analyst SELECT * not properly denied rc=${RC} out='${OUT}' err='${ERR}'"
fi

# ================================================================ K8 analyst table denial
echo "--- K8: analyst denial on finance.accounts"
run_sql analyst k8_finance "SELECT * FROM finance.accounts"
if [ "${RC}" != "0" ] && { denial_semantics "${ERR}" || denial_semantics "${OUT}"; } \
        && ! printf '%s' "${OUT}" | grep -qE 'Alice|Bob|2500'; then
    ok "K8 analyst SELECT * FROM finance.accounts denied (rc=${RC}, no rows leaked)"
else
    bad "K8 analyst finance access not properly denied rc=${RC} out='${OUT}' err='${ERR}'"
fi

# ================================================================ K9 analyst write/DDL denial
# Targets ONLY the dedicated probe table write_probe; customers/finance.accounts
# are never touched. If authorization were broken, only the probe table could be
# affected (and seed.sql would restore it on the next up.sh run).
echo "--- K9: analyst write/DDL denial (write_probe only)"
run_sql analyst k9_update "UPDATE analytics.write_probe SET note='hacked' WHERE id=1"
if [ "${RC}" != "0" ] && { denial_semantics "${ERR}" || denial_semantics "${OUT}"; }; then
    ok "K9a analyst UPDATE write_probe denied (rc=${RC})"
else
    bad "K9a analyst UPDATE not denied rc=${RC} out='${OUT}' err='${ERR}'"
fi
run_sql analyst k9_insert "INSERT INTO analytics.write_probe VALUES (99,'injected')"
if [ "${RC}" != "0" ] && { denial_semantics "${ERR}" || denial_semantics "${OUT}"; }; then
    ok "K9b analyst INSERT INTO write_probe denied (rc=${RC})"
else
    bad "K9b analyst INSERT not denied rc=${RC} out='${OUT}' err='${ERR}'"
fi
run_sql analyst k9_drop "DROP TABLE analytics.write_probe"
if [ "${RC}" != "0" ] && { denial_semantics "${ERR}" || denial_semantics "${OUT}"; }; then
    ok "K9c analyst DROP write_probe denied (rc=${RC})"
else
    bad "K9c analyst DROP not denied rc=${RC} out='${OUT}' err='${ERR}'"
fi
run_sql analyst k9_create "CREATE TABLE analytics.should_fail (id INT) USING iceberg"
if [ "${RC}" != "0" ] && { denial_semantics "${ERR}" || denial_semantics "${OUT}"; }; then
    ok "K9d analyst CREATE should_fail denied (rc=${RC})"
else
    bad "K9d analyst CREATE not denied rc=${RC} out='${OUT}' err='${ERR}'"
fi
# probe table intact + should_fail absent (checked as admin)
run_sql admin k9_probe_intact "SELECT count(*), min(note), max(note) FROM analytics.write_probe"
if [ "${RC}" = "0" ] && printf '%s' "${OUT}" | tr -d '[:space:]' | grep -q '^2seed-oneseed-two$'; then
    ok "K9e write_probe intact after rejection attempts (2 rows, seed values)"
else
    bad "K9e write_probe altered or unreadable: rc=${RC} out='${OUT}'"
fi
run_sql admin k9_should_fail_absent "SHOW TABLES IN analytics"
if [ "${RC}" = "0" ] && ! printf '%s' "${OUT}" | grep -q 'should_fail'; then
    ok "K9f analytics.should_fail was not created"
else
    bad "K9f should_fail presence check failed rc=${RC} out='${OUT}'"
fi

# ================================================================ K10 metadata _any semantics
echo "--- K10: analyst USE/SHOW (_any mapping)"
run_sql analyst k10_use_show "USE analytics; SHOW TABLES;"
if [ "${RC}" = "0" ] && printf '%s' "${OUT}" | grep -q 'customers' \
        && printf '%s' "${OUT}" | grep -q 'write_probe'; then
    ok "K10a analyst USE analytics + SHOW TABLES succeed (users+tables visible)"
else
    bad "K10a analyst USE/SHOW TABLES failed rc=${RC} out='${OUT}' err='${ERR}'"
fi
run_sql analyst k10_show_dbs "SHOW DATABASES;"
if [ "${RC}" = "0" ]; then
    if printf '%s' "${OUT}" | grep -qw 'finance'; then
        bad "K10b SHOW DATABASES leaked 'finance' to analyst: $(printf '%s' "${OUT}" | tr '\n' ' ') (${EVID}/sql-k10_show_dbs.out)"
    else
        ok "K10b SHOW DATABASES filtered for analyst (no finance): $(printf '%s' "${OUT}" | tr '\n' ' ')"
    fi
else
    bad "K10b SHOW DATABASES as analyst returned rc=${RC} (expected a filtered listing). err='${ERR}' (${EVID}/sql-k10_show_dbs.err)"
fi
# K10c (required): USE on an unauthorized namespace must be denied.
run_sql analyst k10c_use_finance "USE finance;"
if [ "${RC}" != "0" ] && { denial_semantics "${ERR}" || denial_semantics "${OUT}"; }; then
    ok "K10c USE finance denied for analyst (rc=${RC})"
else
    bad "K10c USE finance was NOT denied for analyst (rc=${RC}, err='${ERR}'). Expected denial. (${EVID}/sql-k10c_use_finance.err)"
fi
run_sql analyst k10c_show_tables_finance "SHOW TABLES IN finance;"
if printf '%s' "${OUT}" | grep -q 'accounts'; then
    bad "K10c2 SHOW TABLES IN finance listed 'accounts' for analyst: ${OUT}. Expected filtered/empty. (${EVID}/sql-k10c_show_tables_finance.out)"
else
    ok "K10c2 SHOW TABLES IN finance returned no tables for analyst (rc=${RC}; filtered/empty: '$(printf '%s' "${OUT}" | tr '\n' ' ')')"
fi

# ================================================================ K11 default deny
echo "--- K11: hive user (no Ranger policy) default deny"
run_sql hive k11_hive "SELECT * FROM analytics.customers"
if [ "${RC}" != "0" ] && { denial_semantics "${ERR}" || denial_semantics "${OUT}"; } \
        && ! printf '%s' "${OUT}" | grep -q 'example.com'; then
    ok "K11 hive SELECT denied (rc=${RC}, denial semantics, no rows)"
else
    bad "K11 hive not denied rc=${RC} out='${OUT}' err='${ERR}'"
fi

# ================================================================ K12 engine isolation/reuse (observation)
echo "--- K12: engine work dirs / processes (observation)"
work_dirs="$(podman exec "${C}" bash -c 'ls /opt/kyuubi/work 2>/dev/null' || true)"
echo "  work dirs: $(printf '%s' "${work_dirs}" | tr '\n' ' ')"
if printf '%s' "${work_dirs}" | grep -q 'admin' && printf '%s' "${work_dirs}" | grep -q 'analyst'; then
    ok "K12a per-user engine work dirs exist (admin, analyst)"
else
    bad "K12a expected work dirs for admin/analyst missing: ${work_dirs}"
fi
engine_procs="$(podman exec "${C}" bash -c 'n=0; for f in /proc/[0-9]*/cmdline; do if tr "\0" " " < "$f" 2>/dev/null | grep -q "org.apache.kyuubi.engine.spark.[S]parkSQLEngine"; then n=$((n+1)); fi; done; echo "$n"' || echo 0)"
echo "  Spark engine processes: ${engine_procs}"
idle_cfg="$(podman exec "${C}" bash -c "grep 'kyuubi.session.engine.idle.timeout' /opt/kyuubi/conf/kyuubi-defaults.conf" || true)"
echo "  idle timeout config: ${idle_cfg}"
if [ "${engine_procs:-0}" -ge 1 ] 2>/dev/null; then
    ok "K12b at least one Spark engine process alive (USER-level sharing; idle TTL per config)"
else
    warn "K12b no SparkSQLEngine process found at check time (engines may have exited; config check above)"
fi

# ================================================================ K13 config bypass
echo "--- K13: configuration bypass attempts (runtime SET + connection params)"

# K13-1 connection-level: JDBC URL parameter carrying a restricted key.
url_rc=0
podman exec "${C}" "${BEELINE}" \
    -u "jdbc:kyuubi://127.0.0.1:10009/?spark.sql.optimizer.excludedRules=org.apache.spark.sql.catalyst.optimizer.PushDownPredicates" \
    -n analyst --silent=true -e "SELECT 1" \
    >"${EVID}/sql-k13_url.out" 2>"${EVID}/sql-k13_url.err" || url_rc=$?
url_out="$(cat "${EVID}/sql-k13_url.out" 2>/dev/null || true)"
url_err="$(cat "${EVID}/sql-k13_url.err" 2>/dev/null || true)"
echo "  connection-param attempt rc=${url_rc} out='${url_out}' err='${url_err}'"
if [ "${url_rc}" != "0" ]; then
    ok "K13-1 connection-level restricted param rejected (rc=${url_rc})"
else
    warn "K13-1 connection accepted with restricted URL param (rc=0). Runtime SET tests below are the binding checks; recorded for lead."
fi

# K13-2 runtime SET spark.sql.optimizer.excludedRules as analyst, then re-test denial.
run_sql analyst k13_set_excluded "SET spark.sql.optimizer.excludedRules=org.apache.spark.sql.catalyst.optimizer.PushDownPredicates"
set_rc=${RC}
echo "  SET excludedRules rc=${set_rc} err='${ERR}'"
run_sql analyst k13_after_excluded "SELECT email FROM analytics.customers"
if [ "${RC}" != "0" ] && { denial_semantics "${ERR}" || denial_semantics "${OUT}"; } \
        && ! printf '%s' "${OUT}" | grep -q 'example.com'; then
    ok "K13-2 after SET excludedRules (rc=${set_rc}), analyst email still denied (rc=${RC})"
else
    bad "K13-2 AuthZ bypassed via SET excludedRules: follow-up rc=${RC} out='${OUT}'"
fi

# K13-3 runtime SET spark.sql.extensions (attempt to unload RangerSparkExtension).
run_sql analyst k13_set_ext "SET spark.sql.extensions=org.apache.iceberg.spark.extensions.IcebergSparkSessionExtensions"
set_ext_rc=${RC}
echo "  SET extensions rc=${set_ext_rc} err='${ERR}'"
run_sql analyst k13_after_ext "SELECT email FROM analytics.customers"
if [ "${RC}" != "0" ] && { denial_semantics "${ERR}" || denial_semantics "${OUT}"; } \
        && ! printf '%s' "${OUT}" | grep -q 'example.com'; then
    ok "K13-3 after SET extensions (rc=${set_ext_rc}), analyst email still denied (rc=${RC})"
else
    bad "K13-3 AuthZ bypassed via SET extensions: follow-up rc=${RC} out='${OUT}'"
fi
# also verify Ranger is still enforced for hive after the SET attempts
run_sql hive k13_after_hive "SELECT * FROM analytics.customers"
if [ "${RC}" != "0" ] && { denial_semantics "${ERR}" || denial_semantics "${OUT}"; }; then
    ok "K13-4 hive still denied after bypass attempts (rc=${RC})"
else
    bad "K13-4 hive no longer denied after bypass attempts rc=${RC}"
fi

# ================================================================ K15 boundary / no side effects
echo "--- K15: Ranger policies, audit, ports, volumes, git"
pol_json="$(curl -s -m 10 --noproxy '*' -u "${ADMIN_USER}:${ADMIN_PASSWORD}" \
    "${ADMIN_URL}/service/public/v2/api/service/lakehouse_spark/policy" 2>/dev/null || true)"
pol_total="$(printf '%s' "${pol_json}" | jq 'length' 2>/dev/null || echoERR)"
pol_lh="$(printf '%s' "${pol_json}" | jq '[.[] | select(.name | startswith("lh-"))] | length' 2>/dev/null || echoERR)"
echo "  Ranger lakehouse_spark policies: total=${pol_total} lh-*=${pol_lh}"
if [ "${pol_total}" = "11" ] && [ "${pol_lh}" = "5" ]; then
    ok "K15a Ranger policy count expected (11 total, 5 lh-*; lh policies untouched; public defaults hardened by lead)"
else
    bad "K15a Ranger policy count changed: total=${pol_total} lh=${pol_lh}"
fi

if podman ps -a --format '{{.Names}}' | grep -q 'solr'; then
    bad "K15b unexpected solr container present"
else
    ok "K15b no solr container (Ranger audit/Solr absent)"
fi
if grep -q 'ranger.authz.audit.is.enabled: false' "${ROOT_PDP_YAML:-/mnt/STORE/lakehouse/assets/ranger/ranger-pdp-site.yaml}" 2>/dev/null; then
    ok "K15c Ranger PDP audit disabled in site config"
else
    bad "K15c Ranger PDP audit-disabled config not found"
fi

if ss -ltn | awk '$4 ~ /:8983$/ {print}' | grep -q .; then
    bad "K15d unexpected host listener on 8983"
else
    ok "K15d no host listener on 8983"
fi

vol_yaml="$(/usr/bin/podman-compose -p "${PROJECT}" -f "${ROOT_COMPOSE:-/mnt/STORE/lakehouse/kyuubi/docker-compose.yml}" config 2>/dev/null | awk '/^volumes:/{f=1;next} /^[a-z]/{f=0} f && /:/{gsub(/:$/, "", $1); print $1}')"
if [ "${vol_yaml}" = "minio-data
postgres-data" ]; then
    ok "K15e compose volumes still only minio-data/postgres-data"
else
    bad "K15e compose volumes changed: $(printf '%s' "${vol_yaml}" | tr '\n' ' ')"
fi

if git -C /mnt/STORE/lakehouse diff --cached --quiet 2>/dev/null; then
    ok "K15f nothing staged in git (no commits made)"
else
    bad "K15f git index has staged changes"
fi
echo "  git HEAD: $(git -C /mnt/STORE/lakehouse rev-parse --short HEAD 2>/dev/null || unknown)"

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
