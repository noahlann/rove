import 'dart:convert';

class PairingInvitation {
  const PairingInvitation._(
    this.endpoint,
    this.scope,
    this.ticket,
    this.expires,
  );
  final String endpoint, scope, ticket;
  final int expires;
  bool get expired => DateTime.now().millisecondsSinceEpoch >= expires;

  static PairingInvitation parse(String value, {bool emulator = false}) {
    const invalid = FormatException('无效的 Rove 邀请，请在电脑上重新生成配对码。');
    try {
      if (value.length > 768) throw invalid;
      final raw = emulator
          ? utf8.decode(base64Url.decode(base64Url.normalize(value)))
          : value;
      if (raw.length > 512) throw invalid;
      final data = jsonDecode(raw);
      if (data is! Map<String, dynamic> ||
          data.length != 5 ||
          data['rove_pair'] != 1)
        throw invalid;
      final address = data['endpoint'],
          scope = data['scope'],
          key = data['ticket'],
          expiry = data['expires_at_ms'];
      if (address is! String ||
          address.length > 256 ||
          scope is! String ||
          (scope != 'read' && scope != 'control') ||
          key is! String ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(key) ||
          expiry is! int ||
          expiry > DateTime.now().millisecondsSinceEpoch + 360000)
        throw invalid;
      final uri = Uri.parse(address);
      final loopback = const [
        '127.0.0.1',
        '::1',
        'localhost',
      ].contains(uri.host);
      if (uri.host.isEmpty ||
          uri.userInfo.isNotEmpty ||
          uri.hasQuery ||
          uri.hasFragment ||
          uri.path.isNotEmpty ||
          address.contains('@') ||
          uri.port < 1 ||
          uri.port > 65535 ||
          !RegExp(r'^https?://[a-z0-9.:\[\]-]+$').hasMatch(address) ||
          !(uri.scheme == 'https' || (uri.scheme == 'http' && loopback)) ||
          (emulator && (!loopback || uri.scheme != 'http' || uri.port < 1024)))
        throw invalid;
      return PairingInvitation._(address, scope, key, expiry);
    } on FormatException {
      // Never include the scanned text or a decoder's source in a diagnostic.
      throw invalid;
    }
  }
}
