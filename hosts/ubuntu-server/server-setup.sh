#!/bin/bash
set -euo pipefail

host_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
dotfiles=$(cd -- "$host_dir/../.." && pwd -P)
credentials=/etc/restic-joseph
restore_status_dir=/var/lib/server-status/restores
restore_tmp_root=/var/tmp
restore_lock_dir="$HOME/.cache/server-status"
crucial_uuid=04cc0429-f182-4483-982c-ac410a8e7662
linuxstorage_uuid=d1798500-c15e-4005-8919-e6b1b9459a13

die() { printf '%s\n' "$*" >&2; exit 1; }

confirm() {
  local answer
  read -r -p "$1 [y/N] " answer </dev/tty
  [[ "$answer" = y || "$answer" = Y ]]
}

status() {
  grep -E '^(PRETTY_NAME|VERSION_CODENAME)=' /etc/os-release
  lsblk -e7 -o NAME,FSTYPE,LABEL,FSAVAIL,MOUNTPOINTS
  systemctl show joseph-backup.service -p ActiveState -p Result || true
  systemctl list-timers --all joseph-backup.timer --no-pager
  if command -v tailscale >/dev/null; then tailscale serve status; fi
  if command -v ufw >/dev/null; then sudo ufw status verbose; fi
}

backup_idle() {
  local state
  state=$(systemctl show -p ActiveState --value joseph-backup.service 2>/dev/null || true)
  case "$state" in
    active|activating|reloading|deactivating)
      die "Backup is $state. Run 'status' now and wait before changing services." ;;
  esac
}

mount_volume() {
  local uuid=$1 target=$2
  local device entry saved
  if [[ ! -b "/dev/disk/by-uuid/$uuid" ]]; then
    printf 'Volume %s is absent. Skipping %s.\n' "$uuid" "$target"
    return
  fi
  device=$(readlink -e "/dev/disk/by-uuid/$uuid")
  entry=$(findmnt --fstab --evaluate -rn -S "$device" -o TARGET || true)
  if [[ -n "$entry" && "$entry" != "$target" ]]; then
    die "Existing fstab entry for $device points to $entry. Review it before changing $target."
  fi
  if [[ -z "$entry" ]] && findmnt --fstab -rn --mountpoint "$target" >/dev/null; then
    die "An fstab entry already uses $target. Review it before continuing."
  fi

  sudo mkdir -p -- "$target"
  [[ "$(realpath -e -- "$target")" = "$target" ]] || die "Unexpected mount path: $target"
  if ! mountpoint -q "$target"; then
    [[ -z "$(sudo ls -A -- "$target")" ]] || die "$target contains files. Move them before mounting."
    if findmnt -rn -S "$device" >/dev/null; then
      die "$device is already mounted elsewhere. Review findmnt output."
    fi
    sudo mount -t ext4 "UUID=$uuid" "$target"
  fi
  [[ "$(findmnt -rn -M "$target" -o UUID)" = "$uuid" ]] || die "Unexpected volume at $target."
  if [[ -z "$entry" ]]; then
    saved=$(sudo mktemp /etc/fstab.before-server-setup.XXXXXXXX)
    sudo install -m 0600 /etc/fstab "$saved"
    printf '\nUUID=%s %s ext4 defaults,nofail 0 2\n' "$uuid" "$target" | sudo tee -a /etc/fstab >/dev/null
    sudo systemctl daemon-reload
  fi
}

