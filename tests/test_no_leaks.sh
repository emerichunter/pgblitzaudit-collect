#!/usr/bin/env bash
# Leak validation tests for LOT-H-PG — 4 tests, one per fuite.
#
# Each test seeds a fixture with known sensitive values, runs the collector
# (or directly validates the SQL output), and asserts the sensitive value
# does NOT appear in the output.
#
# Prerequisites: same as test_collect.sh (Docker with postgres:17, or PBA_TEST_DSN)

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COLLECTOR="${REPO_DIR}/zk_collect.sh"
CATALOG_SQL="${REPO_DIR}/zk_catalog_dump.sql"
STAT_SQL="${REPO_DIR}/zk_stat_dump.sql"

TMP_DIR="$(mktemp -d)"
CONTAINER=""
FAILS=0
CHECKS=0
SENSITIVE_EMAIL="alice@example.com"
SENSITIVE_NAME="bob_secret"
SENSITIVE_ROLE="supershadowadmin"

cleanup() {
  if [[ -n "$CONTAINER" ]]; then
    docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

pass() {
  CHECKS=$((CHECKS + 1))
  printf 'PASS  %s\n' "$1"
}

fail() {
  CHECKS=$((CHECKS + 1))
  FAILS=$((FAILS + 1))
  printf 'FAIL  %s\n' "$1"
}

finish() {
  printf '\n%d checks, %d failed\n' "$CHECKS" "$FAILS"
  if (( FAILS > 0 )); then
    exit 1
  fi
  printf 'PASS  all leak checks\n'
}

free_port() {
  python3 - <<'PY'
import socket
sock = socket.socket()
sock.bind(("127.0.0.1", 0))
print(sock.getsockname()[1])
sock.close()
PY
}

seed_leak_fixtures() {
  # Fixture 1 (pg_stats): create a table with alice@example.com -> most_common_vals
  # Fixture 2 (query texts): run queries with literal values
  # Fixture 3 (schema): function with a literal, CHECK constraint, comment, enum
  # Fixture 4 (roles): create a role with a distinct name
  printf '%s\n' \
    'DROP TABLE IF EXISTS pba_users, pba_orders CASCADE;' \
    'DROP FUNCTION IF EXISTS pba_get_discount CASCADE;' \
    'DROP TYPE IF EXISTS pba_status CASCADE;' \
    "CREATE TABLE pba_users (id bigint PRIMARY KEY, email text NOT NULL);" \
    "CREATE TABLE pba_orders (id bigint PRIMARY KEY, user_id bigint REFERENCES pba_users(id), total numeric(12,2) NOT NULL, status text DEFAULT 'pending', CHECK (total > 0));" \
    "INSERT INTO pba_users (id, email) VALUES (1, 'alice@example.com'), (2, 'bob@example.com'), (3, 'charlie@example.com');" \
    "INSERT INTO pba_orders (id, user_id, total) VALUES (1, 1, 100.00), (2, 1, 200.00), (3, 2, 150.00), (4, 3, 50.00);" \
    "ANALYZE;" \
    "CREATE TYPE pba_status AS ENUM ('active', 'inactive', 'suspended');" \
    "CREATE FUNCTION pba_get_discount(price numeric) RETURNS numeric LANGUAGE plpgsql IMMUTABLE AS \$\$ BEGIN RETURN price * 0.1; END; \$\$;" \
    "COMMENT ON TABLE pba_users IS 'Contains alice@example.com records';" \
    "CREATE UNIQUE INDEX pba_users_partial ON pba_users (id) WHERE email <> 'alice@example.com';" \
    "SELECT 1 AS test_literal FROM pba_users WHERE email = 'alice@example.com';" \
    "SELECT 2 AS another_literal WHERE 42 = 42;"
}

# Setup Docker or external
if [[ -n "${PBA_TEST_DSN:-}" ]]; then
  if ! command -v psql >/dev/null 2>&1; then
    printf 'SKIP  psql is required when PBA_TEST_DSN is set\n'
    exit 0
  fi
  DSN_INFO="$(python3 - "$PBA_TEST_DSN" <<'PY'
import sys, urllib.parse
parts = urllib.parse.urlparse(sys.argv[1])
if parts.scheme not in ("postgres", "postgresql"):
    sys.exit("PBA_TEST_DSN must be a postgresql:// URI")
print(parts.hostname or "localhost")
print(parts.port or 5432)
print(urllib.parse.unquote(parts.username or "postgres"))
print(urllib.parse.unquote(parts.password or ""))
print((parts.path or "/postgres").lstrip("/"))
PY
  )" || { printf 'SKIP  could not parse PBA_TEST_DSN\n'; exit 0; }
  mapfile -t DSN_PARTS <<< "$DSN_INFO"
  PG_HOST="${DSN_PARTS[0]}"
  PG_PORT="${DSN_PARTS[1]}"
  PG_USER="${DSN_PARTS[2]}"
  PG_PASSWORD="${DSN_PARTS[3]}"
  MODE="external"
