import '../auth/password.dart';
import '../notify/poller.dart';
import '../sync/sync_service.dart';

/// Caseda Schulmenü login (school meals) of an account; null = off.
class CasedaConfig {
  final Uri url;
  final String username;
  final String password;

  const CasedaConfig({
    required this.url,
    required this.username,
    required this.password,
  });
}

/// WebUntis login (second source for substitutions) of an account; null = off.
class UntisConfig {
  /// Host name, e.g. "ghs-griesheim.webuntis.com".
  final String server;

  /// School name in WebUntis (default: first part of [server]).
  final String school;
  final String username;
  final String password;

  const UntisConfig({
    required this.server,
    required this.school,
    required this.username,
    required this.password,
  });

  /// Host name from a host or a pasted web address
  /// ("https://xyz.webuntis.com/timetable/…"); null if invalid.
  static String? parseServer(String input) {
    var v = input.trim();
    if (v.isEmpty) return null;
    if (!v.contains('://')) v = 'https://$v';
    final host = Uri.tryParse(v)?.host.toLowerCase() ?? '';
    return RegExp(r'^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$').hasMatch(host) &&
            host.contains('.')
        ? host
        : null;
  }
}

/// Server configuration from environment variables / `.env`.
class AppConfig {
  /// PBKDF2 hash of the web UI password (see bin/hash_password.dart).
  final String appPasswordHash;
  final String host;
  final int port;

  /// Directory with the built web UI; null = API only.
  final String? webDir;

  /// Directory for the SQLite database (sessions, notification state).
  final String dataDir;

  /// Set the `Secure` flag on the session cookie (enable behind HTTPS).
  final bool cookieSecure;

  /// Use the last X-Forwarded-For address (the one the proxy added) as client
  /// IP.
  final bool trustProxy;
  final Duration sessionTtl;

  final PollerConfig poller;

  /// Background sync with Schulportal (also drives notifications).
  final SyncConfig sync;

  /// Open the web UI in the default browser after start (desktop builds).
  final bool openBrowser;

  /// Look for new releases on GitHub (UPDATE_CHECK, default on).
  final bool updateCheck;

  /// Balance below this is highlighted in the web UI and notified about (CASEDA_BALANCE_WARNING).
  final int mealsBalanceWarningCents;

  const AppConfig({
    required this.appPasswordHash,
    this.host = '127.0.0.1',
    this.port = 8080,
    this.webDir,
    this.dataDir = '.',
    this.cookieSecure = false,
    this.trustProxy = false,
    this.sessionTtl = const Duration(days: 30),
    this.poller = const PollerConfig(),
    this.sync = const SyncConfig(),
    this.openBrowser = false,
    this.updateCheck = true,
    this.mealsBalanceWarningCents = 1000,
    this.missing = const [],
  });

  /// Required settings that are not set yet (with `allowIncomplete`): the
  /// server then starts in setup mode (web UI setup page). The accounts are
  /// not part of the configuration (see `AccountStore`); without one the
  /// server is in setup mode as well.
  final List<String> missing;

  bool get needsSetup => missing.isNotEmpty;

  String get databasePath => '$dataDir/lumo.db';

  static final _hoursPattern = RegExp(r'^\s*(\d{1,2})\s*-\s*(\d{1,2})\s*$');