home_profile() {
  local profile=/nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh
  local activation
  # shellcheck source=/dev/null
  if [[ -r "$profile" ]]; then . "$profile"; fi
  if ! command -v nix >/dev/null; then
    (
      local installer
      installer=$(mktemp)
      trap 'rm -f -- "$installer"' EXIT
      curl --proto '=https' --tlsv1.2 -fsSL https://nixos.org/nix/install -o "$installer"
      sh "$installer" --daemon
    )
    # shellcheck source=/dev/null
    . "$profile"
  fi
  mkdir -p "$HOME/.config/nix"
  if ! grep -Fxq 'extra-experimental-features = nix-command flakes' "$HOME/.config/nix/nix.conf" 2>/dev/null; then
    printf '%s\n' 'extra-experimental-features = nix-command flakes' >> "$HOME/.config/nix/nix.conf"
  fi
  activation=$(nix build --no-write-lock-file --no-link --print-out-paths \
    "$dotfiles#homeConfigurations.ubuntu-server.activationPackage")
  HOME_MANAGER_BACKUP_EXT=before-server-setup "$activation/activate"
  if [[ "$(getent passwd joseph | cut -d: -f7)" != /usr/bin/zsh ]]; then
    sudo chsh -s /usr/bin/zsh joseph
  fi
}

tailnet_dns() {
  tailscale status --json | python3 -c '
import json, sys
status = json.load(sys.stdin)
dns = (status.get("Self") or {}).get("DNSName", "").rstrip(".")
if status.get("BackendState") != "Running" or not dns.endswith(".ts.net"):
    sys.exit("Sign into the tailnet and enable MagicDNS.")
print(dns)
'
}

configure_firewall() {
  local rules routes
  local enable=false
  rules=$(sudo env LC_ALL=C ufw status verbose)
  routes=$(ip -4 route show scope link)
  grep -q '^192\.168\.1\.0/24 ' <<< "$routes" || die 'Review the LAN subnet before configuring UFW.'
  if [[ "$rules" = "Status: inactive"* ]]; then
    confirm 'Add LAN and Tailscale SSH rules, then enable UFW? Keep a second SSH session open.' ||
      die 'Firewall setup paused.'
    enable=true
  elif ! grep -Fq 'deny (incoming)' <<< "$rules"; then
    die 'Review the active UFW default incoming policy before publishing the apps.'
  fi
  sudo ufw allow from 192.168.1.0/24 to any port 22 proto tcp
  sudo ufw allow in on tailscale0 to any port 22 proto tcp
  if "$enable"; then
    sudo ufw default deny incoming
    sudo ufw --force enable
  fi
  sudo ufw status verbose
}

private_endpoint_state() {
  tailscale serve status --json | python3 -c '
import json, sys
host_port, target, legacy_target = sys.argv[1:]
status = json.loads(sys.stdin.read() or "{}") or {}
if (status.get("AllowFunnel") or {}).get(host_port):
    sys.exit(f"Funnel is enabled on {host_port}. Review whether it should be public.")
port = host_port.rsplit(":", 1)[1]
listener = (status.get("TCP") or {}).get(port) or {}
if listener and listener.get("HTTPS") is not True:
    sys.exit(f"Another Tailscale listener uses port {port}.")
server = (status.get("Web") or {}).get(host_port) or {}
handler = (server.get("Handlers") or {}).get("/")
current = handler.get("Proxy") if handler else None
if handler and current != target and (not legacy_target or current != legacy_target):
    sys.exit(f"The existing Serve mapping at {host_port}/ uses a different backend.")
print("ready" if current == target else "update")
' "$1:$2" "$3" "${4:-}"
}

publish_private() {
  local dns=$1 port=$2 upstream=$3 endpoint
  endpoint=$(private_endpoint_state "$@")
  if [[ "$endpoint" = update ]]; then
    sudo tailscale serve --bg --https="$port" "$upstream"
  fi
  printf 'Private endpoint: https://%s:%s/\n' "$dns" "$port"
}

