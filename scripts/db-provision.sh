#!/usr/bin/env bash
# scripts/db-provision.sh
#
# Idempotent provisioner for service databases and Postgres users.
# Reads all databases/*.yaml files, diffs against GCP Secret Manager,
# and provisions only what is missing.
#
# Usage: make db-provision
# Required env: PROJECT_ID, ZONE, IAP_TUNNEL_HOST, PG_ADMIN_USER, PG_ADMIN_PASSWORD
#
set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# Config & validation
# ─────────────────────────────────────────────────────────────────────────────
REPO_ROOT="$(git rev-parse --show-toplevel)"
DATABASES_DIR="$REPO_ROOT/databases"
LOCAL_IAP_PORT=15432
IAP_TUNNEL_PID=""

# Load .env.local if it exists
if [[ -f "$REPO_ROOT/.env.local" ]]; then
  set -o allexport
  # shellcheck source=/dev/null
  source "$REPO_ROOT/.env.local"
  set +o allexport
fi

# Validate required variables
for VAR in PROJECT_ID ZONE IAP_TUNNEL_HOST PG_ADMIN_USER PG_ADMIN_PASSWORD; do
  if [[ -z "${!VAR:-}" ]]; then
    echo "Error: required environment variable '$VAR' is not set." >&2
    echo "  Add it to .env.local or export it before running." >&2
    exit 1
  fi
done

# psql uses the PGPASSWORD environment variable automatically for authentication
export PGPASSWORD="$PG_ADMIN_PASSWORD"

# Check required tools
for TOOL in gcloud psql openssl python3; do
  if ! command -v "$TOOL" &>/dev/null; then
    echo "Error: '$TOOL' is not installed or not in PATH." >&2
    exit 1
  fi
done

# Check databases/ directory
if [[ ! -d "$DATABASES_DIR" ]]; then
  echo "Error: databases/ directory not found at $DATABASES_DIR" >&2
  echo "  Run 'make db-new' first to create a service inventory." >&2
  exit 1
fi

