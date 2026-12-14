import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'package:web/web.dart' as web;

const _key = 'rove.browserAlerts';
bool get supported =>
    web.window.isSecureContext && web.window.has('Notification');
bool get enabled {
  try {
    return supported &&
        web.Notification.permission == 'granted' &&
        web.window.localStorage.getItem(_key) == '1';
  } catch (_) {
    return false;
  }
}

Future<bool> setEnabled(bool enable) async {
  if (!supported) return false;
  final allowed =
      enable &&
      (await web.Notification.requestPermission().toDart).toDart == 'granted';
  web.window.localStorage.setItem(_key, allowed ? '1' : '0');
  return allowed;
}

void notify(
  String route,
  String text, {
  required bool sound,
  required void Function() onTap,
}) {
  if (!web.document.hidden || !enabled) return;
  final notification = web.Notification(
    'Rove',
    web.NotificationOptions(body: text, tag: 'rove:$route', silent: !sound),
  );
  notification.onclick = ((web.Event event) {
    web.window.focus();
    notification.close();
    onTap();
  }).toJS;
}
