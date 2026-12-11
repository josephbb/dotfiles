#!/bin/bash
set -euo pipefail

host_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
dotfiles=$(cd -- "$host_dir/../.." && pwd -P)
credentials=/etc/restic-joseph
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

publish_private() {
  local dns=$1 port=$2 upstream=$3 legacy_upstream=${4:-} endpoint
  endpoint=$(tailscale serve status --json | python3 -c '
import json, sys
host_port, target, legacy_target = sys.argv[1:]
status = json.loads(sys.stdin.read() or "{}") or {}
if (status.get("AllowFunnel") or {}).get(host_port):
    sys.exit(f"Funnel is enabled on {host_port}. Review whether it should be public.")
server = (status.get("Web") or {}).get(host_port) or {}
handler = (server.get("Handlers") or {}).get("/")
current = handler.get("Proxy") if handler else None
if handler and current != target and (not legacy_target or current != legacy_target):
    sys.exit(f"The existing Serve mapping at {host_port}/ uses a different backend.")
print("ready" if current == target else "update")
' "$dns:$port" "$upstream" "$legacy_upstream")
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
  local test_dir
  local -a repositories=(b2)
  backup_idle
  if sudo test -s "$credentials/local-password"; then repositories+=(local); fi
  (
    test_dir=$(sudo mktemp -d /var/tmp/joseph-restore-check.XXXXXXXX)
    trap 'sudo rm -r --one-file-system -- "$test_dir"' EXIT
    local repository
    for repository in "${repositories[@]}"; do
      restic_runner "$repository" restore latest --tag joseph-server \
        --include /etc/fstab --target "$test_dir/$repository" --verify
      sudo test -s "$test_dir/$repository/etc/fstab"
    done
  )
  sudo systemctl enable --now joseph-backup.timer
  systemctl list-timers joseph-backup.timer --no-pager
}

grep -Eq '^ID="?ubuntu"?$' /etc/os-release || die 'Run on Ubuntu.'
[[ "$(id -un)" = joseph ]] || die 'Run as joseph. The script invokes sudo for system steps.'
case "${1:-status}" in
  status) status ;;
  setup) setup ;;
  nextcloud-proxy) nextcloud_proxy ;;
  workstation) workstation ;;
  jenkins) jenkins ;;
  backup) backup_idle; sudo systemctl start --no-block joseph-backup.service ;;
  enable-timer) enable_timer ;;
  recover) recover "${@:2}" ;;
  *) die "Usage: $0 {status|setup|nextcloud-proxy|workstation|jenkins|backup|enable-timer|recover [b2|local] [snapshot]}" ;;
esac
