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

  Future<void> storeDeviceCredential(String value) =>
      _channel.invokeMethod<void>('storeDeviceCredential', {'value': value});

  Future<String?> readDeviceCredential() =>
      _channel.invokeMethod<String>('readDeviceCredential');
  Future<void> deleteDeviceCredential() =>
      _channel.invokeMethod<void>('deleteDeviceCredential');
  Future<void> openNotificationSettings() =>
      _channel.invokeMethod<void>('openNotificationSettings');
}
