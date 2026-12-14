import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import '../native/platform_bridge.dart';
import 'controller.dart';
import 'projection.dart';
import 'transport.dart';

class MachineProfile {
  const MachineProfile(this.id, this.endpoint, this.token, {this.alias = ''});
  final String id, endpoint, token, alias;
  String get name => alias.isEmpty ? Uri.parse(endpoint).authority : alias;
  Json encode() => {
    'machine_id': id,
    'endpoint': endpoint,
    'token': token,
    'alias': alias,
  };
}

/// The original secure slot is replaced atomically only after authentication.
class MachineBook {
  MachineBook([List<MachineProfile> entries = const [], this.preferred = ''])
    : entries = List.unmodifiable(entries);
  final List<MachineProfile> entries;
  late final _ids = {for (final e in entries) e.id: e};
  late final _endpoints = {for (final e in entries) e.endpoint: e};
  final String preferred;
  MachineProfile? get primary =>
      (preferred.isEmpty ? null : byId(preferred)) ?? entries.firstOrNull;
  MachineProfile? byId(String id) => _ids[id];
  MachineProfile? byEndpoint(String endpoint) => _endpoints[endpoint];

  factory MachineBook.decode(String? raw) {
    if (raw == null) return MachineBook();
    final value = jsonDecode(raw) as Json;
    final legacy =
        !value.containsKey('machines') && value['endpoint'] is String;
    if (!legacy && value['version'] != 2)
      throw const FormatException('连接数据版本不支持');
    final entries = <MachineProfile>[];
    final ids = <String>{}, endpoints = <String>{};
    for (final m
        in legacy ? [value] : (value['machines'] as List).cast<Json>()) {
      final id = field(m, 'machine_id'), endpoint = field(m, 'endpoint');
      if (endpoint.isEmpty ||
          field(m, 'token').isEmpty ||
          !endpoints.add(endpoint) ||
          !ids.add(id)) {
        throw const FormatException('保存的电脑信息不完整或重复');
      }
      entries.add(
        MachineProfile(
          id,
          endpoint,
          field(m, 'token'),
          alias: field(m, 'alias'),
        ),
      );
    }
    final preferred = field(value, 'preferred');
    return MachineBook(
      entries,
      entries.any((p) => p.id == preferred) ? preferred : '',
    );
  }

  MachineBook withProfile(MachineProfile profile) {
    final list = entries.toList();
    final index = list.indexWhere(
      (e) =>
          e.id == profile.id ||
          (e.id.isEmpty && e.endpoint == profile.endpoint),
    );
    if (list.any(
      (e) =>
          e.endpoint == profile.endpoint &&
          e.id.isNotEmpty &&
          e.id != profile.id,
    )) {
      throw StateError('地址对应的电脑身份已变化，请先移除旧连接');
    }
    if (index < 0) {
      list.add(profile);
    } else {
      list[index] = profile;
    }
    return MachineBook(list, preferred);
  }

  MachineBook without(String endpoint) {
    final list = entries.where((e) => e.endpoint != endpoint).toList();
    return MachineBook(
      list,
      list.any((e) => e.id == preferred) ? preferred : '',
    );
  }

  String encode() {
    if (entries.any(
      (p) => p.token.isEmpty || utf8.encode(p.token).length > 1024,
    )) {
      throw StateError('单台电脑的连接密钥长度无效');
    }
    final data = jsonEncode({
      'version': 2,
      'preferred': preferred,
      'machines': entries.map((e) => e.encode()).toList(),
    });
    return data;
  }

  Future<void> save() async {
    const bridge = RovePlatformBridge();
    if (entries.isEmpty) return bridge.deleteDeviceCredential();
    await bridge.storeDeviceCredential(encode());
  }
}

typedef MachineRow = ({RoveController owner, Json data});
typedef MachineDial = Future<RoveController> Function(MachineProfile);

Future<RoveController> connectMachine(MachineProfile profile) async {
  final transport = RoveTransport(profile.endpoint, profile.token);
  RoveController? controller;
  try {
    controller = RoveController(transport, await Projection.open());
    await controller.start(expectedMachine: profile.id);
    return controller;
  } catch (_) {
    controller?.dispose();
    if (controller == null) transport.close();
    rethrow;
  }
}

class MachineFleet extends ChangeNotifier {
  MachineFleet(this.book, {this.dial = connectMachine});
  MachineBook book;
  final MachineDial dial;
  final _controllers = <String, RoveController>{};
  final _opening = <String, Future<RoveController>>{};
  static const _dialParallelism = 4;
  final _waiting = <String>{};
  Completer<RoveController>? _first;
  final errors = <String, String>{};
  final _retries = <String, Timer>{};
  final _attempts = <String, int>{};
  bool _disposed = false, _paused = false;
  bool _writing = false;
  int get size =>
      book.entries.length +
      connected.where((c) => book.byId(idOf(c)) == null).length;
  void Function(RoveController)? onJoined;
  Iterable<RoveController> get connected => _controllers.values;
  RoveController? find(String id) => _controllers[id];
  String idOf(RoveController owner) => field(owner.identity, 'machine_id');
  String name(RoveController owner) =>
      book.byId(idOf(owner))?.name ?? owner.transport.base.authority;
  bool connecting(MachineProfile profile) =>
      _opening.containsKey(profile.endpoint);

