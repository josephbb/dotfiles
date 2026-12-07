#!/bin/bash
set -euo pipefail

if (( EUID != 0 )); then
  echo 'Run this script with sudo.' >&2
  exit 1
fi

if ! dpkg-query -W -f='${Status}' protonvpn-stable-release 2>/dev/null | grep -Fxq 'install ok installed'; then
  stage=$(mktemp -d)
  trap 'rm -r -- "$stage"' EXIT
  release=protonvpn-stable-release_1.0.10_all.deb
  curl --proto '=https' -fsSL "https://repo.protonvpn.com/debian/dists/stable/main/binary-all/$release" -o "$stage/$release"
  printf '%s  %s\n' c8a9fffb4ebdd63db08ce7f11c9b0ac394064ae6a210feb9ab63a0f7d8d060a7 "$stage/$release" |
    sha256sum --check -
  dpkg -i "$stage/$release"
fi

apt-get update
apt-get install -y postgresql postgresql-client proton-vpn-gnome-desktop
