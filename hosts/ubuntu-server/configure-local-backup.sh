#!/bin/bash
set -euo pipefail
umask 077

test "$(id -u)" = 0
case "${1:-}" in
  '') ;;
  --init) ;;
  *) echo "Usage: configure-local-backup.sh [--init]" >&2; exit 2 ;;
esac
mount_dir=/mnt/linuxstorage
repo=$mount_dir/restic-joseph
cfg=/etc/restic-joseph
password_file=$cfg/local-password
if [[ "$(findmnt -rn -M "$mount_dir" -o UUID || true)" != d1798500-c15e-4005-8919-e6b1b9459a13 ]]; then
  echo "Mount the LinuxStorage volume at $mount_dir first." >&2
  exit 1
fi
test -d "$cfg"
if [[ -e "$repo" || -L "$repo" ]]; then
  test -d "$repo"
  test "$(realpath -e "$repo")" = "$repo"
fi
if [[ ! -s "$repo/config" ]]; then
  if [[ "${1:-}" != --init ]] || { [[ -d "$repo" ]] && [[ -n "$(ls -A -- "$repo")" ]]; }; then
    echo "The local repository is uninitialized. Use --init with an empty directory." >&2
    exit 1
  fi
  if [[ ! -d "$repo" ]]; then mkdir -m 0700 -- "$repo"; fi
fi

if [[ -f "$password_file" ]]; then
  /usr/bin/restic --repo "$repo" --password-file "$password_file" snapshots
  exit
fi

read -r -s -p 'Local restic repository password: ' password </dev/tty
printf '\n'
test -n "$password"
if [[ ! -s "$repo/config" ]]; then
  read -r -s -p 'Reenter the new local restic password: ' confirm </dev/tty
  printf '\n'
  if [[ "$confirm" != "$password" ]]; then
    echo "The passwords differ." >&2
    exit 1
  fi
  unset confirm
fi
staging=$(mktemp "$cfg/.local-password.XXXXXXXX")
trap 'rm -f -- "$staging"' EXIT
printf '%s\n' "$password" > "$staging"
unset password
if [[ ! -s "$repo/config" ]]; then
  /usr/bin/restic --repo "$repo" --password-file "$staging" init
else
  /usr/bin/restic --repo "$repo" --password-file "$staging" snapshots
fi
mv -T --no-clobber -- "$staging" "$password_file"
test ! -e "$staging"
echo "Local repository opened and its password is stored for the systemd job."