configure_nextcloud() {
  local host_port=$1:8443 http_port installed slot=0 domains
  local -a occ=(sudo /snap/bin/nextcloud.occ)
  if ! snap list nextcloud >/dev/null 2>&1; then
    sudo snap install nextcloud
  fi
  http_port=$(sudo snap get nextcloud ports.http 2>/dev/null || true)
  case "$http_port" in
    ''|80) sudo snap set nextcloud ports.http=8080 ;;
    8080) ;;
    *) die "Nextcloud has a custom HTTP port ($http_port). Review before changing it." ;;
  esac

  installed=$("${occ[@]}" status --output=json | python3 -c '
import json, sys
print("yes" if json.load(sys.stdin)["installed"] else "no")
')
  if [[ "$installed" = no ]]; then
    sudo /bin/bash -c '
      set -euo pipefail
      read -r -s -p "New Nextcloud admin password: " password </dev/tty
      printf "\n"
      read -r -s -p "Reenter the password: " repeated </dev/tty
      printf "\n"
      if [[ -z "$password" || "$password" != "$repeated" ]]; then
        echo "The two passwords must match." >&2
        exit 1
      fi
      /snap/bin/nextcloud.manual-install joseph "$password"
    '
  fi

  domains=$("${occ[@]}" config:system:get trusted_domains 2>/dev/null || true)
  if ! grep -Fxq "$host_port" <<< "$domains"; then
    while "${occ[@]}" config:system:get trusted_domains "$slot" >/dev/null 2>&1; do
      slot=$((slot + 1))
    done
    "${occ[@]}" config:system:set trusted_domains "$slot" --value="$host_port"
  fi
  local proxies
  proxies=$("${occ[@]}" config:system:get trusted_proxies 2>/dev/null || true)
  if ! grep -Fxq 127.0.0.1 <<< "$proxies"; then
    slot=0
    while "${occ[@]}" config:system:get trusted_proxies "$slot" >/dev/null 2>&1; do
      slot=$((slot + 1))
    done
    "${occ[@]}" config:system:set trusted_proxies "$slot" --value=127.0.0.1
  fi
  "${occ[@]}" config:system:set overwritehost --value="$host_port"
  "${occ[@]}" config:system:set overwriteprotocol --value=https
  "${occ[@]}" config:system:set overwrite.cli.url --value="https://$host_port"
}

