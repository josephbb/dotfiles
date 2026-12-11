# Home Assistant and AdGuard Home

Run `bash ~/dotfiles/hosts/ubuntu-server/server-setup.sh smart-home` on Ubuntu as `joseph`. Docker must already be installed, as it is for BookStack. The action pins Home Assistant Container 2026.12.2 and AdGuard Home v1.0.2 and enables Docker at boot. Both containers restart unless stopped.

Home Assistant opens on the host's private Tailscale HTTPS port 12443. Create your owner account there on the first visit. This uses Home Assistant Container, whose integrations and automations run in Docker. Home Assistant OS apps require separate containers or an OS installation. [Home Assistant installation](https://www.home-assistant.io/installation/linux/)

AdGuard Home opens on private HTTPS port 13443. Its generated admin login is in `/etc/smart-home/adguard-initial-credentials`. Read it with `sudo cat` on the server. Credentials persist across installer reruns.

AdGuard DNS binds TCP and UDP port 53 on the LAN address recorded in `/opt/smart-home/.env`. The installer detects the host's address in 192.168.1.0/24 on its first run. Reserve that address in your router's DHCP settings before pointing clients to it. Configure one device to use this address as its DNS server and test browsing and blocking. A network-wide rollout requires updating the router's DHCP DNS setting. [AdGuard Home documentation](https://adguard-dns.io/kb/adguard-home/getting-started/)

The initial upstream resolver is Cloudflare DNS over HTTPS, with the AdGuard DNS filter enabled. Change upstreams and filter settings through AdGuard Home. The server's system resolver and router DHCP settings are managed independently.

The nightly host backup briefly stops both containers and captures their configuration and data consistently, including the Home Assistant SQLite database, in `/var/backups/joseph-server/smart-home.tar`. It restarts the services before the archive is sent to the configured Restic destinations. Failures mark the host backup failed and the other host data still goes to the configured destinations.

For recovery, restore the archive to a private staging directory. Stop the target stack before restoring `/opt/smart-home`, `/etc/smart-home`, `/var/lib/homeassistant`, and `/var/lib/adguardhome` to their original locations. Adjust the DNS address in `.env` if the replacement host uses a different LAN address. Run the smart-home setup action to start the containers, verify their private pages, and republish the routes. Verify Home Assistant sign-in and a DNS query before changing clients.

For a planned upgrade, verify a backup, update the pinned image tag in the dotfiles Compose file, and rerun the action. Existing app configuration is preserved. Custom device integrations may require explicit USB mappings or host permissions.
