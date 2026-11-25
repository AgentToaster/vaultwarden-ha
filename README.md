# Vaultwarden HA on two Raspberry Pi 4s

This repository describes a security-focused, **active/passive** Vaultwarden deployment on two Raspberry Pi 4s in separate locations. Docker Compose runs Vaultwarden and Caddy on the active Pi. The standby Pi receives encrypted, append-only Borg backups over a WireGuard tunnel. Only one Vaultwarden instance is writable at a time.

This is a **warm standby with operator-driven failover**, not automatic or zero-downtime HA. DNS changes, restoring the latest backup, and starting the standby take time; clients may need to reconnect. The scheduled backup interval sets the approximate recovery point (up to 15 minutes, plus backup delay). This tradeoff is intentional: Vaultwarden's SQLite database is not replicated between independent writers, and attempting to run two writable copies risks data loss or split-brain.

## What you need

- Two Raspberry Pi 4s (4 GB RAM or more recommended), official power supplies, active cooling, and a wired Ethernet connection at each site.
- A USB 3 SSD for each Pi. Do not keep the live database or backup repository on a microSD card.
- Two independent Internet connections with reachable public IPv4 addresses (not CGNAT), and routers that can forward ports.
- A domain name and DNS provider where you can update one `A` record. Use a DNS-only record, not a proxy. Do not publish an `AAAA` record unless both sites have working, tested IPv6 firewall and failover.
- A laptop or workstation for initial setup and emergency administration.

Use the latest supported 64-bit Raspberry Pi OS Lite release. Keep both Pis in separate locked locations; enable full-disk encryption if you can reliably unlock and recover the disks after a power outage. A UPS and router/modem backup at each site improve availability.

## Architecture and security decisions

- **One active writer:** the public hostname resolves to exactly one site. Never publish both site IPs as ordinary DNS `A` records.
- **Backups, not live database replication:** Borg encrypts snapshots and the standby SSH key is restricted to an append-only Borg server command. The primary can add backups but cannot use that key to delete old archives.
- **Manual promotion:** a human confirms the primary is unavailable, restores the standby, then moves DNS. Do not automatically promote on a health-check failure; a network partition could otherwise create two writers.
- **TLS at Caddy:** Caddy obtains and renews certificates using public HTTP/HTTPS. Vaultwarden is reachable only from Caddy on the private Docker network.
- **Small attack surface:** registrations and invitations are disabled after initial account creation. Do not configure Vaultwarden's admin panel or expose SSH to the Internet. Host firewall, SSH keys, router port forwards, container capability restrictions, and prompt patching are required.
- **Independent recovery material:** the Borg passphrase and admin SSH access must be recoverable without the Vaultwarden service itself. Store them in an offline emergency kit or another trusted password manager.

Vaultwarden is a community implementation, not the official Bitwarden server. Review its release/security notices and test restores before storing critical secrets.

## 1. Prepare both Raspberry Pis

Repeat this section at **both** locations. Substitute the values in angle brackets; do not copy the brackets.

1. Install the latest 64-bit Raspberry Pi OS Lite to an SSD using Raspberry Pi Imager. Set a unique hostname (`vw-a` and `vw-b`), a non-default administrator account, locale, and a strong password. Enable SSH, but use key authentication for routine access.
2. Connect Ethernet, assign a DHCP reservation in each router, boot, and connect from your admin workstation:

   ```sh
   ssh <admin-user>@<pi-lan-ip>
   ```

3. Update the OS and install required tools:

   ```sh
   sudo apt update
   sudo apt full-upgrade -y
   sudo apt install -y ca-certificates curl gnupg ufw wireguard borgbackup
   sudo reboot
   ```

4. On your workstation, create an SSH key if needed (`ssh-keygen -t ed25519`) and install its public key for the Pi administrator with `ssh-copy-id <admin-user>@<pi-lan-ip>`. Open a second SSH session and verify key login before continuing.
5. Harden SSH on each Pi:

   ```sh
   sudo tee /etc/ssh/sshd_config.d/99-vaultwarden-hardening.conf >/dev/null <<'EOF'
   PermitRootLogin no
   PubkeyAuthentication yes
   PasswordAuthentication no
   KbdInteractiveAuthentication no
   AllowUsers <admin-user> borg
   EOF
   sudo sshd -t
   sudo systemctl reload ssh
   ```

   Replace `<admin-user>` before running. The `borg` account is only needed on the standby; remove it from `AllowUsers` on the active Pi if desired. Keep the existing SSH session open and verify a new key-authenticated session before disconnecting.

