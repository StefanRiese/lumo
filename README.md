<p align="center">
  <img src="deploy/desktop/app-icon-macos.png" alt="" width="128" height="128">
</p>

<h1 align="center">Lumo</h1>

<p align="center"><em>Dein Schulalltag. Einfach organisiert.</em></p>

<p align="center">
  <a href="https://github.com/StefanRiese/lumo/actions/workflows/ci.yml"><img src="https://github.com/StefanRiese/lumo/actions/workflows/ci.yml/badge.svg?branch=main" alt="CI"></a>
  <a href="https://github.com/StefanRiese/lumo/actions/workflows/release.yml"><img src="https://github.com/StefanRiese/lumo/actions/workflows/release.yml/badge.svg?event=push" alt="Release build"></a>
  <a href="https://github.com/StefanRiese/lumo/releases/latest"><img src="https://img.shields.io/github/v/release/StefanRiese/lumo" alt="Latest release"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/StefanRiese/lumo" alt="License: GPL-3.0"></a>
</p>

**Lumo** is a self-hosted companion app for **Schulportal Hessen**: a Dart server (using
[liblanis](https://pub.dev/packages/liblanis)) plus a web UI for Stundenplan, Vertretungsplan,
Hausaufgaben, Noten, Klausuren, Kalender and school meals – and it rings when something changes. It is not an
official app of the state of Hesse.

> **Status:** in use. Server with background sync, web UI, push notifications, setup and
> updates in the browser, LXC deployment and desktop apps for Windows and macOS. See
> [CHANGELOG.md](CHANGELOG.md) and [docs/PLAN.md](docs/PLAN.md).

## Screenshots

Invented sample data from the mock server (`dev/mock-server.mjs`); the web UI follows the
light or dark mode of the device.

| Light | Dark |
|---|---|
| ![Heute (light)](docs/screenshots/heute-light.png) | ![Heute (dark)](docs/screenshots/heute-dark.png) |
| ![Stundenplan (light)](docs/screenshots/stundenplan-light.png) | ![Stundenplan (dark)](docs/screenshots/stundenplan-dark.png) |

## Features

- **All school data in one place:** Heute, Stundenplan, Vertretungen, Hausaufgaben, Noten,
  Fächer, Kalender – synced in the background, so pages open right away, even while the portal
  is down
- **Push notifications** on phone and computer (Web Push, no extra app; needs HTTPS) about new substitutions, homework
  and grades, and about a low school meals balance
- **Several children** on one server, switched in the top bar; student and parent accounts
- **Substitution filter** for the own classes
- Optional: **WebUntis** as a second source for substitutions and **Caseda Schulmenü** for
  school meals (both read-only)
- **Setup, settings and updates in the browser**; light and dark mode, installable as an app
- **REST API** with live updates ([docs/API.md](docs/API.md)) and a
  [Home Assistant integration](https://github.com/StefanRiese/ha-lumo) that finds the server by
  itself
- Runs as a Linux service (e.g. Proxmox LXC) or as a desktop app for Windows and macOS

Details: [web/README.md](web/README.md) (web UI), [server/README.md](server/README.md) (server
and configuration).

## Project structure

```
lumo/
├── server/     # Dart backend (uses liblanis)
├── web/        # Web UI (plain HTML/CSS/JS, no build step)
├── dev/        # Mock API server for UI development
├── deploy/     # systemd units, install script, release build, desktop apps (deploy/README.md)
└── docs/       # Plan and design notes
```

## Installation (Proxmox LXC / Debian)

```sh
curl -fsSLO https://raw.githubusercontent.com/StefanRiese/lumo/main/deploy/install.sh
bash install.sh                                # 1. Lumo itself
bash /opt/lumo/deploy/install.sh --https       # 2. HTTPS (optional, needed for notifications)
```

| Command | Sets up |
|---|---|
| `install.sh` | Lumo with its system user, configuration and service, updates from the web UI, the name `<hostname>.local` |
| `install.sh --https [NAME]` | nginx, a certificate with automatic renewal, a page that helps to set up the devices |

After the first command, open the setup link that it prints and set up school, Schulportal login and
the web UI password in the browser. More children are added later under *Einstellungen → + Kind*.

HTTPS is a separate step because it uses ports 80 and 443 and is not needed behind an existing
reverse proxy or with Tailscale. Run it once; updates keep the certificate. Choose the name
before setting up the devices, because a new name means trusting a new certificate on each of them:

- without `NAME`: `https://<hostname>.local`, works in the home network without further settings;
- `--https lumo.home`: needs a DNS entry in the router (`lumo.home` → IP address of the server). Use
  this to open Lumo over a VPN such as WireGuard too, where `.local` names usually do not work;
  the VPN profile must use the router as its DNS server.

The certificate also covers the IP address of the server, so give it a fixed one in the router.
Then set up each device: [Notifications on the phone](#notifications-on-the-phone).
Full guide: [deploy/README.md](deploy/README.md).

## Notifications on the phone

Browsers allow notifications only over HTTPS: run `install.sh --https` on the server first (see
[Installation](#installation-proxmox-lxc--debian)). It prints the address, `lumo.local` in the steps
below. Then, once on every device in the same network:

**iPhone / iPad** (iOS 16.4 or newer)

1. Open `http://lumo.local` in **Safari**, tap „Zertifikat laden“ and allow the download.
2. *Einstellungen → Allgemein → VPN und Geräteverwaltung*: tap „Lumo (lumo.local)“ and install it.
3. *Einstellungen → Allgemein → Info → Zertifikatsvertrauenseinstellungen* (at the very bottom):
   switch on „Lumo (lumo.local)“. Without this step the iPhone rejects the connection; the entry
   only appears after step 2.
4. Open `https://lumo.local` in Safari (type the `https://`), then *Teilen → Zum Home-Bildschirm*.
5. Open Lumo **from the home screen** and log in. iOS does not allow notifications in a Safari tab.
6. In Lumo: *Einstellungen → Benachrichtigungen → Auf diesem Gerät einschalten*, then **Test**.

**Android, Windows, Mac:** open `http://lumo.local` and follow the steps on the page, then switch
the notifications on in Lumo as in step 6.

Details, other names and alternatives such as Tailscale: [deploy/README.md](deploy/README.md#https).

## Updating

*Einstellungen → Entwickler → Update* shows new releases with their release notes; „Jetzt
aktualisieren“ installs them (LXC, Windows and macOS). On the server alternatively:
`bash /opt/lumo/deploy/install.sh`.

## Windows / macOS

Download `lumo-windows-x64.exe` or `lumo-macos-universal.zip` from the
[releases](https://github.com/StefanRiese/lumo/releases). The app runs in the
notification area / menu bar; right click on the icon to open the web UI. See
[deploy/DESKTOP.md](deploy/DESKTOP.md).

## Development

```sh
cd server
WEB_DIR=../web dart run bin/server.dart
```

Without an account the server starts in setup mode and logs a setup link
(`http://127.0.0.1:8080/einrichtung?token=…`); the settings are stored in the database next to it.
Alternatively, put `SPH_USERNAME`, `SPH_PASSWORD` and `APP_PASSWORD` into `server/.env`
(see `server/.env.example`; the account is taken over once on the first start, after that
accounts are managed in the web UI). Details: [server/README.md](server/README.md),
[web/README.md](web/README.md), REST API: [docs/API.md](docs/API.md).

UI development without Schulportal: `node dev/mock-server.mjs` (port 8090, password `demo`,
invented data). Flags (environment variables) switch scenarios: `MOCK_SETUP=1` the setup page
(`/einrichtung?token=demo-token`), `MOCK_UPDATE=1` an available update, `MOCK_CHILDREN=1` a
second child, `MOCK_PARENT=1` a parent account, `MOCK_ABBREV=1` subject abbreviations like the
real portal, `MOCK_STATUS=bad` a red status LED (default: one yellow), `MOCK_STALE=1` stale data,
`MOCK_NO_PUSH=1` no device registered, notifications listed as „nicht gesendet“.

Debugging against the real services prints counts only: `dart run bin/sph.dart …`,
`bin/caseda.dart --summary`, `bin/untis.dart --summary` (credentials in `server/.env`).

### Checks

CI runs these; run them before committing:

```sh
cd server
dart format --output=none --set-exit-if-changed .
dart analyze --fatal-infos
dart test
cd ..
for f in web/js/*.js web/js/views/*.js dev/*.mjs; do node --check "$f"; done
shellcheck -s bash deploy/*.sh
```

## License

GPL-3.0 (required by the liblanis dependency). See [LICENSE](LICENSE).
