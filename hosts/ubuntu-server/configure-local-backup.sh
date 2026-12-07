#!/bin/bash
set -euo pipefail
umask 077

test "$(id -u)" = 0
mount_dir=/mnt/linuxstorage
repo=$mount_dir/restic-joseph
cfg=/etc/restic-joseph
password_file=$cfg/local-password
if [[ "$(findmnt -rn -M "$mount_dir" -o UUID || true)" != d1798500-c15e-4005-8919-e6b1b9459a13 ]]; then
  echo "Mount the LinuxStorage volume at $mount_dir first." >&2
  exit 1
fi
test -s "$repo/config"
test -d "$cfg"

if [[ -f "$password_file" ]]; then
  /usr/bin/restic --repo "$repo" --password-file "$password_file" snapshots
  exit
fi

read -r -s -p 'Existing local restic repository password: ' password </dev/tty
printf '\n'
test -n "$password"
staging=$(mktemp "$cfg/.local-password.XXXXXXXX")
trap 'rm -f -- "$staging"' EXIT
printf '%s\n' "$password" > "$staging"
unset password
/usr/bin/restic --repo "$repo" --password-file "$staging" snapshots
mv -T --no-clobber -- "$staging" "$password_file"
test ! -e "$staging"
echo "Local repository opened and its password is stored for the systemd job."
