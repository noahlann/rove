import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';

import 'package:ffi/ffi.dart';

final class _RoveBuffer extends Struct {
  external Pointer<Uint8> data;
  @UintPtr()
  external int len;
  @Int32()
  external int status;
}

typedef _ProjectNative = _RoveBuffer Function(Pointer<Uint8>, UintPtr);
typedef _ProjectDart = _RoveBuffer Function(Pointer<Uint8>, int);
typedef _FreeNative = Void Function(Pointer<Uint8>, UintPtr);
typedef _FreeDart = void Function(Pointer<Uint8>, int);

/// Bootstrap ownership/serialization probe; not the production streaming API.
abstract final class RoveFfi {
  static Future<Map<String, Object?>> project(Map<String, Object?> batch, {String libraryPath = 'librove_ffi.so'}) =>
    Isolate.run(() => _project(batch, libraryPath));

  static Map<String, Object?> _project(Map<String, Object?> batch, String path) {
    final bytes = utf8.encode(jsonEncode(batch));
    if (bytes.isEmpty || bytes.length > 256 * 1024) throw ArgumentError('FFI batch exceeds 256 KiB');
    final library = DynamicLibrary.open(path);
    final version = library.lookupFunction<Uint32 Function(), int Function()>('rove_abi_version');
    if (version() != 1) throw StateError('Unsupported Rove ABI');
    final project = library.lookupFunction<_ProjectNative, _ProjectDart>('rove_project_json');
    final release = library.lookupFunction<_FreeNative, _FreeDart>('rove_free_buffer');
    final input = calloc<Uint8>(bytes.length);
    try {
      input.asTypedList(bytes.length).setAll(0, bytes);
      final output = project(input, bytes.length);
      try {
        if (output.data == nullptr || output.len <= 0 || output.len > 512 * 1024) throw StateError('Invalid native output');
        final decoded = jsonDecode(utf8.decode(output.data.asTypedList(output.len)));
        if (output.status != 0) throw StateError('Rove projection failed: $decoded');
        if (decoded is! Map<String, dynamic>) throw StateError('Invalid native projection');
        return Map<String, Object?>.from(decoded);
      } finally {
        release(output.data, output.len);
      }
    } finally {
      calloc.free(input);
    }
  }
}
