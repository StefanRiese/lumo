import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:lumo_server/lumo_server.dart';
import 'package:test/test.dart';

import 'support/fake_gateway.dart';
import 'support/fake_push_service.dart';

/// Minimal portal school list (format of exporteur.php?a=schoollist).
const _schoolList = '''
[{"Name": "Darmstadt", "Schulen": [
  {"Id": "1234", "Name": "Musterschule", "Ort": "Darmstadt"},
  {"Id": "5678", "Name": "Beispiel-Gymnasium", "Ort": "Griesheim"}
]}]''';

void main() {
  late Directory dir;
  late FakeGateway gw;
  late List<SphCredentials> logins;
  late FakeMeals meals;
  late List<CasedaConfig> mealsLogins;
  late FakeUntis untis;
  late List<UntisConfig> untisLogins;
  AppServer? server;
  final client = HttpClient();

  setUp(() {
    dir = Directory.systemTemp.createTempSync('sph_server_');
    gw = FakeGateway();
    logins = [];
    meals = FakeMeals();
    mealsLogins = [];
    untis = FakeUntis();
    untisLogins = [];
  });

  tearDown(() async {
    await server?.stop();
    server = null;
    dir.deleteSync(recursive: true);
  });

  Future<int> freePort() async {
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = socket.port;
    await socket.close();
    return port;
  }

  Future<AppServer> start([
    Map<String, String> env = const {},
    Future<void> Function()? onRestart,
    WebPushService Function(AppDatabase db)? webPush,
  ]) async => server = await AppServer.start(
    {
      'DATA_DIR': dir.path,
      'PORT': '${await freePort()}',
      'SYNC': 'false',
      ...env,
    },
    log: (_, _) {},
    onRestart: onRestart,
    webPush: webPush,
    gateway: (c) {
      logins.add(c);
      return gw;
    },
    mealsGateway: (c) {
      mealsLogins.add(c);
      return meals;
    },
    untisGateway: (c) {
      untisLogins.add(c);
      return untis;
    },
    schools: SchoolDirectory(fetch: () async => _schoolList),
    passwordIterations: 10,
  );

  Future<({int status, Map<String, dynamic> body, HttpHeaders headers})> call(
    String method,
    String path, {
    Object? json,
    String? token,
    String? cookie,
  }) async {
    final req = await client.openUrl(
      method,
      server!.localUrl.resolve(path.substring(1)),
    );
    if (token != null) req.headers.set('x-setup-token', token);
    if (cookie != null) req.headers.set('cookie', cookie);
    if (json != null) {
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(json));
    }
    final res = await req.close();
    final text = await res.transform(utf8.decoder).join();
    final body = text.isEmpty
        ? <String, dynamic>{}
        : switch (jsonDecode(text)) {
            final Map<String, dynamic> m => m,
            final List<dynamic> l => {'list': l},
            _ => <String, dynamic>{},
          };
    return (status: res.statusCode, body: body, headers: res.headers);
  }

  String tokenOf(AppServer s) => s.setupUrl!.queryParameters['token']!;

  String cookieOf(HttpHeaders h) => h.value('set-cookie')!.split(';').first;

  /// Sets up the server like the setup page: first account, then the web
  /// password. [account] adds fields to the account (e.g. a Caseda login).
  Future<String> completeSetup(
    AppServer s, {
    Map<String, Object?> account = const {},
  }) async {
    var r = await call(
      'POST',
      '/api/accounts',
      token: tokenOf(s),
      json: {
        'name': 'Max',
        'schoolId': 1234,
        'username': 'max.muster',
        'password': 'geheim',
        ...account,
      },
    );
    expect(r.status, 201, reason: '${r.body}');
    expect(s.setupRequired, isTrue, reason: 'the web password is missing');
    r = await call(
      'PUT',
      '/api/server-settings',
      token: tokenOf(s),
      json: {'appPassword': 'web-passwort'},
    );
    expect(r.status, 200, reason: '${r.body}');
    return cookieOf(r.headers);
  }

  /// Id of the first account.
  Future<String> firstId(String cookie) async =>
      ((await call('GET', '/api/accounts', cookie: cookie)).body['accounts']
                  as List)
              .first['id']
          as String;

  test(
    'HOST 0.0.0.0 also listens on IPv6 (mDNS names resolve to IPv6)',
    () async {
      final s = await start({'HOST': '0.0.0.0'});
      final port = s.localUrl.port;
      for (final host in ['127.0.0.1', '[::1]']) {
        final req = await client.getUrl(
          Uri.parse('http://$host:$port/healthz'),
        );
        final res = await req.close();
        await res.drain<void>();
        expect(res.statusCode, 200, reason: host);
      }
    },
    skip: _noIpv6() ? 'no IPv6 loopback here' : false,
  );

  group('setup mode', () {
    test('starts without account; only the setup page works', () async {
      final s = await start();
      expect(s.setupRequired, isTrue);
      expect(s.setupUrl!.path, '/einrichtung');
      expect(
        File('${dir.path}/setup-token').readAsStringSync().trim(),
        tokenOf(s),
      );

      expect((await call('GET', '/api/setup')).body, {'setupRequired': true});
      expect((await call('GET', '/healthz')).body['setup'], isTrue);
      expect((await call('GET', '/api/timetable')).status, 503);
      final login = await call(
        'POST',
        '/api/auth/login',
        json: {'password': 'x'},
      );
      expect(login.body['error']['code'], 'setup_required');

      expect((await call('GET', '/api/server-settings')).status, 403);
      expect(
        (await call('GET', '/api/server-settings', token: 'falsch')).status,
        403,
      );
      expect((await call('POST', '/api/accounts', json: {})).status, 403);
      final settings = await call(
        'GET',
        '/api/server-settings',
        token: tokenOf(s),
      );
      expect(settings.status, 200);
      expect(settings.body['setupRequired'], isTrue);
      expect(settings.body['secrets'], {'APP_PASSWORD': false});
      expect(settings.body['values']['PORT'], s.port);
    });

    test('school search by name, town or number', () async {
      final s = await start();
      var r = await call('GET', '/api/schools?q=gries', token: tokenOf(s));
      expect(r.body['list'], [
        {'id': 5678, 'name': 'Beispiel-Gymnasium', 'city': 'Griesheim'},
      ]);
      r = await call('GET', '/api/schools?q=1234', token: tokenOf(s));
      expect((r.body['list'] as List).single['name'], 'Musterschule');
      expect((await call('GET', '/api/schools?q=x')).status, 403);
    });

    test('the login can be tried with the setup token', () async {
      final s = await start();
      var r = await call(
        'POST',
        '/api/accounts/test',
        token: tokenOf(s),
        json: {'username': 'max.muster', 'password': 'geheim'},
      );
      expect(r.status, 200, reason: '${r.body}');
      expect(s.accountCount, 0);
      expect(s.setupRequired, isTrue);
      r = await call(
        'POST',
        '/api/accounts/test',
        json: {'username': 'max.muster', 'password': 'geheim'},
      );
      expect(r.status, 403);
    });

    test('wrong Schulportal credentials are rejected', () async {
      final s = await start();
      gw.loginErrors.add(const SphAuthException('Wrong username or password'));
      final r = await call(
        'POST',
        '/api/accounts',
        token: tokenOf(s),
        json: {'username': 'max.muster', 'password': 'falsch'},
      );
      expect(r.status, 400);
      expect(r.body['error']['code'], 'sph_login_failed');
      expect(s.setupRequired, isTrue);
      expect(s.accountCount, 0);
    });

    test('account and web password together end the setup', () async {
      final s = await start();
      final cookie = await completeSetup(s);
      expect(s.setupRequired, isFalse);
      expect(s.setupUrl, isNull);
      expect(File('${dir.path}/setup-token').existsSync(), isFalse);
      expect(logins.last.schoolId, 1234);
      expect(logins.last.username, 'max.muster');

      final tt = await call('GET', '/api/timetable', cookie: cookie);
      expect(tt.status, 200);
      expect(tt.body['data']['currentWeek'], 'B');

      // Token no longer accepted, login required instead.
      expect(
        (await call('GET', '/api/server-settings', token: tokenOf2(s))).status,
        401,
      );
      final accounts = await call('GET', '/api/accounts', cookie: cookie);
      final account = (accounts.body['accounts'] as List).single as Map;
      expect(account['name'], 'Max');
      expect(account['schoolId'], 1234);
      expect(account['username'], 'max.muster');
      expect(account['caseda'], isNull);
      expect(account['untis'], isNull);
      expect(jsonEncode(accounts.body), isNot(contains('geheim')));
    });

    test('the log is readable in the web UI, without secrets', () async {
      final s = await start();
      final cookie = await completeSetup(s);
      final all = await call('GET', '/api/logs', cookie: cookie);
      expect(all.status, 200);
      final messages = [for (final e in all.body['data'] as List) e['message']];
      expect(messages, anyElement(startsWith('Listening on')));
      expect(messages, anyElement(contains('Setup done')));
      expect(messages, anyElement(contains('[201] /api/accounts')));
      final info = await call('GET', '/api/logs?level=info', cookie: cookie);
      expect(info.body['data'], everyElement(containsPair('level', 'info')));
      expect(jsonEncode(all.body), isNot(contains('geheim')));
      expect(jsonEncode(all.body), isNot(contains('web-passwort')));
      expect((await call('GET', '/api/logs')).status, 401);
    });

    test('the web password first, then the account, also ends it', () async {
      final s = await start();
      var r = await call(
        'PUT',
        '/api/server-settings',
        token: tokenOf(s),
        json: {'appPassword': 'web-passwort'},
      );
      expect(r.status, 200, reason: '${r.body}');
      expect(s.setupRequired, isTrue, reason: 'no account yet');
      r = await call(
        'POST',
        '/api/accounts',
        token: tokenOf(s),
        json: {'username': 'max.muster', 'password': 'geheim'},
      );
      expect(r.status, 201, reason: '${r.body}');
      expect(r.body['name'], 'max.muster', reason: 'default: the user name');
      expect(s.setupRequired, isFalse);
      expect(
        r.headers.value('set-cookie'),
        startsWith('sph_session='),
        reason: 'logged in right away',
      );
    });

    test('install.sh --configure marker gives config.env precedence', () async {
      var s = await start();
      await completeSetup(s);
      expect(
        (await call(
          'PUT',
          '/api/server-settings',
          cookie: cookieOf(
            (await call(
              'POST',
              '/api/auth/login',
              json: {'password': 'web-passwort'},
            )).headers,
          ),
          json: {
            'settings': {'NOTIFY': 'grades', 'POLL_INTERVAL_MINUTES': 20},
          },
        )).status,
        200,
      );
      await s.stop();
      File('${dir.path}/reset-web-settings').writeAsStringSync('NOTIFY\n');
      s = await start({'NOTIFY': 'homework'});
      expect(s.config.poller.notifyValue, 'homework');
      expect(s.config.sync.interval.inMinutes, 20, reason: 'not listed');
      expect(File('${dir.path}/reset-web-settings').existsSync(), isFalse);
    });

    test('settings and accounts survive a restart', () async {
      var s = await start();
      final cookie = await completeSetup(s);
      await call('GET', '/api/timetable', cookie: cookie);
      await s.stop();

      s = await start();
      expect(s.setupRequired, isFalse);
      expect(s.accountCount, 1);
      final tt = await call('GET', '/api/timetable', cookie: cookie);
      expect(tt.body['cached'], isTrue, reason: 'cache restored from the DB');
    });
  });

  group('server settings', () {
    late AppServer s;
    late String cookie;

    setUp(() async {
      s = await start();
      cookie = await completeSetup(s);
    });

    test('notifications change without restart', () async {
      final r = await call(
        'PUT',
        '/api/server-settings',
        cookie: cookie,
        json: {
          'settings': {'NOTIFY': 'homework'},
        },
      );
      expect(r.status, 200);
      expect(r.body['restartRequired'], isEmpty);
      expect(s.config.poller.notifyValue, 'homework');
    });

    test('invalid values are reported, nothing is stored', () async {
      final r = await call(
        'PUT',
        '/api/server-settings',
        cookie: cookie,
        json: {
          'settings': {'POLL_INTERVAL_MINUTES': '1', 'ACTIVE_HOURS': 'nachts'},
        },
      );
      expect(r.status, 400);
      expect(r.body['error']['code'], 'invalid_settings');
      expect(r.body['error']['problems'], hasLength(2));
      expect(s.config.sync.interval, const Duration(minutes: 15));

      final unknown = await call(
        'PUT',
        '/api/server-settings',
        cookie: cookie,
        json: {
          'settings': {'APP_PASSWORD_HASH': 'x'},
        },
      );
      expect(unknown.status, 400);
    });

    test('a port in use is refused, the own one is not', () async {
      final own = server!.port;
      final other = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
      Future<({int status, Map<String, dynamic> body, HttpHeaders headers})>
      setPort(int port) => call(
        'PUT',
        '/api/server-settings',
        cookie: cookie,
        json: {
          'settings': {'PORT': '$port'},
        },
      );
      expect((await setPort(other.port)).status, 400);
      await other.close();
      expect((await setPort(other.port)).status, 200);
      final back = await setPort(own); // in use – by this server
      expect(back.status, 200);
      expect(back.body['restartRequired'], isEmpty);
    });

    test('network settings need a restart', () async {
      final r = await call(
        'PUT',
        '/api/server-settings',
        cookie: cookie,
        json: {
          'settings': {'PORT': '8123'},
        },
      );
      expect(r.body['restartRequired'], ['PORT']);
      final d = await call('GET', '/api/server-settings', cookie: cookie);
      expect(d.body['values']['PORT'], 8123);
      expect(d.body['restartRequired'], ['PORT']);
    });

    test(
      'password change needs the current password, logs out others',
      () async {
        final other = cookieOf(
          (await call(
            'POST',
            '/api/auth/login',
            json: {'password': 'web-passwort'},
          )).headers,
        );
        var r = await call(
          'PUT',
          '/api/server-settings',
          cookie: cookie,
          json: {'appPassword': 'neues-passwort', 'currentPassword': 'falsch'},
        );
        expect(r.status, 403);

        r = await call(
          'PUT',
          '/api/server-settings',
          cookie: cookie,
          json: {
            'appPassword': 'neues-passwort',
            'currentPassword': 'web-passwort',
          },
        );
        expect(r.status, 200);
        expect((await call('GET', '/api/auth/me', cookie: cookie)).body, {
          'authenticated': true,
        });
        expect((await call('GET', '/api/auth/me', cookie: other)).body, {
          'authenticated': false,
        });
        final login = await call(
          'POST',
          '/api/auth/login',
          json: {'password': 'neues-passwort'},
        );
        expect(login.status, 200);
      },
    );
  });

  group('status LEDs', () {
    test('needs a login', () async {
      final s = await start();
      await completeSetup(s);
      expect((await call('GET', '/api/status')).status, 401);
    });

    test('services of the account and of the server', () async {
      final s = await start();
      final cookie = await completeSetup(
        s,
        account: {
          'caseda': {'username': 'eltern@example.org', 'password': 'pw'},
        },
      );
      final r = await call('GET', '/api/status', cookie: cookie);
      expect(r.status, 200, reason: '${r.body}');
      final account = (r.body['accounts'] as List).single as Map;
      expect(account['name'], 'Max');
      final byKey = <Object?, Map>{
        for (final x in account['services'] as List) (x as Map)['key']: x,
      };
      expect(byKey.keys, ['schulportal', 'caseda']);
      // SYNC=false in these tests: nothing is checked in the background.
      expect(byKey['schulportal']!['state'], 'unknown');
      expect(byKey['schulportal']!['detail'], contains('ausgeschaltet'));
      expect((r.body['services'] as List).map((x) => (x as Map)['key']), [
        'updates',
      ]);
      expect(jsonEncode(r.body), isNot(contains('geheim')));
    });
  });

  test(
    'login limit counts the clients behind a proxy on this machine',
    () async {
      await completeSetup(await start());
      Future<int> login(String forwarded) async {
        final req = await client.postUrl(
          server!.localUrl.resolve('api/auth/login'),
        );
        req.headers
          ..contentType = ContentType.json
          ..set('x-forwarded-for', forwarded);
        req.write('{"password":"falsch"}');
        final res = await req.close();
        await res.drain<void>();
        return res.statusCode;
      }

      for (var i = 0; i < 5; i++) {
        // The first entry is what the client claims, the last one the proxy's.
        expect(await login('10.0.0.$i, 192.168.1.50'), 401);
      }
      expect(await login('10.0.0.9, 192.168.1.50'), 429);
      expect(await login('192.168.1.51'), 401);
    },
  );

  group('Web Push', () {
    late FakePushService service;
    late FakeBrowser browser;
    late String cookie;

    setUp(() async {
      service = await FakePushService.start();
      browser = FakeBrowser();
      cookie = await completeSetup(
        await start(
          {'NTFY_TOPIC': 'alt'},
          null,
          (db) => WebPushService(db, allowInsecure: true),
        ),
      );
    });

    tearDown(() => service.close());

    Future<String> login([String password = 'web-passwort']) async => cookieOf(
      (await call(
        'POST',
        '/api/auth/login',
        json: {'password': password},
      )).headers,
    );

    Future<String> register(String name, String cookie) async {
      final r = await call(
        'POST',
        '/api/push/subscriptions',
        cookie: cookie,
        json: {
          'endpoint': service.endpoint(name),
          'keys': browser.keys,
          'name': name,
        },
      );
      expect(r.status, 200, reason: '${r.body}');
      return r.body['id'] as String;
    }

    Future<List<Map>> devices(String cookie) async =>
        ((await call('GET', '/api/push', cookie: cookie)).body['devices']
                as List)
            .cast<Map>();

    test('needs a login', () async {
      expect((await call('GET', '/api/push')).status, 401);
      expect(
        (await call('POST', '/api/push/subscriptions', json: {})).status,
        401,
      );
      expect((await call('DELETE', '/api/push/subscriptions/x')).status, 401);
      expect(
        (await call('PUT', '/api/push/subscriptions/x', json: {})).status,
        401,
      );
      expect(
        (await call('POST', '/api/push/subscriptions/x/test')).status,
        401,
      );
    });

    test('register, test message, status, remove', () async {
      Future<Object?> enabled() async => (await call(
        'GET',
        '/api/notifications',
        cookie: cookie,
      )).body['enabled'];
      Future<Map?> led() async {
        final r = await call('GET', '/api/status', cookie: cookie);
        return (r.body['services'] as List)
            .cast<Map>()
            .where((x) => x['key'] == 'webpush')
            .firstOrNull;
      }

      expect(await enabled(), isFalse);
      expect(await led(), isNull);
      final id = await register('handy', cookie);
      expect(id, PushDevice.idOf(service.endpoint('handy')));
      expect(await enabled(), isTrue);
      expect((await led())!['state'], 'ok');

      final list = await call('GET', '/api/push', cookie: cookie);
      expect(base64UrlBytes(list.body['publicKey'] as String), hasLength(65));
      expect(jsonEncode(list.body), isNot(contains(service.endpoint('handy'))));
      expect((list.body['devices'] as List).single, {
        'id': id,
        'name': 'handy',
        'accounts': null,
        'created': isA<String>(),
        'lastSuccess': null,
        'lastError': null,
        'currentSession': true,
      });

      var r = await call(
        'POST',
        '/api/push/subscriptions/$id/test',
        cookie: cookie,
      );
      expect(r.status, 204);
      expect(browser.decrypt(service.requests.single.body), {
        'title': 'Lumo: Test',
        'message': 'Benachrichtigungen funktionieren.',
        'path': '/benachrichtigungen',
      });

      service.status['/handy'] = 500;
      r = await call(
        'POST',
        '/api/push/subscriptions/$id/test',
        cookie: cookie,
      );
      expect(r.status, 502);
      expect(r.body['error']['code'], 'notify_failed');
      expect((await led())!['state'], 'error');

      r = await call('DELETE', '/api/push/subscriptions/$id', cookie: cookie);
      expect(r.status, 204);
      r = await call('DELETE', '/api/push/subscriptions/$id', cookie: cookie);
      expect(r.status, 404);
      expect(await enabled(), isFalse);
    });

    test('rename a device', () async {
      final id = await register('handy', cookie);
      Future<({int status, dynamic body})> rename(String id, Object? n) async {
        final r = await call(
          'PUT',
          '/api/push/subscriptions/$id',
          cookie: cookie,
          json: {'name': n},
        );
        return (status: r.status, body: r.body);
      }

      final r = await rename(id, 'iPhone Papa');
      expect(r.status, 200);
      expect(r.body['name'], 'iPhone Papa');
      expect((await devices(cookie)).single['name'], 'iPhone Papa');
      expect((await rename(id, ' ')).status, 400);
      expect((await rename('0000', 'x')).status, 404);
    });

    test('invalid registrations: 400', () async {
      final r = await call(
        'POST',
        '/api/push/subscriptions',
        cookie: cookie,
        json: {'endpoint': 'x'},
      );
      expect(r.status, 400);
    });

    test('logout ends the notifications of that device only', () async {
      final other = await login();
      await register('a', cookie);
      await register('b', other);
      await call('POST', '/api/auth/logout', cookie: other);
      final left = (await devices(cookie)).single;
      expect(left['name'], 'a');
      expect(left['currentSession'], isTrue);
    });

    test('a new web password keeps only the asking device', () async {
      final other = await login();
      await register('a', cookie);
      await register('b', other);
      final r = await call(
        'PUT',
        '/api/server-settings',
        cookie: cookie,
        json: {
          'appPassword': 'neues-passwort',
          'currentPassword': 'web-passwort',
        },
      );
      expect(r.status, 200, reason: '${r.body}');
      expect((await devices(cookie)).single['name'], 'a');
    });

    test('the removed ntfy settings are refused', () async {
      final r = await call(
        'PUT',
        '/api/server-settings',
        cookie: cookie,
        json: {
          'settings': {'NTFY_TOPIC': 'x'},
        },
      );
      expect(r.status, 400);
    });
  });

  group('restart', () {
    test('not offered where the server cannot restart itself', () async {
      final s = await start();
      final cookie = await completeSetup(s);
      expect(s.canRestart, isFalse);
      final d = await call('GET', '/api/server-settings', cookie: cookie);
      expect(d.body['canRestart'], isFalse);
      final r = await call('POST', '/api/restart', cookie: cookie);
      expect(r.status, 409);
      expect(r.body['error']['code'], 'restart_unsupported');
    });

    test('needs a login, then restarts after the answer', () async {
      final restarted = Completer<void>();
      final s = await start({}, () async => restarted.complete());
      final cookie = await completeSetup(s);
      expect(s.canRestart, isTrue);
      expect(
        (await call(
          'GET',
          '/api/server-settings',
          cookie: cookie,
        )).body['canRestart'],
        isTrue,
      );

      expect((await call('POST', '/api/restart')).status, 401);
      expect(restarted.isCompleted, isFalse);

      final r = await call('POST', '/api/restart', cookie: cookie);
      expect(r.status, 202);
      expect(r.body, {'restarting': true});
      await restarted.future.timeout(const Duration(seconds: 5));
    });
  });

  group('WebUntis (second source)', () {
    const untisLogin = {
      'server': 'https://schule.webuntis.com/timetable/x',
      'username': 'klasse5e',
      'password': 'richtig',
    };

    test('not set up: off, no sync task', () async {
      final s = await start();
      final cookie = await completeSetup(s);
      final accounts = await call('GET', '/api/accounts', cookie: cookie);
      expect((accounts.body['accounts'] as List).single['untis'], isNull);
      final sync = await call('GET', '/api/sync', cookie: cookie);
      expect((sync.body['tasks'] as Map).keys, isNot(contains('untis')));
    });

    test('set up on the account: login tested, task added', () async {
      final s = await start();
      final cookie = await completeSetup(s);
      final id = await firstId(cookie);

      untis.error = const UntisException('bad', isAuth: true);
      var r = await call(
        'PUT',
        '/api/accounts/$id',
        cookie: cookie,
        json: {
          'untis': {...untisLogin, 'password': 'falsch'},
        },
      );
      expect(r.status, 400);
      expect(r.body['error']['code'], 'untis_login_failed');
      expect(
        ((await call('GET', '/api/accounts', cookie: cookie)).body['accounts']
                as List)
            .single['untis'],
        isNull,
      );

      untis.error = null;
      r = await call(
        'PUT',
        '/api/accounts/$id',
        cookie: cookie,
        json: {'untis': untisLogin},
      );
      expect(r.status, 200, reason: '${r.body}');
      expect(untisLogins.last.server, 'schule.webuntis.com');
      expect(untisLogins.last.school, 'schule', reason: 'from the host name');
      expect(r.body['untis'], {
        'server': 'schule.webuntis.com',
        'school': 'schule',
        'username': 'klasse5e',
      });
      expect(jsonEncode(r.body), isNot(contains('richtig')));
      final sync = await call('GET', '/api/sync', cookie: cookie);
      expect((sync.body['tasks'] as Map).keys, contains('untis'));
    });

    test('incomplete or invalid logins are refused', () async {
      final s = await start();
      final cookie = await completeSetup(s);
      final id = await firstId(cookie);
      for (final untisJson in [
        {'server': 'schule.webuntis.com'},
        {'server': 'ohne punkt', 'username': 'a', 'password': 'b'},
      ]) {
        final r = await call(
          'PUT',
          '/api/accounts/$id',
          cookie: cookie,
          json: {'untis': untisJson},
        );
        expect(r.status, 400);
        expect(r.body['error']['code'], 'invalid_settings');
      }
    });

    test(
      'a changed login keeps the stored password; null removes it',
      () async {
        final s = await start();
        final cookie = await completeSetup(
          s,
          account: {
            'untis': {
              'server': 'schule.webuntis.com',
              'school': 'meine-schule',
              'username': 'klasse5e',
              'password': 'gespeichert',
            },
          },
        );
        final id = await firstId(cookie);
        expect(untisLogins.last.school, 'meine-schule');

        var r = await call(
          'PUT',
          '/api/accounts/$id',
          cookie: cookie,
          json: {
            'untis': {'school': 'andere-schule'},
          },
        );
        expect(r.status, 200, reason: '${r.body}');
        expect(untisLogins.last.username, 'klasse5e');
        expect(untisLogins.last.password, 'gespeichert');
        expect(untisLogins.last.school, 'andere-schule');

        // The stored password is not sent anywhere else.
        final before = untisLogins.length;
        for (final change in [
          {'server': 'fremd.example.com'},
          {'username': 'klasse6e'},
        ]) {
          r = await call(
            'PUT',
            '/api/accounts/$id',
            cookie: cookie,
            json: {'untis': change},
          );
          expect(r.status, 400);
          expect('${r.body}', contains('needs its password'));
        }
        expect(untisLogins, hasLength(before));

        r = await call(
          'PUT',
          '/api/accounts/$id',
          cookie: cookie,
          json: {'untis': null},
        );
        expect(r.status, 200);
        expect(r.body['untis'], isNull);
        final sync = await call('GET', '/api/sync', cookie: cookie);
        expect((sync.body['tasks'] as Map).keys, isNot(contains('untis')));
      },
    );
  });

  test('install.sh finds the address of the server in DATA_DIR', () async {
    final s = await start({'UPDATER': 'systemd', 'HOST': '127.0.0.1'});
    expect(
      File('${dir.path}/listen-address').readAsStringSync(),
      'HOST=127.0.0.1\nPORT=${s.port}\n',
    );
  });

  group('school meals (Caseda)', () {
    test('not set up: /api/meals answers meals_disabled', () async {
      final s = await start();
      final cookie = await completeSetup(s);
      final r = await call('GET', '/api/meals', cookie: cookie);
      expect(r.status, 404);
      expect(r.body['error']['code'], 'meals_disabled');
    });

    test(
      'set up on the account: login tested, then balance and orders',
      () async {
        final s = await start();
        final cookie = await completeSetup(s);
        final id = await firstId(cookie);

        meals.error = const CasedaException('wrong', isAuth: true);
        var r = await call(
          'PUT',
          '/api/accounts/$id',
          cookie: cookie,
          json: {
            'caseda': {'username': 'eltern@example.org', 'password': 'falsch'},
          },
        );
        expect(r.status, 400);
        expect(r.body['error']['code'], 'meals_login_failed');
        expect((await call('GET', '/api/meals', cookie: cookie)).status, 404);

        meals.error = null;
        r = await call(
          'PUT',
          '/api/accounts/$id',
          cookie: cookie,
          json: {
            'caseda': {'username': 'eltern@example.org', 'password': 'richtig'},
          },
        );
        expect(r.status, 200, reason: '${r.body}');
        expect(mealsLogins.last.username, 'eltern@example.org');
        expect(jsonEncode(r.body), isNot(contains('richtig')));
        expect(r.body['caseda'], {
          'url': 'https://www.caseda-schulmenue.de',
          'username': 'eltern@example.org',
        });

        // The warning amount is a server setting for all accounts.
        expect(
          (await call(
            'PUT',
            '/api/server-settings',
            cookie: cookie,
            json: {
              'settings': {'CASEDA_BALANCE_WARNING': '7,50'},
            },
          )).status,
          200,
        );
        r = await call('GET', '/api/meals', cookie: cookie);
        expect(r.status, 200);
        expect(r.body['data']['balanceCents'], 1230);
        expect((r.body['data']['orders'] as List).single['name'], 'Nudeln');
        expect(r.body['balanceWarningCents'], 750);
        expect(r.body['key'], 'meals');

        final sync = await call('GET', '/api/sync', cookie: cookie);
        expect((sync.body['tasks'] as Map).keys, contains('meals'));
      },
    );

    test('removing the login switches the meals off', () async {
      final s = await start();
      final cookie = await completeSetup(
        s,
        account: {
          'caseda': {'username': 'eltern@example.org', 'password': 'pw'},
        },
      );
      final id = await firstId(cookie);
      expect((await call('GET', '/api/meals', cookie: cookie)).status, 200);

      final r = await call(
        'PUT',
        '/api/accounts/$id',
        cookie: cookie,
        json: {'caseda': null},
      );
      expect(r.status, 200);
      expect(
        (await call('GET', '/api/meals', cookie: cookie)).body['error']['code'],
        'meals_disabled',
      );
    });
  });
}

/// The token of a server that is no longer in setup mode (any value).
String tokenOf2(AppServer s) => 'beliebig';

/// Fake Caseda: a fixed snapshot, or an error.
class FakeMeals implements MealsGateway {
  Object? error;

  @override
  Uri? get orderUrl => null;

  @override
  Future<MealsSnapshot> load(DateTime today) async {
    if (error != null) throw error!;
    return MealsSnapshot(
      balanceCents: 1230,
      orders: [
        MealOffer(
          date: DateTime(2026, 11, 10),
          line: 'Menü 1',
          name: 'Nudeln',
          allergens: const ['a'],
          priceCents: 390,
          ordered: 1,
          deadlinePassed: true,
        ),
      ],
    );
  }
}

/// Fake WebUntis: a fixed snapshot, or an error.
class FakeUntis implements UntisGateway {
  Object? error;

  @override
  Future<UntisSnapshot> load(DateTime today) async {
    if (error != null) throw error!;
    return UntisSnapshot(className: '05eG', changes: const []);
  }
}

bool _noIpv6() {
  try {
    return !File('/proc/net/if_inet6').readAsStringSync().contains(' lo');
  } on Object {
    return false;
  }
}
