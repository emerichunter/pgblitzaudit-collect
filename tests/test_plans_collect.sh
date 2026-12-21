#!/usr/bin/env bash
# =============================================================================
#  test_plans_collect.sh  —  LOT-R6 plan/CPU family collection (sans Docker)
#
#  Tests the version-split plan/CPU collection added to zk_stat_dump.sql:
#    - pg_stat_monitor (Percona) — CPU attribution + plan/relations, PG19+ primary
#    - pg_stat_plans   (pganalyze) — plan hash + per-plan cost, PG16-18
#    - PG <= 15        — pg_stat_monitor OR pg_stat_statements, no pg_stat_plans
#
#  Zero-knowledge rule 3: an absent extension is emitted as
#  {"_present":false,"_reason":"..."}, never an empty field.
#
#  Because pg_stat_monitor / pg_stat_plans are Percona / pganalyze extensions not
#  shipped in the stock PostgreSQL image, the "installed" tier is exercised with
#  mock views of the same name (to_regclass finds them via search_path). The
#  version axis (PG19 columns vs PG16 columns) is gated at report time and fully
#  covered by engine/tests/run-plans-tests.sh (bundle pg_version_num is fakeable
#  there, the collector's server_version_num is not).
#
#  Default: local PostgreSQL socket (host /var/run/postgresql, user root).
#  CI:      set PBA_TEST_DSN=postgresql://user:pass@host:port/db to use an
#           already-running server.
#
#  Usage: ./test_plans_collect.sh
# =============================================================================

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DUMP_SQL="${REPO_DIR}/zk_stat_dump.sql"

TMP_DIR="$(mktemp -d /tmp/zk_plans_collect_XXXXXX)"
FAILS=0
CHECKS=0

