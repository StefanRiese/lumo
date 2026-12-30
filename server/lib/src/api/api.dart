import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';
import 'package:shelf_static/shelf_static.dart';

import '../auth/password.dart';
import '../caseda/caseda.dart';
import '../auth/sessions.dart';
import '../config/app_config.dart';
import '../config/server_settings.dart';
import '../notify/notifier.dart';
import '../notify/notification_log.dart';
import '../notify/poller.dart';
import '../storage/app_database.dart';
import '../notify/web_push.dart';
import '../models/models.dart';
import '../sph/errors.dart';
import '../sph/sph_service.dart';
import '../util/failure.dart';
import '../storage/settings_store.dart';
import '../util/log_buffer.dart';
import '../sync/cache_keys.dart';
import '../sync/sync_service.dart';
import '../untis/compare.dart';
import '../untis/merge.dart';
import '../untis/untis.dart';
import '../update/update_service.dart';
import 'cache.dart';
import 'embedded_web.dart';
import 'query_filters.dart';
import 'server_control.dart';
import '../util/dates.dart';

/// How long each kind of data counts as fresh when the background sync does
/// not cover it (disabled, outside active hours). Older entries are still
/// served right away and refreshed in the background.
class CacheTtl {
  static const account = Duration(hours: 1);
  static const timetable = Duration(hours: 6);
  static const substitutions = Duration(minutes: 10);
  static const calendar = Duration(hours: 1);
  static const courses = Duration(hours: 1);
  static const courseDetails = Duration(minutes: 30);
  static const homework = Duration(minutes: 15);

  static const meals = Duration(hours: 2);
  static const allHomework = Duration(minutes: 45);
  static const grades = Duration(hours: 1);
}

const sessionCookie = 'sph_session';
const _maxLoginBody = 4096;
const _maxSettingsBody = 32 * 1024;
const _maxCalendarRange = Duration(days: 400);
const _maxEventStreams = 20;
const _eventPing = Duration(seconds: 25);

/// HTTP API (and optional static web UI) on top of [SphService].
///
/// Endpoints (all JSON):
///   GET  /healthz
///   POST /api/auth/login    {"password": "..."}  → sets session cookie
///   POST /api/auth/logout
///   GET  /api/auth/me
///   GET  /api/account | timetable | substitutions | courses | homework | grades
///   GET  /api/substitutions?alle=1  without the permanent class filter
///   URL filters like on the web UI pages: /api/substitutions?klasse=&art=&
///   ohne_art=&suche=&von=&bis=, /api/calendar?suche=, /api/homework?suche=
///   GET  /api/homework?alle=1   all homework incl. done and older entries
///   GET  /api/calendar?from=YYYY-MM-DD&to=YYYY-MM-DD
///   GET  /api/courses/{id}
///   PUT  /api/courses/{id}/entries/{entry}/homework  {"done": bool}
///   POST /api/refresh       starts a sync of all data (202, async)
///   GET  /api/sync          sync status per task
///   GET  /api/events        Server-Sent Events: update {key, fetchedAt},
///                           sync {running}
///   GET  /api/setup         {setupRequired} (no login needed)
///   GET  /api/server-settings       server settings (secrets only as set/unset)
///   PUT  /api/server-settings       {settings, appPassword?, currentPassword?}
///   GET  /api/schools?q=…   school search (public list of Schulportal Hessen)
///   GET  /api/meals         school meals (Caseda): balance and own orders
///   GET  /api/update        version, latest release, update state
///   POST /api/update/check  look for a new release now
///   POST /api/update/install  install the latest release (202, async)
///   GET  /api/status        health of the services (Schulportal, Caseda, WebUntis,
///                           Web Push, update check) for the LEDs
///   POST /api/restart       restart the server (202; 409 where it cannot)
/// While the server is not set up, the settings endpoints need the setup
/// token (header X-Setup-Token) instead of a login.
///   GET  /api/logs          recent server log lines (level, suche, limit)
///   GET  /api/settings      user settings (subject colors, filters)
///   PUT  /api/settings      change settings (fields not sent are kept)
///   GET  /api/notifications          notification settings + poll status
///   GET  /api/notifications/log      notifications of the last 7 days
///   POST /api/notifications/test     send a test notification
///   POST /api/notifications/check    check for changes now
///   GET    /api/push        key for the browser and registered devices
///   POST   /api/push/subscriptions  register this browser (or change it)
///   PUT    /api/push/subscriptions/{id}       rename a device
///   DELETE /api/push/subscriptions/{id}       remove a device
///   POST   /api/push/subscriptions/{id}/test  test message to one device
/// Several children (accounts): every data endpoint above (account …
/// notifications, `settings`, `refresh`, `sync`, `events`, `meals`) is also
/// available as /api/accounts/{id}/… (without
/// the prefix the first account answers).
///   GET    /api/accounts      the accounts: id, name, school, …
///   POST   /api/accounts      add an account (login is tested first)
///   POST   /api/accounts/test try the logins of an account body, store nothing
///   PUT    /api/accounts/{id}  change name / login of an account
///   DELETE /api/accounts/{id}  remove an account (not the last one)
/// Data endpoints answer from the cache right away (expired entries are
/// refreshed in the background) with `{"data": …, "key": …, "fetchedAt": …,
/// "cached": bool, "stale": bool, "refreshing": bool}`; `?refresh=1` waits
/// for fresh data instead.
class Api {
  /// Log line sink for failures (a request that failed, a wrong login); null =
  /// silent (tests).
  final void Function(String message)? log;

  /// Id of the account this instance serves, for the log ('' = none).
  final String accountId;

  /// Identity of this server (UUID), reported by `GET /healthz`; '' = none.
  final String serverId;

  /// Instances of the accounts by id, set up by the server: each serves the
  /// data endpoints of one account. They share sessions, login limit, update
  /// and server control with the instance that routes to them.
  final Map<String, Api> children = {};

  /// The account that answers the data endpoints without account in the path
  /// (`/api/timetable`); null = this instance serves them itself (one account).
  Api? Function()? defaultAccount;

  /// Portal access of the account this instance serves; null for the
  /// instance that only routes to the accounts.
  SphService? service;

  SphService get _svc =>
      service ?? (throw StateError('This instance serves no account'));
  String passwordHash;
  final SessionStore sessions;
  final LoginRateLimiter limiter;
  final ResponseCache cache;
  final bool cookieSecure;
  final bool trustProxy;
  final String? webDir;

  /// Web UI compiled into the executable; used when [webDir] is null.
  final EmbeddedWeb? embeddedWeb;

  /// Recent log lines for *Einstellungen → Entwickler*; null = not kept
  /// (tests).
  final LogBuffer? logs;