publish_nextcloud() {
  local dns=$1 path headers
  local proxy=http://127.0.0.1:8082
  local -a probe=(curl --noproxy '*' -fsS --retry 5 --retry-connrefused --retry-delay 1
    --max-time 5 -H "Host: $dns:8443")
  sudo loginctl enable-linger joseph
  systemctl --user start nextcloud-proxy.service
  for path in caldav carddav; do
    headers=$("${probe[@]}" -D - -o /dev/null "$proxy/.well-known/$path")
    headers=${headers//$'\r'/}
    grep -Fxiq "Location: https://$dns:8443/remote.php/dav/" <<< "$headers" ||
      die "Unexpected $path redirect from the Nextcloud proxy."
    grep -Fxiq 'Strict-Transport-Security: max-age=15552000' <<< "$headers" ||
      die 'The Nextcloud proxy did not return the HSTS header.'
  done
  "${probe[@]}" "$proxy/status.php" | python3 -c '
import json, sys
if not json.load(sys.stdin).get("installed"):
    sys.exit("The proxy could not reach the installed Nextcloud instance.")
'
  publish_private "$dns" 8443 "$proxy" http://127.0.0.1:8080
}

nextcloud_proxy() {
  local dns
  dns=$(tailnet_dns)
  home_profile
  publish_nextcloud "$dns"
}

configure_cloud_credentials() {
  local mode ping_url
  if sudo test -d "$credentials"; then
    printf '%s\n' "Using the existing restic settings in $credentials."
  else
    read -r -p 'Is this a new B2 restic repository or an existing one? [new/existing] ' mode </dev/tty
    case "$mode" in
      new) sudo /bin/bash "$host_dir/configure-backup.sh" ;;
      existing) sudo /bin/bash "$host_dir/configure-backup.sh" --existing ;;
      *) die 'Enter new or existing when configuring the B2 repository.' ;;
    esac
  fi
  if ! sudo test -s "$credentials/healthchecks-url"; then
    read -r -s -p 'Healthchecks.io ping URL for automated backups: ' ping_url </dev/tty
    printf '\n'
    [[ "$ping_url" =~ ^https://hc-ping\.com/[0-9a-fA-F-]+$ ]] || die 'Use https://hc-ping.com/<uuid>.'
    printf '%s\n' "$ping_url" | sudo install -m 0600 /dev/stdin "$credentials/healthchecks-url"
  fi
}

publish_code_server() {
  sudo loginctl enable-linger joseph
  systemctl --user start code-server.service
  publish_private "$1" 9443 http://127.0.0.1:8081
}

bookstack() {
  local dns state upstream=http://127.0.0.1:8091
  dns=$(tailnet_dns)
  state=$(private_endpoint_state "$dns" 11443 "$upstream")
  sudo -v
  if [[ "$state" == ready ]] && ! sudo test -s /var/lib/bookstack/setup-ready; then
    die 'Port 11443 already publishes the BookStack listener, but installation is incomplete. Review that existing Serve route before initializing BookStack.'
  fi
  backup_idle
  sudo /bin/bash "$host_dir/install-services.sh" --update-backup-script
  sudo /bin/bash "$host_dir/bookstack/setup.sh" "$dns"
  sudo test -s /var/lib/bookstack/setup-ready
  publish_private "$dns" 11443 "$upstream"
  local url="https://$dns:11443"
  local -a probe=(curl --noproxy '*' --silent --show-error --fail --retry 5
    --retry-connrefused --retry-delay 2 --max-time 10)
  "${probe[@]}" "$url/status" | python3 -c '
import json, sys
data = json.load(sys.stdin)
if not isinstance(data, dict) or not all(data.get(name) is True for name in ("database", "cache", "session")):
    sys.exit("BookStack reported an unhealthy database, cache, or session.")
'
  [[ "$("${probe[@]}" --output /dev/null --write-out '%{http_code}' "$url/login")" == 200 ]] ||
    die 'The private BookStack login page did not return HTTP 200.'
  printf 'BookStack is ready at %s/login\n' "$url"
}

server_directory() {
  local dns
  dns=$(tailnet_dns)
  [[ -f "$HOME/github/server-directory/server.py" ]] ||
    die 'Clone your server-directory repository into ~/github/server-directory first.'
  private_endpoint_state "$dns" 14443 http://127.0.0.1:8093 >/dev/null
  mkdir -p "$HOME/.config/systemd/user"
  install -m 0644 "$host_dir/systemd/user/server-directory.service" "$HOME/.config/systemd/user/server-directory.service"
  systemctl --user daemon-reload
  systemctl --user enable --now server-directory.service
  curl --noproxy '*' -fsS --retry 5 --retry-connrefused --retry-delay 1 --max-time 5 -o /dev/null http://127.0.0.1:8093/
  sudo loginctl enable-linger joseph
  publish_private "$dns" 14443 http://127.0.0.1:8093
  curl --noproxy '*' -fsS --max-time 10 -o /dev/null "https://$dns:14443/"
}

smart_home() {
  local dns
  dns=$(tailnet_dns)
  private_endpoint_state "$dns" 12443 http://127.0.0.1:8123 >/dev/null
  private_endpoint_state "$dns" 13443 http://127.0.0.1:8092 >/dev/null
  sudo -v
  backup_idle
  sudo /bin/bash "$host_dir/install-services.sh" --update-backup-script
  sudo /bin/bash "$host_dir/smart-home/setup.sh"
  publish_private "$dns" 12443 http://127.0.0.1:8123
  publish_private "$dns" 13443 http://127.0.0.1:8092
  curl --noproxy '*' -fsS --max-time 10 -o /dev/null "https://$dns:12443/"
  curl --noproxy '*' -fsS --max-time 10 -o /dev/null "https://$dns:13443/"
}

jenkins() (
  local keyring=/etc/apt/keyrings/jenkins-keyring.asc
  local repository=/etc/apt/sources.list.d/jenkins.list
  local dropin=/etc/systemd/system/jenkins.service.d/90-dotfiles-loopback.conf
  local template="$host_dir/systemd/jenkins.service.d/90-dotfiles-loopback.conf"
  local repository_line='deb [signed-by=/etc/apt/keyrings/jenkins-keyring.asc] https://pkg.jenkins.io/debian-stable binary/'
  local stage previous_pid main_pid listeners restart=0

  sudo -v
  previous_pid=$(systemctl show -p MainPID --value jenkins.service 2>/dev/null || true)
  listeners=$(sudo ss -H -ltnp 'sport = :8090')
  if [[ -n "$listeners" ]]; then
    if [[ ! "$previous_pid" =~ ^[1-9][0-9]*$ ]] ||
       ! awk -v pid="$previous_pid" '!index($0, "pid=" pid ",") { exit 1 }' <<< "$listeners"; then
      die 'TCP port 8090 is already in use by another service.'
    fi
  else
    restart=1
  fi

  stage=$(mktemp -d)
  trap 'rm -f -- "$stage/key.asc" "$stage/jenkins.list"; rmdir -- "$stage"' EXIT
  printf '%s\n' "$repository_line" > "$stage/jenkins.list"
  if sudo test -e "$repository" && ! sudo cmp -s "$stage/jenkins.list" "$repository"; then
    die "An existing Jenkins source at $repository differs from the LTS source."
  fi
  curl --proto '=https' -fsSL https://pkg.jenkins.io/debian-stable/jenkins.io-2026.key -o "$stage/key.asc"
  sudo install -d -m 0755 /etc/apt/keyrings
  sudo install -m 0644 "$stage/key.asc" "$keyring"
  sudo install -m 0644 "$stage/jenkins.list" "$repository"
  # The package may start the daemon during installation.
  if ! sudo cmp -s "$template" "$dropin"; then
    sudo install -d -m 0755 /etc/systemd/system/jenkins.service.d
    sudo install -m 0644 "$template" "$dropin"
    restart=1
  fi
  sudo systemctl daemon-reload
  sudo apt-get update
  sudo apt-get install -y fontconfig openjdk-21-jre
  sudo apt-get install -y jenkins
  if (( restart )) && [[ "$previous_pid" =~ ^[1-9][0-9]*$ ]] &&
     [[ "$(systemctl show -p MainPID --value jenkins.service)" = "$previous_pid" ]]; then
    sudo systemctl restart jenkins.service
  fi
  sudo systemctl enable --now jenkins.service

  main_pid=$(systemctl show -p MainPID --value jenkins.service)
  listeners=$(sudo ss -H -ltnp 'sport = :8090')
  if ! awk -v pid="$main_pid" '
      NF { if (!index($0, "pid=" pid ",") || ($4 != "127.0.0.1:8090" && $4 != "[::ffff:127.0.0.1]:8090")) bad=1; found=1 }
      END { exit !(found && !bad) }' <<< "$listeners" ||
     [[ "$(systemctl show -p User --value jenkins.service)" != jenkins ]]; then
    sudo systemctl stop jenkins.service
    die 'Stopped Jenkins because its HTTP listener or service account differed from the configuration.'
  fi

  printf '%s\n' 'Jenkins is listening on 127.0.0.1:8090. See the Ubuntu host README for the SSH tunnel and setup wizard.'
)

workstation() {
  local dns
  dns=$(tailnet_dns)
  sudo /bin/bash "$host_dir/install-workstation-packages.sh"
  home_profile
  publish_code_server "$dns"
}

setup() {
  local dns forgejo_url
  backup_idle
  sudo -v
  sudo /bin/bash "$host_dir/install-services.sh" --replace-managed
  sudo /bin/bash "$host_dir/install-workstation-packages.sh"
  mount_volume "$crucial_uuid" /mnt/crucial
  mount_volume "$linuxstorage_uuid" /mnt/linuxstorage
  home_profile
  if ! systemctl is-active --quiet ssh.socket && ! systemctl is-active --quiet ssh.service; then
    sudo systemctl enable --now ssh.service
  fi
  sudo systemctl enable --now tailscaled.service
  if ! dns=$(tailnet_dns); then
    sudo tailscale up
    dns=$(tailnet_dns)
  fi
  configure_firewall
  sudo /bin/bash "$host_dir/configure-ssh.sh"

  if sudo test -s /etc/forgejo/app.ini; then
    forgejo_url=$(sudo awk '
      /^\[/ { server_section = ($0 == "[server]") }
      server_section && /^[[:space:]]*ROOT_URL[[:space:]]*=/ {
        sub(/^[^=]*=[[:space:]]*/, "")
        sub(/[[:space:]]+$/, "")
        print
      }
    ' /etc/forgejo/app.ini)
    [[ "$forgejo_url" = "https://$dns/" ]] ||
      die "Review Forgejo DOMAIN, SSH_DOMAIN and ROOT_URL in /etc/forgejo/app.ini for https://$dns/."
    sudo systemctl enable --now forgejo.service
  else
    sudo /bin/bash "$host_dir/configure-forgejo.sh"
  fi
  publish_private "$dns" 443 http://127.0.0.1:3000
  configure_nextcloud "$dns"
  publish_nextcloud "$dns"
  publish_code_server "$dns"

  mkdir -p "$HOME/github"
  configure_cloud_credentials
  if [[ "$(findmnt -rn -M /mnt/linuxstorage -o UUID || true)" = "$linuxstorage_uuid" ]]; then
    sudo /bin/bash "$host_dir/configure-local-backup.sh" --init
  fi
  printf '%s\n' "Setup complete. Use '$0 backup' to start a background backup."
}

restic_runner() {
  case "$1" in
    b2) sudo /bin/bash "$host_dir/backup/joseph-restic" "${@:2}" ;;
    local)
      [[ "$(findmnt -rn -M /mnt/linuxstorage -o UUID || true)" = "$linuxstorage_uuid" ]] ||
        die 'Mount LinuxStorage before opening its restic repository.'
      local -a args=(--repo /mnt/linuxstorage/restic-joseph)
      if sudo test -s "$credentials/local-password"; then args+=(--password-file "$credentials/local-password"); fi
      sudo /usr/bin/restic "${args[@]}" "${@:2}" ;;
    *) die "Choose b2 or local." ;;
  esac
}

