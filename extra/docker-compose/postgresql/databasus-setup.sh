#!/usr/bin/env bash
#
# Configures a backup job in Databasus for the fredbet PostgreSQL database
# via the Databasus REST API (see backend/api/openapi.yaml in the Databasus repo).
#
# The backups go to local storage (the /databasus-data volume of the container)
# or to an S3 bucket (AWS or an S3 compatible service such as MinIO).
#
# Idempotent: safe to run again, existing workspace/storage/database are reused
# and the backup config is overwritten with the values below.
#
# Every setting can be given as environment variable. Missing ones are asked for
# interactively; without a terminal the script fails instead of asking.
#
#   STORAGE_TYPE          local | s3
#   S3_BUCKET             bucket name (required for s3)
#   S3_ACCESS_KEY         access key ID (required for s3)
#   S3_SECRET_KEY         secret access key (required for s3)
#   S3_REGION             region, empty to let Databasus look it up
#   S3_ENDPOINT           endpoint of an S3 compatible service, empty for AWS
#   S3_PREFIX             prefix of every stored object, empty for none
#   S3_VIRTUAL_HOSTED     true | false  (bucket as subdomain of the endpoint)
#   S3_SKIP_TLS_VERIFY    true | false
#   S3_STORAGE_CLASS      storage class, empty for the bucket's default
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

is_interactive() { [[ -t 0 ]]; }

# ask VAR "Question" [default] [required|optional|secret]
# Keeps an already set VAR, otherwise asks for it (or uses the default without a terminal).
ask() {
  local var="$1" question="$2" default="${3:-}" mode="${4:-optional}" answer=""
  if [[ -n "${!var:-}" ]]; then
    return
  fi
  if is_interactive; then
    while :; do
      if [[ "$mode" == "secret" ]]; then
        read -r -s -p "${question}: " answer
        echo
      elif [[ -n "$default" ]]; then
        read -r -p "${question} [${default}]: " answer
      else
        read -r -p "${question}: " answer
      fi
      answer="${answer:-$default}"
      [[ -n "$answer" || "$mode" == "optional" ]] && break
      echo "  A value is required." >&2
    done
  else
    answer="$default"
    if [[ -z "$answer" && "$mode" != "optional" ]]; then
      echo "ERROR: ${var} is not set and there is no terminal to ask for it" >&2
      exit 1
    fi
  fi
  printf -v "$var" '%s' "$answer"
}

# ask_bool VAR "Question" default(true|false)
ask_bool() {
  local var="$1"
  ask "$@"
  case "${!var,,}" in
    true | yes | y) printf -v "$var" 'true' ;;
    false | no | n) printf -v "$var" 'false' ;;
    *) echo "ERROR: ${var} must be true or false, got '${!var}'" >&2; exit 1 ;;
  esac
}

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

# --- Storage type --------------------------------------------------------------

if [[ -z "${STORAGE_TYPE:-}" ]] && is_interactive; then
  echo "Where should the backups be stored?"
  echo "  1) local  (Databasus data volume)"
  echo "  2) s3     (AWS S3 or S3 compatible service)"
  read -r -p "Choice [1]: " choice
  case "${choice:-1}" in
    1 | local) STORAGE_TYPE="local" ;;
    2 | s3) STORAGE_TYPE="s3" ;;
    *) echo "ERROR: invalid choice '${choice}'" >&2; exit 1 ;;
  esac
fi
STORAGE_TYPE="${STORAGE_TYPE:-local}"
STORAGE_TYPE="${STORAGE_TYPE,,}"
case "$STORAGE_TYPE" in
  local) STORAGE_NAME="local" ;;
  s3) STORAGE_NAME="s3" ;;
  *) echo "ERROR: STORAGE_TYPE must be 'local' or 's3', got '${STORAGE_TYPE}'" >&2; exit 1 ;;
esac

# --- Sign in --------------------------------------------------------------------

echo "Waiting for Databasus at ${DATABASUS_URL} ..."
for _ in $(seq 1 60); do
  curl -fsS "${API}/system/health" >/dev/null 2>&1 && break
  sleep 2
done
curl -fsS "${API}/system/health" >/dev/null

# Sign up (the first user becomes instance admin) or sign in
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

# --- Workspace ------------------------------------------------------------------

workspace_id=$(api GET "/workspaces?limit=100" | jq -r --arg n "$WORKSPACE_NAME" '.items[] | select(.name == $n) | .id' | head -n1)
if [[ -z "$workspace_id" ]]; then
  workspace_id=$(api POST /workspaces "$(jq -n --arg n "$WORKSPACE_NAME" '{name: $n}')" | jq -r '.id')
  echo "Created workspace ${WORKSPACE_NAME}"
fi

# --- Storage --------------------------------------------------------------------