  /// Notifications; null = disabled. Without a registered device it only
  /// records ([Poller.delivers] is false).
  Poller? poller;

  /// Devices with Web Push; null = not available (tests, and the instances of
  /// the accounts: the endpoints are server-wide).
  final WebPushService? push;

  /// The notifications of the last week of this account; null = not kept
  /// (tests).
  NotificationLog? notificationLog;

  /// Background sync; null = data is only loaded on demand.
  SyncService? _sync;
  StreamSubscription<bool>? _syncSubscription;
  final _syncStates = StreamController<bool>.broadcast(sync: true);

  SyncService? get sync => _sync;

  /// Replaces the sync (settings changed); open event streams follow it.
  set sync(SyncService? value) {
    _syncSubscription?.cancel();
    _sync = value;
    _syncSubscription = value?.runningChanges.listen(_syncStates.add);
  }

  /// Setup page and server settings; null = not available (tests).
  ServerControl? control;

  /// Update check and installation; null = not available (tests).
  UpdateService? update;

  /// School meals (Caseda); null = not set up.
  MealsGateway? meals;

  /// Balance below this is highlighted in the web UI.
  int mealsBalanceWarningCents = 1000;

  /// WebUntis switched on: its changes are merged into the substitutions.
  bool untisEnabled = false;

  /// PBKDF2 cost for new web UI passwords; null = default (tests: lower).
  final int? passwordIterations;
  final SettingsStore settings;
  final DateTime Function() _now;

