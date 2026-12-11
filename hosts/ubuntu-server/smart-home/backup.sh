#!/bin/bash
set -euo pipefail
umask 077
archive=${1:?Supply a private destination archive path}
compose=(docker compose --project-name smart-home --project-directory /opt/smart-home --file /opt/smart-home/compose.yaml)
resume=0
finish() {
  local status=$?
  trap - EXIT
  if (( resume )); then timeout 120s "${compose[@]}" start homeassistant adguardhome || status=1; fi
  rm -f -- "$archive.new" || status=1
  exit "$status"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
test -f /var/lib/homeassistant/setup-ready
test -f /var/lib/adguardhome/setup-ready
running=$("${compose[@]}" ps --status running --services)
for service in homeassistant adguardhome; do
  grep -Fxq "$service" <<< "$running"
done
resume=1
timeout 120s "${compose[@]}" stop --timeout 90 homeassistant adguardhome
timeout 180s tar --acls --xattrs --numeric-owner -cpf "$archive.new" -C / \
  opt/smart-home etc/smart-home var/lib/homeassistant var/lib/adguardhome
timeout 120s "${compose[@]}" start homeassistant adguardhome
resume=0
mv -f -- "$archive.new" "$archive"