cleanup() {
  # Drop any mock view left behind, best-effort
  if [[ -n "${PSQL_CMD:-}" ]]; then
    $PSQL_CMD -q -c "DROP VIEW IF EXISTS pg_stat_monitor;" >/dev/null 2>&1 || true
    $PSQL_CMD -q -c "DROP VIEW IF EXISTS pg_stat_plans;" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

pass() { CHECKS=$((CHECKS + 1)); printf 'PASS  %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL  %s\n' "$1"; }

finish() {
  printf '\n%d checks, %d failed\n' "$CHECKS" "$FAILS"
  if (( FAILS > 0 )); then
    exit 1
  fi
  printf 'PASS  all plan/CPU collection checks\n'
}

# ── Build the psql invocation ───────────────────────────────────────────────
if [[ -n "${PBA_TEST_DSN:-}" ]]; then
  if ! command -v psql >/dev/null 2>&1; then
    printf 'FAIL  psql is required when PBA_TEST_DSN is set\n'
    exit 1
  fi
  PSQL_CMD=(psql "$PBA_TEST_DSN")
else
  PG_HOST="${PG_HOST:-/var/run/postgresql}"
  PG_PORT="${PG_PORT:-5432}"
  PG_USER="${PG_USER:-root}"
  PG_DB="${PG_DB:-postgres}"
  PSQL_CMD=(psql -h "$PG_HOST" -p "$PG_PORT" -U "$PG_USER" -d "$PG_DB")
fi

if ! "${PSQL_CMD[@]}" -q -c "SELECT 1" &>/dev/null 2>&1; then
  printf 'SKIP  PostgreSQL pas joignable; set PBA_TEST_DSN to test an external server\n'
  exit 0
fi

run_dump() {
  local out="$1"
  "${PSQL_CMD[@]}" -A -t -q -f "$DUMP_SQL" -o "$out" 2>/dev/null
}

# ── Phase 1: no plan/CPU extension installed → _present:false ───────────────
printf '\n== Tier: aucune extension plan/CPU (PG %s)\n' \
  "$("${PSQL_CMD[@]}" -A -t -q -c "SELECT current_setting('server_version_num')::int/10000;" 2>/dev/null | tr -d '[:space:]')"

run_dump "$TMP_DIR/absent.json"
python3 - "$TMP_DIR/absent.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
mon = d.get("stat_monitor")
pl = d.get("stat_plans")
ok = True
if not (isinstance(mon, dict) and mon.get("_present") is False and mon.get("_reason")):
    print("stat_monitor absent: _present=false + _reason attendus, got", mon); ok = False
if not (isinstance(pl, dict) and pl.get("_present") is False and pl.get("_reason")):
    print("stat_plans absent: _present=false + _reason attendus, got", pl); ok = False
sys.exit(0 if ok else 1)
PY
if [[ $? -eq 0 ]]; then pass "absence: stat_monitor/stat_plans = _present:false + raison"; else fail "absence: _present:false + raison"; fi

# ── Phase 2: mock pg_stat_monitor installed (PG < 19 → no parallel columns) ──
printf '\n== Tier: pg_stat_monitor installe (colonnes PG<19)\n'
"${PSQL_CMD[@]}" -q <<'SQL' 2>/dev/null
DROP VIEW IF EXISTS pg_stat_monitor;
CREATE VIEW pg_stat_monitor AS
  SELECT * FROM (VALUES
    (1::bigint, 'SELECT a'::text, 100::bigint, 50.0::float8, 30.0::float8, 20.0::float8, 'planA'::text, 'Seq Scan'::text, '{public.t1}'::text[], now()::timestamptz, '10.0.0.1'::inet, 'psql'::text, 'topA'::text),
    (2::bigint, 'SELECT b'::text, 40::bigint, 20.0::float8, 8.0::float8, 4.0::float8, 'planB'::text, 'Index Scan'::text, '{public.t2}'::text[], now()::timestamptz, '10.0.0.2'::inet, 'app'::text, 'topB'::text)
  ) AS m(queryid, query, calls, total_exec_time, cpu_user_time, cpu_sys_time, planid, query_plan, relations, bucket_start_time, client_ip, application_name, top_queryid);
SQL
run_dump "$TMP_DIR/monitor.json"
python3 - "$TMP_DIR/monitor.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
mon = d.get("stat_monitor")
ok = True
if not (isinstance(mon, dict) and mon.get("_present") is True):
    print("stat_monitor present attendu, got", mon); ok = False
rows = (mon or {}).get("rows") or []
if len(rows) != 2:
    print("2 rows monitor attendues, got", len(rows)); ok = False
for r in rows:
    if any(k in r for k in ("parallel_workers_to_launch","parallel_workers_launched","generic_plan_calls","custom_plan_calls")):
        print("colonnes PG19+ ne doivent pas etre collectees sur PG<19:", list(r)); ok = False
    if r.get("cpu_user_time") is None or r.get("cpu_sys_time") is None or r.get("planid") is None:
        print("colonnes cpu/planid manquantes:", r); ok = False
sys.exit(0 if ok else 1)
PY
if [[ $? -eq 0 ]]; then pass "monitor installe: _present:true + cpu/planid collectes, sans colonnes PG19+"; else fail "monitor installe: sous-ensemble attendu"; fi

# ── Phase 3: mock pg_stat_plans installed (PG16-18) ─────────────────────────
printf '\n== Tier: pg_stat_plans installe (PG16-18)\n'
"${PSQL_CMD[@]}" -q -c "DROP VIEW IF EXISTS pg_stat_monitor;" 2>/dev/null
"${PSQL_CMD[@]}" -q <<'SQL' 2>/dev/null
DROP VIEW IF EXISTS pg_stat_plans;
CREATE VIEW pg_stat_plans AS
  SELECT * FROM (VALUES
    (1::bigint, 'planA'::text, 60::bigint, 30.0::float8),
    (1::bigint, 'planB'::text, 40::bigint, 90.0::float8)
  ) AS p(queryid, planid, calls, total_exec_time);
SQL
run_dump "$TMP_DIR/plans.json"
python3 - "$TMP_DIR/plans.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
pl = d.get("stat_plans")
mon = d.get("stat_monitor")
ok = True
if not (isinstance(pl, dict) and pl.get("_present") is True):
    print("stat_plans present attendu, got", pl); ok = False
rows = (pl or {}).get("rows") or []
if len(rows) != 2:
    print("2 rows plans attendues, got", len(rows)); ok = False
for r in rows:
    for k in ("planid","queryid","calls","total_exec_time"):
        if r.get(k) is None:
            print("colonne manquante:", k, r); ok = False
if not (isinstance(mon, dict) and mon.get("_present") is False):
    print("stat_monitor absent attendu (monitor mock retire), got", mon); ok = False
sys.exit(0 if ok else 1)
PY
if [[ $? -eq 0 ]]; then pass "plans installe: _present:true + planid/calls/total_exec_time, monitor absent"; else fail "plans installe: sous-ensemble attendu"; fi

finish
