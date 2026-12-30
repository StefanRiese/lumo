import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show Hmac, sha256;
import 'package:lumo_server/lumo_server.dart';
import 'package:pointycastle/export.dart';

/// A browser with Web Push: its keys and how it decrypts a message (written
/// separately from the server's encryption).
class FakeBrowser {
  final P256KeyPair key = P256KeyPair.generate();
  final Uint8List auth = Uint8List.fromList(List.generate(16, (i) => i * 7));

  Map<String, Object?> get keys => {
    'p256dh': base64UrlNoPad(key.publicKey),
    'auth': base64UrlNoPad(auth),
  };

  Map<String, Object?> decrypt(Uint8List body) {
    List<int> hmac(List<int> k, List<int> m) =>
        Hmac(sha256, k).convert(m).bytes;
    BigInt number(List<int> b) => BigInt.parse(
      b.map((x) => x.toRadixString(16).padLeft(2, '0')).join(),
      radix: 16,
    );
    final salt = body.sublist(0, 16);
    final keyLength = body[20];
    final sender = body.sublist(21, 21 + keyLength);
    final encrypted = body.sublist(21 + keyLength);
    final curve = ECDomainParameters('prime256v1');
    final x = (curve.curve.decodePoint(sender)! * number(key.privateKey))!.x!
        .toBigInteger()!
        .toRadixString(16)
        .padLeft(64, '0');
    final shared = [
      for (var i = 0; i < 64; i += 2)
        int.parse(x.substring(i, i + 2), radix: 16),
    ];
    final ikm = hmac(hmac(auth, shared), [
      ...ascii.encode('WebPush: info\x00'),
      ...key.publicKey,
      ...sender,
      1,
    ]);
    final prk = hmac(salt, ikm);
    Uint8List derive(String info, int n) => Uint8List.fromList(
      hmac(prk, [...ascii.encode('$info\x00'), 1]).sublist(0, n),
    );
    final cipher = GCMBlockCipher(AESEngine())
      ..init(
        false,
        AEADParameters(
          KeyParameter(derive('Content-Encoding: aes128gcm', 16)),
          128,
          derive('Content-Encoding: nonce', 12),
          Uint8List(0),
        ),
      );
    final plain = cipher.process(encrypted);
    if (plain.last != 2) throw const FormatException('Padding delimiter');
    return jsonDecode(utf8.decode(plain.sublist(0, plain.length - 1)))
        as Map<String, Object?>;
  }
}

typedef PushRequest = ({String path, HttpHeaders headers, Uint8List body});

/// Local stand-in for the push service of a browser maker.
class FakePushService {
  final HttpServer _server;
  final requests = <PushRequest>[];

  /// Answer per path; default 201.
  final status = <String, int>{};

  FakePushService._(this._server) {
    _server.listen((r) async {
      final body = BytesBuilder();
      await r.forEach(body.add);
      requests.add((
        path: r.uri.path,
        headers: r.headers,
        body: body.toBytes(),
      ));
      r.response.statusCode = status[r.uri.path] ?? 201;
      await r.response.close();
    });
  }

  static Future<FakePushService> start() async =>
      FakePushService._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));

  String endpoint(String name) => 'http://127.0.0.1:${_server.port}/$name';

  List<PushRequest> to(String name) => [
    for (final r in requests)
      if (r.path == '/$name') r,
  ];

  Future<void> close() => _server.close(force: true);
}