recover() {
  local repository=${1:-b2} snapshot=${2:-latest} restore_dir
  [[ "$snapshot" = latest || "$snapshot" =~ ^[0-9a-fA-F]{8,64}$ ]] || die 'Supply latest or a snapshot ID.'
  case "$repository" in
    b2|local) ;;
    *) die 'Choose b2 or local.' ;;
  esac
  if ! command -v restic >/dev/null; then
    sudo apt-get update
    sudo apt-get install -y restic
  fi
  if [[ "$repository" = b2 ]] && ! sudo test -d "$credentials"; then
    mkdir -p "$HOME/github"
    sudo /bin/bash "$host_dir/configure-backup.sh" --existing
  fi
  if [[ "$repository" = local ]]; then
    mount_volume "$linuxstorage_uuid" /mnt/linuxstorage
  fi
  restore_dir=$(sudo mktemp -d /var/tmp/joseph-recovery.XXXXXXXX)
  printf 'Restoring into %s\n' "$restore_dir"
  restic_runner "$repository" restore "$snapshot" --tag joseph-server --target "$restore_dir" --verify
  printf 'Verified files staged at %s. See the service import instructions in %s/README.md.\n' "$restore_dir" "$host_dir"
}

enable_timer() {
  verify_restores
  sudo systemctl enable --now joseph-backup.timer
  systemctl list-timers joseph-backup.timer --no-pager
}

