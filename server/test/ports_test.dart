import 'dart:io';

import 'package:lumo_server/src/net/ports.dart';
import 'package:test/test.dart';

void main() {
  test('a free port is fine, one in use is not', () async {
    final other = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
    final port = other.port;
    expect(await portProblem(port), contains('PORT $port cannot be used'));
    await other.close();
    expect(await portProblem(port), isNull);
  });

  test('a port below 1024 is rejected without the right to use it', () async {
    final root =
        !Platform.isWindows &&
        (await Process.run('id', ['-u'])).stdout.toString().trim() == '0';
    if (root || Platform.isMacOS || Platform.isWindows) return; // allowed there
    expect(await portProblem(81), contains('below 1024'));
  });
}
