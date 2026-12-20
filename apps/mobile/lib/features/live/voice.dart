import 'dart:async';
import 'dart:convert';
import 'dart:typed_data' show Endian;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../core/controller.dart';
import '../../core/transport.dart';

const _channel = MethodChannel('com.lan.rove/voice');

class VoiceReply {
  String? _id;
  bool get active => _id != null;
  Future<void> speak(String words, void Function(String?) done) async {
    stop();
    final id = _id = commandId();
    _channel.setMethodCallHandler((call) async {
      final args = call.arguments as Map;
      if (call.method != 'spoken' || args['id'] != id || _id != id) return;
      stop();
      done(args['text'] as String?);
    });
    try {
      await _channel.invokeMethod<void>('speak', {
        'id': id,
        'text': String.fromCharCodes(words.runes.take(400)),
      });
    } catch (e) {
      if (_id == id) {
        stop();
        done('朗读失败：$e');
      }
    }
  }

  void stop() {
    final id = _id;
    if (id == null) return;
    _id = null;
    _channel.setMethodCallHandler(null);
    unawaited(
      _channel.invokeMethod<void>('cancel', {'id': id}).catchError((_) {}),
    );
  }
}

Uint8List voiceWav(Uint8List samples) {
  if (samples.isEmpty || samples.length.isOdd || samples.length > 1920000) {
    throw const FormatException('录音无效或超过 60 秒');
  }
  final out = Uint8List(samples.length + 44);
  final header = ByteData.sublistView(out);
  out.setAll(0, ascii.encode('RIFF'));
  header.setUint32(4, samples.length + 36, Endian.little);
  out.setAll(8, ascii.encode('WAVEfmt '));
  out.setAll(16, [
    16,
    0,
    0,
    0,
    1,
    0,
    1,
    0,
    128,
    62,
    0,
    0,
    0,
    125,
    0,
    0,
    2,
    0,
    16,
    0,
  ]);
  out.setAll(36, ascii.encode('data'));
  header.setUint32(40, samples.length, Endian.little);
  out.setAll(44, samples);
  return out;
}

TextEditingValue insertSpeech(TextEditingValue value, String text, int limit) {
  if (value.composing.isValid && !value.composing.isCollapsed) {
    throw StateError('请先确认输入法候选词');
  }
  final selection = value.selection;
  final start = selection.isValid ? selection.start : value.text.length;
  final end = selection.isValid ? selection.end : start;
  final result = value.text.replaceRange(start, end, text);
  if (utf8.encode(result).length > limit) throw StateError('草稿长度超过上限');
  return TextEditingValue(
    text: result,
    selection: TextSelection.collapsed(offset: start + text.length),
  );
}

typedef VoiceChoice = ({
  String text,
  Uint8List? audio,
  bool talk,
  bool submit,
  bool keyboard,
});

Future<VoiceChoice?> voiceInput(
  BuildContext context,
  RoveController c, {
  bool? talk,
  bool canSubmit = false,
  required bool Function() valid,
}) => showModalBottomSheet<VoiceChoice>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  builder: (_) =>
      _VoiceSheet(client: c, talk: talk, valid: valid, canSubmit: canSubmit),
);

class _VoiceSheet extends StatefulWidget {
  const _VoiceSheet({
    required this.client,
    required this.talk,
    required this.canSubmit,
    required this.valid,
  });
  final RoveController client;
  final bool? talk;
  final bool canSubmit;
  final bool Function() valid;
  @override
  State<_VoiceSheet> createState() => _VoiceSheetState();
}

