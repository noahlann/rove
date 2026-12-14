import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'package:ffi/ffi.dart';

final class _Buffer extends Struct {
  external Pointer<Uint8> data;
  @UintPtr()
  external int len;
  @Int32()
  external int status;
}

typedef _ApplyNative = _Buffer Function(Uint32, Pointer<Uint8>, UintPtr);
typedef _ApplyDart = _Buffer Function(int, Pointer<Uint8>, int);

class Projection {
  Projection._(this._port, this._responses, this._isolate) {
    _subscription = _responses.listen((dynamic message) {
      final value = message as List<dynamic>,
          pending = _pending.remove(value[0]);
      if (value[1] is String) {
        pending?.completeError(StateError(value[1] as String));
      } else {
        pending?.complete(Map<String, dynamic>.from(value[1] as Map));
      }
    });
  }
  final SendPort _port;
  final ReceivePort _responses;
  final Isolate _isolate;
  final _pending = <int, Completer<Map<String, dynamic>>>{};
  late final StreamSubscription<dynamic> _subscription;
  int _serial = 0;
  bool _closed = false;
  static Future<Projection> open() async {
    final ready = ReceivePort(), events = ReceivePort();
    final isolate = await Isolate.spawn(_worker, [
      ready.sendPort,
      events.sendPort,
    ]);
    final dynamic result = await ready.first.timeout(
      const Duration(seconds: 10),
    );
    ready.close();
    if (result is! SendPort) {
      isolate.kill();
      events.close();
      throw StateError('Rust 客户端核心无法加载：$result');
    }
    return Projection._(result, events, isolate);
  }

  Future<Map<String, dynamic>> apply(Map<String, dynamic> frame) {
    if (_closed) throw StateError('客户端核心已关闭');
    if (_pending.length >= 32) throw StateError('客户端处理队列已满，请稍后重试。');
    final id = ++_serial, completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    _port.send([id, jsonEncode(frame)]);
    return completer.future;
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final done = ReceivePort();
    _port.send(['close', done.sendPort]);
    try {
      await done.first.timeout(const Duration(seconds: 2));
    } finally {
      done.close();
      _isolate.kill();
      await _subscription.cancel();
      _responses.close();
      for (final value in _pending.values) {
        value.completeError(StateError('连接已关闭'));
      }
      _pending.clear();
    }
  }

  static void _worker(List<SendPort> ports) {
    try {
      final path = const String.fromEnvironment('ROVE_NATIVE_LIBRARY');
      final library = DynamicLibrary.open(
        path.isNotEmpty
            ? path
            : Platform.isWindows
            ? 'rove_ffi.dll'
            : Platform.isMacOS
            ? 'librove_ffi.dylib'
            : 'librove_ffi.so',
      );
      final open = library.lookupFunction<Uint32 Function(), int Function()>(
        'rove_client_open',
      );
      final version = library.lookupFunction<Uint32 Function(), int Function()>(
        'rove_abi_version',
      );
      if (version() != 1) throw StateError('Rust ABI 版本不匹配');
      final close = library
          .lookupFunction<Void Function(Uint32), void Function(int)>(
            'rove_client_close',
          );
      final apply = library.lookupFunction<_ApplyNative, _ApplyDart>(
        'rove_client_apply',
      );
      final free = library
          .lookupFunction<
            Void Function(Pointer<Uint8>, UintPtr),
            void Function(Pointer<Uint8>, int)
          >('rove_free_buffer');
      final handle = open();
      if (handle == 0) throw StateError('客户端核心无法分配连接资源');
      final requests = ReceivePort();
      ports[0].send(requests.sendPort);
      requests.listen((dynamic message) {
        final values = message as List<dynamic>;
        if (values[0] == 'close') {
          close(handle);
          (values[1] as SendPort).send(true);
          requests.close();
          return;
        }
        final bytes = utf8.encode(values[1] as String),
            input = calloc<Uint8>(bytes.length);
        try {
          input.asTypedList(bytes.length).setAll(0, bytes);
          final output = apply(handle, input, bytes.length);
          try {
            final result =
                jsonDecode(utf8.decode(output.data.asTypedList(output.len)))
                    as Map<String, dynamic>;
            ports[1].send([
              values[0],
              output.status == 0 ? result : result['error'].toString(),
            ]);
          } finally {
            free(output.data, output.len);
          }
        } catch (error) {
          ports[1].send([values[0], error.toString()]);
        } finally {
          calloc.free(input);
        }
      });
    } catch (error) {
      ports[0].send(error.toString());
    }
  }
}
