#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

readonly DNS_NAME="${1:-}"
readonly APP_URL="https://${DNS_NAME}:11443"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
readonly SCRIPT_DIR
readonly STACK_DIR="/opt/bookstack"
readonly STATE_DIR="/var/lib/bookstack"
readonly SECRETS_DIR="/etc/bookstack"
readonly COMPOSE_FILE="${STACK_DIR}/compose.yaml"
readonly READY_MARKER="${STATE_DIR}/setup-ready"
readonly ADMIN_FILE="${SECRETS_DIR}/initial-admin-credentials"
readonly ADMIN_PENDING="${SECRETS_DIR}/initial-admin-password.pending"
readonly DB_ENV="${SECRETS_DIR}/mariadb.env"
readonly APP_ENV="${SECRETS_DIR}/bookstack.env"
readonly PROJECT="bookstack"

die() { printf 'BookStack setup: %s\n' "$*" >&2; exit 1; }
info() { printf 'BookStack setup: %s\n' "$*"; }

[[ "$EUID" -eq 0 ]] || die 'run the bookstack action from server-setup.sh as the server administrator'
[[ "$DNS_NAME" =~ ^[a-z0-9-]+\.[a-z0-9.-]+\.ts\.net$ ]] || die 'expected a Tailscale DNS name for this host'
exec 9>/run/bookstack-setup.lock
flock -n 9 || die 'another BookStack setup run is already in progress'

for path in /opt /var/lib /etc; do
  [[ -d "$path" ]] || die "required system directory is missing: $path"
done

if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
  command -v apt-get >/dev/null 2>&1 || die 'Docker Compose is missing and apt-get is unavailable'
  info 'installing Ubuntu Docker Engine, Compose v2, and curl'
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y docker.io docker-compose-v2 curl
fi
command -v curl >/dev/null 2>&1 || die 'curl is required for bounded readiness checks'
docker compose version >/dev/null 2>&1 || die 'Docker Compose v2 is required'
systemctl enable --now docker.service

if ! getent passwd bookstack >/dev/null 2>&1; then
  useradd --system --user-group --home-dir /var/lib/bookstack --no-create-home --shell /usr/sbin/nologin bookstack
fi
bookstack_uid="$(id -u bookstack)"
bookstack_gid="$(id -g bookstack)"

if [[ -e "$STACK_DIR" && ! -d "$STACK_DIR" ]]; then die "$STACK_DIR exists and is not a directory"; fi
if [[ -e "$STATE_DIR" && ! -d "$STATE_DIR" ]]; then die "$STATE_DIR exists and is not a directory"; fi
if [[ -e "$SECRETS_DIR" && ! -d "$SECRETS_DIR" ]]; then die "$SECRETS_DIR exists and is not a directory"; fi
install -d -o root -g root -m 0755 "$STACK_DIR"
install -d -o root -g root -m 0750 "$STATE_DIR"
install -d -o root -g root -m 0700 "$SECRETS_DIR"
for path in "$STATE_DIR/bookstack-config" "$STATE_DIR/mariadb-config"; do
  install -d -o "$bookstack_uid" -g "$bookstack_gid" -m 0750 "$path"
done
printf 'PUID=%s\nPGID=%s\nTZ=America/New_York\n' "$bookstack_uid" "$bookstack_gid" > "$STACK_DIR/.env"
chown root:root "$STACK_DIR/.env"
chmod 0644 "$STACK_DIR/.env"
install -o root -g root -m 0644 "$SCRIPT_DIR/compose.yaml" "$COMPOSE_FILE"

compose() {
  docker compose --project-name "$PROJECT" --project-directory "$STACK_DIR" --file "$COMPOSE_FILE" "$@"
}

if [[ -f "$READY_MARKER" && ( ! -f "$APP_ENV" || ! -f "$DB_ENV" ) ]]; then
  die 'ready marker exists but secret configuration is missing; refusing to recreate credentials'
fi
if [[ -f "$READY_MARKER" && ! -s "$ADMIN_FILE" ]]; then
  die 'ready marker exists but initial administrator setup evidence is missing; inspect the database and credentials before continuing'
fi
if [[ -f "$READY_MARKER" && ( ! -d "$STATE_DIR/mariadb-config/databases" || -z "$(find "$STATE_DIR/mariadb-config/databases" -mindepth 1 -print -quit 2>/dev/null)" ) ]]; then
  die 'ready marker exists but the MariaDB data directory is empty; refusing to recreate the factory-default login'