6. Connect and mount the SSD at `/srv/vaultwarden-ha`, using a stable filesystem UUID in `/etc/fstab`. Use ext4 and mount with `defaults,noatime`; test with `sudo mount -a`. Create the application data directory on both Pis:

   ```sh
   sudo chmod 755 /srv/vaultwarden-ha
   sudo install -d -o root -g root -m 700 /srv/vaultwarden-ha/data
   ```

   The Vaultwarden container runs with reduced capabilities and writes its state here. The standby's Borg repository is stored at `/srv/vaultwarden-ha/borg/vaultwarden` on the same SSD. Prevent Docker from starting containers before the SSD is mounted: run `sudo systemctl edit docker.service` and add a drop-in with `[Unit]` followed by `RequiresMountsFor=/srv/vaultwarden-ha` on both Pis. Then run `sudo systemctl daemon-reload`. Confirm the mount is present before starting Docker or the application.

## 2. Install Docker Engine on both Pis

Use Docker's official Debian repository (not an unverified convenience script). For 64-bit Raspberry Pi OS, add Docker's Debian repository and install the Compose plugin:

```sh
sudo install -m 0755 -d /etc/apt/keyrings
sudo curl -fsSL https://download.docker.com/linux/debian/gpg \
  -o /etc/apt/keyrings/docker.asc
sudo chmod a+r /etc/apt/keyrings/docker.asc
echo \
  "deb [arch=arm64 signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian \
  $(. /etc/os-release && echo "$VERSION_CODENAME") stable" |
  sudo tee /etc/apt/sources.list.d/docker.list >/dev/null
sudo apt update
sudo apt install -y git docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
sudo systemctl enable --now docker
sudo docker version
sudo docker compose version
```

Do not add the administrator account to the `docker` group: Docker access is effectively root access. Use `sudo docker ...`.

## 3. Establish the private site-to-site WireGuard link

Choose a private subnet not used at either site or by remote clients (example: `10.77.0.0/30`). Example addresses are Pi A `10.77.0.1` and Pi B `10.77.0.2`; replace both public endpoint addresses below with the sites' stable public IPs.

On each Pi, generate and record its public key. Keep the private key secret:

```sh
sudo sh -c 'umask 077; wg genkey > /etc/wireguard/privatekey; wg pubkey < /etc/wireguard/privatekey > /etc/wireguard/publickey'
sudo cat /etc/wireguard/publickey
```

Create `/etc/wireguard/wg0.conf` on Pi A:

```ini
[Interface]
Address = 10.77.0.1/30
ListenPort = 51820
PrivateKey = <contents of Pi A /etc/wireguard/privatekey>

[Peer]
PublicKey = <Pi B public key>
AllowedIPs = 10.77.0.2/32
Endpoint = <Pi B public IP>:51820
PersistentKeepalive = 25
```

On Pi B, use the reversed addresses/keys:

```ini
[Interface]
Address = 10.77.0.2/30
ListenPort = 51820
PrivateKey = <contents of Pi B /etc/wireguard/privatekey>

[Peer]
PublicKey = <Pi A public key>
AllowedIPs = 10.77.0.1/32
Endpoint = <Pi A public IP>:51820
PersistentKeepalive = 25
```

Protect and start the tunnel on each Pi:

```sh
sudo chmod 600 /etc/wireguard/wg0.conf
sudo systemctl enable --now wg-quick@wg0
sudo wg show
```

At each router, forward **UDP 51820 only** to that site's Pi. Do not forward SSH. Confirm the tunnel handshake and `ping -c 3 10.77.0.2` from Pi A (and the reverse from Pi B) before continuing. Use the actual peer tunnel IP in firewall rules below.

## 4. Configure the host firewalls and routers

On both Pis, replace `<LAN-CIDR>` with that site's admin LAN (for example `192.168.10.0/24`) and `<PEER-WG-IP>` with the other Pi's WireGuard address. Set up and verify the SSH allow rules **before** enabling UFW:

```sh
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw allow from <LAN-CIDR> to any port 22 proto tcp
sudo ufw allow from <PEER-WG-IP> to any port 22 proto tcp
sudo ufw allow 51820/udp
sudo ufw allow 80/tcp
sudo ufw enable
sudo ufw status verbose
```

