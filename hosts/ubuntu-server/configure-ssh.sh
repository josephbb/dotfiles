#!/bin/bash
set -euo pipefail

if (( EUID != 0 )); then
  echo 'Run this script with sudo.' >&2
  exit 1
fi
if ! runuser -u joseph -- ssh-keygen -l -f /home/joseph/.ssh/authorized_keys >/dev/null 2>&1; then
  echo 'Add an SSH public key to /home/joseph/.ssh/authorized_keys and test a key login first.' >&2
  exit 1
fi

config_dir=/etc/ssh/sshd_config.d
config=$config_dir/00-joseph-key-only.conf
exec 9>/run/lock/joseph-ssh-setup.lock
flock 9
if [[ -L "$config" || ( -e "$config" && ! -f "$config" ) ]]; then
  printf 'Expected a regular configuration file at %s.\n' "$config" >&2
  exit 1
fi
if [[ ! -d /run/sshd ]]; then install -d -m 0755 /run/sshd; fi
/usr/sbin/sshd -t

staging=$(mktemp -d "$config_dir/.joseph-ssh.XXXXXXXX")
restore=false
reloading=false
finish() {
  local result=$?
  if "$restore"; then
    if [[ -f "$staging/previous" ]]; then
      mv -T -- "$staging/previous" "$config"
    else
      rm -f -- "$config"
    fi
    echo 'Restored the previous SSH configuration.' >&2
    if "$reloading"; then systemctl reload ssh.service || result=1; fi
  fi
  rm -f -- "$staging/new" "$staging/previous"
  rmdir -- "$staging"
  exit "$result"
}
trap finish EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

cat > "$staging/new" <<'SSHD'
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
AuthenticationMethods publickey
SSHD
chmod 0644 "$staging/new"
if [[ -f "$config" ]]; then cp -p -- "$config" "$staging/previous"; fi
restore=true
mv -T -- "$staging/new" "$config"

effective=$(/usr/sbin/sshd -T)
for setting in 'pubkeyauthentication yes' 'passwordauthentication no' \
  'kbdinteractiveauthentication no' 'authenticationmethods publickey'; do
  if ! grep -Fxq "$setting" <<< "$effective"; then
    printf 'Effective SSH configuration does not contain %s.\n' "$setting" >&2
    exit 1
  fi
done
if systemctl is-active --quiet ssh.service; then
  reloading=true
  systemctl reload ssh.service
fi
restore=false
printf 'Key-only SSH configured in %s.\n' "$config"
