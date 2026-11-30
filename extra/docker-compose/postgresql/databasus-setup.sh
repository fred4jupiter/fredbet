#!/usr/bin/env bash
#
# Configures a local backup job in Databasus for the fredbet PostgreSQL database
# via the Databasus REST API (see backend/api/openapi.yaml in the Databasus repo).
#
# Idempotent: safe to run again, existing workspace/storage/database are reused
# and the backup config is overwritten with the values below.
#
# Requires: curl, jq. Start the stack first: docker compose up -d
#
set -euo pipefail

DATABASUS_URL="${DATABASUS_URL:-http://localhost:4005}"
API="${DATABASUS_URL}/api/v1"

# Databasus admin account (created on the first run, used to sign in afterwards)
ADMIN_EMAIL="${DATABASUS_ADMIN_EMAIL:-admin@fredbet.local}"
ADMIN_PASSWORD="${DATABASUS_ADMIN_PASSWORD:-Admin4Admin!}"
ADMIN_NAME="${DATABASUS_ADMIN_NAME:-Admin}"

WORKSPACE_NAME="fredbet"
STORAGE_NAME="local"
DATABASE_NAME="fredbetdb"

# Connection as seen from inside the Databasus container (compose service name)
PG_HOST="postgres"
PG_PORT=5432
PG_USER="fred"
PG_PASSWORD="fred"
PG_DATABASE="fredbetdb"

# Daily at 02:00 UTC, keep backups for one week
BACKUP_TIME_UTC="${BACKUP_TIME_UTC:-02:00}"
RETENTION_PERIOD="${RETENTION_PERIOD:-WEEK}"

TOKEN=""

# api METHOD PATH [JSON_BODY] -> prints the response body, fails on HTTP >= 400
api() {
  local method="$1" path="$2" body="${3:-}" out status
  out=$(mktemp)
  local args=(-sS -o "$out" -w '%{http_code}' -X "$method" -H 'Content-Type: application/json')
  [[ -n "$TOKEN" ]] && args+=(-H "Authorization: Bearer ${TOKEN}")
  [[ -n "$body" ]] && args+=(--data "$body")
  status=$(curl "${args[@]}" "${API}${path}")
  if (( status >= 400 )); then
    echo "ERROR: ${method} ${path} -> HTTP ${status}: $(cat "$out")" >&2
    rm -f "$out"
    return 1
  fi
  cat "$out"
  rm -f "$out"
}

echo "Waiting for Databasus at ${DATABASUS_URL} ..."
for _ in $(seq 1 60); do
  curl -fsS "${API}/system/health" >/dev/null 2>&1 && break
  sleep 2
done
curl -fsS "${API}/system/health" >/dev/null

# 1. Sign up (the first user becomes instance admin) or sign in
signup_body=$(jq -n --arg e "$ADMIN_EMAIL" --arg p "$ADMIN_PASSWORD" --arg n "$ADMIN_NAME" \
  '{email: $e, password: $p, name: $n}')
if session=$(api POST /users "$signup_body" 2>/dev/null); then
  echo "Created admin user ${ADMIN_EMAIL}"
else
  session=$(api POST /sessions "$(jq -n --arg e "$ADMIN_EMAIL" --arg p "$ADMIN_PASSWORD" '{email: $e, password: $p}')")
  if [[ "$(jq -r '.outcome' <<<"$session")" != "COMPLETED" ]]; then
    echo "ERROR: sign-in needs a second factor ($(jq -r '.outcome' <<<"$session")), cannot continue" >&2
    exit 1
  fi
  echo "Signed in as ${ADMIN_EMAIL}"
fi
TOKEN=$(jq -r '.token' <<<"$session")

# 2. Workspace
workspace_id=$(api GET "/workspaces?limit=100" | jq -r --arg n "$WORKSPACE_NAME" '.items[] | select(.name == $n) | .id' | head -n1)
if [[ -z "$workspace_id" ]]; then
  workspace_id=$(api POST /workspaces "$(jq -n --arg n "$WORKSPACE_NAME" '{name: $n}')" | jq -r '.id')
  echo "Created workspace ${WORKSPACE_NAME}"
fi

# 3. Local storage (the /databasus-data folder of the container)
storage_id=$(api GET "/storages?workspaceId=${workspace_id}&limit=100" | jq -r --arg n "$STORAGE_NAME" '.items[] | select(.name == $n) | .id' | head -n1)
if [[ -z "$storage_id" ]]; then
  storage_id=$(api POST /storages "$(jq -n --arg w "$workspace_id" --arg n "$STORAGE_NAME" \
    '{workspaceId: $w, name: $n, settings: {type: "LOCAL"}}')" | jq -r '.id')
  echo "Created local storage ${STORAGE_NAME}"
fi

# 4. Database
db_settings=$(jq -n --arg h "$PG_HOST" --argjson port "$PG_PORT" --arg u "$PG_USER" --arg p "$PG_PASSWORD" --arg d "$PG_DATABASE" '{
  type: "POSTGRES_LOGICAL", host: $h, port: $port, username: $u, password: $p, database: $d,
  sslMode: "disable", sshTunnel: {isEnabled: false},
  includeSchemas: [], excludeTables: [], excludeTableData: [],
  cpuCount: 1, isSkipUserMappings: false
}')
database_id=$(api GET "/databases?workspaceId=${workspace_id}&limit=100" | jq -r --arg n "$DATABASE_NAME" '.items[] | select(.name == $n) | .id' | head -n1)
if [[ -z "$database_id" ]]; then
  database_id=$(api POST /databases "$(jq -n --arg w "$workspace_id" --arg n "$DATABASE_NAME" --argjson s "$db_settings" \
    '{workspaceId: $w, name: $n, settings: $s, notifierIds: []}')" | jq -r '.id')
  echo "Created database ${DATABASE_NAME}"
fi

# 5. Backup config: schedule, retention, storage
backup_config=$(jq -n --arg s "$storage_id" --arg t "$BACKUP_TIME_UTC" --arg r "$RETENTION_PERIOD" '{
  isBackupsEnabled: true,
  storageId: $s,
  encryption: "NONE",
  settings: {
    type: "LOGICAL",
    schedule: {type: "DAILY", timeOfDay: $t},
    retention: {policy: "TIME_PERIOD", period: $r, count: 0,
                gfsHours: 0, gfsDays: 0, gfsWeeks: 0, gfsMonths: 0, gfsYears: 0},
    isRetryIfFailed: true,
    maxFailedTriesCount: 3,
    notificationTriggers: []
  }
}')
api PUT "/backup-configs/${database_id}" "$backup_config" >/dev/null
echo "Backup job configured: daily at ${BACKUP_TIME_UTC} UTC, retention ${RETENTION_PERIOD}, local storage"

# 6. Optional: run one backup right away
if [[ "${RUN_BACKUP_NOW:-false}" == "true" ]]; then
  backup_id=$(api POST /logical-backups "$(jq -n --arg d "$database_id" '{databaseId: $d}')" | jq -r '.id')
  echo "Started backup ${backup_id}"
fi

echo "Done. Open ${DATABASUS_URL} and sign in as ${ADMIN_EMAIL}."
