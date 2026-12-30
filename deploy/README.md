# Deployment on Proxmox (LXC)

The server is a single native program plus the web UI. No Docker, no Dart SDK and no Node.js are
needed on the target. It runs as a systemd service under its own system user.

## 1. Create the container

In the Proxmox web UI: **Create CT**

| Setting | Value |
|---|---|
| Template | Debian 12 or 13 (standard) |
| Unprivileged container | yes |
| Nesting | yes (Options → Features; default for new CTs) — enables the service sandbox |
| CPU / RAM / Disk | 1 core, 512 MB, 4 GB |
| Network | DHCP or a fixed IP in your LAN |

Start the container and open its console (or `pct enter <id>` on the Proxmox host).

## 2. Install

```sh
apt update && apt install -y curl ca-certificates
curl -fsSLO https://raw.githubusercontent.com/StefanRiese/lumo/main/deploy/install.sh
bash install.sh
```

The script

1. downloads the latest release from GitHub and checks its SHA-256 checksum,
2. creates the system user `lumo`,
3. installs the program to `/opt/lumo`,
4. installs `avahi-daemon`, so the container is reachable by name: `http://<hostname>.local:8080`,
   e.g. `http://lumo.local:8080` for a container named `lumo`, and announces the server as the
   service `_lumo._tcp` so the Home Assistant integration finds it by itself (`SKIP_AVAHI=1`
   skips both),
5. installs and starts the systemd service `lumo` and checks that it answers,
6. prints the **setup link** `http://<container-ip>:8080/einrichtung?token=…`.

Open the setup link in a browser: choose the school, enter the Schulportal login („Anmeldung
prüfen“ tests it) and a password for the web UI. The web UI then opens, logged in. Later
changes and more children: *Einstellungen* in the web UI (tab *+ Kind*).

The setup link only works until the setup is done; it is also in the log
(`journalctl -u lumo`) and in `/var/lib/lumo/setup-token`.
Without the token nobody else in the network can take over the unconfigured server.

Alternatively, `install.sh` asks in the terminal whether to enter the credentials there; they
are written to `/etc/lumo/config.env` (readable by root only). On a new installation the
Schulportal login in `config.env` becomes the first account on the first start (read once, then
ignored); the accounts are managed in the web UI. `bash /opt/lumo/deploy/install.sh --configure`
does that again later (for the web password; it no longer asks for the Schulportal login of
an installation that is set up).

**Where settings live:** settings made in the web UI are stored in the database
(`/var/lib/lumo/lumo.db`) and take precedence over `config.env`.
`install.sh --configure` hands the keys it writes back to `config.env`.

## Push notifications

Lumo sends notifications with **Web Push** directly to the browser or the installed app; no extra
app or account is needed. Switch them on **on each device**: *Einstellungen → Benachrichtigungen →
Auf diesem Gerät einschalten*, then press **Test**. With several children, each device can choose
which ones it is notified about. *Umbenennen* gives a device its own name, e.g. to tell two
iPhones apart.