write_restore_receipt() {
  local target=$1 result=$2 snapshot_id=$3 attempted_at=$4
  sudo /usr/bin/python3 - "$target" "$result" "$snapshot_id" "$attempted_at" "$restore_status_dir" <<'PY'
import json
import os
import re
import sys
import tempfile

target, result, snapshot_id, attempted_at, directory = sys.argv[1:]
if target not in ("local", "b2") or result not in ("running", "success", "failure", "interrupted", "unconfigured"):
    raise SystemExit("invalid restore receipt fields")
if snapshot_id and not re.fullmatch(r"[0-9a-fA-F]{8,64}", snapshot_id):
    snapshot_id = ""
path = os.path.join(directory, target + ".json")
os.makedirs(directory, mode=0o755, exist_ok=True)
os.chmod(directory, 0o755)
try:
    with open(path, encoding="utf-8") as source:
        previous = json.load(source)
except (OSError, ValueError):
    previous = {}
receipt = {
    "schema": 1,
    "target": target,
    "last_attempt": attempted_at,
    "last_attempt_result": result,
    "last_attempt_snapshot_id": snapshot_id or None,
    "last_success": previous.get("last_success"),
    "last_success_snapshot_id": previous.get("last_success_snapshot_id"),
}
if result == "success":
    if not snapshot_id:
        raise SystemExit("successful restore requires a snapshot ID")
    receipt["last_success"] = attempted_at
    receipt["last_success_snapshot_id"] = snapshot_id
fd, temporary = tempfile.mkstemp(prefix="." + target + ".", dir=directory)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as output:
        json.dump(receipt, output, separators=(",", ":"))
        output.write("\n")
        output.flush()
        os.fsync(output.fileno())
    os.chmod(temporary, 0o644)
    os.replace(temporary, path)
    directory_fd = os.open(directory, os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
    try:
        os.fsync(directory_fd)
    finally:
        os.close(directory_fd)
finally:
    if os.path.exists(temporary):
        os.unlink(temporary)
PY
}

latest_snapshot_id() {
  local repository=$1
  restic_runner "$repository" snapshots --json --host "$(hostname)" --tag joseph-server |
    python3 -c '
import datetime, json, re, sys
records = json.load(sys.stdin)
if not isinstance(records, list):
    sys.exit("Unexpected restic snapshot listing")
valid = []
for record in records:
    snapshot_id = record.get("id", "")
    stamp = record.get("time", "")
    if not re.fullmatch(r"[0-9a-fA-F]{8,64}", snapshot_id):
        continue
    try:
        parsed = datetime.datetime.fromisoformat(stamp.replace("Z", "+00:00"))
        valid.append((parsed.timestamp(), snapshot_id))
    except (TypeError, ValueError, OverflowError):
        continue
if not valid:
    sys.exit("No tagged snapshots found")
print(max(valid)[1])
'
}

verify_restore_target() {
  local repository=$1 target=$2 attempted_at test_dir snapshot_id="" result=failure receipt_error=0
  attempted_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  RESTORE_ACTIVE_TARGET=$target
  RESTORE_ACTIVE_ATTEMPT=$attempted_at
  RESTORE_ACTIVE_SNAPSHOT=""
  RESTORE_ACTIVE_DIR=""
  if ! write_restore_receipt "$target" running "" "$attempted_at"; then
    printf 'Could not record the start of the %s restore check.\n' "$target" >&2
    receipt_error=1
  fi
  test_dir=$(sudo mktemp -d "$restore_tmp_root/joseph-restore-check-${target}.XXXXXXXX") || {
    printf 'Could not create a fresh %s restore directory.\n' "$target" >&2
    write_restore_receipt "$target" failure "" "$attempted_at"
    RESTORE_ACTIVE_TARGET=""
    return 1
  }
  RESTORE_ACTIVE_DIR=$test_dir

  if [[ "$repository" = b2 ]] && ! sudo test -d "$credentials"; then
    printf 'B2 restore credentials are unavailable.\n' >&2
  elif snapshot_id=$(latest_snapshot_id "$repository"); then
    RESTORE_ACTIVE_SNAPSHOT=$snapshot_id
    if restic_runner "$repository" restore "$snapshot_id" --tag joseph-server \
        --include /etc/fstab --target "$test_dir" --verify &&
       sudo test -s "$test_dir/etc/fstab"; then
      result=success
    else
      printf '%s restore verification failed for snapshot %s.\n' "$target" "$snapshot_id" >&2
    fi
  else
    printf 'Could not select a verified %s snapshot.\n' "$target" >&2
  fi

  if ! write_restore_receipt "$target" "$result" "$snapshot_id" "$attempted_at"; then
    printf 'Could not record the final %s restore result.\n' "$target" >&2
    receipt_error=1
  fi
  if ! sudo rm -r --one-file-system -- "$test_dir"; then
    printf 'Could not remove the disposable %s restore directory: %s\n' "$target" "$test_dir" >&2
    result=failure
    write_restore_receipt "$target" failure "$snapshot_id" "$attempted_at"
  fi
  RESTORE_ACTIVE_DIR=""
  if [[ ( "$result" = success || "$result" = unconfigured ) && "$receipt_error" = 0 ]]; then
    if [[ "$result" = unconfigured ]]; then
      printf 'LinuxStorage restore check skipped: repository is not configured.\n'
      RESTORE_ACTIVE_TARGET=""
      return 0
    fi
    printf '%s restore verified from snapshot %s.\n' "$target" "$snapshot_id"
    RESTORE_ACTIVE_TARGET=""
    return 0
  fi
  if [[ "$result" = success ]]; then
    printf '%s restore succeeded but its receipt could not be confirmed.\n' "$target" >&2
  fi
  RESTORE_ACTIVE_TARGET=""
  return 1
}

restore_interrupted() {
  local exit_code=${1:-130}
  trap - INT TERM HUP
  if [[ -n "${RESTORE_ACTIVE_TARGET:-}" ]]; then
    if [[ -n "${RESTORE_ACTIVE_DIR:-}" ]]; then
      sudo rm -r --one-file-system -- "$RESTORE_ACTIVE_DIR" 2>/dev/null || true
    fi
    write_restore_receipt "${RESTORE_ACTIVE_TARGET}" interrupted \
      "${RESTORE_ACTIVE_SNAPSHOT:-}" "${RESTORE_ACTIVE_ATTEMPT:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}" || true
  fi
  exit "$exit_code"
}

verify_restores() {
  local failures=0 lock_fd
  mkdir -p -- "$restore_lock_dir"
  chmod 0700 "$restore_lock_dir"
  exec {lock_fd}>"$restore_lock_dir/verify-restores.lock"
  if ! flock -n "$lock_fd"; then
    exec {lock_fd}>&-
    die 'A restore verification is already running.'
  fi
  RESTORE_ACTIVE_TARGET=""
  RESTORE_ACTIVE_ATTEMPT=""
  RESTORE_ACTIVE_SNAPSHOT=""
  RESTORE_ACTIVE_DIR=""
  trap 'restore_interrupted 130' INT
  trap 'restore_interrupted 143' TERM
  trap 'restore_interrupted 129' HUP
  backup_idle
  # Keep target attempts independent so a failure at one destination never skips the other.
  verify_restore_target b2 b2 || failures=1
  if sudo test -s "$credentials/local-password"; then
    verify_restore_target local local || failures=1
  else
    local attempted_at
    attempted_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    if write_restore_receipt local unconfigured "" "$attempted_at"; then
      printf 'LinuxStorage restore check is unconfigured; B2 was checked.\n'
    else
      printf 'Could not record that LinuxStorage restore checking is unconfigured.\n' >&2
      failures=1
    fi
  fi
  trap - INT TERM HUP
  exec {lock_fd}>&-
  return "$failures"
}

grep -Eq '^ID="?ubuntu"?$' /etc/os-release || die 'Run on Ubuntu.'
[[ "$(id -un)" = joseph ]] || die 'Run as joseph. The script invokes sudo for system steps.'
case "${1:-status}" in
  status) status ;;
  setup) setup ;;
  nextcloud-proxy) nextcloud_proxy ;;
  workstation) workstation ;;
  jenkins) jenkins ;;
  bookstack) bookstack ;;
  smart-home) smart_home ;;
  server-directory) server_directory ;;
  backup) backup_idle; sudo systemctl start --no-block joseph-backup.service ;;
  enable-timer) enable_timer ;;
  verify-restores) verify_restores ;;
  recover) recover "${@:2}" ;;
  *) die "Usage: $0 {status|setup|nextcloud-proxy|workstation|jenkins|bookstack|smart-home|server-directory|backup|verify-restores|enable-timer|recover [b2|local] [snapshot]}" ;;
esac
