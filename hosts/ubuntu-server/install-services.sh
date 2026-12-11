#!/bin/bash
set -euo pipefail

if (( EUID != 0 )); then
  echo "Run this script with sudo." >&2
  exit 1
fi

replace_managed=false
case "${1:-}" in
  '') ;;
  --replace-managed|--update-backup-script) replace_managed=true ;;
  *) echo "Usage: install-services.sh [--replace-managed|--update-backup-script]" >&2; exit 2 ;;
esac

host_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
grep -Eq '^ID="?ubuntu"?$' /etc/os-release

install_managed_file() {
  local source=$1 destination=$2 mode=$3
  local previous
  if [[ -e "$destination" || -L "$destination" ]]; then
    if cmp -s -- "$source" "$destination"; then return; fi
    if ! "$replace_managed" || [[ ! -f "$destination" || -L "$destination" ]]; then
      printf 'Review the existing file before replacing it: %s\n' "$destination" >&2
      exit 1
    fi
    install -d -m 0700 /var/backups/joseph-setup
    previous=$(mktemp "/var/backups/joseph-setup/${destination##*/}.XXXXXXXX")
    install -m 0600 -- "$destination" "$previous"
    printf 'Saved previous %s to %s\n' "$destination" "$previous"
  fi
  install -m "$mode" -- "$source" "$destination"
}

if [[ "${1:-}" == --update-backup-script ]]; then
  install_managed_file "$host_dir/backup/joseph-server-backup" /usr/local/sbin/joseph-server-backup 0700
  install_managed_file "$host_dir/smart-home/backup.sh" /usr/local/sbin/joseph-smart-home-backup 0700
  exit 0
fi

case "$(dpkg --print-architecture)" in
  amd64) forgejo_arch=amd64 ;;
  arm64) forgejo_arch=arm64 ;;
  *) echo "Choose a Forgejo build for this architecture." >&2; exit 1 ;;
esac

stage=$(mktemp -d)
trap 'rm -r -- "$stage"' EXIT
apt-get update
apt-get install -y curl gnupg openssh-server git git-lfs ncurses-term sqlite3 restic ufw zsh snapd

if ! dpkg-query -W -f='${Status}' tailscale 2>/dev/null | grep -Fxq 'install ok installed'; then
  curl --proto '=https' -fsSL https://tailscale.com/install.sh -o "$stage/install-tailscale"
  sh "$stage/install-tailscale"
fi

forgejo=/usr/local/bin/forgejo
if [[ ! -e "$forgejo" && ! -L "$forgejo" ]]; then
  version=17.0.2
  signing_key=EB114F5E6C0DC2BCDD183550A4B61A2DC5923710
  asset="forgejo-$version-linux-$forgejo_arch"
  release="https://codeberg.org/forgejo/forgejo/releases/download/v$version"
  curl --proto '=https' -fLSs "$release/$asset" -o "$stage/$asset"
  curl --proto '=https' -fLSs "$release/$asset.asc" -o "$stage/$asset.asc"
  install -d -m 700 "$stage/gnupg"
  gpg --batch --homedir "$stage/gnupg" --keyserver hkps://keys.openpgp.org --recv-keys "$signing_key"
  gpg --batch --homedir "$stage/gnupg" --verify "$stage/$asset.asc" "$stage/$asset"
  install -m 0755 "$stage/$asset" "$forgejo"
fi
"$forgejo" --version

for unit in forgejo.service joseph-backup.service joseph-backup.timer; do
  install_managed_file "$host_dir/systemd/$unit" "/etc/systemd/system/$unit" 0644
done
install_managed_file "$host_dir/backup/joseph-restic" /usr/local/sbin/joseph-restic 0700
install_managed_file "$host_dir/backup/joseph-server-backup" /usr/local/sbin/joseph-server-backup 0700
install_managed_file "$host_dir/smart-home/backup.sh" /usr/local/sbin/joseph-smart-home-backup 0700
systemctl daemon-reload

printf '%s\n' 'Packages and systemd units installed.' \
  'Continue with the firewall, Nextcloud and service activation in hosts/ubuntu-server/README.md.'