fi
if [[ -d "$STATE_DIR/mariadb-config" && -n "$(find "$STATE_DIR/mariadb-config" -mindepth 1 -print -quit)" && ! -f "$DB_ENV" ]]; then
  die 'MariaDB data exists without its saved credentials; restore /etc/bookstack/mariadb.env before continuing'
fi
if [[ -d "$STATE_DIR/bookstack-config" && -n "$(find "$STATE_DIR/bookstack-config" -mindepth 1 -print -quit)" && ! -f "$APP_ENV" ]]; then
  die 'BookStack data exists without its saved application key; restore /etc/bookstack/bookstack.env before continuing'
fi

if [[ ! -f "$DB_ENV" ]]; then
  db_password="$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')"
  root_password="$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')"
  tmp="$DB_ENV.tmp.$$"
  {
    printf 'MYSQL_ROOT_PASSWORD=%s\n' "$root_password"
    printf 'MYSQL_DATABASE=bookstack\nMYSQL_USER=bookstack\nMYSQL_PASSWORD=%s\n' "$db_password"
  } > "$tmp"
  chmod 0600 "$tmp"
  chown root:root "$tmp"
  mv -n "$tmp" "$DB_ENV"
  unset db_password root_password
fi

if [[ ! -f "$APP_ENV" ]]; then
  if [[ -d "$STATE_DIR/mariadb-config" && -n "$(find "$STATE_DIR/mariadb-config" -mindepth 1 -print -quit)" ]]; then
    die 'database already exists without BookStack application secrets; refusing to mint a replacement key'
  fi
  # Laravel's AES-256 key format is 32 random bytes encoded as base64.
  app_key=$(python3 -c 'import base64, secrets; print("base64:" + base64.b64encode(secrets.token_bytes(32)).decode("ascii"))')
  tmp="$APP_ENV.tmp.$$"
  {
    printf 'APP_URL=%s\n' "$APP_URL"
    printf 'APP_KEY=%s\n' "$app_key"
    printf 'APP_DEBUG=false\nCACHE_DRIVER=file\nSESSION_DRIVER=file\nSESSION_SECURE_COOKIE=true\nQUEUE_CONNECTION=sync\n'
    printf 'DB_HOST=db\nDB_PORT=3306\nDB_USERNAME=bookstack\nDB_PASSWORD='
    sed -n 's/^MYSQL_PASSWORD=//p' "$DB_ENV"
    printf 'DB_DATABASE=bookstack\n'
  } > "$tmp"
  chmod 0600 "$tmp"
  chown root:root "$tmp"
  mv -n "$tmp" "$APP_ENV"
  unset app_key
else
  app_url="$(sed -n 's/^APP_URL=//p' "$APP_ENV")"
  [[ "$app_url" == "$APP_URL" ]] || die "saved APP_URL differs from ${APP_URL}; update it deliberately before restarting"
fi
chmod 0600 "$DB_ENV" "$APP_ENV"
chown root:root "$DB_ENV" "$APP_ENV"
grep -Eq '^APP_KEY=base64:[A-Za-z0-9+/]{43}=$' "$APP_ENV" || die 'saved APP_KEY is missing or malformed'
grep -Fxq "APP_URL=${APP_URL}" "$APP_ENV" || die 'saved APP_URL is missing or malformed'
grep -Fxq 'APP_DEBUG=false' "$APP_ENV" || die 'BookStack debug mode must remain disabled'
grep -Fxq 'CACHE_DRIVER=file' "$APP_ENV" || die 'BookStack cache driver must use persistent file storage'
grep -Fxq 'SESSION_DRIVER=file' "$APP_ENV" || die 'BookStack session driver must use persistent file storage'
grep -Fxq 'SESSION_SECURE_COOKIE=true' "$APP_ENV" || die 'BookStack secure session cookies must remain enabled'
grep -Fxq 'QUEUE_CONNECTION=sync' "$APP_ENV" || die 'BookStack queue connection is missing or malformed'
grep -Fxq 'DB_HOST=db' "$APP_ENV" || die 'saved DB_HOST is missing or malformed'
grep -Fxq 'DB_DATABASE=bookstack' "$APP_ENV" || die 'saved DB_DATABASE is missing or malformed'
grep -Fxq 'MYSQL_DATABASE=bookstack' "$DB_ENV" || die 'saved MariaDB database is missing or malformed'
grep -Fxq 'MYSQL_USER=bookstack' "$DB_ENV" || die 'saved MariaDB user is missing or malformed'
grep -Eq '^MYSQL_PASSWORD=.+' "$DB_ENV" || die 'saved MariaDB password is missing'
grep -Eq '^MYSQL_ROOT_PASSWORD=.+' "$DB_ENV" || die 'saved MariaDB root password is missing'
[[ "$(sed -n 's/^DB_PASSWORD=//p' "$APP_ENV")" == "$(sed -n 's/^MYSQL_PASSWORD=//p' "$DB_ENV")" ]] ||
  die 'the saved application and database credentials disagree'