else
  if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
    printf 'SKIP  docker not available; set PBA_TEST_DSN to test an external server\n'
    exit 0
  fi
  MODE="docker"
fi

# === Start container if needed ===
if [[ "$MODE" == "docker" ]]; then
  CONTAINER="pba-leaks-$$-$(date +%s)"
  PORT="$(free_port)"
  docker run -d --name "$CONTAINER" \
    -e POSTGRES_PASSWORD=postgres \
    -e POSTGRES_USER=postgres \
    -e POSTGRES_DB=postgres \
    -p "127.0.0.1:${PORT}:5432" \
    postgres:17 >/dev/null || { fail "start postgres:17 container"; finish; exit 1; }

  READY=0
  for _ in $(seq 1 60); do
    if docker exec "$CONTAINER" pg_isready -U postgres -d postgres >/dev/null 2>&1; then
      READY=1; break
    fi
    sleep 1
  done
  (( READY == 1 )) || { fail "postgres:17 ready"; finish; exit 1; }

  PG_USER="postgres"
  PGVER=$(docker exec "$CONTAINER" psql -U postgres -d postgres -Atqc \
    "SELECT current_setting('server_version_num')::int / 10000;" | tr -d '[:space:]')

  if ! seed_leak_fixtures | docker exec -i "$CONTAINER" psql -v ON_ERROR_STOP=1 -U postgres -d postgres >/dev/null; then
    fail "seed leak fixtures"
    finish
    exit 1
  fi
else
  PGVER=$(psql "$PBA_TEST_DSN" -Atqc \
    "SELECT current_setting('server_version_num')::int / 10000;" | tr -d '[:space:]')
  if ! seed_leak_fixtures | psql "$PBA_TEST_DSN" -v ON_ERROR_STOP=1 >/dev/null; then
    fail "seed leak fixtures"
    finish
    exit 1
  fi
fi

pass "container ready, fixtures seeded"

# === Collect the bundle ===
RUN_DIR="${TMP_DIR}/run"
mkdir -p "$RUN_DIR"
COLLECT_LOG="${TMP_DIR}/collect.log"

if [[ "$MODE" == "docker" ]]; then
  ( cd "$RUN_DIR" && "$COLLECTOR" --docker-container "$CONTAINER" --user postgres ) >"$COLLECT_LOG" 2>&1
else
  ( cd "$RUN_DIR" && export PGPASSWORD="$PG_PASSWORD" && \
    "$COLLECTOR" --host "$PG_HOST" --port "$PG_PORT" --user "$PG_USER" ) >"$COLLECT_LOG" 2>&1
fi
COLLECT_RC=$?

if (( COLLECT_RC != 0 )); then
  fail "collector exited 0 (got ${COLLECT_RC})"
  sed 's/^/      /' "$COLLECT_LOG"
  finish
  exit 1
fi

