import 'dart:convert';
import 'dart:typed_data';

import 'package:lumo_server/lumo_server.dart';
import 'package:test/test.dart';

import 'support/fake_push_service.dart';

const _note = AppNotification(
  title: 'Hausaufgabe Französisch',
  message: 'Übung – S. 12',
  clickPath: '/kurse/7',
);

void main() {
  group('crypto', () {
    test('encrypts the example of RFC 8291', () {
      final body = encryptPushMessage(
        plaintext: utf8.encode('When I grow up, I want to be a watermelon'),
        p256dh: base64UrlBytes(
          'BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4',
        ),
        auth: base64UrlBytes('BTBZMqHH6r4Tts7J_aSIgg'),
        salt: base64UrlBytes('DGv6ra1nlYgDCS1FRnbzlw'),
        sender: P256KeyPair.fromPrivate(
          base64UrlBytes('yfWPiYE-n46HLnH0KqZOF1fJJU3MYrct3AELtAQ-oRw'),
        ),
      );
      expect(
        base64UrlNoPad(body),
        'DGv6ra1nlYgDCS1FRnbzlwAAEABBBP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27ml'
        'mlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A_yl95bQpu6cVPT'
        'pK4Mqgkf1CXztLVBSt2Ks3oZwbuwXPXLWyouBWLVWGNWQexSgSxsj_Qulcy4a-fN',
      );
    });

    test('a browser can read it; every message is encrypted anew', () {
      final browser = FakeBrowser();
      Uint8List encrypt() => encryptPushMessage(
        plaintext: utf8.encode('{"a":"ü"}'),
        p256dh: browser.key.publicKey,
        auth: browser.auth,
      );
      final a = encrypt(), b = encrypt();
      expect(browser.decrypt(a), {'a': 'ü'});
      expect(browser.decrypt(b), {'a': 'ü'});
      expect(a, isNot(b));
    });

    test('VAPID header: signed token for the origin of the push service', () {
      final key = P256KeyPair.generate();
      final expires = DateTime.utc(2026, 1, 2);
      final value = vapidAuthorization(
        key: key,
        endpoint: Uri.parse('https://push.example.com/send/geheim'),
        expires: expires,
        subject: 'https://example.org',
      );
      final m = RegExp(
        r'^vapid t=([^.]+)\.([^.]+)\.([^,]+), k=(.+)$',
      ).firstMatch(value)!;
      Object? json(int i) => jsonDecode(utf8.decode(base64UrlBytes(m[i]!)));
      expect(json(1), {'typ': 'JWT', 'alg': 'ES256'});
      expect(json(2), {
        'aud': 'https://push.example.com',
        'exp': expires.millisecondsSinceEpoch ~/ 1000,
        'sub': 'https://example.org',
      });
      expect(base64UrlBytes(m[4]!), key.publicKey);
      final signed = utf8.encode('${m[1]}.${m[2]}');
      final signature = base64UrlBytes(m[3]!);
      expect(verifyEs256(key.publicKey, signed, signature), isTrue);
      signature[5] ^= 1;
      expect(verifyEs256(key.publicKey, signed, signature), isFalse);
    });

    test('points off the curve are refused', () {
      final key = P256KeyPair.generate().publicKey;
      expect(isP256PublicKey(key), isTrue);
      final bad = Uint8List.fromList(key)..[40] ^= 1;
      expect(isP256PublicKey(bad), isFalse);
      expect(isP256PublicKey(key.sublist(0, 64)), isFalse);
      expect(isP256PublicKey(Uint8List(65)..[0] = 4), isFalse);
    });
  });

  group('payload', () {
    test('title, text and page', () {
      expect(jsonDecode(utf8.decode(WebPushService.encodePayload(_note))), {
        'title': 'Hausaufgabe Französisch',
        'message': 'Übung – S. 12',
        'path': '/kurse/7',
      });
    });

    test('a long text is cut to what push services accept', () {
      for (final text in ['ü' * 5000, '"\n' * 4000, '😀' * 3000]) {
        final bytes = WebPushService.encodePayload(
          AppNotification(title: 'T', message: text),
        );
        expect(bytes.length, lessThanOrEqualTo(maxPushPayload));
        expect(bytes.length, greaterThan(maxPushPayload - 20));
        final message = (jsonDecode(utf8.decode(bytes)) as Map)['message'];
        expect(message, endsWith('…'));
      }
    });
  });

  group('WebPushService', () {
    late AppDatabase db;
    late FakePushService service;
    late WebPushService push;
    late DateTime clock;
    final browser = FakeBrowser();

    WebPushService create({List<Duration> retryDelays = const []}) =>
        WebPushService(
          db,
          now: () => clock,
          allowInsecure: true,
          retryDelays: retryDelays,
        );

    PushDevice add(
      String name, {
      List<String>? accounts,
      String? session,
      WebPushService? to,
    }) => (to ?? push).register(
      {
        'endpoint': service.endpoint(name),
        'keys': browser.keys,
        'name': name,
        'accounts': accounts,
      },
      session: session ?? 'session-$name',
      knownAccounts: {'max', 'mia'},
    );

    List<String> names() => [for (final d in push.devices) d.name];

    setUp(() async {
      clock = DateTime.utc(2026, 11, 9, 10);
      db = AppDatabase.inMemory();
      service = await FakePushService.start();
      push = create();
    });

    tearDown(() async {
      push.close();
      await service.close();
      db.close();
    });

    test('sends an encrypted, signed message', () async {
      add('a');
      await push.send(_note, 'max');
      final r = service.requests.single;
      expect(browser.decrypt(r.body)['title'], _note.title);
      expect(r.headers.value('content-encoding'), 'aes128gcm');
      expect(r.headers.value('ttl'), '86400');
      expect(r.headers.value('urgency'), 'normal');
      expect(r.headers.value('authorization'), endsWith('k=${push.publicKey}'));
      expect(push.devices.single.lastSuccess, clock);

      await push.send(
        const AppNotification(title: 't', message: 'm', priority: 4),
        'max',
      );
      expect(service.requests.last.headers.value('urgency'), 'high');
      final auth = [
        for (final r in service.requests) r.headers.value('authorization'),
      ];
      expect(auth[0], auth[1], reason: 'the token is reused');
      clock = clock.add(const Duration(hours: 11, minutes: 30));
      await push.send(_note, 'max');
      expect(
        service.requests.last.headers.value('authorization'),
        isNot(auth[0]),
        reason: 'renewed before it expires',
      );
    });

    test('key and devices survive a restart', () {
      add('a');
      final again = create();
      expect(again.publicKey, push.publicKey);
      expect(again.devices.single.name, 'a');
      again.close();
    });

    test('only devices that follow the child get its messages', () async {
      add('alle');
      add('nur-mia', accounts: ['mia']);
      await push.send(_note, 'max');
      expect(service.to('alle'), hasLength(1));
      expect(service.to('nur-mia'), isEmpty);
      await push.send(_note, 'mia');
      expect(service.to('nur-mia'), hasLength(1));
      expect(WebPushNotifier(push, 'max').description, '1 Gerät');
      expect(WebPushNotifier(push, 'mia').description, '2 Geräte');
    });

    test('a device the push service no longer knows is removed', () async {
      add('weg');
      add('da');
      service.status['/weg'] = 410;
      await push.send(_note, 'max');
      expect(names(), ['da']);

      service.status['/da'] = 404;
      await expectLater(
        push.send(_note, 'max'),
        throwsA(isA<NotifyException>()),
      );
      expect(names(), isEmpty);
      expect(WebPushNotifier(push, 'max').delivers, isFalse);
    });

    test('one device got it: the other one is tried again alone', () async {
      push.close();
      push = create(retryDelays: const [Duration(milliseconds: 20)]);
      add('gut');
      add('kaputt');
      service.status['/kaputt'] = 503;
      await push.send(_note, 'max');
      expect(
        push.device(PushDevice.idOf(service.endpoint('kaputt')))!.lastError,
        contains('503'),
      );
      service.status.clear();
      for (var i = 0; i < 100 && service.to('kaputt').length < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(service.to('kaputt'), hasLength(2));
      expect(service.to('gut'), hasLength(1), reason: 'no duplicate');
      for (
        var i = 0;
        i < 100 && push.devices.any((d) => d.lastError != null);
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(push.devices.map((d) => d.lastError), everyElement(isNull));
    });

    test('nobody got it: error for the caller, who tries again', () async {
      push.close();
      push = create(retryDelays: const [Duration(milliseconds: 5)]);
      add('a');
      service.status['/a'] = 500;
      await expectLater(
        push.send(_note, 'max'),
        throwsA(
          isA<NotifyException>().having((e) => e.message, 'm', contains('500')),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(service.requests, hasLength(1), reason: 'no own retry as well');
      expect(names(), ['a']);
    });

    test('the endpoint does not show up in errors', () async {
      add('geheimer-pfad');
      await service.close();
      await expectLater(
        push.send(_note, 'max'),
        throwsA(
          isA<NotifyException>().having(
            (e) => e.message,
            'm',
            allOf(contains('127.0.0.1'), isNot(contains('geheimer-pfad'))),
          ),
        ),
      );
      expect(
        jsonEncode(push.devices.single.describe(null)),
        isNot(contains('/geheimer-pfad')),
      );
    });

    test(
      'registering again changes the device, a new endpoint replaces it',
      () {
        add('a', session: 's1');
        add('a', session: 's1', accounts: ['mia']);
        expect(push.devices.single.accounts, {'mia'});
        add('a-neu', session: 's1');
        expect(names(), ['a-neu']);
        add('b', session: 's2');
        expect(names(), ['a-neu', 'b']);
      },
    );

    test('a chosen name stays when the browser registers again', () {
      final id = add('a', session: 's1').id;
      expect(push.rename(id, '  iPhone\n Mia ')!.name, 'iPhone Mia');
      add('a', session: 's1', accounts: ['mia']);
      expect(names(), ['iPhone Mia']);
      add('a', session: 's2'); // new login
      expect(names(), ['iPhone Mia']);
      add('a-neu', session: 's2'); // the browser replaced the endpoint
      expect(names(), ['iPhone Mia']);
      add('b', session: 's3');
      expect(names(), ['iPhone Mia', 'b']);

      expect(push.rename('gibtsnicht', 'x'), isNull);
      for (final bad in [null, 5, ' \n ']) {
        expect(() => push.rename(id, bad), throwsFormatException);
      }
      final b = PushDevice.idOf(service.endpoint('b'));
      expect(push.rename(b, 'ä' * 99)!.name, hasLength(60));
      final emojis = push.rename(b, '😀' * 99)!.name;
      expect(emojis.runes, hasLength(60));
    });

    test('logout, new password and removed child', () {
      add('a');
      add('b');
      add('c', accounts: ['mia']);
      add('d', accounts: ['mia', 'max']);
      push.removeSession('session-a');
      expect(names(), ['b', 'c', 'd']);
      push.forgetAccount('mia');
      expect(names(), ['b', 'd']);
      expect(push.devices.last.accounts, {'max'});
      push.removeAllExceptSession('session-d');
      expect(names(), ['d']);
    });

    test('at most ${WebPushService.maxDevices} devices', () {
      for (var i = 0; i < WebPushService.maxDevices; i++) {
        add('d$i');
      }
      expect(() => add('zuviel'), throwsFormatException);
      add('d3'); // a known one can still change
    });

    test('invalid registrations are refused', () {
      void refused(Map<String, Object?> change) => expect(
        () => push.register(
          {'endpoint': service.endpoint('x'), 'keys': browser.keys, ...change},
          session: 's',
          knownAccounts: {'max'},
        ),
        throwsFormatException,
        reason: '$change',
      );
      refused({'endpoint': 'kein url'});
      refused({'endpoint': 5});
      refused({'keys': null});
      refused({
        'keys': {...browser.keys, 'auth': 'AAAA'},
      });
      refused({
        'keys': {
          ...browser.keys,
          'p256dh': base64UrlNoPad(Uint8List(65)..[0] = 4),
        },
      });
      refused({'accounts': <String>[]});
      refused({
        'accounts': ['fremd'],
      });
      expect(push.devices, isEmpty);
    });

    test('endpoints must be public https hosts', () {
      final strict = WebPushService(db);
      addTearDown(strict.close);
      bool accepted(String endpoint) {
        try {
          strict.register(
            {'endpoint': endpoint, 'keys': browser.keys},
            session: 's',
            knownAccounts: const {},
          );
          return true;
        } on FormatException {
          return false;
        }
      }

      for (final ok in [
        'https://fcm.googleapis.com/fcm/send/abc:def',
        'https://updates.push.services.mozilla.com/wpush/v2/abc',
        'https://web.push.apple.com/abc',
        'https://wns2-par02p.notify.windows.com/w/?token=abc',
      ]) {
        expect(accepted(ok), isTrue, reason: ok);
      }
      for (final bad in [
        'http://fcm.googleapis.com/x',
        'https://192.168.1.1/x',
        'https://127.0.0.1/x',
        'https://[::1]/x',
        'https://2130706433/x',
        'https://0x7f.1/x',
        'https://localhost/x',
        'https://router/x',
        'https://nas.local/x',
        'https://proxmox.lan/x',
        'https://fcm.googleapis.com:8006/x',
        'https://user:pw@fcm.googleapis.com/x',
        'https://a.example.com/${'x' * 1000}',
      ]) {
        expect(accepted(bad), isFalse, reason: bad);
      }
    });
  });
}