On the **active** Pi only, after initial account setup in the next section, add:

```sh
sudo ufw allow 443/tcp
```

Keep the standby's 443 closed until it is promoted.

At each router, configure DHCP reservations and forward UDP 51820 to its Pi. On the active site's router, forward TCP 80 and 443 to the active Pi after initial setup. Do not forward TCP 22, database ports, or Docker ports. Configure equivalent 80/443 forwards at the standby router, but keep the standby service stopped until failover. If either provider changes public IPs, update WireGuard endpoints and DNS.

**Docker publishes ports using its own packet-filter rules, which may bypass UFW.** Treat the router's port-forward rules as the Internet-facing boundary and do not assume a UFW deny rule blocks a published container port. If you need host-level filtering of published ports, add and test rules in Docker's `DOCKER-USER` chain separately.

## 5. Prepare the standby-only encrypted backup repository

Do this on **Pi B** (the standby). Create a dedicated account and an append-only repository directory:

```sh
sudo useradd --system --create-home --home-dir /var/lib/borg --shell /bin/sh borg
sudo passwd borg
sudo install -d -o root -g root -m 755 /srv/vaultwarden-ha/borg
sudo install -d -o borg -g borg -m 700 /srv/vaultwarden-ha/borg/vaultwarden
sudo install -d -o borg -g borg -m 700 /var/lib/borg/.ssh
sudo touch /var/lib/borg/.ssh/authorized_keys
sudo chown borg:borg /var/lib/borg/.ssh/authorized_keys
sudo chmod 600 /var/lib/borg/.ssh/authorized_keys
```

On **Pi A**, generate a dedicated SSH key for backup writes. Use a passphrase only if you can configure unattended use safely; Borg encryption protects archive contents independently:

```sh
sudo install -d -m 700 /etc/vaultwarden-ha
sudo ssh-keygen -t ed25519 -N '' -f /etc/vaultwarden-ha/borg-ssh
sudo cat /etc/vaultwarden-ha/borg-ssh.pub
```

Verify Pi B's SSH host-key fingerprint through its local console or another trusted channel. Then add this **single line** to Pi B's `/var/lib/borg/.ssh/authorized_keys`, replacing the public key:

```text
command="borg serve --append-only --restrict-to-repository /srv/vaultwarden-ha/borg/vaultwarden",restrict ssh-ed25519 <Pi A borg public key> vaultwarden-backup
```

Set a long random password for this account and keep it offline; SSH password authentication is disabled on both Pis. The forced command and append-only mode prevent the Pi A key from opening a shell or deleting existing archives. Do not reuse this key for administration.

On Pi B's local console, get the SSH host-key fingerprint with `sudo ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`. On Pi A, connect and compare the displayed fingerprint with the value verified through Pi B's trusted local console before accepting it:

```sh
sudo ssh -i /etc/vaultwarden-ha/borg-ssh borg@10.77.0.2
```

The command should fail to provide a shell because the key is restricted. Instead, test the Borg connection and initialize it (choose a long, unique passphrase and record it offline):

```sh
sudo env BORG_RSH='ssh -i /etc/vaultwarden-ha/borg-ssh -o IdentitiesOnly=yes' \
  borg init --encryption=repokey-blake2 borg@10.77.0.2:/srv/vaultwarden-ha/borg/vaultwarden
```

When prompted, enter the Borg passphrase. Save it in an offline emergency kit; do not put it in this repository or rely only on Vaultwarden to retrieve it.

Create `/etc/vaultwarden-ha/backup.env` on Pi A. Use an editor so the passphrase is not included in shell history or process arguments:

```sh
sudo install -o root -g root -m 600 /dev/null /etc/vaultwarden-ha/backup.env
sudoedit /etc/vaultwarden-ha/backup.env
sudo chown root:root /etc/vaultwarden-ha/backup.env
sudo chmod 600 /etc/vaultwarden-ha/backup.env
```

Enter these settings in the editor, replacing the WireGuard address and passphrase:

```ini
BORG_REPO=borg@10.77.0.2:/srv/vaultwarden-ha/borg/vaultwarden
BORG_PASSPHRASE=<a long unique Borg passphrase>
BORG_RSH="ssh -i /etc/vaultwarden-ha/borg-ssh -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes"
```

Use the actual WireGuard address for Pi B. Make sure Pi B's verified SSH host key is in root's `/root/.ssh/known_hosts`; do not blindly trust an unverified `ssh-keyscan` result.

