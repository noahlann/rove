import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';
import 'package:http/http.dart' as http;
import 'package:web_socket_channel/web_socket_channel.dart';

class ApiFailure implements Exception {
  const ApiFailure(
    this.message, {
    this.status = 0,
    this.code = '',
    this.uncertain = false,
  });
  final String message, code;
  final int status;
  final bool uncertain;
  @override
  String toString() => message;
}

String commandId() {
  final random = Random.secure();
  return List.generate(
    16,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

class RoveTransport {
  RoveTransport(String endpoint, this.token) : base = _endpoint(endpoint);
  final Uri base;
  final String token;
  final http.Client _http = http.Client();
  bool _closed = false;
  int _inflight = 0;
  static Uri _endpoint(String value) {
    final uri = Uri.parse(value.trim());
    if (!['https', 'http'].contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        uri.path.isNotEmpty && uri.path != '/')
      throw const FormatException('请输入完整服务地址，例如 https://HOST:PORT');
    return uri.replace(path: '/');
  }

  Uri uri(String path) {
    if (!path.startsWith('/v1/') && path != '/health')
      throw StateError('Invalid service path');
    return base.resolve(path);
  }

  Map<String, String> get headers => {'Authorization': 'Bearer $token'};
  Future<Map<String, dynamic>> request(
    String path, {
    Map<String, dynamic>? body,
    String method = 'GET',
    Uint8List? bytes,
  }) async {
    final data = await raw(
      path,
      body: body,
      method: method,
      bytes: bytes,
      limit: 2 * 1024 * 1024,
    );
    final value = jsonDecode(utf8.decode(data));
    if (value is! Map<String, dynamic>) throw const ApiFailure('服务返回了无效数据');
    if (value['status'] == 'rejected' || value['status'] == 'uncertain')
      throw ApiFailure(
        value['message']?.toString() ?? '原生结果尚未确认',
        uncertain: value['status'] == 'uncertain',
        code: value['status'] as String,
      );
    return value;
  }

  Future<Uint8List> raw(
    String path, {
    Map<String, dynamic>? body,
    String method = 'GET',
    Uint8List? bytes,
    int limit = 10 * 1024 * 1024,
  }) async {
    if (_closed) throw const ApiFailure('连接已关闭');
    if (_inflight >= 8) throw const ApiFailure('最多同时处理8个请求，请稍后重试');
    _inflight++;
    try {
      final request = http.Request(
        bytes != null
            ? method
            : body != null
            ? 'POST'
            : method,
        uri(path),
      );
      request.followRedirects = false;
      if (path != '/v1/pairing/exchange') request.headers.addAll(headers);
      if (body != null) {
        final encoded = utf8.encode(jsonEncode(body));
        if (encoded.length > 16384) throw const ApiFailure('操作内容超过16 KiB');
        request.headers['Content-Type'] = 'application/json';
        request.bodyBytes = encoded;
      }
      if (bytes != null) {
        request.headers['Content-Type'] = 'application/octet-stream';
        request.bodyBytes = bytes;
      }
      final response = await _http
          .send(request)
          .timeout(const Duration(seconds: 30));
      final builder = BytesBuilder(copy: false);
      if ((response.contentLength ?? 0) > limit)
        throw const ApiFailure('服务响应超过当前读取限制');
      await for (final chunk in response.stream.timeout(
        const Duration(seconds: 15),
      )) {
        if (builder.length + chunk.length > limit)
          throw const ApiFailure('服务响应超过当前读取限制');
        builder.add(chunk);
      }
      final result = builder.takeBytes();
      if (response.statusCode < 200 || response.statusCode >= 300) {
        Map<String, dynamic> error = {};
        try {
          error = jsonDecode(utf8.decode(result)) as Map<String, dynamic>;
        } catch (_) {}
        throw ApiFailure(
          error['message']?.toString() ?? 'HTTP ${response.statusCode}',
          status: response.statusCode,
          code: error['code']?.toString() ?? 'http_error',
        );
      }
      return result;
    } on TimeoutException {
      throw ApiFailure(
        '网络超时；请使用原操作核对结果',
        uncertain: body?['command_id'] != null,
      );
    } finally {
      _inflight--;
    }
  }

  WebSocketChannel socket(String path) {
    final target = uri(path);
    return WebSocketChannel.connect(
      target.replace(scheme: target.scheme == 'https' ? 'wss' : 'ws'),
    );
  }

  void close() {
    _closed = true;
    _http.close();
  }
}