  void attach(RoveController owner) {
    if (_disposed) throw StateError('连接已关闭');
    final id = idOf(owner);
    if (id.isEmpty) throw StateError('电脑未返回有效身份');
    final old = _controllers[id];
    if (old == owner) return;
    if (old != null) throw StateError('这台电脑已连接，请直接切换');
    _controllers[id] = owner;
    owner.addListener(_changed);
    if (_paused) unawaited(owner.pause());
    onJoined?.call(owner);
    _first?.complete(owner);
    _first = null;
    _changed();
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  Future<RoveController> ensure(MachineProfile profile) {
    if (_disposed ||
        book.byEndpoint(profile.endpoint)?.token != profile.token) {
      return Future.error(StateError('连接已移除'));
    }
    final existing = find(profile.id);
    if (existing != null) return Future.value(existing);
    final key = profile.endpoint;
    _waiting.remove(key);
    if (_opening.containsKey(key)) return _opening[key]!;
    _retries.remove(key)?.cancel();
    final future = _join(profile);
    _opening[key] = future;
    _changed();
    return future;
  }

  Future<RoveController> _join(MachineProfile profile) async {
    final key = profile.endpoint;
    RoveController? owner;
    try {
      owner = await Future<RoveController>.sync(() => dial(profile));
      if (_disposed || book.byEndpoint(key)?.token != profile.token) {
        throw StateError('连接已移除');
      }
      if (profile.id.isNotEmpty && idOf(owner) != profile.id) {
        throw StateError('电脑身份与原配对不符');
      }
      if (profile.id.isEmpty) {
        final updated = book.withProfile(
          MachineProfile(idOf(owner), key, profile.token, alias: profile.alias),
        );
        await replaceBook(updated);
      }
      if (_disposed) throw StateError('连接已关闭');
      errors.remove(key);
      _attempts.remove(key);
      attach(owner);
      return owner;
    } catch (error) {
      owner?.dispose();
      if (!_disposed && book.byEndpoint(key) != null) {
        errors[key] = error.toString();
        final attempt = _attempts[key] = (_attempts[key] ?? 0) + 1;
        if (!_paused &&
            attempt <= 5 &&
            error is! StateError &&
            !(error is ApiFailure && [401, 403].contains(error.status))) {
          _retries[key] = Timer(Duration(seconds: 1 << attempt), () {
            _retries.remove(key);
            if (!_disposed && !_paused && book.byEndpoint(key) != null) {
              _waiting.add(key);
              _pump();
            }
          });
        }
      }
      rethrow;
    } finally {
      _opening.remove(key);
      _changed();
      _pump();
    }
  }

  void _pump() {
    if (_disposed || _paused) return;
    while (_waiting.isNotEmpty && _opening.length < _dialParallelism) {
      final key = _waiting.first;
      _waiting.remove(key);
      final profile = book.byEndpoint(key);
      if (profile == null || find(profile.id) != null || connecting(profile))
        continue;
      // Explicit taps and deep links can dial directly without waiting for the sweep.
      unawaited(ensure(profile).then<void>((_) {}, onError: (Object _) {}));
    }
    if (_first != null && _opening.isEmpty && _waiting.isEmpty) {
      _first!.completeError(
        StateError(errors.values.firstOrNull ?? '暂时无法连接电脑'),
      );
      _first = null;
    }
  }

  void connectOthers() {
    for (final p in book.entries) {
      if (find(p.id) == null &&
          !connecting(p) &&
          !errors.containsKey(p.endpoint)) {
        _waiting.add(p.endpoint);
      }
    }
    _pump();
  }

  Future<RoveController> firstAvailable({MachineProfile? priority}) {
    if (_disposed || _paused || book.entries.isEmpty)
      return Future.error(StateError('没有可连接的电脑'));
    if (connected.isNotEmpty) return Future.value(connected.first);
    final result = _first ??= Completer<RoveController>();
    final primary = priority ?? book.primary;
    if (primary != null) _waiting.add(primary.endpoint);
    connectOthers();
    return result.future;
  }

  Future<void> replaceBook(MachineBook next) async {
    if (_disposed || _writing) throw StateError('电脑列表正在更新，请稍后重试');
    _writing = true;
    try {
      await next.save();
      book = next;
      _changed();
    } finally {
      _writing = false;
    }
  }

  Future<void> forget(MachineProfile profile) async {
    final owner = find(profile.id);
    if (!book.entries.contains(profile) ||
        owner?.sending == true ||
        connecting(profile))
      throw StateError('请等待当前操作结束');
    _retries.remove(profile.endpoint)?.cancel();
    await replaceBook(book.without(profile.endpoint));
    if (_disposed) return;
    _attempts.remove(profile.endpoint);
    _waiting.remove(profile.endpoint);
    errors.remove(profile.endpoint);
    _controllers.remove(profile.id)?.dispose();
    _changed();
  }

  void pause() {
    _paused = true;
    _waiting.clear();
    for (final timer in _retries.values) {
      timer.cancel();
    }
    for (final owner in connected) {
      unawaited(owner.pause());
    }
  }

  void resume() {
    _paused = false;
    _attempts.clear();
    errors.clear();
    for (final owner in connected) {
      unawaited(owner.resume());
    }
    connectOthers();
  }

  @override
  void dispose() {
    _disposed = true;
    _waiting.clear();
    _first?.completeError(StateError('连接已关闭'));
    _first = null;
    onJoined = null;
    for (final timer in _retries.values) {
      timer.cancel();
    }
    for (final owner in connected) {
      owner.dispose();
    }
    super.dispose();
  }
}