## 6. Deploy Vaultwarden and Caddy on Pi A

Clone this private repository on both Pis, but only start the stack on Pi A:

```sh
sudo git clone https://github.com/AgentToaster/vaultwarden-ha.git /opt/vaultwarden-ha
sudo cp /opt/vaultwarden-ha/.env.example /opt/vaultwarden-ha/.env
sudo chown -R root:root /opt/vaultwarden-ha
sudo chmod 600 /opt/vaultwarden-ha/.env
```

Edit `/opt/vaultwarden-ha/.env` and set `DOMAIN` to the hostname you control. Keep the current explicit image versions, or replace them only after checking the upstream release notes and image availability for ARM64. Review changes before upgrading. Keep `/opt/vaultwarden-ha/.env` private and never commit it.

On Pi A, confirm the DNS `A` record for the hostname points only to Pi A's public IP. For initial certificate issuance, forward TCP 80 from the active router to Pi A, but **do not yet forward TCP 443**. Caddy can obtain its certificate using the HTTP challenge. On your admin workstation, temporarily add a hosts-file entry mapping `<your-domain>` to Pi A's LAN address, then browse to `https://<your-domain>` over the LAN. This ensures public clients cannot reach the open signup window. Remove the hosts-file entry after setup.

Initialize the stack and obtain a certificate:

```sh
cd /opt/vaultwarden-ha
sudo docker compose config
sudo docker compose pull
sudo docker compose up -d
sudo docker compose ps
sudo docker compose logs --tail=100 caddy vaultwarden
```

If needed, wait for Caddy to obtain its certificate and check `https://<your-domain>` from the allowed admin IP.

Create the first Vaultwarden account while the router blocks public HTTPS:

1. Edit `.env` on Pi A to set `SIGNUPS_ALLOWED=true`, then run `sudo docker compose up -d`.
2. From the admin workstation on the local network, create the first account using a unique, long master passphrase. Immediately enable a strong second factor in the client.
3. Set `SIGNUPS_ALLOWED=false` in `.env`, run `sudo docker compose up -d`, and verify registration is closed.
4. Remove the hosts-file entry and enable the active router's TCP 443 forward to Pi A. Keep `sudo ufw allow 443/tcp` in place for host policy, but remember that the router—not UFW—is the boundary for Docker-published ports.
5. Verify the vault and browser/mobile clients work from outside the admin network.

Keep invitations disabled. If you need additional accounts, use an explicitly time-limited, source-IP-restricted enrollment window, then disable signups again. Do not enable the admin page for routine operation.

## 7. Install scheduled backups on Pi A

Copy the included backup script and systemd units into place:

```sh
sudo chmod 700 /opt/vaultwarden-ha/backup.sh
sudo install -o root -g root -m 644 /opt/vaultwarden-ha/vaultwarden-backup.service /etc/systemd/system/
sudo install -o root -g root -m 644 /opt/vaultwarden-ha/vaultwarden-backup.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now vaultwarden-backup.timer
sudo systemctl start vaultwarden-backup.service
sudo systemctl status vaultwarden-backup.service
sudo journalctl -u vaultwarden-backup.service --no-pager -n 100
```

Each backup briefly stops Vaultwarden to copy a consistent SQLite database and all attachments to a local staging directory, then restarts it before encrypted transfer. Measure the stop duration with your real data and Internet link; the copy must finish quickly enough for your availability needs. Borg deduplicates unchanged data. The 15-minute timer is the target interval, not a guarantee if the standby is offline or a backup is still running.

On Pi B, verify the first archive is present using the local repository:

```sh
sudo borg list /srv/vaultwarden-ha/borg/vaultwarden
```

The append-only SSH key cannot prune old archives. Monitor disk space on Pi B. Periodically, from Pi B's trusted local console, prune with a separately controlled maintenance process and the Borg passphrase. For example, after confirming you have recent, restorable archives:

```sh
sudo borg prune --list \
  --keep-hourly=24 --keep-daily=14 --keep-weekly=8 --keep-monthly=12 \
  /srv/vaultwarden-ha/borg/vaultwarden
sudo borg compact /srv/vaultwarden-ha/borg/vaultwarden
```

Both commands prompt for the Borg passphrase. Never put it directly on a command line. Never prune the only good backup. Periodically test `borg check` and perform a full restore to a separate directory or spare media. A backup that has not been restored in a test is not a verified recovery plan.

