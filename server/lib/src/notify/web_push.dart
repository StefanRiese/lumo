import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;

import '../storage/app_database.dart';
import 'notifier.dart';
import 'web_push_crypto.dart';

/// A browser that receives notifications (one per device and browser).
class PushDevice {
  /// Hash of the endpoint: the browser can compute it to find itself, the
  /// endpoint itself is never handed out.
  final String id;

  /// Shown in the settings, e.g. "iPhone" or "Firefox (Linux)".
  final String name;

  /// [name] was chosen by the user: the browser does not change it when it
  /// registers again.
  final bool named;

  /// Address at the push service of the browser maker. A secret: whoever
  /// knows it can address the device.
  final Uri endpoint;
  final Uint8List p256dh;
  final Uint8List auth;

  /// Ids of the children this device is notified about; null = all, also
  /// those added later.
  final Set<String>? accounts;

  /// Hash of the login session that registered the device: logging out ends
  /// the notifications too.
  final String session;
  final DateTime created;
  final DateTime? lastSuccess;

  /// Why the last delivery failed; null = it worked (or none so far).
  final String? lastError;

  const PushDevice({
    required this.id,
    required this.name,
    this.named = false,
    required this.endpoint,
    required this.p256dh,
    required this.auth,
    required this.accounts,
    required this.session,
    required this.created,
    this.lastSuccess,
    this.lastError,
  });

  static String idOf(String endpoint) =>
      sha256.convert(utf8.encode(endpoint)).toString().substring(0, 16);

  bool follows(String account) => accounts?.contains(account) ?? true;

  PushDevice copyWith({
    String? name,
    bool? named,
    Set<String>? accounts,
    DateTime? lastSuccess,
    String? Function()? lastError,
  }) => PushDevice(
    id: id,
    name: name ?? this.name,
    named: named ?? this.named,
    endpoint: endpoint,
    p256dh: p256dh,
    auth: auth,
    accounts: accounts ?? this.accounts,
    session: session,
    created: created,
    lastSuccess: lastSuccess ?? this.lastSuccess,
    lastError: lastError == null ? this.lastError : lastError(),
  );

  factory PushDevice.fromJson(Map<String, Object?> j) => PushDevice(
    id: j['id'] as String,
    name: j['name'] as String,
    named: j['named'] == true,
    endpoint: Uri.parse(j['endpoint'] as String),
    p256dh: base64UrlBytes(j['p256dh'] as String),
    auth: base64UrlBytes(j['auth'] as String),
    accounts: (j['accounts'] as List?)?.cast<String>().toSet(),
    session: j['session'] as String,
    created: DateTime.parse(j['created'] as String),
    lastSuccess: DateTime.tryParse('${j['lastSuccess']}'),
    lastError: j['lastError'] as String?,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    if (named) 'named': true,
    'endpoint': endpoint.toString(),
    'p256dh': base64UrlNoPad(p256dh),
    'auth': base64UrlNoPad(auth),
    'accounts': accounts?.toList(),
    'session': session,
    'created': created.toUtc().toIso8601String(),
    'lastSuccess': lastSuccess?.toUtc().toIso8601String(),
    'lastError': lastError,
  };

  /// For the web UI: no endpoint, no keys. [session] is the asking session.
  Map<String, Object?> describe(String? session) => {
    'id': id,
    'name': name,
    'accounts': accounts?.toList(),
    'created': created.toUtc().toIso8601String(),
    'lastSuccess': lastSuccess?.toUtc().toIso8601String(),
    'lastError': lastError,
    'currentSession': this.session == session,
  };
}

/// The push service no longer knows the device.
class _Gone implements Exception {
  const _Gone();
}

/// Delivery failed; [retry]: it may work later.
class _Failed implements Exception {
  final String message;
  final bool retry;

  const _Failed(this.message, {required this.retry});
}

/// Web Push (RFC 8030): keeps the registered devices and sends them encrypted
/// messages through the push service of their browser.
class WebPushService {
  final AppDatabase _db;
  final void Function(String message) _log;
  final DateTime Function() _now;

  /// Also allow http and local endpoints (tests with a fake push service).
  final bool allowInsecure;

  /// When a device missed a message that others got: tried again after these
  /// pauses (in memory, not after a restart).
  final List<Duration> retryDelays;