// Only merge matching utterances; code, paths and numbers are never rewritten.
String? mergeTerms(String local, String remote) {
  if (local.isEmpty ||
      remote.isEmpty ||
      local == remote ||
      RegExp(r'[/\\~:.@\x60]').hasMatch(local + remote))
    return null;
  const words = [
    'Codex',
    'Claude',
    'Grok',
    'Gemini',
    'GitHub',
    'Flutter',
    'Rust',
    'Rove',
    'WSL',
    'API',
    'CLI',
    'HarmonyOS',
    'Android',
  ];
  final terms = RegExp(
    r'(?<![A-Za-z0-9_-])(?:' +
        words.map((v) => v.split('').join(' *')).join('|') +
        r')(?![A-Za-z0-9_-])',
    caseSensitive: false,
  );
  String normalized(String v) => v.replaceAll(' ', '').toLowerCase();
  String fix(String v) => v.replaceAllMapped(
    terms,
    (m) => words.firstWhere((word) => normalized(word) == normalized(m[0]!)),
  );
  final a = fix(local), b = fix(remote);
  if (a.replaceAll(' ', '') != b.replaceAll(' ', '') ||
      a == local ||
      a == remote)
    return null;
  return a;
}

enum _Stage { preparing, recording, finishing, review, enhancing }

enum _Source { local, remote, merged }