## 8. Configure public DNS and verify service

Set one DNS-only `A` record for the vault hostname to Pi A's public IPv4 address. Use a short TTL such as 60 seconds, while understanding that resolvers and clients may cache longer. Do not configure an `AAAA` record unless IPv6 is deliberately enabled at both sites and tested end to end.

From outside both locations:

- Confirm HTTPS presents a valid certificate and the vault is usable.
- Confirm HTTP redirects to HTTPS.
- Confirm new public signups are disabled.
- Confirm ports 80/443 are the only public application ports; SSH, WireGuard peers, Borg, and Docker APIs are not exposed except as specifically allowed above.
- Confirm backups continue on schedule, the timer is enabled, and Pi B has enough free SSD space.

## 9. Failover to Pi B

Do not promote Pi B just because the primary cannot be reached from one client. Confirm Pi A is actually down or fenced off; if possible, stop its Vaultwarden stack or disconnect its WAN before promotion. This prevents two writable instances.

1. Record the last successful Borg archive time and the DNS record's current value.
2. On Pi B, install/checkout the same reviewed project revision under `/opt/vaultwarden-ha`, copy `.env.example` to `.env`, set the same domain and `DATA_DIR`, and keep `SIGNUPS_ALLOWED=false`. Do not start the stack yet.
3. Restore the most recent archive into Pi B's data directory. Use the offline Borg passphrase and verify the archive before extraction:

   ```sh
   sudo install -d -m 700 /srv/vaultwarden-ha/data
   sudo borg list /srv/vaultwarden-ha/borg/vaultwarden
   sudo borg extract \
     --destination /srv/vaultwarden-ha/data \
     /srv/vaultwarden-ha/borg/vaultwarden::<archive-name>
   ```

   Check that `db.sqlite3` and the attachment directories exist in `/srv/vaultwarden-ha/data`. If the archive layout differs, inspect it with `borg list --short /srv/vaultwarden-ha/borg/vaultwarden::<archive-name>` before starting the service; never start on an empty data directory.

4. Enable HTTPS at Pi B: `sudo ufw allow 443/tcp`. Confirm the router forwards ports 80/443 to Pi B, and that WireGuard and SSH administration are working.
5. Start the stack and inspect logs:

   ```sh
   cd /opt/vaultwarden-ha
   sudo docker compose config
   sudo docker compose pull
   sudo docker compose up -d
   sudo docker compose ps
   sudo docker compose logs --tail=100 caddy vaultwarden
   ```

6. Update the DNS `A` record to Pi B's public IP. Test externally, confirm the account data is current, and document the new active site.
7. Leave Pi A fenced off until it is explicitly rebuilt as the new standby. Before returning it to service, replace its old data with a verified copy from the new primary; never reconnect an old writable copy.

## 10. Routine maintenance and recovery tests

- Apply OS security updates promptly; reboot when required. For application updates, review Vaultwarden/Caddy release notes, update exact image tags in `.env`, pull images, and recreate during a maintenance window. Take and verify a Borg backup first.
- Keep the standby OS, Docker, WireGuard, Compose files, firewall rules, and DNS access current. The standby should normally have no Vaultwarden/Caddy containers running.
- Test promotion and full restoration at least quarterly using a separate hostname or isolated environment. Verify vault records, attachments, DNS/TLS behavior, and measured recovery time; do not test by allowing both sites to serve writes to the production hostname.
- Check UFW, router port forwards, systemd backup status, Borg archive age, SSD health, free space, and Pi temperatures regularly.
- Rotate SSH keys and Borg credentials if either Pi or its storage is lost. Rebuild compromised hosts from trusted media; do not assume reinstalling containers removes a host compromise.
- Keep an offline copy of this runbook, DNS/provider recovery instructions, WireGuard peer details, SSH recovery keys, and Borg passphrase. Restrict access to this private GitHub repository and enable MFA/passkeys and recovery codes on the GitHub account.

## Repository contents

- `compose.yaml` — hardened Docker Compose stack for the active Pi.
- `Caddyfile` — HTTPS reverse proxy configuration.
- `.env.example` — non-secret starting point; copy to the ignored `.env`.
- `backup.sh` and systemd units — periodic encrypted backup to the standby Borg repository.

Secrets, live Vaultwarden data, Caddy certificates, and backup credentials must never be committed.
