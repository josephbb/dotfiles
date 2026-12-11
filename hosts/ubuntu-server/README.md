# Ubuntu workstation and services

The `ubuntu-server` Home Manager profile applies Joseph's tmux, Bash and Zsh, Git, SSH client and agenix settings with `rebuild`. The committed flake and lockfile live on GitHub. Ubuntu owns system packages and units. Run the following phases on the upgraded 26.04 LTS workstation.

## Guided setup

After installing Ubuntu, create the `joseph` user with sudo access and clone this branch from GitHub at `~/dotfiles`. Install your SSH public key in `~/.ssh/authorized_keys` and test a key login before running setup. Run the setup interactively as `joseph` and keep a second SSH session open while applying the access settings.

```bash
bash ~/dotfiles/hosts/ubuntu-server/server-setup.sh status
bash ~/dotfiles/hosts/ubuntu-server/server-setup.sh setup
```

`setup` installs the packages and units, checks the Crucial and LinuxStorage UUIDs, writes missing mount entries, and applies Home Manager. It signs into Tailscale if needed, configures key-only SSH for the LAN and tailnet, configures Forgejo and Nextcloud, publishes their private Serve endpoints, and configures restic. Existing service accounts, app data, and root-owned backup credentials are reused. Prior copies of updated service files are saved under `/var/backups/joseph-setup`. Run `setup` again after an interrupted sign-in or installation.

The prompts that remain are Tailscale sign-in or HTTPS approval, UFW activation, initial Forgejo and Nextcloud accounts, and backup credentials when missing. Enable MagicDNS and HTTPS for the tailnet if prompted. The mount UUIDs belong to this workstation. For replacement disks, update the host's storage configuration before enabling the backup job.

Use `status` while an upload is running. Once setup completes, start a background backup. After it succeeds and you have tested the Forgejo and Nextcloud restores, enable the nightly timer. The timer command verifies a sample restore from every configured destination before enabling the schedule.

```bash
bash ~/dotfiles/hosts/ubuntu-server/server-setup.sh backup
sudo journalctl -fu joseph-backup.service
```

```bash
bash ~/dotfiles/hosts/ubuntu-server/server-setup.sh enable-timer
```

## Recovery from an existing snapshot

Clone the setup branch from GitHub on the recovery machine, then run `recover b2` or `recover local`. The B2 option prompts for the credentials and opens the existing repository if needed. The local option checks the LinuxStorage mount and prompts for its repository password if needed. Check space in `/var/tmp` first. The command restores and verifies the chosen snapshot in a private scratch directory and prints its path. Use a snapshot ID after `b2` or `local` to select an earlier backup.

```bash
bash ~/dotfiles/hosts/ubuntu-server/server-setup.sh recover b2 latest
```

