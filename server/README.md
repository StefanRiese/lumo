# server

Dart backend for Lumo, built on [liblanis](https://pub.dev/packages/liblanis).

## Requirements

- Dart SDK 3.10 or newer

## Milestone 1 spike

`bin/spike.dart` checks that liblanis works against our school:

1. Opens a SQLite database file (verifies the native SQLite library works on this OS).
2. Logs in to Schulportal Hessen.
3. Lists the applets enabled for the account and fetches Stundenplan, Vertretungsplan,
   Kalender, Mein Unterricht (Hausaufgaben, Noten, Klausuren) and Nachrichten.

```sh
cd server
cp .env.example .env        # then fill in SPH_USERNAME and SPH_PASSWORD (debug tools, first start)
dart pub get
dart run bin/spike.dart --db-only   # SQLite only, no network
dart run bin/spike.dart             # login + summary (counts only)
dart run bin/spike.dart --details   # also prints homework, grades, messages
```

`.env` is git-ignored. Environment variables take precedence over `.env`.

## Service layer

```
lib/
  lumo_server.dart      public exports
  src/models/models.dart       app models (JSON), independent of liblanis
  src/sph/sph_gateway.dart     interface over liblanis (test seam)
  src/sph/liblanis_gateway.dart  real implementation
  src/sph/mappers.dart         liblanis → app models
  src/sph/sph_service.dart     session policy, retries, error mapping
  src/sph/errors.dart          SphAuth/Unavailable/FeatureDisabled/NotFound/DataException
  src/caseda/caseda.dart       Caseda Schulmenü: client, parser, MealsGateway (read-only)
  src/untis/untis.dart         WebUntis: client (REST), mapper, UntisGateway (read-only)
  src/untis/merge.dart         combines the WebUntis changes with the Schulportal plan
  src/untis/compare.dart       compares the WebUntis lessons with the Schulportal timetable
  src/config/env.dart          .env loader, credentials (debug tools, first start)
  src/config/accounts.dart     the accounts (children) with their logins, AccountStore
  src/config/migrate_accounts.dart  update function: old single-account settings → first account
  src/storage/portal_state.dart     per-account key prefix (`@<id>/`) in the database
  src/util/failure.dart        describeFailure: one log line for an error
```

`SphService.lessonsSnapshot()` loads every course page once and returns course details,
grades and the full homework list together (used by the sync).

**Parent accounts** differ from students in two places in `lib/src/sph/`: course links carry the
pupil (`id=5&p=9`; `courseKey` turns it into `5-p-9` for paths, cache keys and settings), and
homework cannot be marked as done (`SphFeatureDisabledException`). liblanis (0.2.x) reads the
timetable, the course overview (one block per pupil) and the homework status of parent accounts
itself.

Session policy of `SphService`:

- logs in on the first request; concurrent requests share one login
- on a failed request: logs in again once and retries (expired sessions)
- wrong credentials / portal lockout: no retry, further logins blocked for 10 minutes
- logs out after 5 minutes without requests (no permanent keep-alive pings)

### CLI

Prints JSON from the service:

```sh
dart run bin/sph.dart account
dart run bin/sph.dart timetable
dart run bin/sph.dart substitutions
dart run bin/sph.dart calendar [YYYY-MM-DD] [YYYY-MM-DD]
dart run bin/sph.dart courses
dart run bin/sph.dart homework
dart run bin/sph.dart course <id>
dart run bin/sph.dart grades
```

`bin/caseda.dart` prints the Caseda balance and own orders (`--summary`: counts only;
credentials `CASEDA_USERNAME` / `CASEDA_PASSWORD` in `.env`; like the other `bin/` tools it reads
the environment itself, not the accounts of the server).

`bin/untis.dart` prints the WebUntis changes and compares them with the Schulportal plan
(`--summary`: counts only; `UNTIS_SERVER`, `UNTIS_USERNAME`, `UNTIS_PASSWORD` in `.env`).

Exit codes: 3 auth, 4 portal unavailable, 5 feature disabled / not found, 6 unexpected data.

### Tests

```sh
dart test       # unit tests, no network (fake gateway)
dart analyze
```

## HTTP server

```sh
cd server
WEB_DIR=../web dart run bin/server.dart     # listens on http://127.0.0.1:8080
```

### Configuration

Settings come from three layers (later ones win):

1. `.env` / the file in `ENV_FILE` (see `.env.example`),
2. environment variables,
3. settings made in the web UI (setup page, *Einstellungen*), stored in the database
   (`meta` key `server-config`).

Without an account or web UI password the server starts in **setup mode**: data
endpoints answer `503 setup_required`, the web UI shows the setup page, and the settings
endpoints only accept the one-time setup token (header `X-Setup-Token`). The token is logged as
link `…/einrichtung?token=…` and written to `DATA_DIR/setup-token`; it is discarded when the
setup is done. Settings changes apply at runtime (`AppServer` implements `ServerControl`);
`HOST`, `PORT`, `SESSION_TTL_DAYS`, `COOKIE_SECURE` and `TRUST_PROXY` need a restart (the web UI
offers a restart button where the server can restart itself: Windows / macOS app, systemd
service; `POST /api/restart`). A different school or user of an account clears its cached data
and notification state. `DATA_DIR/reset-web-settings` (one
key per line, written by `install.sh --configure`) drops web UI values on the next start so the
config file applies again.

**Name in the network:** the server itself does not announce a name. On Linux `install.sh`
installs `avahi-daemon`, which announces the machine as `<hostname>.local` (the Proxmox container
`lumo`: `http://lumo.local:8080`). Windows and macOS announce their computer name the same way.
`install.sh` also announces the service `_lumo._tcp` (TXT `app=lumo` and `id=<uuid>`, the port
of the server) so that clients like the Home Assistant integration discover it. The server writes
its address to `DATA_DIR/listen-address` on every start; when the port changes, the root units
`lumo-port.path`/`.service` run `install.sh --sync-port`, which updates the announcement and nginx. The desktop apps do not
announce the service.

A plain `APP_PASSWORD` in the config file is replaced by `APP_PASSWORD_HASH` on start (if the
file is writable).

### Background sync

`SyncService` (`lib/src/sync/`) keeps the cached data fresh during `ACTIVE_HOURS`, one task at a
time with short pauses:

| Task | Interval | Cache keys |
|---|---|---|
| `substitutions`, `homework` | `POLL_INTERVAL_MINUTES` (15, min. 5) | `substitutions`, `homework` (merged into `homework:all`) |
| `lessons` | `GRADES_INTERVAL_MINUTES` (120, min. 30) | `courses`, `course:<id>`, `grades`, `homework:all` – one request per course |
| `calendar` | `CALENDAR_INTERVAL_MINUTES` (60, min. 15) | `calendar:<today>:<+60 days>` |
| `meals` | `MEALS_INTERVAL_MINUTES` (120, min. 30; only with Caseda) | `meals` – balance and own orders of three weeks (`lib/src/caseda/`) |
| `untis` | like `substitutions` (only with WebUntis) | `untis` – changed lessons of the class (`lib/src/untis/`), merged into `/api/substitutions` |
| `account`, `timetable` | `TIMETABLE_INTERVAL_MINUTES` (360, min. 60) | `account`, `timetable` |

### Status of the services (LEDs)

`lib/src/health/health.dart` turns what the server already knows into LED states: the sync status of
the tasks of each account (`healthOfTasks`: failed attempts in a row, rejected login, data older than
three intervals), the delivery state of the notifications (last delivery to each device)
and the result of the update check.
`AppServer.healthStatus()` collects it for `GET /api/status`; the web UI polls it every 30 s and
adds its own LED for the connection to the server.

### Logging

Everything goes to stdout / stderr (journald under systemd). `lib/src/util/failure.dart`
(`describeFailure`) turns an error into one line: exception, causes (Dio: method, address without
query, status) and the first frames of liblanis / our code. Lines of an account start with its id
(`[k3x9ab] …`, the startup lines `Account [id]: …` tell which is which). Logged: failed requests
(`Api._report`: `api GET /api/… [id]: …`), failed sync tasks with their failure count, the first
failure and the retry of `SphService`, failed logins, expired data that could not be refreshed in
the background (`ResponseCache.onBackgroundError`), wrong web logins, and unhandled errors (zone
in `bin/server.dart`). Expected answers (feature not enabled, unknown course) and secrets are not
logged.

### Accounts and optional sources

All accounts (children) are in the database (`AccountStore`, `lib/src/config/accounts.dart`):
Schulportal login, name and – optionally – Caseda and WebUntis. The first one answers the API
paths without account; every account has its own `SphService`, `ResponseCache`, `SyncService`,
`Poller` and `Api` instance (`AppServer._Account`); their rows in `cache`, `seen` and `meta` carry
the prefix `@<id>/` (`lib/src/storage/portal_state.dart`). Web password, sync schedule, notifications and
update are shared settings.

**Update from before 0.19.** There the one account was configured by `SPH_*`, `CASEDA_*`,
`UNTIS_*` and `ACCOUNT_NAME` (config file or web UI). On the first start `migrateLegacyAccount`
(`lib/src/config/migrate_accounts.dart`) turns them into the first account (id `main`), moves
its cached data, seen items, sync / poll status and user settings to the account's scope and
deletes the old keys from the web UI settings, all in one transaction and only once (marker
`accounts-schema` in the table `meta`). Accounts added with 0.18 stay. Afterwards the old keys in
`config.env` are ignored. A new installation that has these keys in `config.env` gets its first
account from them the same way.

Caseda and WebUntis are read-only and sit behind gateway interfaces (`MealsGateway`,
`UntisGateway`), so tests use fakes.

- **School meals (Caseda Schulmenü):** balance and own orders of three weeks; page *Schulessen*,
  today's meal on Heute. Login per account; `CASEDA_BALANCE_WARNING` is a server setting.
- **WebUntis:** changed lessons of the account's class for 21 days from the REST interface of
  the WebUntis web app (a class account is enough). `GET /api/substitutions` combines them
  with the plan (`mergeUntis`): entries in both sources are completed (original teacher,
  substitute, room change, subject, text – the Schulportal's values win, `source: "Schulportal +
  WebUntis"`), entries only WebUntis has are added (`source: "WebUntis"`), days after the end of
  the plan become new days. Notifications get the plan without the completions (fingerprints).
  The regular lessons of the current and the next week are compared with the Schulportal
  timetable (`compareTimetables`); `GET /api/timetable` then adds `differences` and the page
  *Stundenplan* shows a warning. Login per account: address (host or pasted web address), school
  (default: first part of the host), user name, password.

Failures are retried after 5, 10, 20 … min (at most the interval); `SYNC=false` disables the
schedule (data is then loaded on demand). The `ResponseCache` answers from the cache right away
and refreshes expired entries in the background (stale-while-revalidate); entries are persisted
in the `cache` table, so they are there after a restart. Entries count as fresh for their sync
interval + 5 min while the sync covers them, otherwise for the TTLs in `CacheTtl`.

### Updates

`UpdateService` (`lib/src/update/`) checks the latest GitHub release every 12 hours
(`UPDATE_CHECK`) and installs it on request (`POST /api/update/install`). Downloads only come
from `github.com/StefanRiese/lumo` releases and are checked against their `.sha256`. How it
installs depends on the installation (`mode`):

| Mode | When | How |
|---|---|---|
| `systemd` | Linux service installed by install.sh (`UPDATER=systemd` in the unit) | writes the version to `DATA_DIR/update-request`; root units `lumo-update.path`/`.service` run `install.sh --auto-update` (newer releases only); failures come back via `DATA_DIR/update-result` |
| `windows` | Windows desktop build | downloads the exe, renames itself to `.old`, puts the new one in place, restarts |
| `macos` | macOS desktop build | unpacks the app to `DATA_DIR/update/`, exits with code 80; the menu bar app swaps the bundle |
| `manual` | development builds, other installations | notice only |

### API

Full reference with data models and examples: [docs/API.md](../docs/API.md).

All responses are JSON. Data endpoints need the session cookie from the login.

| Method | Path | Notes |
|---|---|---|
| GET | `/healthz` | `{"status": "ok", "app": "lumo", "id": "<uuid>", "version": "v0.28.0", "setup": false}`, no login |
| POST | `/api/auth/login` | body `{"password": "…"}`, `Content-Type: application/json`; sets cookie `sph_session` |
| POST | `/api/auth/logout` | |
| GET | `/api/auth/me` | `{"authenticated": bool}` |
| GET | `/api/account` | enabled features |
| GET | `/api/timetable` | |
| GET | `/api/substitutions` | filtered by the permanent class filter (`substitutionFilter` in `/api/settings`); `?alle=1` = full plan; URL filters `klasse`, `art`, `ohne_art`, `suche`, `von`, `bis` |
| GET | `/api/calendar?from=YYYY-MM-DD&to=YYYY-MM-DD` | default today … +60 days, max 400 days; `suche`, `kategorie` |
| GET | `/api/courses` | |
| GET | `/api/courses/{id}` | history, grades, exams, attendance |
| GET | `/api/homework` | current homework (portal overview) |
| GET | `/api/homework?alle=1` | all homework incl. done and older entries (course histories); `suche` on both |
| PUT | `/api/courses/{id}/entries/{entry}/homework` | body `{"done": true\|false}`; marks homework as done/undone **in Schulportal**; cached lists are patched, not reloaded |
| GET | `/api/grades` | grades and exams of all courses |
| GET / PUT | `/api/settings` | `subjectColors`, `courseSubjects`, `substitutionFilter`; PUT keeps fields not sent |
| POST | `/api/refresh` | starts a sync of all data in the background → `202 {"refreshing": true}` |
| GET | `/api/sync` | sync status per task (last run/success/error, interval, next run) |
| GET | `/api/events` | Server-Sent Events: `update {key, fetchedAt}`, `sync {running}` |
| GET | `/api/notifications` | notification settings and status |
| POST | `/api/notifications/test` | test message |
| POST | `/api/notifications/check` | sync + check now → `{"sent": n}` |
| GET | `/api/setup` | `{"setupRequired": bool}`, no login |
| GET | `/api/server-settings` | settings (secrets only as set/unset), sources, pending restart |
| PUT | `/api/server-settings` | `{"settings": {KEY: value}, "appPassword"?, "currentPassword"?}`; finishing the setup logs in |
| GET / POST | `/api/accounts` | the accounts (children) / add one (login tested first; with the setup token it creates the first) |
| POST | `/api/accounts/test` | try the logins of an account body, store nothing; max. 5 per 5 min |
| PUT / DELETE | `/api/accounts/{id}` | change an account / remove it (not the last) |
| ANY | `/api/accounts/{id}/…` | the per-account endpoints above for one child (without the prefix: the first account) |
| POST | `/api/restart` | restart the server (`202`; `409` where it cannot) |
| GET | `/api/schools?q=…` | school search in the public school list of Schulportal Hessen |
| GET | `/api/meals` | school meals (Caseda): balance and own orders (read-only) |
| GET | `/api/update` | version (`current`), latest release, update state; the web UI also compares `current` to reload an installed app after an update |
| POST | `/api/update/check` | look for a new release now |
| POST | `/api/update/install` | install the latest release (202, async; see docs/API.md) |

The settings endpoints need the login – or, in setup mode, the setup token.

Data responses:
`{"data": …, "key": "…", "fetchedAt": "…", "cached": bool, "stale": bool, "refreshing": bool}`.
`stale` = the last refresh failed (portal down), `refreshing` = a refresh runs in the background.
`?refresh=1` waits for fresh data instead.

Errors: `{"error": {"code": "…", "message": "…"}}`

| Status | Code | Meaning |
|---|---|---|
| 400 | `bad_request` | invalid parameters |
| 400 | `invalid_settings` | settings rejected; `problems` lists them |
| 400 | `sph_login_failed` | the Schulportal login of a new or changed account does not work |
| 401 | `unauthorized` / `invalid_password` | not logged in / wrong web UI password |
| 403 | `setup_token_invalid` / `invalid_password` | setup token missing or wrong / wrong current password |
| 400 | `meals_login_failed` / `untis_login_failed` | the Caseda / WebUntis login of an account does not work |
| 404 | `unknown_account` | no account with that id |
| 409 | `restart_unsupported` | the server cannot restart itself here |
| 404 | `feature_disabled` / `not_found` | applet not enabled / unknown course or path |
| 404 | `meals_disabled` | school meals not set up or switched off |
| 415 | `unsupported_media_type` | request without JSON content type |
| 429 | `too_many_attempts` | too many failed logins or test logins (`Retry-After` header) |
| 502 | `sph_bad_response` | unexpected portal response |
| 503 | `sph_auth_failed` / `sph_unavailable` / `setup_required` | Schulportal login failed / portal down / not set up |
| 503 | `meals_auth_failed` / `meals_unavailable` / `untis_unavailable` | Caseda login rejected / Caseda or WebUntis not reachable |

If `WEB_DIR` is set, the server also serves the web UI from there (the desktop builds embed
it); unknown non-API paths return `index.html`.

## Notifications

`Poller` checks the data of every sync of substitutions, homework and
grades for new items and sends them to the registered devices with Web
Push; without a device they are only recorded. It also reports a low school meals balance and a
sync that keeps failing.

```
lib/src/storage/app_database.dart   SQLite: seen items, status, web sessions (hashed), cache
lib/src/notify/change_detector.dart fingerprints + German notification texts (pure functions)
lib/src/notify/poller.dart          baseline on first run, retry on send failure
lib/src/notify/notifier.dart        notification, name of the child in front of the title
lib/src/notify/web_push.dart        devices, delivery, retries (stored as JSON in `meta`)
lib/src/notify/web_push_crypto.dart encryption (RFC 8291) and VAPID (RFC 8292) with pointycastle
```

- first run per kind records a baseline without notifications
- an item is marked as seen only after its notification was sent: at least one device got it;
  the others are tried again in memory for about an hour
- the VAPID key is created once; the devices are bound to it (a lost database means registering
  them again)
- more than 8 new items at once → ONE notification with all of them (grouped by day or
  course; a very long text is cut at about 3.5 KB with „… und n weitere“, push services refuse more than 4 KB)
- entries added from WebUntis are notified like the others

## Native build

```sh
dart build cli -t bin/server.dart -o build/server
./build/server/bundle/bin/server            # run
./build/server/bundle/bin/server check      # verify SQLite (and embedded files: --desktop)
./build/server/bundle/bin/server version
```

The bundle contains the executable and `lib/libsqlite3.so` (SQLite is bundled by the
`sqlite3` package's build hook).

Release builds come from `bash deploy/build-release.sh` (repository root): a Linux archive
with server, password tool, web UI and install files, the Windows tray exe, or the macOS build
for the app bundle (see `deploy/DESKTOP.md`).