  /// Parses [env]; throws [ConfigException] listing all problems.
  /// With [allowIncomplete], a missing web UI password is no error but listed
  /// in [missing] (setup mode).
  /// [passwordIterations] overrides the PBKDF2 cost for a plain
  /// APP_PASSWORD (tests).
  factory AppConfig.fromEnv(
    Map<String, String> env, {
    int? passwordIterations,
    bool allowIncomplete = false,
  }) {
    final problems = <String>[];
    final missing = <String>[];
    String? get(String key) {
      final v = env[key]?.trim();
      return (v == null || v.isEmpty) ? null : v;
    }

    // APP_PASSWORD (plain text) wins over APP_PASSWORD_HASH; the desktop
    // builds replace it with the hash in the config file (see config_file.dart).
    final plain = get('APP_PASSWORD');
    var hash = get('APP_PASSWORD_HASH') ?? '';
    if (plain != null) {
      if (plain.length < 8) {
        problems.add('APP_PASSWORD must have at least 8 characters');
      } else {
        hash = passwordIterations == null
            ? PasswordHasher.hash(plain)
            : PasswordHasher.hash(plain, iterations: passwordIterations);
      }
    } else if (hash.isEmpty) {
      (allowIncomplete ? missing : problems).add(
        'APP_PASSWORD or APP_PASSWORD_HASH is required (create a hash with '
        'bin/hash_password, or run deploy/install.sh --configure)',
      );
    } else if (!PasswordHasher.isValidFormat(hash)) {
      problems.add('APP_PASSWORD_HASH has an invalid format');
    }

    final port = int.tryParse(get('PORT') ?? '8080');
    if (port == null || port < 1 || port > 65535) {
      problems.add('PORT must be a number between 1 and 65535');
    }

    final ttlDays = int.tryParse(get('SESSION_TTL_DAYS') ?? '30');
    if (ttlDays == null || ttlDays < 1) {
      problems.add('SESSION_TTL_DAYS must be a positive number');
    }

    /// A sync interval in minutes (`null` after a problem was recorded).
    int? minutes(String key, int fallback, int atLeast) {
      final v = int.tryParse(get(key) ?? '$fallback');
      if (v == null || v < atLeast) {
        problems.add('$key must be at least $atLeast');
        return null;
      }
      return v;
    }

    final interval = minutes('POLL_INTERVAL_MINUTES', 15, 5);
    final gradesInterval = minutes('GRADES_INTERVAL_MINUTES', 120, 30);
    final calendarInterval = minutes('CALENDAR_INTERVAL_MINUTES', 60, 15);
    final timetableInterval = minutes('TIMETABLE_INTERVAL_MINUTES', 360, 60);
    final mealsInterval = minutes('MEALS_INTERVAL_MINUTES', 120, 30);

    var from = 6, to = 22;
    final hours = get('ACTIVE_HOURS');
    if (hours != null) {
      final m = _hoursPattern.firstMatch(hours);
      final a = m == null ? null : int.parse(m.group(1)!);
      final b = m == null ? null : int.parse(m.group(2)!);
      if (a == null || b == null || a > 23 || b > 24 || a == b) {
        problems.add('ACTIVE_HOURS must look like "6-22" (hours 0–24)');
      } else {
        from = a;
        to = b;
      }
    }

    final kinds = <WatchKind>{};
    var alertOnFailures = false;
    var alertOnLowBalance = false;
    for (final part
        in (get('NOTIFY') ?? 'substitutions,homework,grades,balance,errors')
            .split(',')
            .where((p) => p.trim().isNotEmpty)) {
      if (part.trim().toLowerCase() == 'errors') {
        alertOnFailures = true;
        continue;
      }
      if (part.trim().toLowerCase() == 'balance') {
        alertOnLowBalance = true;
        continue;
      }
      final k = WatchKind.parse(part);
      if (k == null) {
        problems.add(
          'NOTIFY: unknown "$part" '
          '(allowed: substitutions, homework, grades, balance, errors)',
        );
      } else {
        kinds.add(k);
      }
    }

    int? warning;
    final warningRaw = get('CASEDA_BALANCE_WARNING');
    if (warningRaw != null) {
      final euros = double.tryParse(warningRaw.replaceAll(',', '.'));
      if (euros == null || euros < 0 || euros > 1000) {
        problems.add(
          'CASEDA_BALANCE_WARNING must be an amount in euros (0–1000)',
        );
      } else {
        warning = (euros * 100).round();
      }
    }

    if (problems.isNotEmpty) throw ConfigException(problems);

    return AppConfig(
      appPasswordHash: hash,
      host: get('HOST') ?? '127.0.0.1',
      port: port!,
      webDir: get('WEB_DIR'),
      dataDir: get('DATA_DIR') ?? '.',
      cookieSecure: _bool(env['COOKIE_SECURE']),
      trustProxy: _bool(env['TRUST_PROXY']),
      sessionTtl: Duration(days: ttlDays!),
      poller: PollerConfig(
        kinds: kinds,
        includeGradeValues: _bool(env['NOTIFY_GRADE_VALUES']),
        alertOnFailures: alertOnFailures,
        alertOnLowBalance: alertOnLowBalance,
        balanceWarningCents: warning ?? 1000,
      ),
      sync: SyncConfig(
        enabled: !const {
          '0',
          'false',
          'no',
          'off',
        }.contains(env['SYNC']?.trim().toLowerCase()),
        interval: Duration(minutes: interval!),
        detailsInterval: Duration(minutes: gradesInterval!),
        calendarInterval: Duration(minutes: calendarInterval!),
        slowInterval: Duration(minutes: timetableInterval!),
        mealsInterval: Duration(minutes: mealsInterval!),
        activeFromHour: from,
        activeToHour: to,
      ),
      openBrowser: _bool(env['OPEN_BROWSER']),
      updateCheck: !const {
        '0',
        'false',
        'no',
        'off',
      }.contains(env['UPDATE_CHECK']?.trim().toLowerCase()),
      mealsBalanceWarningCents: warning ?? 1000,
      missing: missing,
    );
  }

  static bool _bool(String? v) =>
      const {'1', 'true', 'yes', 'on'}.contains(v?.trim().toLowerCase());
}

class ConfigException implements Exception {
  final List<String> problems;

  const ConfigException(this.problems);

  @override
  String toString() =>
      'Invalid configuration:\n${problems.map((p) => '  - $p').join('\n')}';
}
