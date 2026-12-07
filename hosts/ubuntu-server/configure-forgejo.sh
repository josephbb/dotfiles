#!/bin/bash
set -euo pipefail
umask 077

test "$(id -u)" = 0
dns=$(tailscale status --json | python3 -c '
import json
import sys

status = json.load(sys.stdin)
if status.get("BackendState") != "Running":
    sys.exit("Sign into Tailscale first.")
print(status["Self"]["DNSName"].rstrip("."))
')
test -n "$dns"

if ! getent passwd git >/dev/null; then
  adduser --system --group --home /home/git --shell /bin/bash --disabled-password --gecos Forgejo git
fi
test "$(getent passwd git | cut -d: -f6)" = /home/git
test "$(id -gn git)" = git
install -d -o git -g git -m 750 /var/lib/forgejo /var/lib/forgejo/data
install -d -o git -g git -m 700 /home/git/.ssh
install -d -o root -g git -m 750 /etc/forgejo

config=/etc/forgejo/app.ini
if [[ ! -e "$config" ]]; then
  cd /var/lib/forgejo
  generate=(runuser -u git -- /usr/local/bin/forgejo generate secret)
  secret=$("${generate[@]}" SECRET_KEY)
  token=$("${generate[@]}" INTERNAL_TOKEN)
  jwt=$("${generate[@]}" JWT_SECRET)
  lfs=$("${generate[@]}" LFS_JWT_SECRET)
  tmp=$(mktemp /etc/forgejo/.app-ini.XXXXXXXX)
  trap 'rm -f -- "$tmp"' EXIT
  cat > "$tmp" <<INI
APP_NAME = Joseph's Forgejo
RUN_USER = git
RUN_MODE = prod
WORK_PATH = /var/lib/forgejo
[server]
DOMAIN = $dns
ROOT_URL = https://$dns/
HTTP_ADDR = 127.0.0.1
HTTP_PORT = 3000
SSH_DOMAIN = $dns
SSH_PORT = 22
START_SSH_SERVER = false
APP_DATA_PATH = /var/lib/forgejo/data
LFS_START_SERVER = true
LFS_JWT_SECRET = $lfs
[database]
DB_TYPE = sqlite3
PATH = /var/lib/forgejo/data/forgejo.db
[repository]
ROOT = /var/lib/forgejo/data/repositories
DEFAULT_PRIVATE = private
FORCE_PRIVATE = true
[service]
DISABLE_REGISTRATION = true
REQUIRE_SIGNIN_VIEW = true
[security]
INSTALL_LOCK = true
SECRET_KEY = $secret
INTERNAL_TOKEN = $token
[oauth2]
JWT_SECRET = $jwt
INI
  chown root:git "$tmp"
  chmod 640 "$tmp"
  mv -T -- "$tmp" "$config"
fi

forgejo=(runuser -u git -- /usr/local/bin/forgejo -w /var/lib/forgejo -c "$config")
"${forgejo[@]}" migrate
admin_count=$(sqlite3 -readonly /var/lib/forgejo/data/forgejo.db \
  "SELECT count(*) FROM user WHERE lower_name='joseph' AND is_admin=1;")
if [[ "$admin_count" = 0 ]]; then
  read -r -p 'Email for the Forgejo administrator: ' email
  "${forgejo[@]}" admin user create --username joseph --email "$email" --admin \
    --random-password --random-password-length 32 --must-change-password
fi
systemctl enable --now forgejo.service
curl --retry 10 --retry-connrefused -fsS http://127.0.0.1:3000/api/healthz
printf '\nForgejo is ready at https://%s/ once Tailscale Serve is enabled.\n' "$dns"