**HTTPS is required** (rule of the browsers): over `http://lumo.local:8080` or the IP address
notifications cannot be switched on. Set it up with `install.sh --https`, see [HTTPS](#https). Exception:
`http://localhost` / `http://127.0.0.1` on the computer the server runs on.

- **iPhone / iPad** (iOS 16.4 or newer): only in the installed app. In Safari open Lumo over
  HTTPS, *Teilen → Zum Home-Bildschirm*, open Lumo from the home screen and switch them on there.
- **Android, Windows, macOS, Linux**: in Chrome, Edge, Firefox or the installed app.
- An app installed from the `http://` address does not count as HTTPS: install it again from the
  `https://` address.

What happens:

- the server keeps all data in sync in the background: substitutions and homework every
  15 min, grades and course pages every 2 h, only between 6 and 22 o'clock; notifications
  come from these syncs;
- the first check after setup only records the current state (no flood of old entries);
- new or changed substitutions, new homework and new grades are sent once each;
  tapping a notification opens the matching page;
- a school meals balance (Caseda) below the limit set at *Schulessen* is reported once, with the
  amount, and again only after it was topped up;
- grade values are **not** included by default (`NOTIFY_GRADE_VALUES='true'` to change);
- if no device can be reached, the notification is sent with the next check. If only some fail,
  they are tried again for about an hour (not after a restart of the server);
- logging out on a device ends its notifications; a new web UI password ends them on all
  other devices.

Privacy: the messages go through the push service of the browser maker (Apple, Google, Mozilla,
Microsoft). They are encrypted for the device, so the service cannot read them; it does see when
a message is sent and to which device. The server needs outgoing HTTPS connections to them.

**Update from a version with ntfy:** ntfy is no longer supported. `NTFY_URL`, `NTFY_TOPIC`,
`NTFY_TOKEN` and `APP_URL` are ignored and can be deleted from `config.env`. Switch the
notifications on once on each device; the topic in the ntfy app can be removed.

All settings: see `config.env.example` (`NOTIFY`, `SYNC`, `POLL_INTERVAL_MINUTES`,
`GRADES_INTERVAL_MINUTES`, `CALENDAR_INTERVAL_MINUTES`, `TIMETABLE_INTERVAL_MINUTES`,
`MEALS_INTERVAL_MINUTES`, `ACTIVE_HOURS`, …). Change them in the web UI (*Einstellungen →
Allgemein*), with `install.sh --configure`, or by editing `config.env` and restarting the service
(values set in the web UI take precedence over `config.env`).

Without internet access on the container, copy a release archive over and use
`bash install.sh --from lumo-linux-x64.tar.gz`.

## HTTPS

```sh
bash /opt/lumo/deploy/install.sh --https            # https://<hostname>.local
bash /opt/lumo/deploy/install.sh --https lumo.home  # another name (needs a DNS entry in the router)
```

This installs nginx in front of Lumo with a certificate from an own CA. The CA is made on the
server and limited to its names and its current IP address, so its key is of no use for other
websites. **Every device has to trust it once:** open `http://<hostname>.local` on the device, the
page explains the steps for iPhone, Android, Windows and Mac (iPhone in detail:
[README](https://github.com/StefanRiese/lumo#notifications-on-the-phone)). Compare the fingerprint with the
output of `install.sh` if in doubt.

- Port 8080 stays open without encryption (Home Assistant, old bookmarks). Leave „Nur über HTTPS“
  off as long as something logs in there.
- `lumo-cert.timer` renews the certificate; the devices keep trusting it for ten years.
- If the IP address changes, the name keeps working. For a new name or address in the
  certificate run `--https-off`, then `--https`; the devices must trust the new CA.
- Ports 80 and 443 must be free or used by nginx. Other sites of an existing nginx stay.
- Alternatives without an own CA: Tailscale Serve or an existing reverse proxy, see
  [below](#access-from-outside-the-lan).

## School meals and WebUntis (optional)

Both are read-only and set up per child in the web UI under *Einstellungen* (tab of the child):

- **Schulessen** – login of the Caseda Schulmenü account; shows the own orders (page
  *Schulessen*, today's meal on Heute) and the balance. Ordering stays on the Caseda website.
- **Vertretungen (WebUntis)** – login of the school's WebUntis (a class account is enough);
  completes the Schulportal substitutions with what WebUntis knows and adds changes the
  Schulportal plan does not have yet. „Anmeldung prüfen“ tests the logins.

The logins are tested before they are saved; removing a login switches the source off.

## Day-to-day

| Task | Command |
|---|---|
| Update to the latest release | web UI: *Einstellungen → Entwickler → Update*, or `bash /opt/lumo/deploy/install.sh` |
| Install a specific version | `bash /opt/lumo/deploy/install.sh --version v0.1.0` |
| Back to the previous version | `bash /opt/lumo/deploy/install.sh --rollback` |
| Change logins / web password / notifications / sync | web UI: *Einstellungen* (web password also `install.sh --configure`) |
| HTTPS on / off | `bash /opt/lumo/deploy/install.sh --https` / `--https-off` |
| Status | `systemctl status lumo` |
| Logs | `journalctl -u lumo -f` (failures with account `[id]`, cause and code location) |
| Restart | web UI: *Einstellungen → Entwickler → Neustart*, or `systemctl restart lumo` (after editing config.env) |
| Remove (keep config + data) | `bash /opt/lumo/deploy/install.sh --uninstall` |
| Remove everything | `bash /opt/lumo/deploy/install.sh --uninstall --purge` |

Updates keep `config.env`. The previous version stays in `/opt/lumo.old` for
`--rollback`.

**Updating from before 0.19:** on the first start the server turns the old single-account
settings (`SPH_*`, `CASEDA_*`, `UNTIS_*`, `ACCOUNT_NAME` from the web UI or `config.env`) into the
first account and moves its data along (update function, once). The old keys in `config.env` stay
in the file but are ignored afterwards. Going back to 0.18 afterwards needs a backup of
`/var/lib/lumo/lumo.db` – make one before updating (`cp /var/lib/lumo/lumo.db ~/lumo.db.bak`).

**Updates from the web UI:** the server checks GitHub for new releases every 12 hours
(`UPDATE_CHECK`) and shows a notice. „Jetzt aktualisieren“ in *Einstellungen → Entwickler → Update*
lets the (unprivileged) service write the wanted version to
`/var/lib/lumo/update-request`; the root units `lumo-update.path`
/ `.service` (installed and enabled by `install.sh`) then run `install.sh --auto-update`. It
only installs releases newer than the installed one, verifies the checksum, keeps the previous
version for `--rollback` and restarts the service. If the installation fails or the new version does
not start, the previous one is restored. Log: `journalctl -u lumo-update`.

## Files

| Path | Content |
|---|---|
| `/opt/lumo/` | program (`bin/`, `lib/`), web UI (`web/`), `deploy/`, `VERSION` |
| `/etc/lumo/config.env` | configuration (mode 600, root) |
| `/var/lib/lumo/` | database `lumo.db`: settings from the web UI, the accounts with their logins, cached portal data, web logins (hashed), notification state; `setup-token` until set up |
| `/etc/ssl/lumo/` | with `--https`: CA, certificate and keys, `hosts` (names in the certificate) |
| `/etc/nginx/sites-available/lumo` | with `--https`: nginx site (overwritten by updates) |
| `/etc/systemd/system/lumo.service` | systemd unit |
| `/etc/systemd/system/lumo-update.{path,service}` | updates requested in the web UI (root) |

`config.env` settings are described in `/opt/lumo/config.env.example`.
Values are written in single quotes so special characters in passwords are read literally.

## Access from outside the LAN

Do not forward the port on your router. Options:

- **VPN / Tailscale** (recommended): install Tailscale in this or another container and open
  `http://<tailscale-ip>:8080`.
- **Reverse proxy with HTTPS** (e.g. Nginx Proxy Manager, Caddy, Traefik): proxy to
  `http://<container-ip>:8080`, then enable *Einstellungen → Web-Oberfläche*
  „Nur über HTTPS“ and „Hinter einem Reverse-Proxy“ (or in `config.env`:
  `COOKIE_SECURE='true'`, `TRUST_PROXY='true'`) and restart the service. With a proxy on the
  same container you can also choose „Nur auf diesem Gerät“ (`HOST='127.0.0.1'`).
  The proxy must not buffer `/api/events` (Server-Sent Events) for live updates.

## Backups

Proxmox backups (vzdump) of the container include configuration and data. The database
contains the Schulportal (and Caseda / WebUntis) credentials if they were entered in the web UI – treat backups
accordingly. The program itself
can always be reinstalled with `install.sh`.

## Sandbox without "Nesting"

The unit uses systemd sandboxing (read-only system, private `/tmp`, no capabilities, …). In an
unprivileged container without *Nesting*, systemd cannot set this up and the service fails
with `226/NAMESPACE`. `install.sh` detects this and adds
`/etc/systemd/system/lumo.service.d/no-namespaces.conf`, which relaxes the
sandbox. To restore full sandboxing: enable Nesting, restart the container, delete that file,
then run `systemctl daemon-reload && systemctl restart lumo`.

## Building a release yourself

On a Linux x64 machine with the Dart SDK (Debian 12 / Ubuntu 22.04 or older, so the binary
runs on Debian 12 and 13):

```sh
bash deploy/build-release.sh     # → dist/lumo-linux-x64.tar.gz (+ .sha256)
```

The Windows exe and the macOS app can only be built on Windows / macOS (see
[DESKTOP.md](DESKTOP.md)); `gh workflow run release.yml --ref main` builds everything on GitHub
Actions without publishing.

Pushing a tag `v*` builds releases for Linux, Windows and macOS on GitHub Actions and
publishes them as a GitHub release. The Windows and macOS builds are desktop apps with a tray /
menu bar icon, see [DESKTOP.md](DESKTOP.md).