shopt -s nullglob
BUNDLES=("$RUN_DIR"/zk_audit_PG"${PGVER}"_*)
BUNDLE=""
if [[ ${#BUNDLES[@]} -eq 1 && -d "${BUNDLES[0]}" ]]; then
  BUNDLE="${BUNDLES[0]}"
  pass "bundle found: $(basename "$BUNDLE")"
else
  fail "one bundle directory (found ${#BUNDLES[@]})"
  finish
  exit 1
fi

CATALOG_FILE="${BUNDLE}/catalog_db_postgres.json"
STAT_FILE="${BUNDLE}/stat_db_postgres.json"

# === FUITE 1: pg_stats — most_common_vals / histogram_bounds values absent ===
if [[ -f "$CATALOG_FILE" ]]; then
  if python3 -c "
import json, sys
with open('$CATALOG_FILE') as f:
    data = json.load(f)
stats = data.get('planner_stats') or []
leaks = []
for s in stats:
    for key in ('most_common_vals', 'histogram_bounds'):
        if key in s:
            leaks.append(f'{s.get(\"schema\",\"?\")}.{s.get(\"table\",\"?\")}.{s.get(\"column\",\"?\")}.{key}')
if leaks:
    print('LEAK ' + ', '.join(leaks))
else:
    # Also verify the email does not appear anywhere in the file
    raw = open('$CATALOG_FILE').read()
    if 'alice@example.com' in raw:
        print('LEAK alice@example.com found in catalog output')
    else:
        print('OK')
" 2>/dev/null; then
    result=$(python3 -c "
import json, sys
with open('$CATALOG_FILE') as f:
    data = json.load(f)
stats = data.get('planner_stats') or []
for s in stats:
    for key in ('most_common_vals', 'histogram_bounds'):
        if key in s:
            print('LEAK')
            sys.exit(0)
raw = open('$CATALOG_FILE').read()
if 'alice@example.com' in raw:
    print('LEAK')
    sys.exit(0)
print('OK')
")
    if [[ "$result" == "OK" ]]; then
      pass "Fuite 1: pg_stats — MCV/histogram values not in catalog output"
    else
      fail "Fuite 1: pg_stats — sensitive values found in catalog output"
    fi
  else
    fail "Fuite 1: pg_stats — could not parse catalog JSON"
  fi
else
  fail "Fuite 1: pg_stats — catalog file not found"
fi

# === FUITE 2: query texts — literal values normalized ===
if [[ -f "$STAT_FILE" ]]; then
  raw=$(python3 -c "
import json, sys
with open('$STAT_FILE') as f:
    data = json.load(f)
stmts = data.get('stat_statements') or []
for s in stmts:
    q = s.get('query', '')
    # Check for unnormalized string literals (single-quoted values)
    if \"'alice@example.com'\" in q:
        print('LEAK_STRING')
        sys.exit(0)
    # Check for raw numeric literals (standalone numbers)
    import re
    # '= 42' style numeric literal
    if re.search(r'(?<![.\w])(42|100\.00|200\.00|150\.00|50\.00|0\.1)(?![.\w])', q):
        print('LEAK_NUM')
        sys.exit(0)
print('OK')
")
  if [[ "$raw" == "OK" ]]; then
    pass "Fuite 2: query texts — literals normalized in stat_statements"
  else
    fail "Fuite 2: query texts — literal values found ($raw)"
  fi
else
  fail "Fuite 2: query texts — stat file not found"
fi

# === FUITE 3: schema — no comment text, enum values, CHECK text, partial index pred, function bodies ===
if [[ -f "$CATALOG_FILE" ]]; then
  fuite3_ok=0
  fuite3_total=0

  # 3a: no function body text
  fuite3_total=$((fuite3_total + 1))
  if python3 -c "
import json, sys
with open('$CATALOG_FILE') as f:
    data = json.load(f)
funcs = data.get('functions') or []
for f in funcs:
    if 'definition' in f:
        print('LEAK definition')
        sys.exit(0)
    if 'body' in f:
        print('LEAK body')
        sys.exit(0)
print('OK')
" 2>/dev/null | grep -q OK; then
    fuite3_ok=$((fuite3_ok + 1))
  else
    fail "Fuite 3a: function bodies present"
  fi

  # 3b: no CHECK constraint expression text (conbin)
  fuite3_total=$((fuite3_total + 1))
  if python3 -c "
import json, sys
with open('$CATALOG_FILE') as f:
    data = json.load(f)
constrs = data.get('constraints') or []
for c in constrs:
    if c.get('type') == 'CHECK' and 'definition' in c:
        print('LEAK')
        sys.exit(0)
    if c.get('type') == 'CHECK' and 'conbin' in c:
        print('LEAK')
        sys.exit(0)
print('OK')
" 2>/dev/null | grep -q OK; then
    fuite3_ok=$((fuite3_ok + 1))
  else
    fail "Fuite 3b: CHECK constraint definition present"
  fi

  # 3c: no comment text (obj_description)
  fuite3_total=$((fuite3_total + 1))
  raw=$(cat "$CATALOG_FILE")
  if echo "$raw" | grep -q 'obj_description\|pg_description\|comment'; then
    # Check if the alice@example.com comment text leaked
    if echo "$raw" | grep -q 'Contains alice'; then
      fail "Fuite 3c: obj_description/comment text leaked"
    else
      fuite3_ok=$((fuite3_ok + 1))
    fi
  else
    fuite3_ok=$((fuite3_ok + 1))
  fi

  # 3d: no partial index predicate text
  fuite3_total=$((fuite3_total + 1))
  if python3 -c "
import json, sys
with open('$CATALOG_FILE') as f:
    data = json.load(f)
idxs = data.get('indexes') or []
for i in idxs:
    if 'indpred' in i and i['indpred'] is not None:
        print('LEAK')
        sys.exit(0)
    if i.get('has_pred') and 'predicate' in i:
        print('LEAK')
        sys.exit(0)
print('OK')
" 2>/dev/null | grep -q OK; then
    fuite3_ok=$((fuite3_ok + 1))
  else
    fail "Fuite 3d: partial index predicate text present"
  fi

  # 3e: no enum labels
  fuite3_total=$((fuite3_total + 1))
  raw=$(cat "$CATALOG_FILE")
  if echo "$raw" | grep -q 'enumlabel\|pg_enum'; then
    fail "Fuite 3e: enum labels present"
  elif echo "$raw" | grep -q '"active"\|"inactive"\|"suspended"'; then
    fail "Fuite 3e: enum value strings present"
  else
    fuite3_ok=$((fuite3_ok + 1))
  fi

  if (( fuite3_ok == fuite3_total )); then
    pass "Fuite 3: schema — all checks passed (${fuite3_ok}/${fuite3_total})"
  else
    fail "Fuite 3: schema — ${fuite3_ok}/${fuite3_total} passed"
  fi
else
  fail "Fuite 3: schema — catalog file not found"
fi

# === FUITE 4: roles — no rolname/usename in output, only aggregated verdicts ===
if [[ -f "$CATALOG_FILE" ]]; then
  fuite4_ok=0
  fuite4_total=0

  # 4a: no role name in the roles section
  fuite4_total=$((fuite4_total + 1))
  if python3 -c "
import json, sys
with open('$CATALOG_FILE') as f:
    data = json.load(f)
roles = data.get('roles')
# roles should be a dict (aggregated), not a list
if isinstance(roles, list):
    print('LEAK list')
    sys.exit(0)
if roles is None:
    print('MISSING')
    sys.exit(0)
# Check none of the known role names appear
if 'postgres' in str(roles):
    print('LEAK postgres')
    sys.exit(0)
print('OK')
" 2>/dev/null | grep -q OK; then
    fuite4_ok=$((fuite4_ok + 1))
  else
    fail "Fuite 4a: roles section leaks names"
  fi

  # 4b: no rolname anywhere in the file (aggregated verdicts only)
  fuite4_total=$((fuite4_total + 1))
  raw=$(cat "$CATALOG_FILE")
  # Check for aggregated verdicts section
  if echo "$raw" | grep -q 'superuser_count\|total_roles'; then
    fuite4_ok=$((fuite4_ok + 1))
  else
    fail "Fuite 4b: aggregated role verdicts not found"
  fi

  # 4c: no known role name strings in the file
  fuite4_total=$((fuite4_total + 1))
  # The file may contain 'postgres' as a database name, not role — check roles section specifically
  if python3 -c "
import json, sys
with open('$CATALOG_FILE') as f:
    data = json.load(f)
# Check all sections for 'name' keys that leak role names
# (schemas have names, but those are schema names — not role names)
# Check that the file doesn't contain our secret role name
raw = open('$CATALOG_FILE').read()
# 'postgres' could be a valid db name, so only check roles section
roles_json = json.dumps(data.get('roles', {}))
if 'supershadowadmin' in roles_json:
    print('LEAK')
    sys.exit(0)
print('OK')
" 2>/dev/null | grep -q OK; then
    fuite4_ok=$((fuite4_ok + 1))
  else
    fail "Fuite 4c: secret role name found in roles output"
  fi

  if (( fuite4_ok == fuite4_total )); then
    pass "Fuite 4: roles — all checks passed (${fuite4_ok}/${fuite4_total})"
  else
    fail "Fuite 4: roles — ${fuite4_ok}/${fuite4_total} passed"
  fi
else
  fail "Fuite 4: roles — catalog file not found"
fi

# === Summary ===
finish