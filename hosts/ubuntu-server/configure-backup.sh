#!/bin/bash
set -euo pipefail
umask 077

test "$(id -u)" = 0
host_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
case "${1:-}" in
  '') action=init ;;
  --existing) action=snapshots ;;
  *) echo "Usage: configure-backup.sh [--existing]" >&2; exit 2 ;;
esac

invalid() { printf '%s\n' "$1" >&2; exit 1; }
cfg=/etc/restic-joseph
if [[ -e "$cfg" ]]; then
  printf 'Existing credentials directory: %s. Review it before reconfiguring.\n' "$cfg" >&2
  exit 1
fi
project_dir=$(realpath -e /home/joseph/github)
project_uuid=$(findmnt -rn -T "$project_dir" -o UUID)
test -n "$project_uuid"
read -r -p 'B2 repository URL (s3:https://...): ' repository
[[ "$repository" =~ ^s3:https://s3\.([a-z0-9-]+)\.backblazeb2\.com/[^/]+/[^[:space:]]+$ ]] ||
  invalid 'Use s3:https://s3.REGION.backblazeb2.com/BUCKET/REPOSITORY with your actual endpoint.'
endpoint_region=${BASH_REMATCH[1]}
read -r -p 'B2 S3 region: ' region
[[ "$region" = "$endpoint_region" ]] || invalid "The B2 region must match the URL ($endpoint_region)."
read -r -p 'B2 application key ID: ' key_id
read -r -s -p 'B2 application key: ' key
printf '\n'
read -r -s -p 'Restic recovery password: ' password
printf '\n'
read -r -s -p 'Reenter that password: ' repeat
printf '\n'
if [[ "$action" = snapshots ]]; then
  read -r -s -p 'Healthchecks.io ping URL (blank for restore only): ' ping_url
else
  read -r -s -p 'Healthchecks.io ping URL: ' ping_url
fi
printf '\n'
[[ -n "$key_id" && -n "$key" ]] || invalid 'The B2 Key ID and Application Key are both required.'
[[ -n "$password" && "$password" = "$repeat" ]] || invalid 'The two restic passwords must be nonempty and identical.'
if [[ "$action" = init || -n "$ping_url" ]]; then
  [[ "$ping_url" =~ ^https://hc-ping\.com/[0-9a-fA-F-]+$ ]] || invalid 'Use the base Healthchecks URL, https://hc-ping.com/<uuid>.'
fi

staging=$(mktemp -d /etc/.restic-joseph.XXXXXXXX)
trap 'if [[ -d "$staging" ]]; then rm -r -- "$staging"; fi' EXIT
printf '%s\n' "$repository" > "$staging/repository"
printf '%s\n' "$region" > "$staging/region"
printf '%s\n' "$key_id" > "$staging/access-id"
printf '%s\n' "$key" > "$staging/secret-key"
printf '%s\n' "$password" > "$staging/password"
printf '%s\n' "$project_uuid" > "$staging/projects-uuid"
printf '%s\n' "$ping_url" > "$staging/healthchecks-url"
JOSEPH_RESTIC_CONFIG="$staging" /bin/bash "$host_dir/backup/joseph-restic" "$action"
mv -T --no-clobber -- "$staging" "$cfg"
test ! -e "$staging"
