# BookStack

From the Mac, replace `your-server` with the Ubuntu host’s Tailscale DNS name and run the installer. Enter the Ubuntu sudo password at the terminal prompt.

```sh
ssh -t joseph@your-server 'bash ~/dotfiles/hosts/ubuntu-server/server-setup.sh bookstack'
```

The installer runs BookStack and MariaDB in Docker Compose. BookStack listens on `127.0.0.1:8091`. MariaDB is reachable only on the Compose network. After the database, cache and session checks pass and the initial administrator is configured, Tailscale Serve publishes the private HTTPS login page. The installer prints the login URL.

To sign in for the first time, read the generated credentials in your own terminal.

```sh
ssh -t joseph@your-server 'sudo cat /etc/bookstack/initial-admin-credentials'
```

The default account receives a random password during setup. You can change the password and email in BookStack. On an existing installation the file can instead indicate that an administrator already existed. Rerunning setup preserves the stored application key and database passwords.

## Operation

The project lives in `/opt/bookstack`. Both containers use `restart: unless-stopped`, and the installer enables Docker at boot. To inspect them or follow their logs on Ubuntu, run the commands below.

```sh
cd /opt/bookstack
sudo docker compose ps
sudo docker compose logs --tail 80
```

The Compose file pins each image to a version. For an upgrade, verify a current backup, change the image tag in dotfiles, and run the BookStack action again. [BookStack updates](https://www.bookstackapp.com/docs/admin/updates/)

## Backup and recovery

After setup, the nightly host backup captures BookStack in `/var/backups/joseph-server/bookstack.tar` and includes the archive in its configured Restic destinations. The archive contains the logical database dump (`bookstack.sql`), uploads and configuration in `var/lib/bookstack/bookstack-config`, Compose files, and private credentials in `etc/bookstack`. The backup briefly stops the web app while copying uploads and dumping the database, then starts it again before uploading the archive. A failed BookStack export marks the job failed and the other host data still goes to both configured destinations. Keep the archive private. The application key is needed for encrypted data. [BookStack backup and restore](https://www.bookstackapp.com/docs/admin/backup-restore/)

To recover, use the host's `recover local` or `recover b2` action and extract the BookStack archive into a private staging directory. Work on an empty destination with the same pinned image versions. Restore the Compose files, BookStack application data, and credentials to their original paths before starting the app. Create the dedicated `bookstack` system user and group with the UID and GID recorded in the restored Compose `.env`, or update `.env` and the restored data ownership together. Keep `/etc/bookstack` private to root.

In a root shell on the recovery host, start the database alone. After MariaDB accepts connections, import the staged SQL and start the BookStack setup action as `joseph` to verify the application and publish its private route.

```sh
cd /opt/bookstack
docker compose up -d db
docker compose exec -T db sh -c 'export MYSQL_PWD="$MYSQL_PASSWORD"; exec mariadb --user="$MYSQL_USER" "$MYSQL_DATABASE"' < /path/to/staging/bookstack.sql
```

Verify that you can sign in, open an existing page and download one of its attachments. Keep the original snapshot until those checks succeed.