Review that directory before importing service data. Copy back desired home files from its `home/joseph/` subtree. For Forgejo, the archive at `var/backups/joseph-server/forgejo.tar` contains the repositories, database, configuration and SSH keys. Start with a fresh destination and install the base packages and unit with `install-services.sh`. Create the service user with `sudo adduser --system --group --home /home/git --shell /bin/bash --disabled-password git` if it does not exist. With Forgejo stopped, extract `etc/forgejo`, `var/lib/forgejo`, and `home/git/.ssh` from the archive. Set the restored data and SSH directories to `git:git`, and keep `/etc/forgejo/app.ini` owned by `root:git` with mode `0640`. Check `DOMAIN`, `SSH_DOMAIN`, and `ROOT_URL` if the tailnet hostname changed. Run `forgejo migrate` as `git` using the restored configuration before starting Forgejo. [Forgejo data directories and service account](https://forgejo.org/docs/latest/admin/installation/binary/)

For Nextcloud, locate the timestamped export under `var/snap/nextcloud/common/backups/` in the recovery directory. Copy that export into the destination snap's `/var/snap/nextcloud/common/` and run `sudo nextcloud.import` with its path. Use a fresh or intentionally empty Nextcloud installation because the import replaces application data. Re-run setup to verify the tailnet endpoints after restoring. [Nextcloud export and import](https://github.com/nextcloud-snap/nextcloud-snap/wiki/Export-and-Import)

The sections below document the same phases for individual setup and troubleshooting.

## Terminal, GitHub and agenix

From Ubuntu, check the terminal database for your user and for sudo.

```bash
sudo apt-get install -y ncurses-term
infocmp xterm-ghostty >/dev/null
sudo infocmp xterm-ghostty >/dev/null
```

When either Ghostty check fails, copy the definition from the Mac and compile it system-wide. Run this on the Mac from Ghostty. [Ghostty terminfo](https://ghostty.org/docs/help/terminfo)

```bash
(
  set -e
  termfile=$(mktemp)
  trap 'rm -f -- "$termfile"' EXIT
  infocmp -x xterm-ghostty > "$termfile"
  scp "$termfile" joseph@192.168.1.169:ghostty.terminfo.txt
  TERM=xterm-256color ssh -t joseph@192.168.1.169 \
    'sudo tic -x -o /etc/terminfo "$HOME/ghostty.terminfo.txt" &&
     sudo infocmp xterm-ghostty >/dev/null &&
     rm -- "$HOME/ghostty.terminfo.txt"'
)
```

Use a separate SSH deploy key for the server's private GitHub checkout. Generate it on Ubuntu and add the displayed public key in the GitHub repository's **Settings → Deploy keys**. Leave write access disabled. GitHub then stays available for rebuilds when Forgejo is offline. [GitHub deploy keys](https://docs.github.com/en/authentication/connecting-to-github-with-ssh/managing-deploy-keys#deploy-keys)

```bash
install -d -m 700 ~/.ssh
ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519_dotfiles -C 'ubuntu-server dotfiles deploy'
/bin/cat ~/.ssh/id_ed25519_dotfiles.pub
```

Add the following entry to `~/.ssh/config.local` on Ubuntu, creating the file if needed. Home Manager includes it after the first activation.

```ssh-config
Host github-dotfiles
  HostName github.com
  User git
  IdentityFile ~/.ssh/id_ed25519_dotfiles
  IdentitiesOnly yes
```

Fetch and apply the branch once it is on GitHub. The first fetch explicitly reads the SSH client config you just created.

```bash
git -C ~/dotfiles remote add github git@github-dotfiles:josephbb/dotfiles.git
GIT_SSH_COMMAND="ssh -F $HOME/.ssh/config.local" \
  git -C ~/dotfiles fetch github ubuntu-server
git -C ~/dotfiles merge --ff-only github/ubuntu-server
git -C ~/dotfiles branch --set-upstream-to=github/ubuntu-server
home-manager switch -b before-server-profile --flake "$HOME/dotfiles#ubuntu-server"
tmux -V
git config --get alias.st
bash -ic 'alias ll g rebuild'
```

After that, the server can update in place with `git -C ~/dotfiles pull --ff-only` and `rebuild`.

For user credentials, give the Ubuntu profile its own age identity. Store the off-server recovery identity in Proton Pass or another recovery location. Encrypt any user secret to both recipient public keys before adding its ciphertext to GitHub. Add the secret's `age.secrets.<name>.file` declaration to `home.nix` when the encrypted file exists. [agenix Home Manager setup](https://github.com/ryantm/agenix#home-manager)

```bash
install -d -m 700 ~/.config/agenix
ssh-keygen -t ed25519 -N '' -f ~/.config/agenix/identity -C 'ubuntu-server agenix'
/bin/cat ~/.config/agenix/identity.pub
```

Add the Ubuntu and recovery public keys as recipients for the new file in `secrets.nix`. From the repo root, run `agenix -e secrets/ubuntu-example.age` once those recipients are in the rule. Commit the encrypted file and the corresponding `age.secrets.example.file = ../../secrets/ubuntu-example.age;` in `home.nix`. Keep the two private identities with their respective owners.

For system services, keep the installed files under root ownership with mode `0600` or stricter. Store recovery copies of the B2 application key, restic password and age recovery identity off-server. An encrypted file can be tracked in the repo and decrypted by an administrator directly into a restricted service file.

## System packages, firewall and Crucial mount

Run on Ubuntu. The installer adds signed Tailscale packages, a signature-verified Forgejo binary and the backup units. [Tailscale 26.04 packages](https://pkgs.tailscale.com/stable/#ubuntu-resolute) · [Forgejo download and signature](https://forgejo.org/download/)

```bash
sudo /bin/bash ~/dotfiles/hosts/ubuntu-server/install-services.sh
sudo tailscale up
tailscale status
findmnt --mountpoint /mnt/crucial -o SOURCE,UUID,TARGET,FSTYPE,OPTIONS
findmnt --fstab --evaluate --mountpoint /mnt/crucial
ip -4 route show scope link
sudo ufw status verbose
```

Keep the existing UUID-backed `/mnt/crucial` entry and its verified upgrade backup. Confirm the LAN is `192.168.1.0/24` and SSH is on port 22 before applying this firewall block. Keep the current session open and test a new SSH login from the Mac after enabling it. In Tailscale, allow this server's TCP 22, 443 and 8443 only to the intended users or devices. [Ubuntu firewall guide](https://ubuntu.com/server/docs/how-to/security/firewalls/) · [Tailscale access controls](https://tailscale.com/docs/features/access-control)

```bash
sudo ufw allow from 192.168.1.0/24 to any port 22 proto tcp
sudo ufw allow in on tailscale0 to any port 22 proto tcp
sudo ufw default deny incoming
sudo ufw enable
sudo ufw status verbose
```

On an existing Ubuntu installation, use the SSH helper to apply key-only authentication. Keep the current session open and test fresh connections from the Mac over both Tailscale and the LAN. The script validates the effective OpenSSH configuration before any reload. [Ubuntu OpenSSH guide](https://ubuntu.com/server/docs/how-to/security/openssh-server/)

```bash
sudo /bin/bash ~/dotfiles/hosts/ubuntu-server/configure-ssh.sh
```

## Forgejo and Nextcloud

The Forgejo setup generates the SQLite database and a temporary password for `joseph`. Sign in, set a new password, and add your Git SSH key in Forgejo settings. Forgejo listens on loopback and Tailscale serves it over HTTPS. [Forgejo binary installation](https://forgejo.org/docs/latest/admin/installation/binary/) · [Tailscale Serve](https://tailscale.com/docs/reference/tailscale-cli/serve)

```bash
sudo /bin/bash ~/dotfiles/hosts/ubuntu-server/configure-forgejo.sh
sudo tailscale serve --bg --https=443 http://127.0.0.1:3000
```

Use the official Nextcloud snap on Ubuntu. The firewall and tailnet policy above should be active before installing. Keep its default data directory so the backup export includes uploaded documents. Set the admin password interactively. [Nextcloud snap configuration](https://github.com/nextcloud-snap/nextcloud-snap)

```bash
sudo snap install nextcloud
sudo snap set nextcloud ports.http=8080
/bin/bash <<'BASH'
set -euo pipefail
read -r -s -p 'New Nextcloud admin password: ' password </dev/tty
printf '\n'
test -n "$password"
sudo nextcloud.manual-install joseph "$password"
BASH
```

Give Nextcloud its own HTTPS port on the same tailnet hostname. The setup uses a loopback Caddy proxy to add HSTS and send CalDAV and CardDAV discovery to the HTTPS DAV endpoint. Sign in from your browser and use this address in the Nextcloud sync client. [Nextcloud reverse proxy guide](https://docs.nextcloud.com/server/stable/admin_manual/configuration_server/reverse_proxy_configuration.html)

```bash
(
  set -eo pipefail
  dns=$(tailscale status --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))')
  test -n "$dns"
  sudo nextcloud.occ config:system:set trusted_domains 1 --value="$dns:8443"
  sudo nextcloud.occ config:system:set trusted_proxies 0 --value=127.0.0.1
  sudo nextcloud.occ config:system:set overwritehost --value="$dns:8443"
  sudo nextcloud.occ config:system:set overwriteprotocol --value=https
  sudo nextcloud.occ config:system:set overwrite.cli.url --value="https://$dns:8443"
  bash "$HOME/dotfiles/hosts/ubuntu-server/server-setup.sh" nextcloud-proxy
  tailscale serve status
  printf 'Nextcloud is at https://%s:8443/\n' "$dns"
)
```

On an existing Nextcloud setup, run the `nextcloud-proxy` command by itself to switch port `8443` to the new proxy after the local checks pass. Its HTTPS URL stays the same.

## Backblaze B2 and failure alerts

Create a private Backblaze B2 bucket and a bucket-scoped application key with read and write access. Use its S3-compatible endpoint. Create a daily Healthchecks.io check with a notification destination and an interval that allows for backup duration. Keep the ping URL private. [restic with B2](https://restic.readthedocs.io/en/stable/030_preparing_a_new_repo.html#backblaze-b2) · [Healthchecks failure signals](https://healthchecks.io/docs/signaling_failures/)

Run on Ubuntu. Supply a repository URL such as `s3:https://s3.us-west-004.backblazeb2.com/YOUR-BUCKET/joseph-workstation`, your actual B2 region, and the new application key. The script records the volume currently serving `~/github`, which is the Sabrent root filesystem at the time of setup. If you move the repos to another volume, update the recorded UUID and reload systemd.

```bash
sudo /bin/bash ~/dotfiles/hosts/ubuntu-server/configure-backup.sh
sudo systemctl start joseph-backup.service
sudo /usr/local/sbin/joseph-restic snapshots --tag joseph-server
```

If repository initialization fails after the credential files are written, review those files with `sudoedit`, then retry `sudo /usr/local/sbin/joseph-restic init`. For an existing repository, confirm the password and access with `snapshots` first.

Test an off-site restore before enabling the timer. Put a test file in Nextcloud before the first backup to exercise the document restore. The scratch restore includes a Forgejo SQLite integrity check and the Nextcloud export. A full Nextcloud application import belongs on a separate test instance because `nextcloud.import` replaces the target data. [Nextcloud export and import](https://github.com/nextcloud-snap/nextcloud-snap/wiki/Export-and-Import)

```bash
(
  set -e
  restore_dir=$(sudo mktemp -d /var/tmp/joseph-restore.XXXXXXXX)
  sudo /usr/local/sbin/joseph-restic restore latest --host "$(hostname)" --tag joseph-server \
    --target "$restore_dir" --include /var/backups/joseph-server/forgejo.tar \
    --include /var/snap/nextcloud/common/backups
  sudo tar -xpf "$restore_dir/var/backups/joseph-server/forgejo.tar" -C "$restore_dir"
  integrity=$(sudo sqlite3 -readonly "$restore_dir/var/lib/forgejo/data/forgejo.db" 'PRAGMA integrity_check;')
  test "$integrity" = ok
  sudo find "$restore_dir/var/snap/nextcloud/common/backups" -maxdepth 3 -type f | head -n 30
  printf 'Forgejo SQLite verified. Review the restored Nextcloud export at %s\n' "$restore_dir"
)
```

### Add the local LinuxStorage repository

Mount the ext4 `LinuxStorage` volume (UUID `d1798500-c15e-4005-8919-e6b1b9459a13`) at `/mnt/linuxstorage`. Initialize the restic repository once at `/mnt/linuxstorage/restic-joseph`. Use the password you set at initialization in the configuration script below.

After the current backup has finished, run this on Ubuntu from the GitHub checkout. It verifies the local credentials, installs the revised job, and starts a background run. The job exports Forgejo and Nextcloud once, then backs up the same files to LinuxStorage and B2. It attempts B2 even if LinuxStorage fails, and Healthchecks receives a failure signal if either destination fails.

```bash
(
  set -e
  state=$(systemctl show -p ActiveState --value joseph-backup.service)
  case "$state" in
    inactive|failed) ;;
    *) printf 'Wait for the current backup to finish (state: %s).\n' "$state"; exit 1 ;;
  esac
  host_dir="$HOME/dotfiles/hosts/ubuntu-server"
  sudo /bin/bash "$host_dir/configure-local-backup.sh"
  sudo install -m 0700 "$host_dir/backup/joseph-server-backup" /usr/local/sbin/joseph-server-backup
  sudo install -m 0644 "$host_dir/systemd/joseph-backup.service" /etc/systemd/system/joseph-backup.service
  sudo systemctl daemon-reload
  sudo systemctl start --no-block joseph-backup.service
)
sudo journalctl -fu joseph-backup.service
```

After the job succeeds, exit the log viewer with **Ctrl-C** and check both snapshot lists. Confirm the HDD snapshot by restoring a sample archive to a temporary directory. The B2 restore check above verifies the off-site copy.

```bash
(
  set -e
  local_repo=/mnt/linuxstorage/restic-joseph
  password_file=/etc/restic-joseph/local-password
  sudo /usr/local/sbin/joseph-restic snapshots --tag joseph-server
  sudo restic --repo "$local_repo" --password-file "$password_file" snapshots --tag joseph-server
  restore_dir=$(sudo mktemp -d /var/tmp/joseph-local-restore.XXXXXXXX)
  sudo restic --repo "$local_repo" --password-file "$password_file" restore latest \
    --tag joseph-server --target "$restore_dir" --include /var/backups/joseph-server/forgejo.tar
  sudo tar -tf "$restore_dir/var/backups/joseph-server/forgejo.tar" >/dev/null
  printf 'HDD restore verified at %s\n' "$restore_dir"
)
```

After checking the restores and confirming the Healthchecks notification channel, enable the nightly timer. It runs at 03:15 server time with up to ten minutes of randomized delay. Both backup destinations run under systemd even when nobody is logged in.

Run `verify-restores` at any time to recheck the latest tagged snapshot from LinuxStorage and B2. Each configured check selects and pins a snapshot ID, restores `/etc/fstab` into its own fresh disposable directory, verifies it, and records the attempt under `/var/lib/server-status/restores/`. The root-owned JSON receipts contain only attempt/result times and snapshot IDs; the directory is readable by the dashboard account. A failed check leaves the previous successful snapshot receipt intact. Overlapping checks are refused, and an interrupted check cleans its temporary restore and records the interruption. `enable-timer` runs the same checks before enabling the timer; when local credentials are absent, B2 alone is required as before. This is an explicit action and adds no restore schedule.

```bash
bash ~/dotfiles/hosts/ubuntu-server/server-setup.sh verify-restores
```

```bash
sudo systemctl enable --now joseph-backup.timer
systemctl list-timers joseph-backup.timer
```

## Workstation apps and VS Code

The Ubuntu Home Manager profile installs GitHub CLI (`gh`), DuckDB, Proton Pass, Proton Mail, Proton Drive CLI, and code-server. Setup installs PostgreSQL and Proton VPN from APT. Sign in to the Proton apps as needed and connect Proton VPN from the GNOME desktop when you want it. [Proton VPN for Ubuntu](https://protonvpn.com/support/linux-vpn-debian-ubuntu) · [Proton Drive CLI](https://proton.me/support/drive-cli)

On an already configured server, apply these defaults from your Ubuntu checkout.

```bash
bash ~/dotfiles/hosts/ubuntu-server/server-setup.sh workstation
```

Open the HTTPS URL on port `9443` from a tailnet device. code-server runs as `joseph`, listens on loopback, and starts even when you're logged out. Use the generated password in `~/.config/code-server/config.yaml` at the login screen. [code-server access guide](https://coder.com/docs/code-server/guide)

The backup script can include a PostgreSQL database named `research` once that database exists and root creates `/etc/restic-joseph/include-research-db`.

## Private service directory

Clone your private Forgejo server-directory repository into ~/github/server-directory and run the server-directory action of server-setup.sh. The user service starts at boot with linger enabled, serves on loopback port 8093, and publishes through private Tailscale HTTPS port 14443. The source checkout is included in the existing home-directory backup.

## Optional Home Assistant and AdGuard Home

Run `bash ~/dotfiles/hosts/ubuntu-server/server-setup.sh smart-home` as `joseph` on Ubuntu. [Setup, login, DNS rollout, and recovery](smart-home/README.md)

## Optional BookStack

Run the following command as `joseph` on Ubuntu. It installs BookStack and MariaDB, adds BookStack to the existing nightly backup job, and verifies the private HTTPS endpoint on port 11443. [BookStack login, maintenance, and recovery](bookstack/README.md)

```bash
bash ~/dotfiles/hosts/ubuntu-server/server-setup.sh bookstack
```

## Optional Jenkins controller

On Ubuntu, this action installs Java 21 and the Jenkins LTS package, then enables the dedicated `jenkins` service. Its web interface binds to `127.0.0.1:8090`. [Jenkins Linux installation](https://www.jenkins.io/doc/book/installing/linux/)

```bash
bash ~/dotfiles/hosts/ubuntu-server/server-setup.sh jenkins
```

On the Mac, connect to Tailscale and open an SSH tunnel. Keep it running while using [the Jenkins web interface](http://127.0.0.1:8090/).

```bash
ssh -N -o ExitOnForwardFailure=yes -L 127.0.0.1:8090:127.0.0.1:8090 joseph@joseph-workstation
```

At first sign-in, the setup wizard asks for the initial unlock password. Read it in your Ubuntu terminal, enter it in the wizard, and create your administrator account.

```bash
sudo cat /var/lib/jenkins/secrets/initialAdminPassword
```