# Refuse a port collision unless the current listener is this stack's expected
# BookStack container, bound on loopback. This avoids adopting unrelated apps.
if ss -ltnH 'sport = :8091' 2>/dev/null | grep -q .; then
  ids="$(docker ps -q --filter "label=com.docker.compose.project=${PROJECT}" --filter 'label=com.docker.compose.service=bookstack')"
  [[ -n "$ids" && "$ids" != *$'\n'* ]] || die 'TCP port 8091 is already in use by an unrelated listener'
  label="$(docker inspect --format '{{index .Config.Labels "com.docker.compose.project"}}/{{index .Config.Labels "com.docker.compose.service"}}' "$ids" 2>/dev/null || true)"
  mapping="$(docker port "$ids" 80/tcp 2>/dev/null || true)"
  [[ "$label" == 'bookstack/bookstack' && "$mapping" == '127.0.0.1:8091' ]] || die 'TCP port 8091 is occupied, or an existing BookStack container has an unexpected binding'
fi

info 'starting BookStack and MariaDB with persistent restart policies'
compose up -d

deadline=$((SECONDS + 300))
until curl --noproxy '*' --silent --fail --max-time 3 -H "Host: $DNS_NAME:11443" http://127.0.0.1:8091/status |
    python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except ValueError:
    sys.exit(1)
sys.exit(not (isinstance(data, dict) and all(data.get(k) is True for k in ("database", "cache", "session"))))
'; do
  (( SECONDS < deadline )) || die 'BookStack health check timed out; inspect docker compose logs'
  sleep 5
done

if [[ ! -s "$ADMIN_FILE" ]]; then
  if [[ ! -s "$ADMIN_PENDING" ]]; then
    info 'setting a generated password for the BookStack default administrator'
    if compose exec -T -u abc bookstack php /app/www/artisan bookstack:create-admin --no-interaction --no-ansi --initial --email=admin@admin.com --name=Administrator --generate-password > "$ADMIN_PENDING"; then
      chmod 0600 "$ADMIN_PENDING"
      chown root:root "$ADMIN_PENDING"
    else
      status=$?
      rm -f "$ADMIN_PENDING"
      if [[ "$status" -eq 2 ]]; then
        info 'BookStack reports an administrator already exists; no account was changed'
        tmp="$ADMIN_FILE.tmp.$$"
        printf 'existing-admin-detected\n' > "$tmp"
        chmod 0600 "$tmp"
        chown root:root "$tmp"
        mv -f "$tmp" "$ADMIN_FILE"
      else
        die "initial administrator setup failed with status $status; application data was preserved"
      fi
    fi
  fi
  if [[ -s "$ADMIN_PENDING" ]]; then
    password="$(cat "$ADMIN_PENDING")"
    [[ -n "$password" ]] || die 'BookStack returned an empty administrator password'
    tmp="$ADMIN_FILE.tmp.$$"
    {
      printf 'email=admin@admin.com\n'
      printf 'password=%s\n' "$password"
    } > "$tmp"
    chmod 0600 "$tmp"
    chown root:root "$tmp"
    mv -f "$tmp" "$ADMIN_FILE"
    rm -f "$ADMIN_PENDING"
    unset password
    info "initial administrator credentials are stored in ${ADMIN_FILE} (root-only)"
  fi
fi

tmp="$READY_MARKER.tmp.$$"
{
  printf 'ready\n'
  printf 'app_url=%s\n' "$APP_URL"
  printf 'checked_at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} > "$tmp"
chmod 0640 "$tmp"
chown root:root "$tmp"
mv -f "$tmp" "$READY_MARKER"
info 'database, cache, and session healthy on loopback; administrator setup complete'