class _VoiceSheetState extends State<_VoiceSheet> with WidgetsBindingObserver {
  var stage = _Stage.preparing;
  String id = commandId(), partial = '', local = '', remote = '', platform = '';
  String? error;
  Uint8List? audio;
  bool asr = false, native = false, raw = false;
  String? merged;
  _Source source = _Source.local;
  late bool talk = widget.talk ?? false;
  Timer? timer;
  int seconds = 0;
  RoveController get c => widget.client;
  bool get secure =>
      c.transport.base.scheme == 'https' ||
      ['localhost', '127.0.0.1', '::1'].contains(c.transport.base.host);
  bool get live =>
      mounted && widget.valid() && ModalRoute.of(context)?.isCurrent == true;
  bool get review => stage == _Stage.review;
  String get text => switch (source) {
    _Source.remote => remote,
    _Source.local => local,
    _Source.merged => merged ?? local,
  };

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    c.addListener(_guard);
    _channel.setMethodCallHandler(_event);
    unawaited(_discover());
    unawaited(_start());
  }

  void _guard() {
    if (mounted && !widget.valid()) _abort('会话已变化，语音操作已取消');
  }

  Future<void> _discover() async {
    if (!secure) return;
    try {
      final info = await c.transport.request('/v1/voice');
      if (mounted)
        setState(() {
          asr = info['transcription'] == true;
          native =
              widget.talk != null &&
              info['codex_audio_opt_in'] == true &&
              c.workbench['mode'] == 'shared_codex' &&
              !c.running;
        });
    } on ApiFailure catch (e) {
      if (mounted && e.status != 404) setState(() => error = '无法查询电脑语音能力：$e');
    } catch (e) {
      if (mounted) setState(() => error = '电脑增强暂不可用：$e');
    }
  }

  Future<void> _event(MethodCall call) async {
    final data = call.arguments as Map;
    if (!mounted || data['id'] != id) return;
    final value = data['text'] as String? ?? '';
    if (call.method == 'partial') setState(() => partial = value);
    if (call.method == 'warning') setState(() => error = value);
    if (call.method == 'end' && stage == _Stage.recording) await _finish();
  }

  Future<void> _cancel(String token) async {
    try {
      await _channel.invokeMethod<void>('cancel', {'id': token});
    } catch (_) {}
  }

  void _abort(String message) {
    timer?.cancel();
    unawaited(_cancel(id));
    id = commandId();
    setState(() {
      audio = null;
      merged = null;
      local = remote = partial = '';
      error = message;
      stage = _Stage.review;
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _abort('录音已取消');
    }
  }

  Future<void> _start({bool pcm = false}) async {
    final token = id = commandId();
    setState(() {
      stage = _Stage.preparing;
      seconds = 0;
      error = null;
      raw = pcm;
      source = _Source.local;
      merged = null;
      partial = local = remote = '';
      audio = null;
    });
    try {
      platform =
          await _channel.invokeMethod<String>('capabilities', {'id': token}) ??
          '';
      if (!mounted || token != id) return;
      await _channel
          .invokeMethod<void>('start', {'id': token, 'raw': pcm})
          .timeout(const Duration(seconds: 30));
      if (!mounted || id != token) return;
      setState(() => stage = _Stage.recording);
      timer = Timer.periodic(const Duration(seconds: 1), (tick) {
        if (!mounted || token != id) return;
        setState(() => seconds = tick.tick);
        if (seconds >= 60) unawaited(_finish());
      });
    } catch (e) {
      if (mounted && id == token)
        _abort(e is MissingPluginException ? '当前系统未接入麦克风，可使用输入法听写' : '无法录音：$e');
    }
  }

  Future<void> _finish() async {
    if (stage != _Stage.recording) return;
    final token = id;
    timer?.cancel();
    setState(() => stage = _Stage.finishing);
    try {
      final result = await _channel
          .invokeMapMethod<String, dynamic>('finish', {'id': token})
          .timeout(const Duration(seconds: 5));
      if (!mounted || token != id) return;
      local = (result?['text'] as String? ?? partial).trim();
      final bytes = result?['pcm'] as Uint8List?;
      if (bytes != null && bytes.isNotEmpty) audio = voiceWav(bytes);
      if (local.isEmpty && !raw) error ??= '未识别到语音';
    } catch (e) {
      if (!mounted || id != token) return;
      unawaited(_cancel(token));
      local = partial;
      error = '识别中断：$e';
    }
    setState(() => stage = _Stage.review);
  }

  Future<void> _enhance() async {
    if (!live || !review || !asr || audio == null) return;
    final token = id;
    setState(() {
      stage = _Stage.enhancing;
      error = null;
    });
    try {
      final reply = await c.transport.request(
        '/v1/voice/transcribe',
        method: 'POST',
        bytes: audio,
      );
      if (!live || id != token) return;
      remote = field(reply, 'text').trim();
      if (remote.isEmpty) throw StateError('转写结果为空');
      merged = mergeTerms(local, remote);
      source = merged != null
          ? _Source.merged
          : local.isEmpty
          ? _Source.remote
          : _Source.local;
    } catch (e) {
      if (!mounted || token != id) return;
      error = '增强失败：$e';
    } finally {
      if (mounted && token == id) setState(() => stage = _Stage.review);
    }
  }

  bool _accepted = false;
  void _accept({
    bool original = false,
    bool keyboard = false,
    bool submit = false,
  }) {
    if (!live) return;
    _accepted = true;
    _channel.setMethodCallHandler(null);
    Navigator.pop(context, (
      text: original || keyboard ? '' : text,
      audio: original ? audio : null,
      talk: talk,
      submit: submit,
      keyboard: keyboard,
    ));
  }

  @override
  void dispose() {
    timer?.cancel();
    c.removeListener(_guard);
    WidgetsBinding.instance.removeObserver(this);
    if (!_accepted) _channel.setMethodCallHandler(null);
    unawaited(_cancel(id));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final recording = stage == _Stage.recording;
    final caption = switch (stage) {
      _Stage.preparing => '正在准备麦克风…',
      _Stage.recording =>
        '$seconds / 60 秒 · ' +
            (raw
                ? '仅录音'
                : platform == 'harmony'
                ? '本机离线识别'
                : '系统识别'),
      _Stage.finishing => '正在识别…',
      _Stage.enhancing => '电脑转写中…',
      _Stage.review =>
        source == _Source.merged
            ? '术语校对'
            : source == _Source.remote
            ? '电脑转写'
            : audio != null && local.isEmpty
            ? '录音已就绪'
            : '系统听写',
    };
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 18),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(caption, style: theme.textTheme.titleMedium),
                ),
                IconButton(
                  tooltip: '使用输入法',
                  onPressed: widget.valid()
                      ? () => _accept(keyboard: true)
                      : null,
                  icon: const Icon(Icons.keyboard_outlined),
                ),
                IconButton(
                  tooltip: '取消语音',
                  onPressed: () => Navigator.pop(context),
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
            if (widget.talk != null)
              SegmentedButton<bool>(
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(
                    value: false,
                    label: Text('听写'),
                    icon: Icon(Icons.edit_note),
                  ),
                  ButtonSegment(
                    value: true,
                    label: Text('对话朗读'),
                    icon: Icon(Icons.record_voice_over_outlined),
                  ),
                ],
                selected: {talk},
                onSelectionChanged: (s) => setState(() => talk = s.first),
              ),
            if (widget.talk != null)
              Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Text(
                  !talk
                      ? '听写只插入文字，由你编辑后发送。'
                      : widget.canSubmit
                      ? '确认发送后，留在本页听取本轮答复，最多朗读 400 字。'
                      : '先合并到草稿，确认发送后朗读本轮答复，最多 400 字。',
                  style: theme.textTheme.bodySmall,
                ),
              ),
            const SizedBox(height: 12),
            if (recording) LinearProgressIndicator(value: seconds / 60),
            if (!review && !recording) const LinearProgressIndicator(),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 16),
              child: SelectableText(
                review || stage == _Stage.enhancing ? text : partial,
                minLines: 2,
                maxLines: 6,
                style: theme.textTheme.bodyLarge,
              ),
            ),
            if (error != null)
              Text(error!, style: TextStyle(color: theme.colorScheme.error)),
            if (review &&
                remote.isNotEmpty &&
                local.isNotEmpty &&
                remote != local)
              Wrap(
                spacing: 8,
                children: [
                  ChoiceChip(
                    label: const Text('本机'),
                    selected: source == _Source.local,
                    onSelected: (_) => setState(() => source = _Source.local),
                  ),
                  ChoiceChip(
                    label: const Text('电脑'),
                    selected: source == _Source.remote,
                    onSelected: (_) => setState(() => source = _Source.remote),
                  ),
                  if (merged != null)
                    ChoiceChip(
                      label: const Text('术语校对'),
                      selected: source == _Source.merged,
                      onSelected: (_) =>
                          setState(() => source = _Source.merged),
                    ),
                ],
              ),
            if (review && widget.valid())
              Wrap(
                alignment: WrapAlignment.center,
                spacing: 8,
                children: [
                  if (audio != null && asr && remote.isEmpty)
                    TextButton.icon(
                      onPressed: _enhance,
                      icon: const Icon(Icons.upload_outlined),
                      label: const Text('上传电脑增强'),
                    ),
                  if (audio != null && native)
                    TextButton.icon(
                      onPressed: () => _accept(original: true),
                      icon: const Icon(Icons.graphic_eq),
                      label: const Text('附加原音给 Codex · 实验'),
                    ),
                  if (platform == 'android' && (asr || native) && !raw)
                    TextButton(
                      onPressed: () => _start(pcm: true),
                      child: const Text('重录原音'),
                    ),
                ],
              ),
            const SizedBox(height: 12),
            if (recording)
              FilledButton.icon(
                onPressed: _finish,
                icon: const Icon(Icons.stop_rounded),
                label: const Text('结束录音'),
              ),
            if (review && widget.valid() && talk && widget.canSubmit)
              FilledButton.icon(
                onPressed: text.trim().isEmpty
                    ? null
                    : () => _accept(submit: true),
                icon: const Icon(Icons.record_voice_over_outlined),
                label: const Text('发送并朗读'),
              ),
            if (review && widget.valid())
              Row(
                children: [
                  IconButton(
                    tooltip: '重新录音',
                    onPressed: _start,
                    icon: const Icon(Icons.refresh),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: text.isEmpty ? null : () => _accept(),
                      icon: const Icon(Icons.check),
                      label: const Text('插入草稿'),
                    ),
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}
