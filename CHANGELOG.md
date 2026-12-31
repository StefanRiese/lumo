# Changelog

All notable changes to this project are documented here.
Format: [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), versioning: [SemVer](https://semver.org/).
Pushing a tag `vX.Y.Z` builds and publishes the release (see `deploy/README.md`).

## [Unreleased]

## [0.32.1] – 2026-12-31

### Changed
- WebUntis and Caseda: after a rejected login the server tries again only once a day (or when you
  refresh or change the login), so the account does not get locked. The notification about it
  comes at once.
- A new port is tried before it is saved; one that is in use is refused. `install.sh --configure`
  offers to reset the address and port changed in the web UI.

### Fixed
- Notifications: a substitution was not reported if the plan already had the same line for
  another class.
- WebUntis: with parallel groups (for example religion and ethics) a cancelled lesson could be
  missing or show the data of the other group.
- The class filter treats „5eG“ and „05eG“ as the same class.
- The app shows current data when it is opened again after a while in the background, after an
  interrupted connection and after midnight.
- After changing an account to another person, data of the old account could appear again.
- „heute“ and „morgen“ in notifications were wrong on the days the clock changes.
- WebUntis, Caseda and the school list: a connection that stopped halfway blocked the background sync.
- Devices in use stay logged in: the cookie is renewed, not only the session on the server.
- `install.sh`, HTTPS and the announcement in the network use the port set in the web UI and follow
  a change of it.
- Settings: an invalid value on another tab blocked saving without a message.
- Updates: if an installation fails or the new version does not start, the previous version is
  restored.
- Windows: „Neu starten“ could end with Lumo not running.

### Security
- A stored WebUntis or Caseda password is only used for the address and user it was saved for.
- Login limit: attempts sent at the same time are all counted.
- „Hinter einem Reverse-Proxy“: the login limit uses the address added by the proxy; before, clients
  could make one up.
- `install.sh` (root) no longer follows links in the data folder of the service.

## [0.32.0] – 2026-12-30

### Added
- Notification when the school meals balance (Caseda) falls below the limit, with the amount:
  *Einstellungen → Benachrichtigungen → Guthaben Schulessen*. Once each time it falls below, again
  after it was topped up. If the kinds of notifications were changed in the web UI or
  `config.env` before, switch it on there (`NOTIFY=…,balance`).
- Devices with notifications can be renamed (*Umbenennen*), for example to tell two iPhones apart. API:
  `PUT /api/push/subscriptions/{id}`.

### Changed
- Notifications about homework and grades open *Hausaufgaben* and *Noten* (before: the page of
  the subject if there was only one).

### Fixed
- Tapping a notification while Lumo is open shows the page it is about (for example
  *Schulessen* for the balance): the app now changes the page itself, because not every browser
  lets the notification do it.

## [0.31.0] – 2026-12-30

### Added
- **Push notifications directly on the phone or computer (Web Push)**, without an extra app:
  *Einstellungen → Benachrichtigungen → Auf diesem Gerät einschalten*. Each device chooses the
  children it is notified about; the settings list all devices with test and remove. Messages are
  encrypted for the device. Needs HTTPS (except on the computer the server runs on); on iPhone and
  iPad Lumo must be installed on the home screen (iOS 16.4 or newer). See `deploy/README.md`.
- `install.sh --https` sets up HTTPS on the server: nginx with a certificate from an own CA
  (limited to this server, renewed automatically) and a page `http://<name>/` that explains how each
  device trusts it. The HTTP port stays open, e.g. for Home Assistant; `--https-off` removes it.
- The login limit counts the real clients behind a proxy on the same machine, also without
  „Hinter einem Reverse-Proxy“.
- API: `GET /api/push`, `POST /api/push/subscriptions`, `DELETE /api/push/subscriptions/{id}`,
  `POST /api/push/subscriptions/{id}/test`; `GET /api/status` has the service `webpush`.

### Removed
- **ntfy.** After the update no messages are sent to ntfy any more: switch the notifications on
  once on each device. `NTFY_URL`, `NTFY_TOPIC`, `NTFY_TOKEN` and `APP_URL` are ignored and can be
  deleted from `config.env`; `PUT /api/server-settings` refuses them, and the service `ntfy` is
  gone from `GET /api/status`.

### Fixed
- *Einstellungen → Entwickler* no longer shows a child's name twice in front of a notification.

## [0.30.2] – 2026-12-30

### Changed
- Updated liblanis to 0.3.8 (timetable: a portal outage (HTTP 503) and an expired login are
  recognized as such) and the other packages (dio 5.12.0, sqlite3 3.9.4, html 0.15.8,
  shelf_static 1.2.1). Built with Dart 3.14.5.

## [0.30.1] – 2026-12-11

### Fixed
- Vertretungen and Heute no longer show yesterday's substitutions in the morning. The sync pauses
  at night (22–6 h), so the cached plan still started with the previous day; days before today
  (also those added from WebUntis) are now left out of `GET /api/substitutions`.

## [0.30.0] – 2026-12-09

### Added
- Grades get a full date with the year (`fullDate`, `YYYY-MM-DD`) when they are loaded from the
  Schulportal. Some schools show grade dates without a year („So, 15.11.“); Lumo adds the year of
  the latest such day (up to a week ahead), checked against the weekday. The web UI shows grade
  dates with the year. `date` stays as the portal delivers it, so no grade is announced again.

## [0.29.1] – 2026-12-07

### Changed
- Web UI: the homework copy button moved to the upper right corner of the entry and no longer stays highlighted after a click.

## [0.29.0] – 2026-12-07

### Added
- Web UI: a small copy button on every homework entry copies it as plain text (course, date, task) for pasting into a chat.

## [0.28.0] – 2026-11-27

### Added
- `GET /healthz` also reports the installed `version` and whether the server is still in setup
  mode (`setup`), so monitoring and clients can tell "running but not set up" from "running"
  without a login.

## [0.27.1] – 2026-11-25

### Changed
- Updated liblanis to 0.3.4 (more robust re-authentication and error handling, distinct login
  errors for parent accounts) and sqlite3 to 3.9.2.

## [0.27.0] – 2026-11-23

### Added
- The server has an identity: a UUID created on the first start (kept in the database; `SERVER_ID`
  in `config.env` overrides it). `GET /healthz` reports it as `id`, and `install.sh` announces it
  in the mDNS record (`id=<uuid>`), so clients like the Home Assistant integration recognise the
  server whatever address (IPv4, IPv6, name) they reach it by.

## [0.26.3] – 2026-11-20

### Fixed
- Parent accounts: the full homework list („alle“) and the course history showed every older
  homework as open. The portal gives parents a done/open marker only for the latest entry of each
  course, so older entries now count as done.

## [0.26.2] – 2026-11-20

### Fixed
- Parent accounts: courses, homework and grades failed with „Das Schulportal hat unerwartete Daten
  geliefert“ since 0.26.1 (only the Stundenplan worked). The course pages are now read with
  liblanis' parent parser.

## [0.26.1] – 2026-11-20

### Changed
- liblanis 0.2.1 (was 0.1.5): parent accounts' timetable, courses and homework status are now
  read by liblanis itself; Lumo's own workarounds (course pages, timetable applet) are removed.

## [0.26.0] – 2026-11-18

### Added
- `install.sh` announces the server as the mDNS service `_lumo._tcp`, so the Home Assistant
  integration (`ha-lumo` from 0.3.0) discovers it automatically.

## [0.25.6] – 2026-11-18

### Changed
- App icon: the four squares are larger, the indigo border around them thinner (web icon, home
  screen icon, Windows / macOS app and menu bar icons).

## [0.25.5] – 2026-11-18

### Fixed
- Side menu (wide screens, e.g. iPhone in landscape) scrolls on its own, apart from the page, when
  it is taller than the screen.
- iPhone in landscape: the side menu no longer adds the Dynamic Island space on top of its normal
  padding (less empty space on the left).

## [0.25.4] – 2026-11-18

### Fixed
- iPhone in landscape: the top bar, side menu and bottom bar no longer sit behind the Dynamic
  Island / notch (the safe areas on the left and right are respected).

## [0.25.3] – 2026-11-18

### Fixed
- *Einstellungen → Entwickler → Abgleich* no longer overflows the screen on phones: every area is
  shown as a small card instead of a wide table.

## [0.25.2] – 2026-11-17

### Fixed
- Homework notifications also cover homework that only appears in the full homework list (older
  lesson entries, courses without a current entry): the course page sync (every 2 h) announces it
  once; before, only the 15-minute overview was watched. The first run after the update only
  records the list, so no old homework is announced.

## [0.25.1] – 2026-11-17

### Added
- *Vertretungen*: every notice (e.g. „Von Entfall betroffene Klassen“) has an „Ausblenden“ button
  that adds its heading to the hidden notices of the child. Undo under *Einstellungen →
  Vertretungen*. Not shown with „Alle Klassen“ (`?alle=1`), which ignores the filter.

## [0.25.0] – 2026-11-17

### Changed
- All sync intervals can be set under *Einstellungen → Abgleich*: besides substitutions/homework
  and course pages now also the calendar (default 60 min), timetable and account (360 min) and
  school meals (120 min). New keys `CALENDAR_INTERVAL_MINUTES`, `TIMETABLE_INTERVAL_MINUTES`,
  `MEALS_INTERVAL_MINUTES`; the defaults are the old fixed values.
- The *Entwickler* tab has five sections of their own, in this order: Abgleich, Benachrichtigungen,
  Log, Update, Neustart. The log filters only reload the log.

### Fixed
- The refresh icon in the top bar spun clockwise while its arrows point counter-clockwise; it now
  spins the way the arrows point.

## [0.24.0] – 2026-11-17

### Added
- Notification „Abgleich fehlgeschlagen“ when a part of the data (Stundenplan, Vertretungen, …)
  could not be loaded three times in a row, e.g. because the portal changed its pages. New
  entry „Fehler beim Abgleich“ under *Einstellungen → Benachrichtigen bei* (`NOTIFY=…,errors`);
  on by default where `NOTIFY` is not set, otherwise switch it on there.
- *Einstellungen → Entwickler*: list of the notifications of the last 7 days, newest first, with
  time and text. Also without ntfy: then the notifications are only recorded and marked „nicht
  gesendet“. New endpoint `GET /api/notifications/log`.
- *Einstellungen → Entwickler* starts with „Letzter Abgleich“: per child and area when it last
  ran, when it last worked, what failed and when it runs next.

### Changed
- More than 8 new substitutions, homework entries or grades at once now come in ONE notification
  that lists all of them (grouped by day or course), instead of a summary with „Details in der
  App“.
- *Update* and *Neustart* moved from *Allgemein* to the *Entwickler* tab (a link to `#update` still
  opens it).

## [0.23.1] – 2026-11-17

### Changed
- *Einstellungen → Entwickler* is its own tab, loads the log when it is opened, and every log
  level has its own color (Fehler red, Warnung amber, Info blue, Debug gray).

## [0.23.0] – 2026-11-17

### Added
- *Einstellungen → Entwickler*: shows the server log (the last 1000 lines since the start),
  filtered by Fehler / Warnung / Info / Debug and by text. Debug shows the requests to the
  server. New endpoint `GET /api/logs`.

## [0.22.0] – 2026-11-17

### Added
- *Einstellungen → Kalender*: hide calendar entries by their title, e.g. the week markers „A-Woche“
  and „B-Woche“. Applies on all devices (for the child of the tab) in the calendar and on *Heute*.

## [0.21.1] – 2026-11-17

### Changed
- Updated liblanis to 0.1.5 (fixes parsing of student lessons).

## [0.21.0] – 2026-11-12

### Added
- *Einstellungen → Update* shows that Lumo is free software under the GPL-3.0, with links to the
  source code and the license (the Windows exe carried no license notice before).
- The releases include the license notices of the bundled packages (`THIRD-PARTY-LICENSES.txt`,
  also at `/THIRD-PARTY-LICENSES.txt` in the web UI).

## [0.20.1] – 2026-11-11

### Fixed
- Phone: the details of the status LEDs opened partly outside the screen on the left. On small
  screens the panel now spans the screen width below the top bar.

## [0.20.0] – 2026-11-11

### Added
- **Status LEDs** in the top bar: the connection to the server and the health of the Schulportal,
  school meals (Caseda) and WebUntis of the shown child, plus ntfy and the update check. Green =
  fine, yellow = limited or retrying, red = down (login rejected, three failed attempts in a row,
  server or ntfy not reachable), gray = not known yet. A click shows the details of all children
  with the last successful update; the state is also written out, not only shown as a color. API:
  `GET /api/status`. Mock server: `MOCK_STATUS=bad`.

## [0.19.5] – 2026-11-11

### Fixed
- Parent accounts: open homework showed as done, so only closed homework was listed. A parent's
  page has no checkbox but a status label on every homework („erledigt“ / „offen“); „offen" is
  now read as not done.

## [0.19.4] – 2026-11-11

### Added
- **Parent accounts** now show what the portal offers them: Stundenplan (liblanis only counted it for
  students, the portal shows it to parents too), Mein Unterricht with all courses, their entries,
  Hausaufgaben, Noten and Klausuren, and Kalender. Vertretungen stays off because the portal does
  not offer it to this account type. Homework is read-only (marking it as done is a pupil's action
  in the portal; the checkbox is replaced by „erledigt“). With several children in one parent
  account the first one is shown.
- Mock server: `MOCK_PARENT=1` makes the first account a parent account.

### Changed
- Stundenplan: the warning „Achtung: Schulportal und WebUntis zeigen einen unterschiedlichen
  Stundenplan“ is shown below the timetable instead of above it.

## [0.19.3] – 2026-11-11

### Fixed
- The update check offered the wrong release when releases were published out of order (GitHub's
  „latest release“ is the one published last, not the highest version). The server now reads the
  release list and takes the highest version; drafts and pre-releases are ignored.

## [0.19.2] – 2026-11-11

### Changed
- The settings page always opens on the tab *Allgemein* (links to a section such as
  `#vertretungsplan` still open the tab that has it).

## [0.19.1] – 2026-11-11

### Added
- **Restart button.** *Einstellungen → Allgemein → Neustart* restarts the server (also offered in
  the notice „Neustart nötig“ after changing network settings); the page reloads itself when the
  server is back. It works in the Windows and macOS app and for the systemd service (the server
  exits with code 81 and `Restart=on-failure` starts it again); for a server started by hand it
  is not offered. API: `POST /api/restart`, `canRestart` in the server settings.

### Changed
- **More in the log (`journalctl -u lumo`) when something fails.** Failed requests, background
  syncs, refreshes of expired data, wrong web logins and failed account tests now log what
  failed and where: the account (`[id]`, see the startup lines `Account [id]: …`), the exception
  with its cause, HTTP method, address (without query) and status of portal requests, and the
  first lines of the code that threw it. The portal service logs the first failed attempt and the
  retry after a new login; unhandled errors are logged before the process ends. Expected answers
  (area not enabled, unknown course) are not logged; passwords and personal data never are.

## [0.19.0] – 2026-11-11

### Fixed
- Marking homework as done failed with „Das Schulportal hat unerwartete Daten geliefert“ since
  0.18.2: the repair of the course overview page also changed the portal's short answer „1“ to
  the change. It is now only applied to pages that are loaded, never to answers.

### Changed
- **All accounts are equal.** The first account is no longer special: the settings `SPH_SCHOOL_ID`,
  `SPH_USERNAME`, `SPH_PASSWORD`, `ACCOUNT_NAME`, `CASEDA_ENABLED`, `CASEDA_URL`,
  `CASEDA_USERNAME`, `CASEDA_PASSWORD`, `UNTIS_ENABLED`, `UNTIS_SERVER`, `UNTIS_SCHOOL`,
  `UNTIS_USERNAME` and `UNTIS_PASSWORD` are gone. Schulportal, Caseda and WebUntis logins belong
  to the account, in *Einstellungen* every child's tab has the same form, and a login is tested
  with „Anmeldung prüfen“ or when saving. Only `CASEDA_BALANCE_WARNING` (for all children) stays a server setting, now in
  the tab *Allgemein*.
- **Update function.** On the first start after the update the server turns the old settings
  (web UI, config file or environment) into the first account, moves its cached data,
  notification state, filter and colors along, and deletes the old keys from the web UI settings.
  This happens once, in one transaction; accounts added with 0.18 stay. The old keys in
  `config.env` are ignored afterwards. Going back to 0.18 would need a backup of `lumo.db`.
- Setup page: the account is created with the web password in two steps (password first, then
  the account with its login test), so a wrong login can be corrected and sent again.
- `install.sh --configure` no longer asks for the Schulportal login of an installation that is
  set up already (the accounts are managed in the web UI).
- API: accounts have random ids (`main` only for an account taken over from the old settings);
  `GET /api/accounts` has no `primary`; any account can be removed except the last one;
  `POST /api/accounts` works with the setup token and ends the setup together with the web
  password; the name is optional (default: the user name).

### Removed
- API: `POST /api/server-settings/test-login`, `…/test-caseda` and `…/test-untis`; the new
  `POST /api/accounts/test` replaces them (Schulportal, Caseda and WebUntis of an account at once;
  empty passwords of an existing account use the stored ones). The button „Anmeldung prüfen“ is
  in every account form, on the tab *+ Kind* and on the setup page.

## [0.18.2] – 2026-11-11

### Changed
- Settings are split into tabs: *Allgemein* (notifications, sync, web UI, update), one tab per
  child (login, substitution filter, school meals, colors) and *+ Kind*. Choosing a child's tab
  also switches the child shown in the top bar. Links like `/einstellungen#vertretungsplan`
  open the right tab.

### Fixed
- Parent accounts (and any account whose „Mein Unterricht“ page has no course list) no longer
  fail with „Das Schulportal hat unerwartete Daten geliefert“: Hausaufgaben, Noten and Fächer
  are empty instead of an error. Incomplete course cards and entries on that page are skipped.
- The settings page opens even when the portal data of the shown account cannot be loaded, so
  such an account can still be changed or removed.
- Errors about unexpected portal data name the failing liblanis line in the server log.

## [0.18.1] – 2026-11-11

### Fixed
- Phone: the tab bar at the bottom no longer scrolls away or lags in long lists (e.g. Hausaufgaben).

## [0.18.0] – 2026-11-11

### Added
- **Several children on one server.** *Einstellungen → Kinder* adds further Schulportal accounts
  (name, school, login, optionally Caseda and WebUntis); a drop-down in the top bar switches
  between them. Every child has its own cached data, background sync, substitution filter,
  subject colors and notification status; the web password, sync schedule and ntfy are shared.
  Notifications start with the child's name once there are several, and their links open that
  child. The first account is configured as before (new setting `ACCOUNT_NAME` for its name).
  Nothing changes for a server with one account, and existing databases are used as they are.
- API: `GET/POST /api/accounts`, `PUT/DELETE /api/accounts/{id}`, and every per-account endpoint
  below `/api/accounts/{id}/…` (without the prefix the first account answers).

## [0.17.0] – 2026-11-10

### Changed
- The name `lumo.local` now comes from `avahi-daemon`, which `install.sh` installs on Linux (the
  standard mDNS responder; works with Windows and iPhone). Lumo's own mDNS responder and
  `MDNS_NAME` are removed: its answers were not accepted by Windows. A line `MDNS_NAME=…` in
  `config.env` is ignored and can be deleted. Windows and macOS announce their computer name
  (`<computername>.local`) themselves.
- With „Auch von anderen Geräten“ (`HOST=0.0.0.0`) the server also listens on IPv6. Windows
  resolves `lumo.local` to the IPv6 address, so the browser could not connect before (ping worked).
  Without IPv6 on the machine it listens on IPv4 as before.
- Release notes contain only the changes and the compare link (no installation section).

## [0.16.4] – 2026-11-10

### Fixed
- mDNS: AAAA questions for `lumo.local` now really get the „no IPv6 address“ answer (NSEC); 0.16.2 contained the answer but never sent it.

## [0.16.3] – 2026-11-10

### Fixed
- mDNS: answers are sent with IP TTL 255 as the standard requires; Windows and Apple devices dropped them before.

## [0.16.2] – 2026-11-10

### Fixed
- mDNS: AAAA questions for `lumo.local` are answered with „no IPv6 address, only IPv4“ (NSEC) so that Windows does not wait for a missing answer.

## [0.16.1] – 2026-11-10

### Fixed
- mDNS: `lumo.local` now also works in containers that cannot list network interfaces (error „Bad value for ai_flags“); the addresses are read from `/proc/net/fib_trie` there.

## [0.16.0] – 2026-11-10

### Added
- mDNS: the server is reachable as `http://lumo.local:8080` (name via `MDNS_NAME`, `off` disables it).
- Settings: ports below 1024 are rejected when the server is not allowed to open them (it would not start after the restart); the port field shows a hint.

## [0.15.1] – 2026-11-10

### Changed
- Phone tab bar: „Hausaufgaben“ is shown as „HA“ so the label is no longer cut off.
- Substitution cards: the strip on the left uses the subject color, like lessons and homework (before: always orange/red).

## [0.15.0] – 2026-11-10

### Added
- Button in the top bar to switch between light and dark by hand (remembered per device; until
  then the device decides).

### Changed
- The top bar no longer shows „Stand vor … Min.“; it only says „Wird aktualisiert …“ while data
  loads and „Offline – Stand …“ when the portal is not reachable.
- Color scheme *Lumo (Indigo)* is easier to tell from the blue one: indigo top bar, gold marker
  for the active page, stronger lavender background and borders (light and dark).

## [0.14.0] – 2026-11-10

### Added
- Second color scheme **Lumo (Indigo)** from the app icon, light and dark (follows the device).
  Choose it in *Einstellungen → Web-Oberfläche → Farbschema*; it applies immediately and is
  remembered per device (the default stays blue).

### Changed
- The logout button moved from the top bar to *Einstellungen* (group *Web-Oberfläche*, „Abmelden“).

## [0.13.0] – 2026-11-10

### Changed
- New name and icon: **Lumo – Dein Schulalltag. Einfach organisiert.** (was: Gong). The icon is a
  timetable grid with one checked cell. Everything was renamed, as with 0.8.0: repository
  `StefanRiese/lumo`, release files (`lumo-linux-x64.tar.gz`, `lumo-windows-x64.exe`,
  `lumo-macos-universal.zip`), macOS app (`Lumo.app`), paths (`/opt/lumo`, `/etc/lumo`,
  `/var/lib/lumo`), systemd units (`lumo.service`, `lumo-update.*`), system user `lumo`,
  desktop data folders and the database (`lumo.db`). **Installations of 0.12.0 and earlier
  cannot update themselves to this version** (the update looks for the old release files):
  install anew and copy `config.env` / the database if needed.

## [0.12.0] – 2026-11-10

### Added
- **WebUntis as a second source for the timetable:** the regular lessons of the current and the
  next week are compared with the Schulportal timetable. If they differ (a lesson only in one
  source, another subject, another room), the *Stundenplan* page shows a warning that lists the
  differences. Parallel groups (religion / ethics) and days without WebUntis lessons (holidays)
  are not reported. `GET /api/timetable` gets an optional `differences` field.

## [0.11.1] – 2026-11-10

### Changed
- The settings page no longer has a full-width save bar: „Speichern“ and „Verwerfen“ are a small
  floating entry at the top that appears only while something is unsaved; „Gespeichert.“ shows
  briefly, errors stay until the next change.

## [0.11.0] – 2026-11-10

### Changed
- **Settings restructured:** everything is on one page (*Einstellungen*) in eight flat groups –
  Schulportal, Vertretungen (own class, filters and WebUntis), Schulessen, Fächer & Farben,
  Benachrichtigungen, Abgleich, Web-Oberfläche (password, login duration, network) and Update –
  with **one „Speichern“ button** instead of one per section (and instead of settings that saved
  themselves). The page shows unsaved changes, asks before they are lost and saves only what
  changed. The page *Einstellungen → Server* and the long link lists are gone; old addresses and
  anchors lead to the new page, the desktop apps open it directly.

## [0.10.2] – 2026-11-10

### Fixed
- The web UI installed as an app (home screen) kept showing an old version after a server
  update, because the phone keeps the app in memory and does not reload it. The app now checks
  the server version when it starts, when it becomes visible again, when the network is back and
  every 10 minutes, and reloads itself after an update (not while typing).

## [0.10.1] – 2026-11-10

### Changed
- WebUntis and the Schulportal are now really combined: a Schulportal entry that WebUntis also
  has is completed with what only WebUntis knows (original teacher, substitute, room change,
  subject, text; the Schulportal's values win) and marked „Schulportal + WebUntis“. Changes only
  WebUntis has are still added („laut WebUntis“). Notifications are not affected.
- The replaced teacher is struck through, like in WebUntis.
- Vertretungen and Heute show a teacher change as „Becker → Wolf“ (Lehrkraft), a substitute
  without a named teacher as „Vertretung: Wolf“, and a missing teacher without a substitute as
  „Becker entfällt“ (before: two separate rows).

## [0.10.0] – 2026-11-10

### Added
- **WebUntis as an optional second source for the substitutions.** Changed lessons of the
  class (cancellations, substitute teachers, room changes, texts) are added to the Vertretungen
  when the Schulportal plan does not have them yet – for example for later days. These entries
  are marked „laut WebUntis“; notifications cover them too. Set up in *Einstellungen → Server →
  Vertretungen* (address, user name, password – a class account is enough; login test shows
  the class). Read-only. `bin/untis.dart` compares both sources on the command line.

## [0.9.2] – 2026-11-10

### Added
- New page **Schulessen** (menu item when Caseda is switched on): own orders of this week and
  the next two weeks day by day, with price, allergens, weekly total, the balance and the
  link to the ordering page.

### Changed
- Heute shows only the ordered meal (and further orders) without the balance, with a link to
  the new page.

## [0.9.1] – 2026-11-10

### Fixed
- Hausaufgaben, Noten and Kurse failed with „Das Schulportal hat unerwartete Daten geliefert.“:
  the portal changed the teacher list on the course pages, which liblanis 0.1.4 cannot read
  any more. Gong now adapts the page before liblanis parses it.

## [0.9.0] – 2026-11-10

### Added
- School meals from **Caseda Schulmenü**: Heute shows the meal ordered for the day, further
  orders and the balance (highlighted when it is low), with a link to the ordering page.
  Read-only – ordering stays on the Caseda website. Set up and switched on/off in
  *Einstellungen → Server → Schulessen* (e-mail, password, login test, warning amount); the
  background sync refreshes it every 2 hours. `GET /api/meals`; `bin/caseda.dart` for the
  command line.
- REST API: the filters of the web UI pages also work as URL parameters on the API, e.g.
  `/kalender?suche=05eg` → `/api/calendar?suche=05eg`. `/api/substitutions` accepts `suche`,
  `klasse`, `art`, `ohne_art`, `von` and `bis` (on top of the permanent filter, or of the
  full plan with `alle=1`); `/api/calendar` accepts `suche` and `kategorie` (e.g.
  `kategorie=Klausuren,Arbeiten`), `/api/homework` accepts `suche`.
- Kalender: `?kategorie=Klausuren` shows only these categories (temporary, the saved category
  chips stay as they are), so page and API URLs match.

## [0.8.3] – 2026-11-09

### Changed
- Stundenplan on phones: subject abbreviations (M, D, E, Geo, PoWi …) and the weekdays
  (Mo … Fr) are shown in a clearly larger font; long subject names stay small and hyphenated.
  Taller rows and larger lesson numbers/times use the screen height (checked at the viewport
  of iPhone 15 and iPhone 11).

## [0.8.2] – 2026-11-09

### Changed
- Einstellungen grouped: Vertretungsplan, Benachrichtigungen, Konto & Server (links to the
  server settings), Fächer & Farben. „Meine Klasse“ is a dropdown with the classes of the
  current plan (one class); hiding types and notices moved to „Weitere Filter“.
- Server-Einstellungen grouped under Konto, Daten, Benachrichtigungen and System; an
  available update is shown at the top, otherwise under System. Every section can be linked
  (`#schulportal`, `#passwort`, `#abgleich`, `#benachrichtigungen`, `#netzwerk`, `#update`).

## [0.8.1] – 2026-11-09

### Changed
- Stundenplan: the week table (days as columns) is now also used on phones instead of a list
  per day – compact with short weekdays („Mo“ … „Fr“), a narrow time column, smaller fonts
  and subject names that wrap with hyphenation; the teacher is only shown on wide screens
  (and in the tooltip). Break rows are lower. Below 330 px the table scrolls sideways.

## [0.8.0] – 2026-11-09

### Changed
- New name: **Gong – dein Schulportal-Begleiter für Hessen** (was: schulportal-client). The
  repository is now `StefanRiese/gong`; everything was renamed: release files
  (`gong-linux-x64.tar.gz`, `gong-windows-x64.exe`, `gong-macos-universal.zip`), the
  macOS app (`Gong.app`), web UI, paths (`/opt/gong`, `/etc/gong`, `/var/lib/gong`),
  systemd units (`gong.service`, `gong-update.*`), system user `gong`, desktop data
  folders (`%LOCALAPPDATA%\gong`, `~/Library/Application Support/gong`) and the database
  (`gong.db`). Installations of earlier versions are not migrated – install anew.

## [0.7.0] – 2026-11-09

### Added
- App updates from the web UI: the server checks GitHub for new releases (every 12 hours,
  `UPDATE_CHECK`), shows a notice with the release notes and installs the update with
  „Jetzt aktualisieren“ in *Einstellungen → Server → Update*. Downloads come only from the
  GitHub releases and are checked against their SHA-256; the page reloads when the new version
  runs.
  - LXC/Linux: through the new root units `schulportal-client-update.path`/`.service`
    (installed by `install.sh`), which run `install.sh --auto-update` – only newer releases,
    previous version kept for `--rollback`. Existing installations get them with the next
    `install.sh` run.
  - Windows: the exe replaces itself and restarts. macOS: the menu bar app swaps the app bundle.
- `GET /api/update`, `POST /api/update/check`, `POST /api/update/install`.

### Changed
- One icon everywhere: the mortarboard over the open book is now also used for the favicon,
  the logo in the web UI, the tray and menu bar icons and the small Windows icon sizes (before,
  small sizes showed only the mortarboard).
- *Einstellungen → Vertretungsplan*: notices of the substitution plan (e.g. „Allgemein“) can be
  hidden by their heading; they then disappear from Vertretungen and Heute
  (`substitutionFilter.hiddenNotices`; „Alle Klassen anzeigen“ still shows them).

## [0.6.0] – 2026-11-09

### Added
- Substitution plan filter in *Einstellungen → Vertretungsplan*: choose the own classes (from the
  classes in the current plan, or entered by hand), whether entries without class (break
  supervision, care) are shown, and which types to hide. Stored on the server: Vertretungen,
  Heute and notifications only show / report these entries, on all devices
  (`substitutionFilter` in `/api/settings`; `/api/substitutions?alle=1` for the full plan).
- Vertretungen: additional filters on the page – all classes, a single class, search
  (subject, teacher, room, note, …) and type chips; the page shows how many entries the
  permanent filter hides.

### Changed
- Heute only shows substitutions in the lessons for entries that name one of the own classes
  exactly and match period and subject. Before, any entry of the school's plan in the same
  period changed the lesson. Without own classes, Heute only lists the substitutions.
- `PUT /api/settings` keeps fields that are not sent (was: replace everything).

## [0.5.0] – 2026-11-09

### Added
- Background sync: the server keeps all data (Stundenplan, Vertretungen, Hausaufgaben, Noten,
  Kalender, course pages) up to date on its own during `ACTIVE_HOURS`, also without ntfy.
  Pages open right away from the cached data; expired data is refreshed in the background.
  `SYNC=false` switches it off (data is then loaded on demand).
- Cached data is stored in the database: available immediately after a restart and while the
  portal is down.
- Live updates: open pages update themselves when the server has new data (`/api/events`).
- „Neu laden“ starts a sync in the background; the button spins while the server syncs and
  the page updates when it is done. The status shows „· wird aktualisiert“ during a background
  refresh.
- `GET /api/sync` shows the sync status per data kind.
- Setup page in the web UI: without Schulportal login or web UI password the server starts in
  setup mode instead of failing. The setup page (school search by name, login test, web UI
  password) is protected by a one-time token from the setup link: the desktop apps open it in
  the browser on first start, `install.sh` and the log show it on the LXC server.
- *Einstellungen → Server* in the web UI: Schulportal login (with school search and login
  test), web UI password (needs the current one, logs out other devices), sync intervals and
  active hours, ntfy notifications (random topic), network. Changes apply without restart,
  except network settings. Stored in the database; they take precedence over `config.env`.
  Another school or user discards the cached data and notification state of the old account.

### Changed
- Course pages are loaded once per sync for grades, the full homework list and the course
  pages (previously separately), which halves the requests to the portal.
- New homework appears in the full homework list right after the 15-minute sync, not only
  after the next course page sync.
- `POLL_INTERVAL_MINUTES` defaults to 15 (was 20) and now also applies without notifications.
- `POST /api/refresh` answers `202` and syncs asynchronously (was: clear cache, `204`).
- Desktop apps: first start opens the setup page in the browser instead of `config.env` in
  Notepad / TextEdit; the tray / menu bar item „Einstellungen“ opens *Einstellungen → Server*.
  `config.env` is optional.
- `install.sh` starts the service also without credentials and prints the setup link; asking
  for the credentials in the terminal is optional.

## [0.4.0] – 2026-11-09

### Added
- Windows desktop app: a single `schulportal-client-windows-x64.exe` with the web UI built in.
  It runs without a console window as an icon in the notification area; right click opens a
  menu with „Schulportal-Client öffnen“, „Einstellungen bearbeiten“, „Protokoll anzeigen“,
  „Neu starten“ and „Beenden“ (double click opens the web UI). Uses the SQLite that ships
  with Windows.
- macOS desktop app: universal `Schulportal-Client.app` (Apple Silicon + Intel) as a menu bar
  app with the same menu, released as `schulportal-client-macos-universal.zip`.
- First start of the desktop apps creates `config.env` in the user profile and opens it in
  Notepad / TextEdit; a second start opens the web UI. See `deploy/DESKTOP.md`.
- `APP_PASSWORD` (plain text) as alternative to `APP_PASSWORD_HASH`; the server replaces it
  with the hash in the config file on start.
- App icon for the desktop apps (mortarboard over an open book): Windows exe icon (Explorer,
  taskbar), tray icon, macOS app and menu bar icon; generated by `deploy/desktop/make-icons.py`.
- `OPEN_BROWSER=true` opens the web UI in the default browser after start.
- `server check` verifies a build (SQLite, embedded files) and `server version` prints the
  version.

### Changed
- The web UI uses the new app icon (mortarboard over an open book) as favicon, PWA and
  home screen icon, like the desktop apps.
- `/healthz` also returns `"app": "schulportal-client"`.
- The release no longer contains per-architecture macOS archives or a Windows `.tar.gz`.

## [0.3.1] – 2026-11-09

### Fixed
- Portal outages (HTTP 5xx, e.g. `login.schulportal.hessen.de` answering 502) and connection
  problems are reported as „Das Schulportal ist gerade nicht erreichbar …“ instead of
  „unerwartete Daten“; cached data is served where available.
- The web UI starts even if the portal cannot be reached: it uses the sections of the last
  successful start and shows a notice with „Erneut versuchen“.

## [0.3.0] – 2026-11-09

### Changed
- One subject color assignment for the whole app: courses ("Mathematik 05eg") are matched
  automatically to timetable abbreviations ("M"), so Fächer, Hausaufgaben, Noten, course pages,
  Heute and Vertretungen use the same colors as the Stundenplan.
- Einstellungen → „Fächer & Farben“ lists courses by full name with color picker and a
  dropdown to correct the timetable abbreviation; abbreviations without a course get their
  own rows. Stored on the server (`courseSubjects` in `/api/settings`).
- Subject colors are now also shown on Noten cards, the course page, homework cards on Heute
  and as a dot on substitution cards.

### Fixed
- HTML entities from the portal (e.g. `schulische Veranstaltung &amp; Fahrten`) are decoded in
  plain-text fields: calendar titles/places/categories, subjects, rooms, teachers, course
  names, topics, grades.
- Push notifications show homework text without HTML tags and entities.

## [0.2.0] – 2026-11-09

### Added
- Subject colors in Stundenplan and Heute: automatic, distinct colors for up to 16 subjects,
  changeable on the new Einstellungen page (gear icon); stored on the server for all devices.
- Mark homework as „erledigt“ on Hausaufgaben, Heute and the course page; the change is saved
  in Schulportal (`PUT /api/courses/{id}/entries/{entry}/homework`).
- Full homework list from all course histories (`/api/homework?alle=1`); the poller keeps it
  fresh.
- Hausaufgaben grouped by course, open homework by default, „Erledigte anzeigen“ toggle.
- In open-only lists, homework marked as done disappears right away with a „Rückgängig“ toast.
- Fächer page: all courses as cards with open-homework badges, links to the course pages.
- Short labels in the phone tab bar (7 items).

### Changed
- Heute shows open homework of the last 14 days (older ones are linked) and loads it after
  the rest of the page.
- Course pages link back to Fächer.
- Marking homework as done patches cached data instead of reloading from the portal.

### Fixed
- Open homework from earlier lessons was missing (the portal overview only lists the latest
  lesson per course).

## [0.1.0] – 2026-11-09

First release.

### Added
- Dart server using liblanis: login to Schulportal Hessen with re-login on session expiry,
  idle logout, login block after wrong credentials.
- HTTP API with app login (PBKDF2 password hash, HttpOnly session cookie, rate limit),
  per-endpoint cache with stale fallback when the portal is down, strict CSP.
- Web UI (plain HTML/CSS/JS, no build step): Heute, Stundenplan, Vertretungen, Hausaufgaben,
  Noten, course pages, Kalender with filters; responsive, dark mode, installable.
- Push notifications via ntfy for new substitutions, homework and grades; background polling
  with baseline, retry and summary; persistent web sessions in SQLite.
- LXC deployment: systemd unit with sandboxing, `install.sh` (install, update, rollback,
  configure, uninstall), release builds for Linux/Windows/macOS via GitHub Actions.

[Unreleased]: https://github.com/StefanRiese/lumo/compare/v0.21.0...HEAD
[0.21.0]: https://github.com/StefanRiese/lumo/compare/v0.20.1...v0.21.0
[0.20.1]: https://github.com/StefanRiese/lumo/compare/v0.20.0...v0.20.1
[0.20.0]: https://github.com/StefanRiese/lumo/compare/v0.19.5...v0.20.0
[0.19.5]: https://github.com/StefanRiese/lumo/compare/v0.19.4...v0.19.5
[0.19.4]: https://github.com/StefanRiese/lumo/compare/v0.19.3...v0.19.4
[0.19.3]: https://github.com/StefanRiese/lumo/compare/v0.19.2...v0.19.3
[0.19.2]: https://github.com/StefanRiese/lumo/compare/v0.19.1...v0.19.2
[0.19.1]: https://github.com/StefanRiese/lumo/compare/v0.19.0...v0.19.1
[0.19.0]: https://github.com/StefanRiese/lumo/compare/v0.18.2...v0.19.0
[0.18.2]: https://github.com/StefanRiese/lumo/compare/v0.18.1...v0.18.2
[0.18.1]: https://github.com/StefanRiese/lumo/compare/v0.18.0...v0.18.1
[0.18.0]: https://github.com/StefanRiese/lumo/compare/v0.17.0...v0.18.0
[0.17.0]: https://github.com/StefanRiese/lumo/compare/v0.16.4...v0.17.0
[0.16.4]: https://github.com/StefanRiese/lumo/compare/v0.16.3...v0.16.4
[0.16.3]: https://github.com/StefanRiese/lumo/compare/v0.16.2...v0.16.3
[0.16.2]: https://github.com/StefanRiese/lumo/compare/v0.16.1...v0.16.2
[0.16.1]: https://github.com/StefanRiese/lumo/compare/v0.16.0...v0.16.1
[0.16.0]: https://github.com/StefanRiese/lumo/compare/v0.15.1...v0.16.0
[0.15.1]: https://github.com/StefanRiese/lumo/compare/v0.15.0...v0.15.1
[0.11.1]: https://github.com/StefanRiese/lumo/compare/v0.11.0...v0.11.1
[0.11.0]: https://github.com/StefanRiese/lumo/compare/v0.10.2...v0.11.0
[0.10.2]: https://github.com/StefanRiese/lumo/compare/v0.10.1...v0.10.2
[0.10.1]: https://github.com/StefanRiese/lumo/compare/v0.10.0...v0.10.1
[0.10.0]: https://github.com/StefanRiese/lumo/compare/v0.9.2...v0.10.0
[0.9.2]: https://github.com/StefanRiese/lumo/compare/v0.9.1...v0.9.2
[0.9.1]: https://github.com/StefanRiese/lumo/compare/v0.9.0...v0.9.1
[0.9.0]: https://github.com/StefanRiese/lumo/compare/v0.8.3...v0.9.0
[0.8.3]: https://github.com/StefanRiese/lumo/compare/v0.8.2...v0.8.3
[0.8.2]: https://github.com/StefanRiese/lumo/compare/v0.8.1...v0.8.2
[0.8.1]: https://github.com/StefanRiese/lumo/compare/v0.8.0...v0.8.1
[0.8.0]: https://github.com/StefanRiese/lumo/compare/v0.7.0...v0.8.0
[0.7.0]: https://github.com/StefanRiese/lumo/compare/v0.6.0...v0.7.0
[0.6.0]: https://github.com/StefanRiese/lumo/compare/v0.5.0...v0.6.0
[0.5.0]: https://github.com/StefanRiese/lumo/compare/v0.4.0...v0.5.0
[0.4.0]: https://github.com/StefanRiese/lumo/compare/v0.3.1...v0.4.0
[0.3.1]: https://github.com/StefanRiese/lumo/compare/v0.3.0...v0.3.1
[0.3.0]: https://github.com/StefanRiese/lumo/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/StefanRiese/lumo/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/StefanRiese/lumo/releases/tag/v0.1.0
