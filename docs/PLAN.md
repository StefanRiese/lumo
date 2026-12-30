# Plan: Lumo – Schulportal Hessen client

Goal (app name since 0.8.0: **Lumo**, before: schulportal-client): a self-hosted client for **Schulportal Hessen** (school ID `6128`, login at
`https://login.schulportal.hessen.de/?i=6128`) that shows Stundenplan, Vertretungsplan,
Hausaufgaben, Noten, Kalender and Nachrichten in a clean, fast web UI.

## Decisions

| Topic | Decision |
|---|---|
| Architecture | **Self-hosted server + web UI** (option A, see below) |
| Language (backend) | **Dart** |
| Portal access | **[liblanis](https://pub.dev/packages/liblanis)** from the lanis-mobile project |
| License | **GPL-3.0** (required because liblanis is GPL-3.0) |
| Deployment | **Proxmox LXC container** (Debian), native binary as systemd service — **no Docker** |

## 1. Background: how Schulportal Hessen works

- There is **no official API**. All clients log in like a browser and parse HTML / internal
  AJAX responses. Portal changes can break parsing.
- A pure browser webapp **cannot** talk to Schulportal directly (no CORS headers, cookies not
  readable cross-origin), so a backend is required.
- Login flow (for reference; handled by liblanis):
  `POST login.schulportal.hessen.de/?i=6128` with `user2=<user>&user=6128.<user>&password=…`
  → redirect via `connect.schulportal.hessen.de` → `start.schulportal.hessen.de` sets cookie `sid`.
- Which modules (applets) exist depends on the school's configuration. Noten are only visible
  if school 6128 has enabled them in "Mein Unterricht".

## 2. Why liblanis

liblanis is the pure-Dart library behind the Lanis-Mobile app (no Flutter dependency,
published on pub.dev, actively maintained).

| Feature we need | liblanis parser |
|---|---|
| Stundenplan | `timetable` |
| Vertretungsplan | `substitutions` |
| Hausaufgaben, Noten, Klausuren | `lessons` (Mein Unterricht: `Homework`, `LessonMark`, `LessonExam`) |
| Kalender | `calendar` |
| Nachrichten (encrypted) | `conversations` (RSA/AES handshake included) |
| Dateispeicher | `data_storage` |
| Login, session keep-alive, offline cache | `EasyLanisClient`, optional SQLite |

Compared alternatives: `SPHclient` (TypeScript, MIT) covers only login, Vertretungsplan and
Kalender; `liblanis-for-python` (MIT) has login/encryption but no module parsers yet.

**Risks:** liblanis is pre-1.0 (`0.x`), so its API may change → pin the version and wrap it
behind our own service layer so a change only touches one place. If a parser breaks, fix it
upstream with a PR instead of forking.

## 3. Architecture

```
┌───────────────┐   HTTPS/JSON   ┌───────────────────────────────────────┐   HTTPS   ┌────────────────────┐
│ Web UI (PWA)  │ ─────────────▶ │ Dart backend (shelf)                  │ ────────▶ │ Schulportal Hessen │
│ phone/desktop │ ◀───────────── │  api/      REST endpoints + auth      │ ◀──────── │ login./start.      │
└───────────────┘                │  service/  wraps liblanis             │           └────────────────────┘
                                 │  storage/  SQLite (cache, accounts)   │
                                 │  jobs/     polling + notifications    │
                                 └───────────────────────────────────────┘
```

- **Backend:** Dart with `shelf` + `shelf_router`. One process, compiled to a native binary.
- **Storage:** SQLite (`lumo.db`: cache of the portal data, web sessions (hashed), notification
  state, settings made in the web UI). Credentials are stored in the database and in
  `config.env`, not encrypted at rest (see section 8).
- **Optional second sources** (read-only, behind gateway interfaces like liblanis):
  Caseda Schulmenü for school meals and WebUntis for substitutions. WebUntis changes are
  combined with the Schulportal plan when the API answers.
- **Web UI:** plain HTML/CSS/JavaScript modules in `web/`, served as static files by the
  backend (`WEB_DIR`). No framework, no build step.
- **API sketch:**
  - `POST /api/login` / `POST /api/logout` – login to *our* app (not SPH)
  - `GET /api/timetable`, `/api/substitutions?date=`, `/api/homework`, `/api/grades`,
    `/api/exams`, `/api/calendar?from=&to=`, `/api/messages`
  - `POST /api/homework/{id}/done` – mark homework as done (if supported by SPH)
  - `POST /api/refresh` – force refresh from SPH
  - implemented API: see `server/README.md`

## 4. Platforms

| Part | Windows | Linux | macOS |
|---|---|---|---|
| Backend (native bundle via `dart build cli`) | ✅ | ✅ | ✅ |
| Web UI | any modern browser, incl. Android/iOS (installable as PWA) | | |

Notes:
- Use `dart build cli` (not `dart compile exe`, which does not support native assets). It builds
  for the OS it runs on; build Windows/macOS bundles on those OSes (GitHub Actions matrix).
- SQLite: the `sqlite3` package's build hook downloads a prebuilt SQLite library for the target
  OS and bundles it (`bundle/lib/`). Verified on Linux in milestone 1; Windows/macOS use the same
  mechanism and get checked in CI.
- Main deployment target: Linux binary in a Proxmox LXC container (see section 6).

## 5. Project structure (target)

```
lumo/
├── server/                 # Dart backend (own pubspec.yaml)
│   ├── bin/                # server.dart (entry point), CLIs: sph, caseda, untis, hash_password
│   ├── lib/src/
│   │   ├── sph/            # SphService + SphGateway: wraps liblanis, maps to our models
│   │   ├── api/            # shelf routes, auth, response cache, URL filters, server control
│   │   ├── sync/           # background sync of all data, cache keys
│   │   ├── notify/         # change detection, ntfy
│   │   ├── caseda/         # school meals (read-only)
│   │   ├── untis/          # WebUntis second source (read-only), merge into the plan
│   │   ├── update/         # release check and install
│   │   ├── config/ storage/ server/ models/ desktop/
│   └── test/
├── web/                    # Web UI (plain HTML/CSS/JS)
├── dev/                    # mock API server for UI development
├── docs/
├── deploy/                 # systemd units, install/update script, example config, desktop apps
└── .github/workflows/      # CI: analyze, test; release: binaries for win/linux/mac
```

## 6. Deployment on Proxmox (LXC)

No Docker: the backend is a single native binary, so it runs directly in an unprivileged
LXC container.

- **Container:** Debian 12/13 template, unprivileged, ~1 vCPU, 512 MB RAM, 2–4 GB disk.
  No Dart SDK needed in the container — only the build bundle + static web files.
- **Build:** `dart build cli -t bin/server.dart` on a Linux x64 machine or in CI (GitHub Actions
  release artifact). The bundle (`bin/` + `lib/libsqlite3.so`) only needs glibc; SQLite is
  included.
- **Layout in the container:**
  - `/opt/lumo/` – binary + `web/` static files
  - `/etc/lumo/config.env` – port, secret key, polling interval (mode 600)
  - `/var/lib/lumo/` – SQLite database
  - runs as dedicated user `schulportal` via systemd unit `lumo.service`
- **Install/update:** `deploy/install.sh` downloads the latest release (or copies a local
  build), installs the unit, restarts the service. Proxmox snapshots/backups (vzdump) cover
  the database. Step-by-step guide: `deploy/README.md`.
- **Access:** expose the port only in the LAN; from outside via VPN/Tailscale (can run in the
  same or a separate LXC) or an existing reverse proxy with TLS.

## 7. Milestones

1. **Spike** – Dart project in `server/`, add liblanis, CLI script that logs into school 6128
   and dumps which applets exist and what timetable/substitutions/lessons return.
   Answers: does school 6128 provide Noten? Does SQLite work on all three OSes?
   *Result (2026-11-09):* login to school 6128 works (account type: student). Enabled applets:
   Stundenplan, Vertretungsplan, Kalender, Mein Unterricht — all parsed successfully, including
   Hausaufgaben, Noten and Klausuren. Nachrichten is **not enabled** for this account.
   SQLite + native build verified on Linux.
2. **Service layer** – `SphService` wrapping `EasyLanisClient`: login, re-login on session
   expiry, typed results for all needed modules; unit tests with mocked liblanis.
   *Result (2026-11-09):* done. `SphService` (lazy single-flight login, one re-login + retry,
   idle logout after 5 min instead of liblanis' 10 s keep-alive ping, login block for 10 min
   after wrong credentials), own JSON models, `SphGateway` seam over liblanis, 28 unit tests,
   CLI `bin/sph.dart`. Verified against school 6128.
3. **REST API** – shelf server with the endpoints above, app login, response caching.
   *Result (2026-11-09):* done. `bin/server.dart` with shelf; app login with PBKDF2 password hash
   (`bin/hash_password.dart`), HttpOnly/SameSite=Strict session cookie, login rate limit;
   per-endpoint TTL cache with shared loads and stale fallback when the portal is down;
   optional static web UI with SPA fallback; security headers; clean SIGTERM shutdown.
   68 unit tests; verified end-to-end against school 6128 (native build).
   Sessions are in memory for now (lost on restart).
4. **Web UI** – views: Heute (Stundenplan + Vertretungen), Hausaufgaben, Noten, Klausuren,
   Kalender, Nachrichten. Installable PWA.
   *Result (2026-11-09):* done with plain HTML/CSS/JS modules (no framework, no build step).
   Views: Heute (today's lessons with substitutions merged in, homework, next events),
   Stundenplan (week grid / day list, A/B weeks), Vertretungen, Hausaufgaben, Noten, Kurs detail,
   Kalender (month list). Responsive (sidebar ≥ 800 px, bottom tab bar below), dark mode,
   installable via web manifest. No innerHTML; server sends a strict CSP. Mock API server
   (`dev/mock-server.mjs`) for UI work without the portal. Checked in headless Firefox at desktop
   and phone width, light and dark, against mock data and the real server.
   Nachrichten not built (not enabled for school 6128).
5. **Background jobs & notifications** – poll every 15–30 min, detect new homework, grades,
   substitutions; send via ntfy/Pushover/Home Assistant.
   *Result (2026-11-09):* done with **ntfy**, for substitutions, homework and grades, one
   recipient. SQLite database (seen items, poll status, persistent web sessions with hashed
   tokens); poller every 20 min (grades 2 h), 6–22 h; baseline on first run; retry on failed
   delivery; summary when > 8 new items; grade values off by default (ntfy.sh topics are
   readable by anyone who knows the name). Web UI page „Benachrichtigungen“ (status, test,
   check now); `install.sh --configure` sets up ntfy with a random topic. 92 unit tests;
   end-to-end test with real data against a local fake ntfy server.
   *Update (2026-11-09):* the poller became a general **background sync** (`lib/src/sync/`):
   all data (timetable, substitutions, homework, calendar, course pages) is kept fresh at
   per-kind intervals during active hours and stored in SQLite (`cache` table), so the API
   answers from the cache right away (stale-while-revalidate) and survives restarts.
   Notifications are derived from the synced data. `/api/events` (Server-Sent Events) pushes
   updates to the web UI; „Neu laden“ starts an asynchronous sync.
6. **Deployment** – systemd unit + install/update script for the LXC container, CI builds
   for Windows/Linux/macOS, docs.
   *Result (2026-11-09):* done. `deploy/lumo.service` (own system user, systemd
   sandbox, automatic fallback for containers without Nesting), `deploy/install.sh` (install /
   update from GitHub release with SHA-256 check or local archive, interactive credentials,
   `--configure`, `--rollback`, `--uninstall [--purge]`), `deploy/build-release.sh`, GitHub
   Actions CI (format, analyze, tests, JS/shell lint) and release workflow (tag `v*` → Linux
   x64/arm64, Windows, macOS archives). Guide: `deploy/README.md`. Tested without root via
   test overrides; sandboxed run checked with user systemd. Not yet run in a real LXC container
   or on GitHub Actions.
7. **Extras** – multiple accounts (siblings; done, see below), Dateispeicher, dark mode (an offline view was dropped: decided against it).
   *Done since (2026-11-09):* dark mode; desktop apps (Windows tray exe, universal macOS app);
   background sync with SQLite cache and live updates; setup and server settings in the web UI;
   substitution filter (own classes, types, notices); updates from the web UI; REST API
   reference (`docs/API.md`); rename to **Gong** (0.8.0, now Lumo; „Ranzen“ is taken by an App Store app
   for Schulportal Hessen).
   *Several children (0.19):* all accounts are equal and live in the database (`accounts`,
   `lib/src/config/accounts.dart`, managed in the web UI / `/api/accounts`); the old settings
   `SPH_*`, `CASEDA_*`, `UNTIS_*`, `ACCOUNT_NAME` are only read once by the update function
   `migrateLegacyAccount` (first start after the update; the account becomes id `main`, its
   data is moved to the scope `@main/`). Each account has its own `SphService`,
   `ResponseCache`, `SyncService`, `Poller` and `Api` instance (`AppServer._Account`); their rows
   in `cache`, `seen`, `meta` carry the prefix `@<id>/` (`lib/src/storage/portal_state.dart`). The
   root `Api` routes `/api/accounts/<id>/<endpoint>` to the instance of that account, the paths
   without account to the first one. Web password, sync schedule, notifications and update are shared. The
   web UI picks the account in a top bar drop-down (`web/js/accounts.js`, remembered per browser,
   `?konto=<id>` from notification links); `api.js` adds the prefix. The settings page has a tab
   per account with one form for all (login, Caseda, WebUntis). Notifications get the child's
   name in the title once there are several accounts (`LabeledNotifier`).
   *Ideas from comparing with native apps (Lanis Mobile, Ranzen):* messages (read and reply),
   Dateispeicher, iCal feed for timetable and calendar,
   holidays and countdowns on Heute, attendance overview across courses, grade calculator.
   WebUntis as an optional second substitution source (0.10.0): the old JSON-RPC interface
   shows no teachers for class accounts, but the REST interface of the web app does, so changed
   lessons are merged into the plan (`lib/src/untis/`); 0.10.1 completes Schulportal entries
   with what only WebUntis knows and strikes through the replaced teacher.
   *Also (2026-11-10):* school meals from Caseda Schulmenü (0.9.0, page *Schulessen* 0.9.2),
   a workaround for a changed course page in liblanis (0.9.1, liblanis issue #3), and installed
   apps reload themselves after a server update (0.10.2).

## 8. Security & privacy

- Student data is personal data (DSGVO). Self-host for your own family only; no public service.
- Credentials (Schulportal, Caseda, WebUntis) are stored in `config.env` (mode 600) and in the
  database (settings made in the web UI), **not encrypted at rest**: protect the container and
  its backups. `.env` and `*.db` are git-ignored. Caseda and WebUntis are read-only.
- Web UI has its own login; backend never exposed to the internet without authentication
  (prefer VPN/Tailscale, otherwise reverse proxy with TLS).
- Gentle on the portal: caching, polling no more often than every 15 minutes, clear User-Agent.
- Unofficial access may conflict with the portal's terms of use; keep it personal.

## 9. Open decisions

- [x] Frontend: plain HTML/CSS/JavaScript modules (no framework, no build step)
- [x] Notification channel: first ntfy, replaced by Web Push (per device, needs HTTPS)
- [ ] Remote access: VPN/Tailscale vs. reverse proxy (both documented in `deploy/README.md`)
- [x] Single account or several (siblings) from the start: several, all accounts equal (`AccountStore`)

## References

- [liblanis](https://github.com/lanis-mobile/liblanis) (Dart, GPL-3.0) – portal access library
- [lanis](https://github.com/lanis-mobile/lanis) (Flutter app, GPL-3.0) – real-world usage of liblanis
- [SPHclient](https://github.com/lanis-mobile/SPHclient) (TypeScript, MIT) – minimal reference for the login flow
