import 'dart:io';

/// Why the server could not listen on [port] of [host], or null when it can.
///
/// A port that is refused after the restart would leave the server
/// unreachable, so it is tried before the setting is saved: ports below 1024
/// are refused for normal users on Linux (the systemd service has no
/// `CAP_NET_BIND_SERVICE`), others may belong to another program.
Future<String?> portProblem(int port, {String host = '0.0.0.0'}) async {
  try {
    final s = await ServerSocket.bind(host, port);
    await s.close();
    return null;
  } on SocketException catch (e) {
    final reason = e.osError?.message.trim();
    final detail = reason == null || reason.isEmpty ? e.message : reason;
    // EACCES: 13 on Linux and macOS, 10013 on Windows.
    if (port < 1024 && const {13, 10013}.contains(e.osError?.errorCode)) {
      return 'PORT $port cannot be used: ports below 1024 are not allowed for '
          'this server ($detail). Use a port from 1024';
    }
    return 'PORT $port cannot be used, probably another program has it '
        '($detail)';
  }
}