  Api({
    this.log,
    this.accountId = '',
    this.serverId = '',
    this.service,
    required this.passwordHash,
    SessionStore? sessions,
    LoginRateLimiter? limiter,
    ResponseCache? cache,
    this.cookieSecure = false,
    this.trustProxy = false,
    this.webDir,
    this.embeddedWeb,
    this.poller,
    this.push,
    SyncService? sync,
    this.control,
    this.passwordIterations,
    this.logs,
    SettingsStore? settings,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now,
       settings = settings ?? SettingsStore(),
       sessions = sessions ?? SessionStore(now: now),
       limiter = limiter ?? LoginRateLimiter(now: now),
       cache = cache ?? createCache(now: now) {
    this.sync = sync;
  }

  /// Cache shared by the API and the background sync; with [store] it
  /// survives restarts.
  static ResponseCache createCache({
    DateTime Function()? now,
    CacheStore? store,
    void Function(String key, Object error, StackTrace stack)?
    onBackgroundError,
  }) => ResponseCache(
    now: now,
    store: store,
    onBackgroundError: onBackgroundError,
    codecFor: CacheKeys.codecFor,
    serveStaleOn: (e) =>
        e is SphUnavailableException ||
        e is SphDataException ||
        e is SphAuthException ||
        e is CasedaException ||
        e is UntisException,
  );

  Handler get handler =>
      const Pipeline().addMiddleware(_securityHeaders).addHandler(routes);

  Handler? _routes;

  /// The endpoints without the security headers (those of the further
  /// accounts are served through the first account's [handler]).
  Handler get routes => _routes ??= _buildRoutes();

  Handler _buildRoutes() {
    final router = Router(notFoundHandler: _notFound)
      ..get(
        '/healthz',
        (Request r) => _json(200, {
          'status': 'ok',
          'app': 'lumo',
          if (serverId.isNotEmpty) 'id': serverId,
          'version': ?update?.currentVersion,
          if (control != null) 'setup': control!.setupRequired,
        }),
      )
      ..post('/api/auth/login', _login)
      ..post('/api/auth/logout', _logout)
      ..get('/api/auth/me', _me)
      ..get(
        '/api/account',
        _data(CacheKeys.account, CacheTtl.account, (_) => _svc.account()),
      )
      ..get(
        '/api/timetable',
        _data(
          CacheKeys.timetable,
          CacheTtl.timetable,
          (_) => _svc.timetable(),
          present: _timetableDifferences,
        ),
      )
      ..get(
        '/api/substitutions',
        _data(
          CacheKeys.substitutions,
          CacheTtl.substitutions,
          (_) => _svc.substitutions(),
          present: _filterSubstitutions,
        ),
      )
      ..get('/api/calendar', _calendar)
      ..get(
        '/api/courses',
        _data(CacheKeys.courses, CacheTtl.courses, (_) => _svc.courses()),
      )
      ..get('/api/courses/<id>', (Request r, String id) {
        return _data(
          CacheKeys.course(id),
          CacheTtl.courseDetails,
          (_) => _svc.courseDetails(id),
        )(r);
      })
      ..put('/api/courses/<id>/entries/<entry>/homework', _setHomeworkDone)
      ..get('/api/homework', (Request r) {
        final all = const {'1', 'true'}.contains(r.url.queryParameters['alle']);
        return all
            ? _data(
                CacheKeys.allHomework,
                CacheTtl.allHomework,
                (_) => _svc.allHomework(),
                present: _searchHomework,
              )(r)
            : _data(
                CacheKeys.homework,
                CacheTtl.homework,
                (_) => _svc.homework(),
                present: _searchHomework,
              )(r);
      })
      ..get(
        '/api/grades',
        _data(CacheKeys.grades, CacheTtl.grades, (_) => _svc.grades()),
      )
      ..post('/api/refresh', _refresh)
      ..get('/api/sync', _syncStatus)
      ..get('/api/logs', _logs)
      ..get('/api/events', _events)
      ..get('/api/setup', _setup)
      ..get('/api/server-settings', _getServerSettings)
      ..put('/api/server-settings', _putServerSettings)
      ..get('/api/meals', _meals)
      ..get('/api/schools', _schools)
      ..get('/api/update', _updateStatus)
      ..post('/api/update/check', _updateCheck)
      ..post('/api/update/install', _updateInstall)
      ..get('/api/settings', _getSettings)
      ..put('/api/settings', _putSettings)
      ..get('/api/notifications', _notifications)
      ..get('/api/notifications/log', _notificationLog)
      ..post('/api/notifications/test', _notificationTest)
      ..post('/api/notifications/check', _notificationCheck)
      ..get('/api/push', _pushInfo)
      ..post('/api/push/subscriptions', _pushRegister)
      ..put('/api/push/subscriptions/<id>', _pushRename)
      ..delete('/api/push/subscriptions/<id>', _pushRemove)
      ..post('/api/push/subscriptions/<id>/test', _pushTest)
      ..get('/api/accounts', _accounts)
      ..get('/api/status', _status)
      ..post('/api/restart', _restart)
      ..post('/api/accounts', _addAccount)
      ..post('/api/accounts/test', _testAccount)
      ..put('/api/accounts/<id>', _updateAccount)
      ..delete('/api/accounts/<id>', _removeAccount)
      ..all('/api/accounts/<id>/<rest|.*>', _accountScoped);

    return (Request request) {
      // Data endpoints without account belong to the default account.
      final segments = request.url.pathSegments;
      final fallback = defaultAccount;
      if (fallback != null &&
          segments.length >= 2 &&
          segments[0] == 'api' &&
          _scopedEndpoints.contains(segments[1])) {
        if (control?.setupRequired ?? false) return _setupRequired();
        if (!_authorized(request)) {
          return _error(401, 'unauthorized', 'Login required');
        }
        final target = fallback();
        if (target == null) {
          return _error(404, 'unknown_account', 'No account is set up');
        }
        return target.routes(request);
      }
      return router.call(request);
    };
  }

  // --- accounts (children) -----------------------------------------------------

  /// Endpoints that exist per account.
  static const _scopedEndpoints = {
    'account',
    'timetable',
    'substitutions',
    'calendar',
    'courses',
    'homework',
    'grades',
    'refresh',
    'sync',
    'events',
    'meals',
    'settings',
    'notifications',
  };

  /// `/api/accounts/<id>/<endpoint…>`: the request goes to the instance of
  /// that account as `/api/<endpoint…>`.
  Future<Response> _accountScoped(Request request, String id, String rest) {
    if (control?.setupRequired ?? false) return Future.value(_setupRequired());
    if (!_authorized(request)) {
      return Future.value(_error(401, 'unauthorized', 'Login required'));
    }
    final target = children[id];
    if (target == null) {
      return Future.value(_error(404, 'unknown_account', 'No such account'));
    }
    if (!_scopedEndpoints.contains(rest.split('/').first)) {
      return Future.value(_error(404, 'not_found', 'No such endpoint'));
    }
    final forwarded = Request(
      request.method,
      request.requestedUri.replace(path: '/api/$rest'),
      headers: request.headers,
      body: request.read(),
      context: request.context,
    );
    return Future.value(target.routes(forwarded));
  }

  Response _accounts(Request request) {
    if (control?.setupRequired ?? false) return _setupRequired();
    if (!_authorized(request)) {
      return _error(401, 'unauthorized', 'Login required');
    }
    return _json(200, {'accounts': control?.listAccounts() ?? const []});
  }

  /// Reads the JSON object of an account request; null = error [response].
  Future<(Map<String, Object?>?, Response?)> _accountBody(
    Request request,
  ) async {
    if (!_isJson(request)) {
      return (
        null,
        _error(415, 'unsupported_media_type', 'Use application/json'),
      );
    }
    try {
      final body = jsonDecode(await _readLimited(request, _maxLoginBody));
      if (body is! Map) throw const FormatException();
      return (body.cast<String, Object?>(), null);
    } on Object {
      return (null, _error(400, 'bad_request', 'Expected a JSON object'));
    }
  }

  /// Logins of accounts are tried before they are saved: the same limit as
  /// the test logins of the settings page protects the Schulportal accounts.
  Response? _loginBudget() {
    final now = _now();
    _testLogins.removeWhere(
      (t) => now.difference(t) > const Duration(minutes: 5),
    );
    if (_testLogins.length >= 5) {
      return _error(
        429,
        'too_many_attempts',
        'Too many test logins, try again later',
        headers: {'retry-after': '300'},
      );
    }
    _testLogins.add(now);
    return null;
  }

  Future<Response> _changeAccount(
    Request request,
    Future<Map<String, Object?>> Function(
      ServerControl control,
      Map<String, Object?> body,
    )
    change, {
    int status = 200,
  }) async {
    final c = control;
    if (c == null) return _error(404, 'not_found', 'Not available');
    // The first account is added on the setup page (setup token).
    if (!_settingsAuthorized(request)) return _settingsDenied();
    final (body, bad) = await _accountBody(request);
    if (bad != null) return bad;
    final limited = _loginBudget();
    if (limited != null) return limited;
    final wasSetup = c.setupRequired;
    try {
      final result = await change(c, body!);
      // The account ended the setup: logged in right away.
      return _json(
        status,
        result,
        headers: wasSetup && !c.setupRequired
            ? {'set-cookie': _cookie(sessions.create(), sessions.ttl)}
            : const {},
      );
    } on ConfigException catch (e) {
      return _error(
        400,
        'invalid_settings',
        'Invalid settings',
        extra: {'problems': e.problems},
      );
    } on AccountNotFound {
      return _error(404, 'unknown_account', 'No such account');
    } on SphAuthException catch (e, st) {
      _report(request, e, st);
      return _error(400, 'sph_login_failed', e.message);
    } on SphException catch (e, st) {
      _report(request, e, st);
      return _sphError(e);
    } on CasedaException catch (e, st) {
      _report(request, e, st);
      return e.isAuth
          ? _error(400, 'meals_login_failed', e.message)
          : _error(503, 'meals_unavailable', e.message);
    } on UntisException catch (e, st) {
      _report(request, e, st);
      return e.isAuth
          ? _error(400, 'untis_login_failed', e.message)
          : _error(503, 'untis_unavailable', e.message);
    }
  }

  /// Tries the logins of an account body without storing anything.
  Future<Response> _testAccount(Request request) => _changeAccount(
    request,
    (c, body) async => {'ok': true, 'checked': await c.testAccount(body)},
  );

  Future<Response> _addAccount(Request request) =>
      _changeAccount(request, (c, body) => c.addAccount(body), status: 201);

  Future<Response> _updateAccount(Request request, String id) =>
      _changeAccount(request, (c, body) => c.updateAccount(id, body));

  Future<Response> _removeAccount(Request request, String id) async {
    final c = control;
    if (c == null) return _error(404, 'not_found', 'Not available');
    if (c.setupRequired) return _setupRequired();
    if (!_authorized(request)) {
      return _error(401, 'unauthorized', 'Login required');
    }
    try {
      await c.removeAccount(id);
      return Response(204);
    } on AccountNotFound {
      return _error(404, 'unknown_account', 'No such account');
    } on ArgumentError catch (e) {
      return _error(400, 'bad_request', '${e.message}');
    }
  }

  // --- auth ------------------------------------------------------------------

  Future<Response> _login(Request request) async {
    if (control?.setupRequired ?? false) return _setupRequired();
    if (!_isJson(request)) {
      return _error(415, 'unsupported_media_type', 'Use application/json');
    }
    final client = _clientId(request);
    Response? blocked() {
      final wait = limiter.retryAfter(client);
      if (wait == null) return null;
      log?.call(
        'login blocked: too many failed attempts from $client '
        '(${wait.inSeconds + 1} s left)',
      );
      return _error(
        429,
        'too_many_attempts',
        'Too many failed logins, try again later',
        headers: {'retry-after': '${wait.inSeconds + 1}'},
      );
    }

    if (blocked() case final response?) return response;

    final String? password;
    try {
      final body = await _readLimited(request, _maxLoginBody);
      final decoded = jsonDecode(body);
      password = decoded is Map ? decoded['password'] as String? : null;
    } on Object {
      return _error(400, 'bad_request', 'Expected {"password": "..."}');
    }
    if (password == null || password.isEmpty) {
      return _error(400, 'bad_request', 'Expected {"password": "..."}');
    }

    // Counts as failed until it is verified: attempts sent at the same time
    // must not all pass the check above. A successful login resets the count.
    if (blocked() case final response?) return response;
    limiter.recordFailure(client);
    final ok = await _verifyPassword(password, passwordHash);
    if (!ok) {
      log?.call('login failed: wrong password from $client');
      return _error(401, 'invalid_password', 'Wrong password');
    }
    limiter.reset(client);
    final token = sessions.create();
    return _json(
      200,
      {'authenticated': true},
      headers: {'set-cookie': _cookie(token, sessions.ttl)},
    );
  }

  /// In an own function: the closure is sent to the isolate with everything
  /// around it, and requests cannot be sent.
  static Future<bool> _verifyPassword(String password, String hash) =>
      Isolate.run(() => PasswordHasher.verify(password, hash));

  Response _logout(Request request) {
    final token = _sessionToken(request);
    sessions.revoke(token);
    if (token != null) push?.removeSession(AppDatabase.hashToken(token));
    return _json(
      200,
      {'authenticated': false},
      headers: {'set-cookie': _cookie('', Duration.zero)},
    );
  }

  /// The session is extended with every use; the cookie has to follow, or
  /// the browser drops it [SessionStore.ttl] after the login.
  Response _me(Request request) {
    final token = _sessionToken(request);
    final valid = sessions.validate(token);
    return _json(
      200,
      {'authenticated': valid},
      headers: valid ? {'set-cookie': _cookie(token!, sessions.ttl)} : const {},
    );
  }

  bool _authorized(Request request) =>
      !(control?.setupRequired ?? false) &&
      sessions.validate(_sessionToken(request));

  Response _setupRequired() => _error(
    503,
    'setup_required',
    'The server is not set up yet (setup page)',
  );

  String _cookie(String value, Duration maxAge) => [
    '$sessionCookie=$value',
    'Path=/',
    'HttpOnly',
    'SameSite=Strict',
    'Max-Age=${maxAge.inSeconds}',
    if (cookieSecure) 'Secure',
  ].join('; ');

  String? _sessionToken(Request request) {
    final header = request.headers['cookie'];
    if (header == null) return null;
    for (final part in header.split(';')) {
      final i = part.indexOf('=');
      if (i < 0) continue;
      if (part.substring(0, i).trim() == sessionCookie) {
        return part.substring(i + 1).trim();
      }
    }
    return null;
  }

  String _clientId(Request request) {
    if (trustProxy) {
      final forwarded = request.headers['x-forwarded-for'];
      if (forwarded != null && forwarded.trim().isNotEmpty) {
        // The proxy adds the address it sees at the end; everything before
        // it comes from the client and can be made up.
        return forwarded.split(',').last.trim();
      }
    }
    final info = request.context['shelf.io.connection_info'];
    if (info is HttpConnectionInfo) {
      // A proxy on this machine (install.sh --https): the address it added
      // last is the client. Nobody else can connect from here.
      final forwarded = request.headers['x-forwarded-for'];
      if (info.remoteAddress.isLoopback && forwarded != null) {
        final last = forwarded.split(',').last.trim();
        if (last.isNotEmpty) return last;
      }
      // IPv4 clients of the dual-stack socket appear as ::ffff:a.b.c.d.
      final a = info.remoteAddress.address;
      return a.startsWith('::ffff:') && a.contains('.') ? a.substring(7) : a;
    }
    return 'unknown';
  }

  // --- data ------------------------------------------------------------------

  /// Data endpoint over the cache. [present] can adapt the cached value for
  /// the response (e.g. apply a filter) and add fields to the envelope.
  Handler _data(
    String key,
    Duration ttl,
    Future<Object?> Function(Request request) load, {
    Map<String, Object?> Function(Object? value, Request request)? present,
  }) {
    return (Request request) async {
      if (control?.setupRequired ?? false) return _setupRequired();
      if (!_authorized(request)) {
        return _error(401, 'unauthorized', 'Login required');
      }
      final refresh = const {
        '1',
        'true',
      }.contains(request.url.queryParameters['refresh']);
      try {
        final result = refresh
            ? await cache.get<Object?>(
                key,
                ttl,
                () => load(request),
                refresh: true,
              )
            : await cache.read<Object?>(
                key,
                sync?.freshFor(key) ?? ttl,
                () => load(request),
              );
        return _json(200, {
          'data': result.value,
          ...?present?.call(result.value, request),
          'key': key,
          'fetchedAt': result.fetchedAt.toUtc().toIso8601String(),
          'cached': result.cached,
          'stale': result.stale,
          'refreshing': result.refreshing,
        });
      } on SphException catch (e, st) {
        _report(request, e, st);
        return _sphError(e);
      } on CasedaException catch (e, st) {
        _report(request, e, st);
        return _casedaError(e);
      } on ArgumentError catch (e) {
        return _error(400, 'bad_request', '${e.message}');
      }
    };
  }

  // --- school meals (Caseda) ---------------------------------------------------

  /// Balance and own orders; 404 meals_disabled if Caseda is not set up.
  Future<Response> _meals(Request request) async {
    if (control?.setupRequired ?? false) return _setupRequired();
    if (!_authorized(request)) {
      return _error(401, 'unauthorized', 'Login required');
    }
    final m = meals;
    if (m == null) {
      return _error(404, 'meals_disabled', 'School meals are not set up');
    }
    // Rejected login: no further attempts by just opening the page.
    if ((sync?.loginPaused(SyncTask.meals) ?? false) &&
        cache.fetchedAt(CacheKeys.meals) == null &&
        !const {'1', 'true'}.contains(request.url.queryParameters['refresh'])) {
      return _casedaError(const CasedaException('Login failed', isAuth: true));
    }
    return _data(
      CacheKeys.meals,
      CacheTtl.meals,
      (_) => m.load(_now()),
      present: (_, _) => {
        'balanceWarningCents': mealsBalanceWarningCents,
        'orderUrl': m.orderUrl?.toString(),
      },
    )(request);
  }

  Response _casedaError(CasedaException e) => e.isAuth
      ? _error(503, 'meals_auth_failed', e.message)
      : _error(503, 'meals_unavailable', e.message);

  /// Differences between the Schulportal timetable and WebUntis (second
  /// source): `differences` is only present when there are some.
  Map<String, Object?> _timetableDifferences(Object? value, Request request) {
    if (!untisEnabled || value is! Timetable) return const {};
    final diffs = compareTimetables(
      value,
      cache.peek<UntisSnapshot>(CacheKeys.untis),
      _now(),
    );
    return diffs.isEmpty
        ? const {}
        : {
            'differences': [for (final d in diffs) d.toJson()],
          };
  }

  /// The permanent filter from the settings (own classes, hidden types);
  /// `?alle=1` returns the full plan.
  Map<String, Object?> _filterSubstitutions(Object? value, Request request) {
    final filter = settings.load().substitutionFilter;
    final all = const {
      '1',
      'true',
    }.contains(request.url.queryParameters['alle']);
    if (value is! List<SubstitutionDay>) return const {};
    // WebUntis (second source) adds what the Schulportal plan does not have.
    final merged = untisEnabled
        ? mergeUntis(value, cache.peek<UntisSnapshot>(CacheKeys.untis))
        : value;
    // Past days: the cached plan is from the last sync (none at night), so
    // in the morning it can still start with yesterday.
    final now = _now();
    final today = DateTime(now.year, now.month, now.day);
    final plan = [
      for (final d in merged)
        if (!DateTime(d.date.year, d.date.month, d.date.day).isBefore(today)) d,
    ];
    // URL filters (klasse, art, ohne_art, suche, von, bis) on top.
    List<SubstitutionDay> query(List<SubstitutionDay> days) =>
        filterSubstitutionsByQuery(days, request.url.queryParameters) ?? days;
    if (all || !filter.isActive) {
      return {
        'data': query(plan),
        'filter': {'active': false, 'hidden': 0},
      };
    }
    final (days, hidden) = filter.apply(plan);
    return {
      'data': query(days),
      'filter': {'active': true, 'hidden': hidden, 'classes': filter.classes},
    };
  }

  /// `?suche=` for calendar and homework, like on the web UI pages.
  Map<String, Object?> _searchCalendar(Object? value, Request request) {
    if (value is! List<CalendarEntry>) return const {};
    // The permanent filter from the settings (hidden titles), then the URL's.
    final shown = settings.load().calendarFilter.apply(value);
    final found = filterCalendarByQuery(shown, request.url.queryParameters);
    return {'data': found ?? shown};
  }

  Map<String, Object?> _searchHomework(Object? value, Request request) {
    if (value is! List<Homework>) return const {};
    final found = filterHomeworkByQuery(value, request.url.queryParameters);
    return found == null ? const {} : {'data': found};
  }

  Future<Response> _calendar(Request request) async {
    final q = request.url.queryParameters;
    DateTime? from, to;
    try {
      from = q['from'] == null ? null : _parseDate(q['from']!);
      to = q['to'] == null ? null : _parseDate(q['to']!);
    } on FormatException {
      return _error(400, 'bad_request', 'Dates must be YYYY-MM-DD');
    }
    final (defaultStart, defaultEnd) = CacheKeys.defaultCalendarRange(_now());
    final start = from ?? defaultStart;
    final end = to ?? (from == null ? defaultEnd : addDays(start, 60));
    if (end.isBefore(start)) {
      return _error(400, 'bad_request', '"to" must not be before "from"');
    }
    if (end.difference(start) > _maxCalendarRange) {
      return _error(400, 'bad_request', 'Range must not exceed 400 days');
    }
    return _data(
      CacheKeys.calendar(start, end),
      CacheTtl.calendar,
      (_) => _svc.calendar(from: start, to: end),
      present: _searchCalendar,
    )(request);
  }

  Future<Response> _setHomeworkDone(
    Request request,
    String courseId,
    String entryId,
  ) async {
    if (!_authorized(request)) {
      return _error(401, 'unauthorized', 'Login required');
    }
    if (!_isJson(request)) {
      return _error(415, 'unsupported_media_type', 'Use application/json');
    }
    final bool done;
    try {
      final body = jsonDecode(await _readLimited(request, _maxLoginBody));
      final value = body is Map ? body['done'] : null;
      if (value is! bool) throw const FormatException();
      done = value;
    } on FormatException {
      return _error(400, 'bad_request', 'Expected {"done": true|false}');
    }
    try {
      await _svc.setHomeworkDone(courseId, entryId, done);
    } on SphException catch (e, st) {
      _report(request, e, st);
      return _sphError(e);
    } on ArgumentError catch (e) {
      return _error(400, 'bad_request', '${e.message}');
    }
    // Apply the change to cached data instead of discarding it: reloading the
    // full homework list takes one portal request per course.
    List<Homework> patch(List<Homework> list) => [
      for (final h in list)
        h.courseId == courseId && h.entryId == entryId ? h.withDone(done) : h,
    ];
    cache.update<List<Homework>>(CacheKeys.homework, patch);
    cache.update<List<Homework>>(CacheKeys.allHomework, patch);
    cache.update<CourseDetails>(
      CacheKeys.course(courseId),
      (d) => d.withHistory([
        for (final e in d.history)
          e.id == entryId ? e.withHomeworkDone(done) : e,
      ]),
    );
    return _json(200, {'done': done});
  }

  /// Starts a sync of all data and answers right away; the web UI follows
  /// the progress via /api/events or /api/sync.
  Response _refresh(Request request) {
    if (!_authorized(request)) {
      return _error(401, 'unauthorized', 'Login required');
    }
    final s = sync;
    if (s == null) {
      cache.clear();
      return Response(204);
    }
    s.refreshNow().ignore();
    return _json(202, {'refreshing': true});
  }

  /// The recent log lines, newest first: `?level=warning,error` (default:
  /// all), `?suche=` text, `?limit=` (default 200, at most 1000).
  Response _logs(Request request) {
    if (!_authorized(request)) {
      return _error(401, 'unauthorized', 'Login required');
    }
    final q = request.url.queryParameters;
    Set<LogLevel>? levels;
    final wanted = q['level']?.split(',').map((l) => l.trim().toLowerCase());
    if (wanted != null && wanted.any((l) => l.isNotEmpty)) {
      levels = {};
      for (final name in wanted.where((l) => l.isNotEmpty)) {
        final level = LogLevel.values.where((l) => l.name == name).firstOrNull;
        if (level == null) {
          return _error(
            400,
            'bad_request',
            'level must be debug, info, warning or error',
          );
        }
        levels.add(level);
      }
    }
    final limit = q.containsKey('limit') ? int.tryParse(q['limit']!) : 200;
    if (limit == null || limit < 1 || limit > LogBuffer.maxQueryLimit) {
      return _error(
        400,
        'bad_request',
        'limit must be 1–${LogBuffer.maxQueryLimit}',
      );
    }
    final buffer = logs;
    final entries =
        buffer?.query(levels: levels, search: q['suche'], limit: limit) ??
        const <LogEntry>[];
    return _json(200, {
      'data': [for (final e in entries) e.toJson()],
      'capacity': buffer?.capacity ?? 0,
    });
  }

  Response _syncStatus(Request request) {
    if (!_authorized(request)) {
      return _error(401, 'unauthorized', 'Login required');
    }
    final s = sync;
    if (s == null) return _json(200, {'enabled': false, 'running': false});
    final c = s.config;
    return _json(200, {
      'enabled': c.enabled,
      'running': s.running,
      'activeHours': [c.activeFromHour, c.activeToHour],
      'tasks': {
        for (final t in s.tasks)
          t.name: {
            ...s.status(t).toJson(),
            'intervalMinutes': c.intervalFor(t).inMinutes,
            'nextRun': c.enabled
                ? s.nextRun(t).toUtc().toIso8601String()
                : null,
          },
      },
    });
  }

  // --- setup and server settings ------------------------------------------------

  /// Setup token (setup mode) or login (afterwards).
  bool _settingsAuthorized(Request request) {
    final c = control;
    if (c == null) return false;
    if (c.setupRequired) {
      return c.checkSetupToken(request.headers['x-setup-token']);
    }
    return _authorized(request);
  }

  Response _settingsDenied() => control?.setupRequired ?? false
      ? _error(403, 'setup_token_invalid', 'Missing or wrong setup token')
      : _error(401, 'unauthorized', 'Login required');

  Response _setup(Request request) =>
      _json(200, {'setupRequired': control?.setupRequired ?? false});

  Response _getServerSettings(Request request) {
    if (control == null) return _error(404, 'not_found', 'Not available');
    if (!_settingsAuthorized(request)) return _settingsDenied();
    return _json(200, control!.describeSettings());
  }

  Future<Response> _putServerSettings(Request request) async {
    final c = control;
    if (c == null) return _error(404, 'not_found', 'Not available');
    if (!_settingsAuthorized(request)) return _settingsDenied();
    if (!_isJson(request)) {
      return _error(415, 'unsupported_media_type', 'Use application/json');
    }
    final Map<String, String> changes;
    final String? appPassword, currentPassword;
    try {
      final body = jsonDecode(await _readLimited(request, _maxSettingsBody));
      if (body is! Map) throw const FormatException('Expected an object');
      final settings = body['settings'] ?? const {};
      if (settings is! Map) {
        throw const FormatException('"settings" must be an object');
      }
      changes = {};
      for (final MapEntry(:key, :value) in settings.entries) {
        if (key is! String ||
            !ServerSettingKeys.editable.contains(key) ||
            key == 'APP_PASSWORD_HASH') {
          throw FormatException('Unknown setting: $key');
        }
        if (value is! String && value is! num && value is! bool) {
          throw FormatException('Invalid value for $key');
        }
        changes[key] = '$value'.trim();
      }
      appPassword = body['appPassword'] as String?;
      currentPassword = body['currentPassword'] as String?;
    } on FormatException catch (e) {
      return _error(400, 'bad_request', e.message);
    } on TypeError {
      return _error(400, 'bad_request', 'Invalid request');
    }

    final wasSetup = c.setupRequired;
    var passwordChanged = false;
    if (appPassword != null && appPassword.isNotEmpty) {
      if (appPassword.length < 8) {
        return _error(
          400,
          'invalid_settings',
          'Password too short',
          extra: {
            'problems': ['APP_PASSWORD must have at least 8 characters'],
          },
        );
      }
      if (!wasSetup) {
        final hash = passwordHash;
        final current = currentPassword ?? '';
        final ok = await Isolate.run(
          () => PasswordHasher.verify(current, hash),
        );
        if (!ok) {
          return _error(403, 'invalid_password', 'Current password is wrong');
        }
      }
      final plain = appPassword;
      final iterations = passwordIterations ?? PasswordHasher.defaultIterations;
      changes['APP_PASSWORD_HASH'] = await Isolate.run(
        () => PasswordHasher.hash(plain, iterations: iterations),
      );
      passwordChanged = true;
    }

    final ApplyResult result;
    try {
      result = await c.apply(changes);
    } on ConfigException catch (e) {
      return _error(
        400,
        'invalid_settings',
        'Invalid settings',
        extra: {'problems': e.problems},
      );
    }

    final headers = <String, String>{};
    if (wasSetup && !c.setupRequired) {
      // Setup done: logged in right away.
      headers['set-cookie'] = _cookie(sessions.create(), sessions.ttl);
    } else if (passwordChanged) {
      final token = _sessionToken(request);
      sessions.revokeAllExcept(token);
      push?.removeAllExceptSession(
        token == null ? null : AppDatabase.hashToken(token),
      );
    }
    return _json(200, {
      'saved': true,
      'setupRequired': c.setupRequired,
      'restartRequired': result.restartRequired,
    }, headers: headers);
  }

  final _testLogins = <DateTime>[];

  Future<Response> _schools(Request request) async {
    final c = control;
    if (c == null) return _error(404, 'not_found', 'Not available');
    if (!_settingsAuthorized(request)) return _settingsDenied();
    final q = request.url.queryParameters['q'] ?? '';
    try {
      final schools = await c.searchSchools(q);
      return _json(200, [for (final s in schools) s.toJson()]);
    } on Object {
      return _error(
        503,
        'sph_unavailable',
        'School list of Schulportal not reachable',
      );
    }
  }

  // --- status (LEDs) ------------------------------------------------------------

  /// Connection and health of the services; the web UI shows them as LEDs.
  Future<Response> _status(Request request) async {
    if (control?.setupRequired ?? false) return _setupRequired();
    if (!_authorized(request)) {
      return _error(401, 'unauthorized', 'Login required');
    }
    final c = control;
    if (c == null) return _error(404, 'not_found', 'Not available');
    return _json(200, await c.healthStatus());
  }

  // --- restart ----------------------------------------------------------------

  /// Restarts the server (Windows / macOS app, systemd service): 202 right
  /// away, the server is away for a few seconds.
  Response _restart(Request request) {
    if (!_authorized(request)) {
      return _error(401, 'unauthorized', 'Login required');
    }
    final c = control;
    if (c == null || !c.canRestart) {
      return _error(
        409,
        'restart_unsupported',
        'The server cannot restart itself here',
      );
    }
    c.restart();
    return _json(202, {'restarting': true});
  }

  // --- app updates ---------------------------------------------------------------

  Response _updateStatus(Request request) {
    if (!_authorized(request)) {
      return _error(401, 'unauthorized', 'Login required');
    }
    final u = update;
    if (u == null) return _json(200, {'mode': 'manual', 'available': false});
    return _json(200, u.status());
  }

  Future<Response> _updateCheck(Request request) async {
    if (!_authorized(request)) {
      return _error(401, 'unauthorized', 'Login required');
    }
    final u = update;
    if (u == null) return _error(404, 'not_found', 'Not available');
    await u.check();
    return _json(200, u.status());
  }

  Response _updateInstall(Request request) {
    if (!_authorized(request)) {
      return _error(401, 'unauthorized', 'Login required');
    }
    final u = update;
    if (u == null || !u.canInstall) {
      return _error(409, 'no_update', 'No update can be installed');
    }
    u.install();
    return _json(202, u.status());
  }

  // --- live updates (Server-Sent Events) -----------------------------------------

  final _eventStreams = <StreamController<List<int>>>{};

  /// Pushes cache updates and sync start/end to the web UI.
  Response _events(Request request) {
    if (!_authorized(request)) {
      return _error(401, 'unauthorized', 'Login required');
    }
    if (_eventStreams.length >= _maxEventStreams) {
      return _error(503, 'too_many_streams', 'Too many open event streams');
    }
    final token = _sessionToken(request);
    final subscriptions = <StreamSubscription<Object?>>[];
    Timer? ping;
    late final StreamController<List<int>> controller;

    void write(String text) {
      if (!controller.isClosed) controller.add(utf8.encode(text));
    }

    void send(String event, Object data) =>
        write('event: $event\ndata: ${jsonEncode(data)}\n\n');

    void cleanup() {
      ping?.cancel();
      for (final s in subscriptions) {
        s.cancel();
      }
      subscriptions.clear();
      _eventStreams.remove(controller);
    }

    controller = StreamController<List<int>>(
      onListen: () {
        // Reconnect delay for the browser's EventSource.
        write('retry: 5000\n\n');
        send('sync', {'running': sync?.running ?? false});
        subscriptions.add(
          cache.updates.listen(
            (u) => send('update', {
              'key': u.key,
              'fetchedAt': u.fetchedAt.toUtc().toIso8601String(),
            }),
          ),
        );
        subscriptions.add(
          _syncStates.stream.listen((r) => send('sync', {'running': r})),
        );
        ping = Timer.periodic(_eventPing, (_) {
          if (!sessions.validate(token)) {
            cleanup();
            controller.close();
            return;
          }
          write(': ping\n\n');
        });
      },
      onCancel: cleanup,
    );
    _eventStreams.add(controller);
    return Response.ok(
      controller.stream,
      headers: {
        'content-type': 'text/event-stream; charset=utf-8',
        // Keeps HttpServer.autoCompress from buffering the stream.
        'content-encoding': 'identity',
        'x-accel-buffering': 'no',
      },
      context: {'shelf.io.buffer_output': false},
    );
  }

  /// Ends open event streams (on shutdown; they would keep the server open).
  /// Does not wait for slow clients to receive the end of the stream.
  Future<void> close() async {
    for (final c in _eventStreams.toList()) {
      _eventStreams.remove(c);
      c.close().ignore();
    }
    await _syncSubscription?.cancel();
  }

  // --- settings ----------------------------------------------------------------

  Response _getSettings(Request request) {
    if (!_authorized(request)) {
      return _error(401, 'unauthorized', 'Login required');
    }
    return _json(200, settings.load().toJson());
  }

  Future<Response> _putSettings(Request request) async {
    if (!_authorized(request)) {
      return _error(401, 'unauthorized', 'Login required');
    }
    if (!_isJson(request)) {
      return _error(415, 'unsupported_media_type', 'Use application/json');
    }
    final AppSettings parsed;
    try {
      // Fields not sent keep their stored value.
      parsed = AppSettings.fromJson(
        jsonDecode(await _readLimited(request, _maxSettingsBody)),
        base: settings.load(),
      );
    } on FormatException catch (e) {
      return _error(400, 'bad_request', e.message);
    }
    settings.save(parsed);
    return _json(200, parsed.toJson());
  }

  // --- notifications -----------------------------------------------------------

  Response _notifications(Request request) {
    if (!_authorized(request)) {
      return _error(401, 'unauthorized', 'Login required');
    }
    final p = poller;
    if (p == null || !p.delivers) return _json(200, {'enabled': false});
    final c = p.config;
    final sc = p.sync.config;
    return _json(200, {
      'enabled': true,
      'target': p.notifier.description,
      'kinds': c.names,
      'sync': sc.enabled,
      'intervalMinutes': sc.interval.inMinutes,
      'gradesIntervalMinutes': sc.detailsInterval.inMinutes,
      'activeHours': [sc.activeFromHour, sc.activeToHour],
      'includeGradeValues': c.includeGradeValues,
      'status': {
        for (final k in c.kinds)
          k.name: {
            ...p.status(k).toJson(),
            'nextRun': sc.enabled
                ? p.nextRun(k).toUtc().toIso8601String()
                : null,
          },
      },
    });
  }

  static const _testMessage = AppNotification(
    title: 'Lumo: Test',
    message: 'Benachrichtigungen funktionieren.',
    clickPath: '/benachrichtigungen',
  );

  Future<Response> _notificationTest(Request request) async {
    if (!_authorized(request)) {
      return _error(401, 'unauthorized', 'Login required');
    }
    final p = poller;
    if (p == null || !p.delivers) {
      return _error(409, 'notifications_disabled', 'No device is registered');
    }
    try {
      await p.notifier.send(_testMessage);
      return Response(204);
    } on NotifyException catch (e) {
      return _error(502, 'notify_failed', e.message);
    }
  }

  /// The notifications of the last 7 days, newest first – also those that
  /// were only recorded because no device is registered.
  Response _notificationLog(Request request) {
    if (!_authorized(request)) {
      return _error(401, 'unauthorized', 'Login required');
    }
    return _json(200, {
      'data': [
        for (final e in notificationLog?.entries() ?? const []) e.toJson(),
      ],
      'days': NotificationLog.retention.inDays,
    });
  }

  Future<Response> _notificationCheck(Request request) async {
    if (!_authorized(request)) {
      return _error(401, 'unauthorized', 'Login required');
    }
    final p = poller;
    if (p == null || !p.delivers) {
      return _error(409, 'notifications_disabled', 'No device is registered');
    }
    final sent = await p.runNow();
    return _json(200, {'sent': sent});
  }

  // --- Web Push devices ----------------------------------------------------------

  Future<Response> _withPush(
    Request request,
    FutureOr<Response> Function(WebPushService push, String session) action,
  ) async {
    if (!_authorized(request)) {
      return _error(401, 'unauthorized', 'Login required');
    }
    final p = push;
    if (p == null) return _error(404, 'not_found', 'Not available');
    return action(p, AppDatabase.hashToken(_sessionToken(request)!));
  }

  Future<Response> _pushInfo(Request request) => _withPush(
    request,
    (push, session) => _json(200, {
      'publicKey': push.publicKey,
      'devices': [for (final d in push.devices) d.describe(session)],
    }),
  );

  Future<Response> _pushRegister(Request request) =>
      _withPush(request, (push, session) async {
        final (body, bad) = await _accountBody(request);
        if (bad != null) return bad;
        try {
          final device = push.register(
            body!,
            session: session,
            knownAccounts: children.keys.toSet(),
          );
          return _json(200, device.describe(session));
        } on FormatException catch (e) {
          return _error(400, 'bad_request', e.message);
        }
      });

  Future<Response> _pushRename(Request request, String id) =>
      _withPush(request, (push, session) async {
        final (body, bad) = await _accountBody(request);
        if (bad != null) return bad;
        try {
          final device = push.rename(id, body!['name']);
          return device == null
              ? _error(404, 'not_found', 'No such device')
              : _json(200, device.describe(session));
        } on FormatException catch (e) {
          return _error(400, 'bad_request', e.message);
        }
      });

  Future<Response> _pushRemove(Request request, String id) => _withPush(
    request,
    (push, session) => push.remove(id)
        ? Response(204)
        : _error(404, 'not_found', 'No such device'),
  );

  Future<Response> _pushTest(Request request, String id) =>
      _withPush(request, (push, session) async {
        final device = push.device(id);
        if (device == null) return _error(404, 'not_found', 'No such device');
        try {
          await push.sendTo(device, _testMessage);
          return Response(204);
        } on NotifyException catch (e) {
          return _error(502, 'notify_failed', e.message);
        }
      });

  // --- static web UI / fallbacks -----------------------------------------------

  FutureOr<Response> _notFound(Request request) {
    final path = request.url.path;
    if (webDir == null && (embeddedWeb?.isEmpty ?? true) ||
        path == 'api' ||
        path.startsWith('api/') ||
        request.method != 'GET' && request.method != 'HEAD') {
      return _error(404, 'not_found', 'No such endpoint');
    }
    return _static(request);
  }

  late final Handler _staticFiles = createStaticHandler(
    webDir!,
    defaultDocument: 'index.html',
  );

  /// Serves files from [webDir]; unknown paths get index.html (SPA routing).
  Future<Response> _static(Request request) async {
    if (webDir == null) {
      return embeddedWeb!.serve(request) ??
          _error(404, 'not_found', 'No such file');
    }
    final response = await _staticFiles(request);
    if (response.statusCode != 404) return response;
    final index = File('$webDir/index.html');
    if (!index.existsSync()) return response;
    return Response.ok(
      index.openRead(),
      headers: {'content-type': 'text/html; charset=utf-8'},
    );
  }

  // --- helpers ---------------------------------------------------------------

  /// Only same-origin scripts/styles; no inline code, no framing, no plugins.
  static const contentSecurityPolicy =
      "default-src 'self'; script-src 'self'; style-src 'self'; "
      "img-src 'self' data:; connect-src 'self'; manifest-src 'self'; "
      "object-src 'none'; base-uri 'none'; form-action 'self'; "
      "frame-ancestors 'none'";

  static Handler _securityHeaders(Handler inner) {
    return (Request request) async {
      final response = await inner(request);
      final isApi = request.url.path.startsWith('api/');
      return response.change(
        headers: {
          'x-content-type-options': 'nosniff',
          'x-frame-options': 'DENY',
          'referrer-policy': 'no-referrer',
          'content-security-policy': contentSecurityPolicy,
          // API data must not be cached; web UI files are revalidated on each
          // load (ETag/Last-Modified) so updates show up immediately.
          'cache-control': isApi ? 'no-store' : 'no-cache',
        },
      );
    };
  }

  /// Writes a failed request to the log: what was asked, for which account,
  /// what failed and where. Expected answers (area not enabled, unknown id)
  /// are not logged.
  void _report(Request request, Object error, [StackTrace? stack]) {
    final write = log;
    if (write == null) return;
    if (error is SphFeatureDisabledException || error is SphNotFoundException) {
      return;
    }
    final who = accountId.isEmpty ? '' : ' [$accountId]';
    write(
      'api ${request.method} /${request.url.path}$who: '
      '${describeFailure(error, stack: stack)}',
    );
  }

  Response _sphError(SphException e) => switch (e) {
    SphAuthException() => _error(
      503,
      'sph_auth_failed',
      e.message,
      extra: {'retryAfter': e.retryAfter?.toUtc().toIso8601String()},
    ),
    SphUnavailableException() => _error(503, 'sph_unavailable', e.message),
    SphFeatureDisabledException() => _error(404, 'feature_disabled', e.message),
    SphNotFoundException() => _error(404, 'not_found', e.message),
    SphDataException() => _error(
      502,
      'sph_bad_response',
      'Unexpected response from Schulportal',
    ),
  };

  static bool _isJson(Request r) =>
      (r.mimeType ?? '').toLowerCase() == 'application/json';

  static Future<String> _readLimited(Request request, int max) async {
    final bytes = <int>[];
    await for (final chunk in request.read()) {
      bytes.addAll(chunk);
      if (bytes.length > max) throw const FormatException('Body too large');
    }
    return utf8.decode(bytes);
  }

  static final _datePattern = RegExp(r'^\d{4}-\d{2}-\d{2}$');

  static DateTime _parseDate(String s) {
    if (!_datePattern.hasMatch(s)) throw FormatException('Bad date', s);
    final d = DateTime.parse(s);
    if (_ymd(d) != s) throw FormatException('Bad date', s);
    return d;
  }

  static String _ymd(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-'
      '${d.month.toString().padLeft(2, '0')}-'
      '${d.day.toString().padLeft(2, '0')}';

  static Response _json(
    int status,
    Object? body, {
    Map<String, String> headers = const {},
  }) => Response(
    status,
    body: jsonEncode(body),
    headers: {'content-type': 'application/json; charset=utf-8', ...headers},
  );

  static Response _error(
    int status,
    String code,
    String message, {
    Map<String, Object?> extra = const {},
    Map<String, String> headers = const {},
  }) => _json(status, {
    'error': {'code': code, 'message': message, ...extra},
  }, headers: headers);
}