  final _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 10)
    ..userAgent = 'lumo';
  final _retries = <Timer>{};
  final _authorizations = <String, ({String value, DateTime expires})>{};
  late final P256KeyPair _key = _loadKey();
  bool _closed = false;

  WebPushService(
    this._db, {
    void Function(String message)? log,
    DateTime Function()? now,
    this.allowInsecure = false,
    this.retryDelays = const [
      Duration(minutes: 1),
      Duration(minutes: 5),
      Duration(minutes: 15),
      Duration(minutes: 35),
    ],
  }) : _log = log ?? ((_) {}),
       _now = now ?? DateTime.now;

  static const maxDevices = 20;
  static const maxNameLength = 60;
  static const _maxEndpointLength = 1000;

  /// How long the push service keeps a message for a device that is offline.
  static const _timeToLive = Duration(days: 1);

  /// Contact for the push services (required by some): the project, never the
  /// person running the server.
  static const _subject = 'https://github.com/StefanRiese/lumo';

  static const _keyKey = 'webpush-key';
  static const _devicesKey = 'webpush-devices';

  /// Created once: browsers bind their registration to it.
  P256KeyPair _loadKey() {
    final saved = _db.getJson(_keyKey)?['privateKey'];
    if (saved is String) {
      try {
        return P256KeyPair.fromPrivate(base64UrlBytes(saved));
      } on FormatException {
        _log('web push: the stored key is damaged, creating a new one');
      }
    }
    final key = P256KeyPair.generate();
    _db.setJson(_keyKey, {'privateKey': base64UrlNoPad(key.privateKey)});
    return key;
  }

  /// The `applicationServerKey` for the browser (base64url).
  String get publicKey => base64UrlNoPad(_key.publicKey);

  // --- devices -----------------------------------------------------------------

  List<PushDevice> get devices {
    final raw = _db.getJson(_devicesKey)?['devices'];
    if (raw is! List) return const [];
    final result = <PushDevice>[];
    for (final d in raw) {
      try {
        result.add(PushDevice.fromJson((d as Map).cast<String, Object?>()));
      } on Object {
        // an unreadable entry is dropped
      }
    }
    return result;
  }

  void _save(Iterable<PushDevice> devices) => _db.setJson(_devicesKey, {
    'devices': [for (final d in devices) d.toJson()],
  });

  PushDevice? device(String id) => devices.where((d) => d.id == id).firstOrNull;

  List<PushDevice> devicesFor(String account) => [
    for (final d in devices)
      if (d.follows(account)) d,
  ];

  /// Registers a browser or changes its registration. [body] is the request
  /// of the web UI: `endpoint`, `keys` (`p256dh`, `auth`), `name`,
  /// `accounts` (list of ids or null = all). Throws [FormatException].
  PushDevice register(
    Map<String, Object?> body, {
    required String session,
    required Set<String> knownAccounts,
  }) {
    final rawEndpoint = body['endpoint'];
    final endpoint = rawEndpoint is String ? _endpoint(rawEndpoint) : null;
    if (endpoint == null) throw const FormatException('Invalid endpoint');
    final keys = body['keys'];
    final p256dh = _bytes(keys is Map ? keys['p256dh'] : null);
    final auth = _bytes(keys is Map ? keys['auth'] : null);
    if (p256dh == null ||
        !isP256PublicKey(p256dh) ||
        auth == null ||
        auth.length != 16) {
      throw const FormatException('Invalid keys');
    }
    final rawAccounts = body['accounts'];
    Set<String>? accounts;
    if (rawAccounts != null) {
      if (rawAccounts is! List ||
          rawAccounts.isEmpty ||
          !rawAccounts.every(knownAccounts.contains)) {
        throw const FormatException('accounts: list of account ids or null');
      }
      accounts = rawAccounts.cast<String>().toSet();
    }
    final id = PushDevice.idOf(rawEndpoint as String);
    final all = devices;
    final previous = all.where((d) => d.id == id).firstOrNull;
    // A name chosen by the user stays, also when the browser replaced the
    // endpoint (same login, see below).
    final renamed = [
      ?previous,
      ...all.where((d) => d.session == session),
    ].where((d) => d.named).firstOrNull;
    final name = renamed?.name ?? _name(body['name']) ?? 'Gerät';
    // The same login with another endpoint: the browser replaced it.
    final others = [
      for (final d in all)
        if (d.id != id && d.session != session) d,
    ];
    if (others.length >= maxDevices) {
      throw const FormatException('At most $maxDevices devices');
    }
    final device = PushDevice(
      id: id,
      name: name,
      named: renamed != null,
      endpoint: endpoint,
      p256dh: p256dh,
      auth: auth,
      accounts: accounts,
      session: session,
      created: previous?.created ?? _now(),
      lastSuccess: previous?.lastSuccess,
      lastError: previous?.lastError,
    );
    _save([...others, device]);
    if (previous == null) _log('web push: device added ($name)');
    return device;
  }

  /// Renames a device; null = no such device. Throws [FormatException] for
  /// an empty name.
  PushDevice? rename(String id, Object? name) {
    final clean = _name(name);
    if (clean == null) throw const FormatException('A name is required');
    final all = devices;
    final i = all.indexWhere((d) => d.id == id);
    if (i < 0) return null;
    all[i] = all[i].copyWith(name: clean, named: true);
    _save(all);
    return all[i];
  }

  /// One line, at most [maxNameLength] characters; null = empty or no text.
  static String? _name(Object? v) {
    if (v is! String) return null;
    final runes = v.replaceAll(RegExp(r'[\s\x00-\x1f\x7f]+'), ' ').trim().runes;
    if (runes.isEmpty) return null;
    return String.fromCharCodes(runes.take(maxNameLength)).trim();
  }

  static Uint8List? _bytes(Object? v) {
    if (v is! String || v.length > 200) return null;
    try {
      return base64UrlBytes(v);
    } on FormatException {
      return null;
    }
  }

  /// The server sends requests to this address, so it must be a public https
  /// host and not something in the local network.
  Uri? _endpoint(String s) {
    if (s.length > _maxEndpointLength) return null;
    final u = Uri.tryParse(s);
    if (u == null || u.host.isEmpty || u.userInfo.isNotEmpty) return null;
    if (allowInsecure) {
      return u.isScheme('http') || u.isScheme('https') ? u : null;
    }
    if (!u.isScheme('https') || u.port != 443) return null;
    final host = u.host.toLowerCase();
    final public =
        // A name with a top-level domain of letters: no IP address.
        RegExp(r'^([a-z0-9-]+\.)+[a-z][a-z0-9-]*[a-z0-9]$').hasMatch(host) &&
        !RegExp(
          r'\.(local|localhost|localdomain|internal|intranet|lan|home|corp|arpa)$',
        ).hasMatch(host);
    return public ? u : null;
  }

  bool remove(String id) {
    final all = devices;
    final kept = all.where((d) => d.id != id).toList();
    if (kept.length == all.length) return false;
    _save(kept);
    return true;
  }

  /// Logout: ends the notifications of that login's device.
  void removeSession(String session) => _retain((d) => d.session != session);

  /// New web UI password: like the logins, only the asking device stays.
  void removeAllExceptSession(String? session) =>
      _retain((d) => d.session == session);

  /// The account was removed: devices that only followed it are removed too.
  void forgetAccount(String account) => _save([
    for (final d in devices)
      if (d.accounts == null)
        d
      else if (d.accounts!.any((a) => a != account))
        d.copyWith(accounts: {...d.accounts!}..remove(account)),
  ]);

  void _retain(bool Function(PushDevice) keep) {
    final all = devices;
    final kept = all.where(keep).toList();
    if (kept.length != all.length) _save(kept);
  }

  // --- sending -------------------------------------------------------------------

  /// Sends [notification] to all devices that follow [account]. Succeeds when
  /// at least one device got it; the others are tried again in the background.
  /// Throws [NotifyException] when no device got it.
  Future<void> send(AppNotification notification, String account) async {
    final targets = devicesFor(account);
    final payload = encodePayload(notification);
    final urgent = notification.priority >= 4;
    final results = await Future.wait([
      for (final d in targets) _deliver(d, payload, urgent: urgent),
    ]);
    if (!results.contains(null)) {
      throw NotifyException(
        results.whereType<_Failed>().firstOrNull?.message ??
            'kein Gerät ist mehr angemeldet',
      );
    }
    for (final (i, r) in results.indexed) {
      if (r is _Failed && r.retry) {
        _scheduleRetry(targets[i].id, payload, urgent, _now(), 0);
      }
    }
  }

  /// Sends to one device only (test message). Throws [NotifyException].
  Future<void> sendTo(PushDevice device, AppNotification notification) async {
    final error = await _deliver(
      device,
      encodePayload(notification),
      urgent: notification.priority >= 4,
    );
    if (error == null) return;
    throw NotifyException(
      error is _Failed ? error.message : 'das Gerät ist nicht mehr angemeldet',
    );
  }

  void _scheduleRetry(
    String id,
    Uint8List payload,
    bool urgent,
    DateTime since,
    int attempt,
  ) {
    if (_closed || attempt >= retryDelays.length) return;
    late final Timer timer;
    timer = Timer(retryDelays[attempt], () async {
      _retries.remove(timer);
      final d = device(id); // removed meanwhile?
      if (d == null) return;
      final error = await _deliver(d, payload, urgent: urgent);
      if (error is _Failed && error.retry) {
        _scheduleRetry(id, payload, urgent, since, attempt + 1);
      }
    });
    _retries.add(timer);
  }

  /// Null = delivered to the push service. Keeps the device's state.
  Future<Exception?> _deliver(
    PushDevice d,
    Uint8List payload, {
    required bool urgent,
  }) async {
    Exception? error;
    try {
      await _post(d, payload, urgent: urgent);
    } on _Gone catch (e) {
      error = e;
    } on _Failed catch (e) {
      error = e;
    }
    if (_closed) return error; // the database is closed
    if (error is _Gone) {
      remove(d.id);
      _log('web push: ${d.name} is no longer registered, removed');
      return error;
    }
    final failed = error as _Failed?;
    _save([
      for (final x in devices)
        if (x.id != d.id)
          x
        else if (failed == null)
          x.copyWith(lastSuccess: _now(), lastError: () => null)
        else
          x.copyWith(lastError: () => failed.message),
    ]);
    if (failed != null) {
      _log('web push to ${d.name} failed: ${failed.message}');
    }
    return error;
  }

  /// Off the main isolate: the elliptic curve math takes a moment. Static, so
  /// the closure takes along nothing but its arguments.
  static Future<Uint8List> _encrypt(
    Uint8List payload,
    Uint8List p256dh,
    Uint8List auth,
  ) => Isolate.run(
    () => encryptPushMessage(plaintext: payload, p256dh: p256dh, auth: auth),
  );

  Future<void> _post(
    PushDevice d,
    Uint8List payload, {
    required bool urgent,
  }) async {
    final int status;
    try {
      final body = await _encrypt(payload, d.p256dh, d.auth);
      status = await () async {
        final request = await _client.postUrl(d.endpoint);
        request
          ..followRedirects = false
          ..contentLength = body.length
          ..headers.contentType = ContentType('application', 'octet-stream')
          ..headers.set('content-encoding', 'aes128gcm')
          ..headers.set('authorization', _authorization(d.endpoint))
          ..headers.set('ttl', '${_timeToLive.inSeconds}')
          ..headers.set('urgency', urgent ? 'high' : 'normal')
          ..add(body);
        final response = await request.close();
        await response.drain<void>();
        return response.statusCode;
      }().timeout(const Duration(seconds: 20));
    } on Object catch (e) {
      // The endpoint is a secret: only the host may show up in the log.
      final reason = switch (e) {
        TimeoutException() => 'keine Antwort',
        SocketException() => 'nicht erreichbar',
        _ => '${e.runtimeType}',
      };
      throw _Failed('${d.endpoint.host}: $reason', retry: true);
    }
    if (status >= 200 && status < 300) return;
    if (status == 404 || status == 410) throw const _Gone();
    throw _Failed(
      '${d.endpoint.host} antwortet mit $status',
      retry: status == 429 || status >= 500,
    );
  }

  /// Reused for 11 hours: push services ask not to sign every message anew.
  String _authorization(Uri endpoint) {
    final now = _now();
    final cached = _authorizations[endpoint.origin];
    if (cached != null &&
        cached.expires.difference(now) > const Duration(hours: 1)) {
      return cached.value;
    }
    final expires = now.add(const Duration(hours: 12));
    final value = vapidAuthorization(
      key: _key,
      endpoint: endpoint,
      expires: expires,
      subject: _subject,
    );
    _authorizations[endpoint.origin] = (value: value, expires: expires);
    return value;
  }

  /// JSON for `sw.js`; a long text is cut so the encrypted message is accepted.
  static Uint8List encodePayload(AppNotification n) {
    Uint8List encode(String message) => utf8.encode(
      jsonEncode({
        'title': n.title,
        'message': message,
        'path': n.clickPath ?? '/',
      }),
    );
    var bytes = encode(n.message);
    var runes = n.message.runes.toList();
    while (bytes.length > maxPushPayload && runes.isNotEmpty) {
      // A character takes at most 6 bytes in JSON: never cuts far too much.
      final over = bytes.length - maxPushPayload;
      final cut = (over / 6).ceil().clamp(1, runes.length);
      runes = runes.sublist(0, runes.length - cut);
      bytes = encode('${String.fromCharCodes(runes).trimRight()}…');
    }
    return bytes;
  }

  void close() {
    _closed = true;
    for (final t in _retries) {
      t.cancel();
    }
    _retries.clear();
    _client.close(force: true);
  }
}

/// Sends the notifications of one account to the devices that follow it.
class WebPushNotifier implements Notifier {
  final WebPushService service;
  final String account;

  WebPushNotifier(this.service, this.account);

  @override
  bool get delivers => service.devicesFor(account).isNotEmpty;

  @override
  String get description {
    final n = service.devicesFor(account).length;
    return n == 1 ? '1 Gerät' : '$n Geräte';
  }

  @override
  Future<void> send(AppNotification notification) =>
      service.send(notification, account);
}
