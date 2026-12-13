import 'dart:convert';
import 'dart:js_interop';

@JS('roveCoreOpen')
external JSPromise<JSNumber> _open();
@JS('roveCoreApply')
external JSString _apply(JSNumber handle, JSString input);
@JS('roveCoreClose')
external void _close(JSNumber handle);

class Projection {
  Projection._(this._handle);
  final int _handle;
  static Future<Projection> open() async =>
      Projection._((await _open().toDart).toDartInt);
  Future<Map<String, dynamic>> apply(Map<String, dynamic> frame) async {
    final value =
        jsonDecode(_apply(_handle.toJS, jsonEncode(frame).toJS).toDart)
            as Map<String, dynamic>;
    if (value.containsKey('error')) throw StateError(value['error'] as String);
    return value;
  }

  Future<void> close() async => _close(_handle.toJS);
}
