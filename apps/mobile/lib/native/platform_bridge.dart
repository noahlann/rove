import 'dart:convert';
import 'package:flutter/services.dart';

import '../domain/view_models.dart';

typedef PushRoute = ({String machine, String route});

/// Implement once per native host. MissingPluginException remains visible.
class RovePlatformBridge {
  const RovePlatformBridge();
  static const _channel = MethodChannel('com.lan.rove/platform');

  Future<String?> scanPairing() => _channel.invokeMethod<String>('scanPairing');

  Future<bool> toolSheets({bool? enabled}) async =>
      await _channel.invokeMethod<bool>('toolSheets', {
        if (enabled != null) 'enabled': enabled,
      }) ??
      false;

  Future<String?> consumePairing() async {
    try {
      return await _channel.invokeMethod<String>('consumePairing');
    } on MissingPluginException {
      return null;
    }
  }

  Future<bool> localAlerts({bool? enabled}) async =>
      await _channel.invokeMethod<bool>('localAlerts', {
        if (enabled != null) 'enabled': enabled,
      }) ??
      false;

  Future<void> localNotice(
    PushRoute link,
    String text, {
    bool cancel = false,
    bool sound = true,
  }) => _channel.invokeMethod<void>('localNotice', {
    'route': link.route,
    'machine': link.machine,
    'text': text,
    'sound': sound,
    'cancel': cancel,
  });

  Future<bool> requestNotificationPermission() async =>
      await _channel.invokeMethod<bool>('requestNotificationPermission') ??
      false;

  Future<String> registerPush() async {
    final token = await _channel.invokeMethod<String>('registerPush');
    if (token == null || token.isEmpty) throw StateError('平台没有返回 push token。');
    return token;
  }

  Future<bool> hasLaunchRequest() async {
    try {
      return await _channel.invokeMethod<bool>('hasLaunchRequest') ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<bool> notificationEnabled() async =>
      await _channel.invokeMethod<bool>('notificationEnabled') ?? false;

  Future<Map<String, bool>> notificationPresentation() async {
    try {
      return await _channel.invokeMapMethod<String, bool>(
            'notificationPresentation',
          ) ??
          {};
    } on MissingPluginException {
      return {};
    }
  }

  void listen(Future<void> Function(String)? handler) {
    _channel.setMethodCallHandler(
      handler == null ? null : (call) => handler(call.method),
    );
  }

  Future<Object?> consumeLaunchRequest() async {
    final data = await _channel.invokeMapMethod<String, Object?>(
      'consumeLaunchRequest',
    );
    if (data == null) return null;
    String field(String key) {
      final value = data[key];
      if (value is! String || value.isEmpty || value.length > 256)
        throw FormatException('Invalid launch field: $key');
      return value;
    }

    if (data.containsKey('rove_route')) {
      final route = field('rove_route');
      if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(route))
        throw const FormatException('Invalid push route');
      return (machine: field('machine_id'), route: route);
    }
    final revision = data['revision'];
    if (revision is! int || revision < 1)
      throw const FormatException('Invalid launch revision');
    return RequestLink(
      machineId: field('machine_id'),
      sessionId: field('session_id'),
      runtimeEpoch: field('runtime_epoch'),
      requestId: field('request_id'),
      revision: revision,
    );
  }

  // Small books keep the original slot. For larger books publish the new
  // manifest last, after every page is safely stored in the inactive bank.
  static const _slotBytes = 8192;
  static const _prefix = 'rove-pages-v1:';
  ({int bank, int count})? _pages(String? root) {
    if (root == null || !root.startsWith(_prefix)) return null;
    final parts = root.substring(_prefix.length).split(':');
    final bank = int.tryParse(parts.first);
    final count = int.tryParse(parts.last);
    if (parts.length != 2 ||
        bank == null ||
        bank < 0 ||
        bank > 1 ||
        count == null ||
        count < 2) {
      throw const FormatException('安全存储目录损坏');
    }
    return (bank: bank, count: count);
  }

  Future<String?> _root() =>
      _channel.invokeMethod<String>('readDeviceCredential');
  Future<String?> readDeviceCredential() async {
    final root = await _root();
    final pages = _pages(root);
    if (pages == null) return root;
    final encoded = StringBuffer();
    for (var i = 0; i < pages.count; i++) {
      final page = await _channel.invokeMethod<String>('readCredentialPage', {
        'slot': '${pages.bank}.$i',
      });
      if (page == null ||
          page.isEmpty ||
          (i + 1 < pages.count && page.length != _slotBytes)) {
        throw const FormatException('安全存储内容不完整，未修改原连接');
      }
      encoded.write(page);
    }
    return utf8.decode(base64Decode(encoded.toString()));
  }

  Future<void> _clean(int bank, int count) async {
    for (var i = 0; i < count; i++) {
      try {
        await _channel.invokeMethod<void>('deleteCredentialPage', {
          'slot': '$bank.$i',
        });
      } on PlatformException {
        // An old encrypted page must not roll back a committed manifest.
      }
    }
  }

  Future<void> storeDeviceCredential(String value) async {
    final old = _pages(await _root());
    final bytes = utf8.encode(value);
    var root = value;
    final bank = old?.bank == 0 ? 1 : 0;
    var written = 0;
    try {
      if (bytes.length > _slotBytes) {
        final encoded = base64Encode(bytes);
        for (var start = 0; start < encoded.length; start += _slotBytes) {
          final end = (start + _slotBytes).clamp(0, encoded.length);
          await _channel.invokeMethod<void>('storeCredentialPage', {
            'slot': '$bank.$written',
            'value': encoded.substring(start, end),
          });
          written++;
        }
        root = '$_prefix$bank:$written';
      }
      await _channel.invokeMethod<void>('storeDeviceCredential', {
        'value': root,
      });
    } catch (_) {
      await _clean(bank, written);
      rethrow;
    }
    if (old != null) await _clean(old.bank, old.count);
  }

  Future<void> deleteDeviceCredential() async {
    final old = _pages(await _root());
    await _channel.invokeMethod<void>('deleteDeviceCredential');
    if (old != null) await _clean(old.bank, old.count);
  }

  Future<void> openNotificationSettings() =>
      _channel.invokeMethod<void>('openNotificationSettings');
}
