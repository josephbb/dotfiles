#!/bin/bash
set -euo pipefail
umask 077

test "$(id -u)" = 0
cfg=/etc/restic-joseph
if [[ -e "$cfg" ]]; then
  printf 'Existing credentials directory: %s. Review it before reconfiguring.\n' "$cfg" >&2
  exit 1
fi
project_dir=$(realpath -e /home/joseph/github)
project_uuid=$(findmnt -rn -T "$project_dir" -o UUID)
test -n "$project_uuid"
read -r -p 'B2 repository URL (s3:https://...): ' repository
[[ "$repository" =~ ^s3:https://s3\.[a-z0-9-]+\.backblazeb2\.com/[^/]+/.+ ]]
read -r -p 'B2 S3 region: ' region
read -r -p 'B2 application key ID: ' key_id
read -r -s -p 'B2 application key: ' key
printf '\n'
read -r -s -p 'Restic recovery password: ' password
printf '\n'
read -r -s -p 'Reenter that password: ' repeat
printf '\n'
read -r -s -p 'Healthchecks.io ping URL: ' ping_url
printf '\n'
test -n "$key_id"
test -n "$key"
test -n "$region"
test -n "$password"
test "$password" = "$repeat"
[[ "$ping_url" =~ ^https://hc-ping\.com/[0-9a-fA-F-]+$ ]]

staging=$(mktemp -d /etc/.restic-joseph.XXXXXXXX)
trap 'if [[ -d "$staging" ]]; then rm -r -- "$staging"; fi' EXIT
printf '%s\n' "$repository" > "$staging/repository"
printf '%s\n' "$region" > "$staging/region"
printf '%s\n' "$key_id" > "$staging/access-id"
printf '%s\n' "$key" > "$staging/secret-key"
printf '%s\n' "$password" > "$staging/password"
printf '%s\n' "$project_uuid" > "$staging/projects-uuid"
printf '%s\n' "$ping_url" > "$staging/healthchecks-url"
mv -T --no-clobber -- "$staging" "$cfg"
test ! -e "$staging"
/usr/local/sbin/joseph-restic init