storage_id=$(api GET "/storages?workspaceId=${workspace_id}&limit=100" | jq -r --arg n "$STORAGE_NAME" '.items[] | select(.name == $n) | .id' | head -n1)
if [[ -n "$storage_id" ]]; then
  echo "Using existing ${STORAGE_TYPE} storage '${STORAGE_NAME}' (change or delete it in the Databasus UI to use other settings)"
else
  if [[ "$STORAGE_TYPE" == "local" ]]; then
    storage_settings='{"type": "LOCAL"}'
  else
    echo "S3 storage settings:"
    ask S3_BUCKET "  Bucket" "" required
    ask S3_ACCESS_KEY "  Access key ID" "" required
    ask S3_SECRET_KEY "  Secret access key" "" secret
    ask S3_ENDPOINT "  Endpoint of an S3 compatible service (empty for AWS)" ""
    ask S3_REGION "  Region (empty to look it up)" ""
    ask S3_PREFIX "  Object prefix (empty for none)" ""
    # AWS uses virtual-hosted style, most self-hosted services (MinIO, ...) path style
    if [[ -n "$S3_ENDPOINT" ]]; then vhost_default=false; else vhost_default=true; fi
    ask_bool S3_VIRTUAL_HOSTED "  Virtual-hosted style addressing (true/false)" "$vhost_default"
    ask_bool S3_SKIP_TLS_VERIFY "  Skip TLS certificate verification (true/false)" "false"
    ask S3_STORAGE_CLASS "  Storage class (empty for the bucket's default)" ""

    # Optional fields are left out when empty
    storage_settings=$(jq -n \
      --arg bucket "$S3_BUCKET" --arg ak "$S3_ACCESS_KEY" --arg sk "$S3_SECRET_KEY" \
      --arg endpoint "$S3_ENDPOINT" --arg region "$S3_REGION" --arg prefix "$S3_PREFIX" \
      --arg class "$S3_STORAGE_CLASS" \
      --argjson vhost "$S3_VIRTUAL_HOSTED" --argjson skiptls "$S3_SKIP_TLS_VERIFY" '
      {type: "S3", s3Bucket: $bucket, s3AccessKey: $ak, s3SecretKey: $sk,
       isVirtualHostedStyle: $vhost, isSkipTlsVerify: $skiptls}
      + (if $endpoint != "" then {s3Endpoint: $endpoint} else {} end)
      + (if $region != "" then {s3Region: $region} else {} end)
      + (if $prefix != "" then {s3Prefix: $prefix} else {} end)
      + (if $class != "" then {s3StorageClass: $class} else {} end)')
  fi

  echo "Testing ${STORAGE_TYPE} storage connection ..."
  test_result=$(api POST /storage-tests "$(jq -n --arg w "$workspace_id" --argjson s "$storage_settings" \
    '{workspaceId: $w, settings: $s}')")
  if [[ "$(jq -r '.isConnected' <<<"$test_result")" != "true" ]]; then
    echo "ERROR: storage test failed: $(jq -r '.error // "unknown error"' <<<"$test_result")" >&2
    exit 1
  fi

  storage_id=$(api POST /storages "$(jq -n --arg w "$workspace_id" --arg n "$STORAGE_NAME" --argjson s "$storage_settings" \
    '{workspaceId: $w, name: $n, settings: $s}')" | jq -r '.id')
  echo "Created ${STORAGE_TYPE} storage '${STORAGE_NAME}'"
fi

# --- Database -------------------------------------------------------------------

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

# --- Backup config --------------------------------------------------------------

# Databasus deletes the existing backups of a database when its config is saved
# with another storage, so switching storages needs a confirmation.
current_storage_id=$(api GET "/backup-configs/${database_id}" | jq -r '.storageId // empty')
if [[ -n "$current_storage_id" && "$current_storage_id" != "$storage_id" ]]; then
  echo "WARNING: ${DATABASE_NAME} currently backs up to another storage." >&2
  echo "         Switching to '${STORAGE_NAME}' DELETES all its existing backups." >&2
  if [[ "${CONFIRM_STORAGE_SWITCH:-}" != "true" ]]; then
    if is_interactive; then
      read -r -p "Switch storage and delete the existing backups? [y/N]: " confirm
      [[ "${confirm,,}" == "y" || "${confirm,,}" == "yes" ]] || { echo "Aborted."; exit 1; }
    else
      echo "ERROR: set CONFIRM_STORAGE_SWITCH=true to switch without a terminal" >&2
      exit 1
    fi
  fi
fi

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
echo "Backup job configured: daily at ${BACKUP_TIME_UTC} UTC, retention ${RETENTION_PERIOD}, ${STORAGE_TYPE} storage '${STORAGE_NAME}'"

# Optional: run one backup right away
if [[ "${RUN_BACKUP_NOW:-false}" == "true" ]]; then
  backup_id=$(api POST /logical-backups "$(jq -n --arg d "$database_id" '{databaseId: $d}')" | jq -r '.id')
  echo "Started backup ${backup_id}"
fi

echo "Done. Open ${DATABASUS_URL} and sign in as ${ADMIN_EMAIL}."
