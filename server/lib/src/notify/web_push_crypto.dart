import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show Hmac, sha256;
import 'package:pointycastle/export.dart';

/// The cryptography of Web Push: message encryption (RFC 8291 with the
/// `aes128gcm` coding of RFC 8188) and the server's identification towards
/// the push service (VAPID, RFC 8292). Pure functions, no I/O.

final _curve = ECDomainParameters('prime256v1');

/// Field prime and coefficient b of P-256 (a = -3), to check foreign points.
final _p = BigInt.parse(
  'ffffffff00000001000000000000000000000000ffffffffffffffffffffffff',
  radix: 16,
);
final _b = BigInt.parse(
  '5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b',
  radix: 16,
);

String base64UrlNoPad(List<int> bytes) =>
    base64Url.encode(bytes).replaceAll('=', '');

/// Decodes base64url with or without padding; throws [FormatException].
Uint8List base64UrlBytes(String s) => base64Url.decode(base64Url.normalize(s));

BigInt _toInt(List<int> bytes) =>
    bytes.fold(BigInt.zero, (a, x) => (a << 8) | BigInt.from(x));

Uint8List _to32Bytes(BigInt v) {
  final out = Uint8List(32);
  for (var i = 31; i >= 0; i--) {
    out[i] = (v & BigInt.from(0xff)).toInt();
    v >>= 8;
  }
  return out;
}

Uint8List _randomBytes(int n) {
  final random = Random.secure();
  return Uint8List.fromList(List.generate(n, (_) => random.nextInt(256)));
}

/// A P-256 key pair: the server's VAPID identity, or the one-time key of a
/// message.
class P256KeyPair {
  final BigInt _d;

  /// Uncompressed point (65 bytes).
  final Uint8List publicKey;

  P256KeyPair._(this._d) : publicKey = (_curve.G * _d)!.getEncoded(false);

  factory P256KeyPair.generate() {
    while (true) {
      final d = _toInt(_randomBytes(32));
      if (d > BigInt.zero && d < _curve.n) return P256KeyPair._(d);
    }
  }

  /// From the 32 byte private key; throws [FormatException].
  factory P256KeyPair.fromPrivate(List<int> bytes) {
    final d = _toInt(bytes);
    if (bytes.length != 32 || d <= BigInt.zero || d >= _curve.n) {
      throw const FormatException('Invalid P-256 private key');
    }
    return P256KeyPair._(d);
  }

  Uint8List get privateKey => _to32Bytes(_d);

  /// ECDH: x coordinate of the shared point.
  Uint8List _sharedSecret(Uint8List otherPublic) {
    final point = _curve.curve.decodePoint(otherPublic)! * _d;
    return _to32Bytes(point!.x!.toBigInteger()!);
  }

  /// ES256 signature (r ‖ s, 64 bytes) of [message].
  Uint8List sign(List<int> message) {
    final random = FortunaRandom()..seed(KeyParameter(_randomBytes(32)));
    final signer = ECDSASigner(SHA256Digest())
      ..init(
        true,
        ParametersWithRandom(
          PrivateKeyParameter<ECPrivateKey>(ECPrivateKey(_d, _curve)),
          random,
        ),
      );
    final s =
        signer.generateSignature(Uint8List.fromList(message)) as ECSignature;
    return Uint8List.fromList([..._to32Bytes(s.r), ..._to32Bytes(s.s)]);
  }
}

/// Whether [key] is an uncompressed point on the curve P-256. Points off the
/// curve must be refused before they are used in a key agreement.
bool isP256PublicKey(List<int> key) {
  if (key.length != 65 || key[0] != 4) return false;
  final x = _toInt(key.sublist(1, 33)), y = _toInt(key.sublist(33));
  if (x >= _p || y >= _p) return false;
  final right = (x * x * x - BigInt.from(3) * x + _b) % _p;
  return (y * y) % _p == right;
}

/// Verifies an ES256 signature (r ‖ s) with an uncompressed [publicKey].
bool verifyEs256(List<int> publicKey, List<int> message, List<int> signature) {
  if (signature.length != 64) return false;
  final verifier = ECDSASigner(SHA256Digest())
    ..init(
      false,
      PublicKeyParameter<ECPublicKey>(
        ECPublicKey(_curve.curve.decodePoint(publicKey), _curve),
      ),
    );
  return verifier.verifySignature(
    Uint8List.fromList(message),
    ECSignature(
      _toInt(signature.sublist(0, 32)),
      _toInt(signature.sublist(32)),
    ),
  );
}

List<int> _hmac(List<int> key, List<int> message) =>
    Hmac(sha256, key).convert(message).bytes;

/// Push services accept bodies up to 4096 bytes; this much is left for the
/// text after header (86), padding delimiter (1) and tag (16).
const maxPushPayload = 4096 - 86 - 1 - 16;

/// Encrypts [plaintext] for the browser with the public key [p256dh] and the
/// secret [auth]. [salt] and [sender] are random unless given (tests).
Uint8List encryptPushMessage({
  required Uint8List plaintext,
  required Uint8List p256dh,
  required Uint8List auth,
  Uint8List? salt,
  P256KeyPair? sender,
}) {
  if (plaintext.length > maxPushPayload) {
    throw ArgumentError('Message too long: ${plaintext.length} bytes');
  }
  if (!isP256PublicKey(p256dh)) throw ArgumentError('Invalid public key');
  final key = sender ?? P256KeyPair.generate();
  final s = salt ?? _randomBytes(16);

  final ikm = _hmac(_hmac(auth, key._sharedSecret(p256dh)), [
    ...utf8.encode('WebPush: info'),
    0,
    ...p256dh,
    ...key.publicKey,
    1,
  ]);
  final prk = _hmac(s, ikm);
  Uint8List derive(String info, int length) => Uint8List.fromList(
    _hmac(prk, [...utf8.encode(info), 0, 1]).sublist(0, length),
  );

  final cipher = GCMBlockCipher(AESEngine())
    ..init(
      true,
      AEADParameters(
        KeyParameter(derive('Content-Encoding: aes128gcm', 16)),
        128,
        derive('Content-Encoding: nonce', 12),
        Uint8List(0),
      ),
    );
  // One record; 2 marks the last one.
  final encrypted = cipher.process(Uint8List.fromList([...plaintext, 2]));
  return Uint8List.fromList([
    ...s,
    0, 0, 0x10, 0, // record size 4096
    key.publicKey.length,
    ...key.publicKey,
    ...encrypted,
  ]);
}

/// `Authorization` header (RFC 8292) for the push service at [endpoint].
/// Valid until [expires] (at most 24 hours ahead); the same value can be used
/// for every message to that service.
String vapidAuthorization({
  required P256KeyPair key,
  required Uri endpoint,
  required DateTime expires,
  required String subject,
}) {
  String part(Object json) => base64UrlNoPad(utf8.encode(jsonEncode(json)));
  final token =
      '${part({'typ': 'JWT', 'alg': 'ES256'})}.'
      '${part({'aud': endpoint.origin, 'exp': expires.millisecondsSinceEpoch ~/ 1000, 'sub': subject})}';
  final signature = base64UrlNoPad(key.sign(utf8.encode(token)));
  return 'vapid t=$token.$signature, k=${base64UrlNoPad(key.publicKey)}';
}
