#!/bin/bash
set -euo pipefail
umask 077
source_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
[[ $EUID = 0 ]] || { echo 'Run with sudo.' >&2; exit 1; }
exec 9>/run/smart-home-setup.lock
flock -n 9 || { echo 'Smart home setup is already running.' >&2; exit 1; }
docker compose version >/dev/null
systemctl enable --now docker.service
if ! /usr/bin/python3 -c 'import bcrypt, yaml' 2>/dev/null; then
  apt-get update
  apt-get install -y python3-bcrypt python3-yaml
fi
install -d -m 0700 /etc/smart-home /var/lib/homeassistant /var/lib/adguardhome
install -d -m 0700 /var/lib/adguardhome/work /var/lib/adguardhome/conf
install -d -m 0755 /opt/smart-home
if [[ ! -f /opt/smart-home/.env ]]; then
  lan_ip=$(ip -j -4 addr show scope global | python3 -c '
import ipaddress,json,sys
addresses=[v["local"] for interface in json.load(sys.stdin)
    for v in interface.get("addr_info",[]) if v.get("family")=="inet"
    and ipaddress.ip_address(v["local"]) in ipaddress.ip_network("192.168.1.0/24")]
if len(addresses)!=1: sys.exit("Expected one LAN address in 192.168.1.0/24.")
print(addresses[0])
')
  printf 'ADGUARD_DNS_IP=%s\n' "$lan_ip" > /opt/smart-home/.env
fi
# Never replace a user's existing app configuration on a repeat installation.
if [[ ! -e /var/lib/homeassistant/configuration.yaml ]]; then
  cat > /var/lib/homeassistant/configuration.yaml <<'YAML'
default_config:
http:
  server_host: 127.0.0.1
  use_x_forwarded_for: true
  trusted_proxies:
    - 127.0.0.1
    - ::1
YAML
fi
if [[ ! -e /var/lib/adguardhome/conf/AdGuardHome.yaml ]]; then
  /usr/bin/python3 - <<'PY'
from pathlib import Path
import bcrypt,json,secrets
root=Path("/etc/smart-home")
pending=root/"adguard-initial-credentials"
if pending.exists():
    password=json.loads(pending.read_text())["password"]
else:
    password=secrets.token_urlsafe(24)
    pending.write_text(json.dumps({"username":"admin","password":password})+"\n")
    pending.chmod(0o600)
encoded=bcrypt.hashpw(password.encode(),bcrypt.gensalt()).decode()
config=f"""http:
  address: 0.0.0.0:3000
users:
  - name: admin
    password: {encoded}
auth_attempts: 5
block_auth_min: 15
dns:
  bind_hosts:
    - 0.0.0.0
  port: 53
  upstream_dns:
    - https://dns.cloudflare.com/dns-query
  bootstrap_dns:
    - 1.1.1.1
    - 1.0.0.1
  protection_enabled: true
  filtering_enabled: true
filters:
  - enabled: true
    url: https://adguardteam.github.io/HostlistsRegistry/assets/filter_1.txt
    name: AdGuard DNS filter
    id: 1
schema_version: 35
"""
path=Path("/var/lib/adguardhome/conf/AdGuardHome.yaml")
temporary=path.with_suffix(".new")
temporary.write_text(config)
temporary.chmod(0o600)
temporary.replace(path)
PY
fi
# Reject conflicting named containers or listeners before changing the stack.
for name in homeassistant adguardhome; do
  if docker inspect "$name" >/dev/null 2>&1; then
    project=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$name")
    [[ "$project" = smart-home ]] || { echo "Container $name belongs to another project." >&2; exit 1; }
  fi
done
if ! docker inspect homeassistant >/dev/null 2>&1 && ss -H -ltn 'sport = :8123' | grep -q .; then
  echo 'Home Assistant port 8123 is already occupied.' >&2; exit 1
fi
if ! docker inspect adguardhome >/dev/null 2>&1 && ss -H -ltn 'sport = :8092' | grep -q .; then
  echo 'AdGuard admin port 8092 is already occupied.' >&2; exit 1
fi
install -m 0644 "$source_dir/compose.yaml" /opt/smart-home/compose.yaml
cd /opt/smart-home
docker compose --project-name smart-home config --quiet
docker compose --project-name smart-home pull
docker compose --project-name smart-home run --rm --no-deps adguardhome --check-config
docker compose --project-name smart-home up -d
for port in 8123 8092; do
  deadline=$((SECONDS + 300))
  until curl --noproxy '*' -fsS --max-time 4 -o /dev/null "http://127.0.0.1:$port/"; do
    (( SECONDS < deadline )) || { echo "Service on $port did not become ready." >&2; exit 1; }
    sleep 4
  done
done

if /usr/bin/python3 "$source_dir/promote-http.py" --needed; then
  docker compose --project-name smart-home stop --timeout 90 homeassistant
  if ! /usr/bin/python3 "$source_dir/promote-http.py"; then
    docker compose --project-name smart-home start homeassistant
    exit 1
  fi
  docker compose --project-name smart-home start homeassistant
  deadline=$((SECONDS + 180))
  until curl --noproxy '*' -fsSL --max-time 4 -H 'X-Forwarded-For: 100.64.0.1' -o /dev/null http://127.0.0.1:8123/; do
    (( SECONDS < deadline )) || { echo 'Home Assistant proxy verification timed out.' >&2; exit 1; }
    sleep 3
  done
fi
touch /var/lib/homeassistant/setup-ready /var/lib/adguardhome/setup-ready
echo 'Home Assistant and AdGuard Home are ready on loopback.'
echo 'AdGuard admin credentials are in /etc/smart-home/adguard-initial-credentials.'