YAML_FILES=("$DATABASES_DIR"/*.yaml)
if [[ "${#YAML_FILES[@]}" -eq 0 ]] || [[ ! -f "${YAML_FILES[0]}" ]]; then
  echo "No YAML files found in databases/. Nothing to provision." >&2
  exit 0
fi

# ─────────────────────────────────────────────────────────────────────────────
# Helpers
# ─────────────────────────────────────────────────────────────────────────────

log_info()    { echo "  [INFO]  $*"; }
log_ok()      { echo "  ✔ $*"; }
log_skip()    { echo "  ↷ [SKIP] $*"; }
log_section() { echo ""; echo "── $* ──────────────────────────────────────────"; }

cleanup() {
  if [[ -n "$IAP_TUNNEL_PID" ]]; then
    log_info "Closing IAP tunnel (PID $IAP_TUNNEL_PID)..."
    kill "$IAP_TUNNEL_PID" 2>/dev/null || true
  fi
}
trap cleanup EXIT INT TERM

# Read a scalar value from a simple YAML file using python3 (no yq required)
yaml_get() {
  local FILE="$1" KEY="$2"
  python3 "$REPO_ROOT/scripts/yaml_get.py" "$FILE" "$KEY"
}

# Read roles block from YAML (returns "name:grants" pairs, one per line)
yaml_get_roles() {
  local FILE="$1"
  python3 "$REPO_ROOT/scripts/yaml_get_roles.py" "$FILE"
}

secret_exists() {
  local SECRET_NAME="$1"
  gcloud secrets describe "$SECRET_NAME" \
    --project="$PROJECT_ID" \
    --format="value(name)" \
    2>/dev/null | grep -q "." && return 0 || return 1
}

db_exists() {
  local DB="$1"
  psql -h localhost -p "$LOCAL_IAP_PORT" -U "$PG_ADMIN_USER" \
    -tAc "SELECT 1 FROM pg_database WHERE datname='${DB}';" 2>/dev/null | grep -q "1"
}

# ─────────────────────────────────────────────────────────────────────────────
# Step 1: Open IAP Tunnel
# ─────────────────────────────────────────────────────────────────────────────
log_section "Opening IAP Tunnel"
log_info "Forwarding localhost:${LOCAL_IAP_PORT} → ${IAP_TUNNEL_HOST}:5432 via IAP..."

gcloud compute ssh "$IAP_TUNNEL_HOST" \
  --tunnel-through-iap \
  --zone="$ZONE" \
  --project="$PROJECT_ID" \
  -- -L "${LOCAL_IAP_PORT}:localhost:5432" -N -f -o ExitOnForwardFailure=yes \
  -o StrictHostKeyChecking=no \
  2>/dev/null &
IAP_TUNNEL_PID=$!

# Wait for tunnel to become ready
for i in {1..10}; do
  if psql -h localhost -p "$LOCAL_IAP_PORT" -U "$PG_ADMIN_USER" \
      -c "SELECT 1;" &>/dev/null; then
    break
  fi
  if [[ $i -eq 10 ]]; then
    echo "Error: IAP tunnel did not become ready after 10 seconds." >&2
    exit 1
  fi
  sleep 1
done
log_ok "IAP tunnel is ready (localhost:${LOCAL_IAP_PORT})"

# ─────────────────────────────────────────────────────────────────────────────
# Step 2: Process each databases/*.yaml
# ─────────────────────────────────────────────────────────────────────────────
TOTAL_PROVISIONED=0
TOTAL_SKIPPED=0

for YAML_FILE in "$DATABASES_DIR"/*.yaml; do
  SERVICE=$(yaml_get "$YAML_FILE" "service")
  DATABASE=$(yaml_get "$YAML_FILE" "database")

  log_section "Service: $SERVICE  (database: $DATABASE)"

  # ── Create database if it doesn't exist ────────────────────────────────────
  if db_exists "$DATABASE"; then
    log_skip "Database '$DATABASE' already exists"
  else
    log_info "Creating database '$DATABASE'..."
    psql -h localhost -p "$LOCAL_IAP_PORT" -U "$PG_ADMIN_USER" \
      -c "CREATE DATABASE ${DATABASE};" 2>/dev/null

    # Revoke default PUBLIC access — explicit GRANT required per role
    psql -h localhost -p "$LOCAL_IAP_PORT" -U "$PG_ADMIN_USER" \
      -c "REVOKE ALL ON DATABASE ${DATABASE} FROM PUBLIC;"

    log_ok "Created database '$DATABASE' (PUBLIC access revoked)"
  fi

  # ── Provision each role ────────────────────────────────────────────────────
  while IFS=: read -r ROLE GRANTS; do
    [[ -z "$ROLE" ]] && continue

    PG_USER="${DATABASE//-/_}_${ROLE}"   # e.g. core_auth_api
    SECRET_NAME="${SERVICE}-${ROLE}-db-credentials"

    # Idempotency check: secret exists means already provisioned
    if secret_exists "$SECRET_NAME"; then
      log_skip "[${SERVICE}/${ROLE}] Secret '${SECRET_NAME}' already exists → skipping"
      ((TOTAL_SKIPPED++)) || true
      continue
    fi

    log_info "[${SERVICE}/${ROLE}] Provisioning user '${PG_USER}'..."

    # 1. Generate a secure random password (32 bytes of entropy → 44 base64 chars)
    PASSWORD=$(openssl rand -base64 32)

    # 2. Create Postgres user (fails gracefully if already exists — shouldn't happen
    #    since we check the secret first, but defensive coding is good)
    psql -h localhost -p "$LOCAL_IAP_PORT" -U "$PG_ADMIN_USER" \
      -c "CREATE USER ${PG_USER} WITH PASSWORD '${PASSWORD}' NOSUPERUSER NOCREATEDB NOCREATEROLE;" \
      2>/dev/null || {
        echo "  [WARN] User '${PG_USER}' may already exist in Postgres but secret was missing."
        echo "         Updating password to match new secret..."
        psql -h localhost -p "$LOCAL_IAP_PORT" -U "$PG_ADMIN_USER" \
          -c "ALTER USER ${PG_USER} WITH PASSWORD '${PASSWORD}';"
      }

    # 3. Grant the database connection right
    psql -h localhost -p "$LOCAL_IAP_PORT" -U "$PG_ADMIN_USER" \
      -c "GRANT CONNECT ON DATABASE ${DATABASE} TO ${PG_USER};"

    # 4. Switch to the database context and grant table-level privileges
    psql -h localhost -p "$LOCAL_IAP_PORT" -U "$PG_ADMIN_USER" \
      -d "$DATABASE" \
      -c "GRANT ${GRANTS} ON ALL TABLES IN SCHEMA public TO ${PG_USER};"

    # 5. Set default privileges so future tables are also accessible
    psql -h localhost -p "$LOCAL_IAP_PORT" -U "$PG_ADMIN_USER" \
      -d "$DATABASE" \
      -c "ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ${GRANTS} ON TABLES TO ${PG_USER};"

    # 6. Grant schema usage
    psql -h localhost -p "$LOCAL_IAP_PORT" -U "$PG_ADMIN_USER" \
      -d "$DATABASE" \
      -c "GRANT USAGE ON SCHEMA public TO ${PG_USER};"

    # 7. Write credentials to GCP Secret Manager as a JSON payload
    #    Uses --data-file=- to avoid the password ever touching a temp file
    #    Keys are dynamically prefixed to avoid K8s environment variable collisions
    PREFIX=$(echo "${DATABASE}_${ROLE}" | tr '[:lower:]' '[:upper:]')

    printf '{
  "%s_USERNAME": "%s",
  "%s_PASSWORD": "%s",
  "%s_HOST": "postgres-ha.data-layer.svc.cluster.local",
  "%s_PORT": "5432",
  "%s_DBNAME": "%s"
}' "${PREFIX}" "${PG_USER}" "${PREFIX}" "${PASSWORD}" "${PREFIX}" "${PREFIX}" "${PREFIX}" "${DATABASE}" \
      | gcloud secrets create "${SECRET_NAME}" \
          --data-file=- \
          --replication-policy="automatic" \
          --project="$PROJECT_ID"

    log_ok "[${SERVICE}/${ROLE}] → secret: ${SECRET_NAME}"
    ((TOTAL_PROVISIONED++)) || true

  done < <(yaml_get_roles "$YAML_FILE")
done

# ─────────────────────────────────────────────────────────────────────────────
# Summary
# ─────────────────────────────────────────────────────────────────────────────
log_section "Provisioning Complete"
echo "  Provisioned : $TOTAL_PROVISIONED role(s)"
echo "  Skipped     : $TOTAL_SKIPPED role(s) (already provisioned)"
echo ""