import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'voice.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../core/controller.dart';
import '../../core/transport.dart';
import '../../core/attachments.dart';
import '../../design/widgets.dart';
import 'rich_content.dart';
import 'home.dart';
import 'files_page.dart';
import 'choices.dart';
import 'reasoning.dart';
import 'session_usage.dart';
import 'slash_commands.dart';
import 'terminal_page.dart';
import 'request_sheet.dart';
import 'transcript.dart';
import 'transcript_scroll.dart';

class TaskPage extends StatefulWidget {
  const TaskPage({super.key, required this.controller, this.machineName});
  final String? machineName;
  final RoveController controller;
  @override
  State<TaskPage> createState() => _TaskPageState();
}

class Utf8DraftLimit extends TextInputFormatter {
  const Utf8DraftLimit(this.onOverflow);
  final VoidCallback onOverflow;
  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    if (newValue.text.length <= 8192 &&
        utf8.encode(newValue.text).length <= 8192)
      return newValue;
    onOverflow();
    return oldValue;
  }
}

class _TaskPageState extends State<TaskPage> with WidgetsBindingObserver {
  final _speaker = VoiceReply();
  bool _talk = false;
  int _generation = 0;
  String? _replyTurn, _lastNotice;
  ({Object? epoch, Object? history, Object? previous})? _awaiting;
  void _stopSpeech() {
    _generation++;
    _awaiting = null;
    _replyTurn = null;
    _speaker.stop();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _scheduleRead();
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _stopSpeech();
      if (mounted) setState(() => _talk = false);
    }
  }

  Future<void> _voice() async {
    final fence = (
      c.selected,
      c.task?['runtime_epoch'],
      c.task?['history_generation'],
    );
    final editor = _texts[_anchorPart] ?? _prompt;
    final snapshot = editor.value;
    if (snapshot.composing.isValid && !snapshot.composing.isCollapsed) {
      setState(() => _error = '请先确认输入法候选词');
      return;
    }
    bool valid() =>
        mounted &&
        c.live &&
        c.connected &&
        c.control &&
        !c.sending &&
        c.requests.isEmpty &&
        (c.selected, c.task?['runtime_epoch'], c.task?['history_generation']) ==
            fence;
    _stopSpeech();
    final choice = await voiceInput(
      context,
      c,
      talk: _talk,
      valid: valid,
      canSubmit: _parts.isEmpty && snapshot.text.isEmpty && !c.running,
    );
    if (choice == null || !valid() || editor.text != snapshot.text) return;
    setState(() {
      _talk = choice.talk;
      _error = null;
    });
    if (choice.keyboard) {
      _focus.requestFocus();
      return;
    }
    if (choice.audio != null) {
      if (c.running) {
        setState(() => _error = '原音仅支持新回合');
        return;
      }
      await _attach(
        chosen: [Attachment('语音.wav', choice.audio!, 'audio/wav')],
        voice: true,
      );
      return;
    }
    try {
      _insert(editor, snapshot, choice.text);
      if (choice.submit && !c.running && _parts.isEmpty) await _send();
    } catch (e) {
      setState(() => _error = e.toString());
    }
  }

  void _insert(
    TextEditingController editor,
    TextEditingValue snapshot,
    String text,
  ) {
    final others =
        _parts
            .where((p) => p['type'] == 'text' && p['draft_id'] != _anchorPart)
            .map((p) => field(p, 'text'))
            .join() +
        (editor == _prompt ? '' : _prompt.text);
    if (text.length > 8192) throw StateError('每条消息最多 8 KiB 文字，草稿未修改');
    editor.value = insertSpeech(
      snapshot,
      text,
      8192 - utf8.encode(others).length,
    );
    if (editor != _prompt) {
      _parts.firstWhere((p) => p['draft_id'] == _anchorPart)['text'] =
          editor.text;
      _edited();
    }
  }

  void _overflow() => setState(() => _error = '每条消息最多 8 KiB 文字，草稿未修改');

  Future<void> _paste() async {
    final session = c.selected, part = _anchorPart;
    final editor = _texts[part] ?? _prompt;
    final snapshot = editor.value;
    try {
      final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
      if (!mounted ||
          session != c.selected ||
          part != _anchorPart ||
          editor != (_texts[part] ?? _prompt) ||
          editor.value != snapshot ||
          !c.control)
        return;
      if (text == null || text.isEmpty) throw StateError('剪贴板没有可粘贴的文字');
      _insert(editor, snapshot, text);
      if (editor == _prompt) _focus.requestFocus();
      setState(() => _error = null);
    } catch (e) {
      if (mounted && session == c.selected) setState(() => _error = '粘贴失败：$e');
    }
  }

  void _watchReply() {
    if (!_talk) return;
    final pending = _awaiting;
    if (pending != null) {
      if (!c.connected ||
          !c.live ||
          pending.epoch != c.task?['runtime_epoch'] ||
          pending.history != c.task?['history_generation']) {
        _stopSpeech();
        return;
      }
      // HTTP acceptance and the WebSocket turn update can arrive in either order.
      final turn = c.task?['turn_id'] as String?;
      if (turn != null && turn != pending.previous) _replyTurn ??= turn;
    }
    if (_replyTurn == null) return;
    if (_replyTurn != c.task?['turn_id'] ||
        ['failed', 'interrupted'].contains(c.task?['status'])) {
      _stopSpeech();
      return;
    }
    if (_speaker.active) return;
    final notice = c.notifications
        .where(
          (n) =>
              n['task_id'] == c.selected &&
              n['runtime_epoch'] == c.task?['runtime_epoch'] &&
              n['kind'] == 'completed',
        )
        .firstOrNull;
    if (notice == null || notice['id'] == _lastNotice) return;
    _lastNotice = field(notice, 'id');
    unawaited(_readAnswer(_lastNotice!, _generation));
  }

  Future<void> _readAnswer(String id, int generation) async {
    bool current() =>
        mounted &&
        _talk &&
        generation == _generation &&
        _replyTurn != null &&
        c.live &&
        c.connected &&
        c.task?['turn_id'] == _replyTurn &&
        ModalRoute.of(context)?.isCurrent == true &&
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    try {
      final detail = await c.transport.request(
        '/v1/notifications/${Uri.encodeComponent(id)}',
      );
      if (!current() ||
          detail['task_id'] != c.selected ||
          detail['runtime_epoch'] != c.task?['runtime_epoch'] ||
          detail['history_generation'] != c.task?['history_generation'] ||
          detail['turn_id'] != _replyTurn)
        return;
      final text = field(detail, 'answer', field(detail, 'summary')).trim();
      if (text.isEmpty) {
        _stopSpeech();
        setState(() => _error = '本轮没有可朗读的最终答复');
        return;
      }
      unawaited(
        _speaker.speak(text, (error) {
          if (mounted && generation == _generation)
            setState(() {
              _replyTurn = null;
              _awaiting = null;
              if (error != null && error.isNotEmpty) _error = error;
            });
        }),
      );
      setState(() {});
    } catch (e) {
      if (current()) {
        _stopSpeech();
        setState(() => _error = '读取朗读内容失败：$e');
      }
    }
  }

  RoveController get c => widget.controller;
  final _scroll = TranscriptScroll(),
      _prompt = TextEditingController(),
      _focus = FocusNode();
  final _parts = <Json>[];
  final _texts = <String, TextEditingController>{};
  String? _error, _mode, _model, _effort;
  bool? _fast;
  bool _newOutput = false;
  String? _lastItem;
  bool _uploading = false, _cancelUpload = false;
  int _edit = 0;
  String? _draftTask;
  String? _anchorPart;
  void Function() _cancelInput = () {};
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    c.viewingLatest = _viewingLatest;
    c.addListener(_changed);
    c.outputRevision.addListener(_outputChanged);
    _scroll.addListener(_scrolled);
    _prompt.addListener(_edited);
    _cancelInput = watchAttachmentInput(
      active: () =>
          mounted &&
          ModalRoute.of(context)?.isCurrent == true &&
          c.live &&
          c.control &&
          c.connected &&
          !c.sending &&
          !_uploading,
      onFiles: (files) => _attach(chosen: files),
      onError: (error) {
        if (mounted) setState(() => _error = error.toString());
      },
    );
    _changed();
  }

  bool _viewingLatest() =>
      mounted &&
      _scroll.following &&
      _scroll.hasClients &&
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed &&
      ModalRoute.of(context)?.isCurrent == true;

  bool _reading = false;
  (String?, Object?, int)? _readThrough;
  void _scheduleRead() {
    if (_reading ||
        !c.connected ||
        !c.live ||
        c.notifications.isEmpty ||
        _error?.startsWith('标记已读失败') == true)
      return;
    _reading = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        if (!_viewingLatest() ||
            !c.live ||
            !c.connected ||
            c.task?['runtime_epoch'] == null)
          return;
        final pending = c.notifications
            .where(
              (n) =>
                  n['task_id'] == c.selected &&
                  n['read_at_ms'] == null &&
                  n['runtime_epoch'] == c.task?['runtime_epoch'] &&
                  (c.viewingResult(n) ||
                      n['kind'] == 'attention' &&
                          (n['status'] != 'open' ||
                              c.visibleRequests.isNotEmpty)),
            )
            .toList();
        final through = c.notifications.firstOrNull?['created_at_ms'] as int?;
        final results = pending.where((n) => n['status'] != 'open').toList();
        final more =
            c.unreadCount >
            c.notifications.where((n) => n['read_at_ms'] == null).length;
        if (through != null &&
            (results.length > 1 ||
                more &&
                    _readThrough !=
                        (c.selected, c.task?['runtime_epoch'], through))) {
          _readThrough = (c.selected, c.task?['runtime_epoch'], through);
          await c.markSessionResults(results, through);
        }
        for (final n in pending) {
          if (!_viewingLatest() ||
              !c.connected ||
              !c.live ||
              n['task_id'] != c.selected ||
              n['runtime_epoch'] != c.task?['runtime_epoch'])
            break;
          if (n['read_at_ms'] == null) await c.markRead(n);
        }
      } catch (e) {
        if (mounted) setState(() => _error = '标记已读失败：$e');
      } finally {
        _reading = false;
      }
    });
  }

  void _edited() {
    _edit++;
    _saveDraft();
  }

  void _saveDraft() {
    if (_draftTask != null)
      c.drafts[_draftTask!] = [
        ..._parts.map((part) => Json.from(part)),
        {'type': 'text', 'text': _prompt.text},
      ];
    while (c.drafts.length > 8) {
      c.drafts.remove(c.drafts.keys.first);
    }
  }

  void _outputChanged() {
    if (!_scroll.following && !_newOutput) setState(() => _newOutput = true);
  }

  void _changed() {
    if (!mounted) return;
    if (_draftTask != c.selected) {
      _stopSpeech();
      _error = _anchorPart = null;
      _talk = false;
      _newOutput = false;
      _scroll.following = true;
      for (final value in _texts.values) {
        value.dispose();
      }
      _texts.clear();
      _mode = _model = _effort = null;
      _fast = null;
      _draftTask = c.selected;
      final draft = c.drafts[_draftTask] ?? [];
      _parts
        ..clear()
        ..addAll(
          draft.take(draft.isEmpty ? 0 : draft.length - 1).map(Json.from),
        );
      _prompt.text = draft.isEmpty ? '' : field(draft.last, 'text');
    }
    final latest = c.itemIds.lastOrNull;
    if (!_scroll.following && latest != null && _lastItem != latest)
      _newOutput = true;
    _lastItem = latest;
    _watchReply();
    setState(() {});
  }

  void _scrolled() {
    if (!_scroll.hasClients) return;
    final near = _scroll.position.extentAfter <= 1;
    if (_scroll.following != near)
      setState(() {
        _scroll.following = near;
        if (near) {
          _newOutput = false;
          _scheduleRead();
        }
      });
  }

  void _toggleInline() {
    _scroll.reading();
    // A collapse can expose the bottom without sending a scroll event.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _scrolled();
    });
  }

  bool _metricsChanged(ScrollMetricsNotification event) {
    // A stationary finger can stop follow without producing a scroll event.
    if (event.depth == 0 &&
        _scroll.following &&
        _scroll.touching &&
        _scroll.position.extentAfter > 1) {
      setState(() {
        _scroll.following = false;
        _newOutput = true;
      });
    }
    return false;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stopSpeech();
    _saveDraft();
    _cancelInput();
    if (c.viewingLatest == _viewingLatest) c.viewingLatest = null;
    c.removeListener(_changed);
    c.outputRevision.removeListener(_outputChanged);
    _prompt.removeListener(_edited);
    _prompt.dispose();
    _focus.dispose();
    _scroll.dispose();
    for (final field in _texts.values) {
      field.dispose();
    }
    super.dispose();
  }

  Future<void> _send() async {
    if ([
      _prompt,
      ..._parts
          .map((part) => _texts[part['draft_id']])
          .whereType<TextEditingController>(),
    ].any(
      (editor) =>
          editor.value.composing.isValid && !editor.value.composing.isCollapsed,
    )) {
      setState(() => _error = '请先确认输入法候选词');
      return;
    }
    final text = _prompt.text.trim();
    if (text.startsWith('/') && c.live && c.connected && c.control) {
      final match = RegExp(
        r'^(/[a-zA-Z][a-zA-Z0-9_-]*)(?:\s+([\s\S]*))?$',
      ).firstMatch(text);
      final name = match?.group(1)?.toLowerCase();
      final argument = match?.group(2)?.trim();
      if (name != null && _commands.containsKey(name))
        return _shortcut(name, argument: argument);
      if (RegExp(r'^/[^\s]*').hasMatch(text)) {
        setState(() => _error = '未识别的快捷指令');
        return;
      }
    }
    if (_uploading ||
        c.sending ||
        !c.connected ||
        !c.control ||
        !c.live ||
        c.requests.isNotEmpty ||
        (c.running && !c.capability('steer')))
      return;
    final input = <Json>[
      ..._parts
          .where(
            (part) =>
                part['type'] != 'text' || field(part, 'text').trim().isNotEmpty,
          )
          .map(
            (part) => {
              'type': part['type'],
              if (part['type'] == 'text')
                'text': part['text']
              else
                'file_id': part['file_id'],
            },
          ),
      if (_prompt.text.trim().isNotEmpty)
        {'type': 'text', 'text': _prompt.text},
    ];
    if (input.isEmpty) return;
    if (input.length > 16 ||
        utf8
                .encode(
                  input
                      .where((part) => part['type'] == 'text')
                      .map((part) => field(part, 'text'))
                      .join(),
                )
                .length >
            8192) {
      setState(() => _error = '每条消息最多16段、8 KiB文字与4个附件');
      return;
    }
    final revision = _edit;
    final session = c.selected;
    final oldTurn = c.task?['turn_id'];
    final target = (
      epoch: c.task?['runtime_epoch'],
      history: c.task?['history_generation'],
      previous: c.task?['turn_id'],
    );
    final steering = c.running;
    _stopSpeech();
    final generation = _generation;
    _lastNotice = c.notifications.firstOrNull?['id'] as String?;
    try {
      final receipt = await c.command(
        'messages',
        data: {
          'input': input,
          if (c.running)
            'turn_id': c.task?['turn_id']
          else ...{
            if (_mode != null) 'collaboration_mode': _mode,
            if (_model != null) 'model': _model,
            if (_effort != null) 'effort': _effort,
            if (_fast != null) 'fast': _fast,
          },
        },
      );
      if (receipt['status'] != 'native_accepted') {
        if (mounted && session == c.selected) {
          setState(
            () => _error = field(
              receipt,
              'message',
              c.operationStatus ?? '发送结果待确认',
            ),
          );
        }
        return;
      }
      if (mounted &&
          _talk &&
          session == c.selected &&
          generation == _generation &&
          receipt['status'] == 'native_accepted') {
        _awaiting = target;
        if (steering) _replyTurn = oldTurn as String?;
        _watchReply();
      }
      if (mounted && session == c.selected && revision == _edit) {
        _parts.clear();
        _anchorPart = null;
        for (final text in _texts.values) {
          text.dispose();
        }
        _texts.clear();
        _prompt.clear();
        c.drafts.remove(_draftTask);
        setState(() => _error = null);
      }
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  bool _picking = false;
  Future<void> _attach({
    List<Attachment>? chosen,
    bool voice = false,
    bool photosOnly = false,
  }) async {
    if (_picking || _uploading || c.sending || !c.connected) return;
    final taskId = c.selected!;
    final identity = (c.task?['runtime_epoch'], c.task?['history_generation']);
    var restorePrompt = _focus.hasFocus;
    _picking = true;
    try {
      final limit = 4 - _parts.where((part) => part['type'] != 'text').length;
      if (limit <= 0) throw StateError('每条消息最多4个附件');
      final files =
          chosen ?? await pickAttachments(photosOnly: photosOnly, limit: limit);
      // Opening a system picker may have paused the authenticated stream.
      if (mounted && files.isNotEmpty && !c.connected) {
        final client = c;
        final ready = Completer<void>();
        void check() {
          if (!ready.isCompleted &&
              (client.connected || client.selected != taskId))
            ready.complete();
        }

        client.addListener(check);
        try {
          await ready.future.timeout(
            const Duration(seconds: 6),
            onTimeout: () {},
          );
        } finally {
          client.removeListener(check);
        }
      }
      if (!mounted ||
          files.isEmpty ||
          c.selected != taskId ||
          ModalRoute.of(context)?.isCurrent != true)
        return;
      if (identity !=
              (c.task?['runtime_epoch'], c.task?['history_generation']) ||
          !c.connected ||
          !c.live ||
          !c.control ||
          c.sending ||
          c.requests.isNotEmpty) {
        throw StateError('会话状态已变化，请稍后重新选择附件');
      }
      if (photosOnly && files.any((file) => !file.image)) {
        throw StateError('图片支持 PNG、JPEG、GIF 和 WebP，其他格式请用文件发送');
      }
      if (files.length > limit) throw StateError('每条消息最多4个附件');
      if (_parts.length + files.length + 1 > 15)
        throw StateError('每条消息最多16段，请先发送或移除部分附件');
      setState(() {
        _uploading = true;
        _cancelUpload = false;
        _error = null;
      });
      final anchor = _anchorPart == null
              ? -1
              : _parts.indexWhere((part) => part['draft_id'] == _anchorPart),
          editor = anchor < 0 ? _prompt : _texts[_anchorPart]!;
      final selection = editor.selection,
          at = selection.isValid ? selection.start : editor.text.length,
          end = selection.isValid ? selection.end : at;
      restorePrompt = anchor < 0;
      final before = editor.text.substring(0, at),
          after = editor.text.substring(end);
      var insertion = _parts.length;
      if (anchor < 0) {
        if (before.isNotEmpty)
          _parts.add({'type': 'text', 'text': before, 'draft_id': commandId()});
        insertion = _parts.length;
        _prompt.text = after;
      } else {
        _parts[anchor]['text'] = before;
        editor.text = before;
        insertion = anchor + 1;
        _parts.insert(insertion, {
          'type': 'text',
          'text': after,
          'draft_id': commandId(),
        });
      }
      for (final file in files) {
        if (file.bytes.length > 10485760) throw StateError('每个文件最多10 MiB');
        final upload = await c.transport.request(
          '/v1/tasks/${Uri.encodeComponent(taskId)}/uploads',
          body: {'name': file.name, 'size': file.bytes.length},
        );
        final id = field(upload, 'id');
        var offset = (upload['received'] as num).toInt();
        try {
          while (offset < file.bytes.length || file.bytes.isEmpty) {
            if (_cancelUpload ||
                !mounted ||
                taskId != c.selected ||
                identity !=
                    (c.task?['runtime_epoch'], c.task?['history_generation']))
              throw StateError('上传已取消');
            final end = (offset + 65536).clamp(0, file.bytes.length);
            final result = await c.transport.request(
              '/v1/files/$id/chunks?offset=$offset',
              method: 'PUT',
              bytes: Uint8List.sublistView(file.bytes, offset, end),
            );
            offset = (result['received'] as num).toInt();
            if (result['state'] == 'ready') break;
          }
          if (!mounted ||
              taskId != c.selected ||
              _cancelUpload ||
              identity !=
                  (c.task?['runtime_epoch'], c.task?['history_generation']))
            throw StateError('上传页面已关闭');
          setState(
            () => _parts.insert(insertion++, {
              'type': voice
                  ? 'audio'
                  : file.image
                  ? 'image'
                  : 'file',
              'file_id': id,
              'name': file.name,
            }),
          );
        } catch (e) {
          await c.transport
              .request('/v1/files/$id/cancel', body: {})
              .catchError((_) => <String, dynamic>{});
          rethrow;
        }
      }
      _edited();
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      _picking = false;
      if (mounted) {
        _edited();
        setState(() => _uploading = false);
        if (restorePrompt && ModalRoute.of(context)?.isCurrent == true) {
          // Reconnect text input after inserting editors before the composer.
          _focus.unfocus();
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && ModalRoute.of(context)?.isCurrent == true)
              _focus.requestFocus();
          });
        }
      }
    }
  }

  Future<void> _removePart(Json part) async {
    try {
      if (part['file_id'] != null)
        await c.transport.request(
          '/v1/files/${part['file_id']}/cancel',
          body: {},
        );
      setState(() => _parts.remove(part));
      _edited();
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  Future<void> _action(String operation, {Json data = const {}}) async {
    try {
      await c.command(operation, data: data);
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  Future<void> _manage(String operation, {String? initialText}) async {
    final task = c.task!;
    final scope = (
      c.selected,
      task['runtime_epoch'],
      task['history_generation'],
    );
    final text = TextEditingController(
      text: operation == 'rename' ? initialText ?? field(task, 'title') : '',
    );
    final yes = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          {
                'rename': '修改会话名称',
                'archive': '归档会话',
                'fork': '创建独立分支',
                'compact': '压缩上下文？',
                'unarchive': '取消归档',
                'delete': '删除会话',
                'review': '审查代码改动',
              }[operation] ??
              operation,
        ),
        content: operation == 'rename'
            ? TextField(controller: text, autofocus: true)
            : Text(
                operation == 'compact'
                    ? 'Codex 将总结较早的对话，为后续消息腾出上下文空间。不会删除聊天记录。'
                    : operation == 'fork'
                    ? '会新建具有独立原生 ID 的分支会话。'
                    : operation == 'delete'
                    ? '会永久删除此会话及其子会话，且无法恢复。'
                    : operation == 'review'
                    ? '会把当前未提交改动交给原生 Codex 做一次代码审查。'
                    : '操作目标：${task['title']}',
              ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('确认'),
          ),
        ],
      ),
    );
    final value = text.text;
    text.dispose();
    if (yes != true || !mounted) return;
    if (scope !=
            (
              c.selected,
              c.task?['runtime_epoch'],
              c.task?['history_generation'],
            ) ||
        c.running ||
        c.requests.isNotEmpty ||
        c.sending) {
      setState(() => _error = '会话状态已变化，请重新确认操作');
      return;
    }
    try {
      final receipt = await c.command(
        'manage/$operation',
        data: operation == 'rename' ? {'text': value} : {},
      );
      if (const {'archive', 'delete'}.contains(operation) && mounted) {
        Navigator.pop(context);
      } else if (operation == 'fork') {
        await c.select(field(receipt, 'task_id'));
      } else if (operation == 'unarchive') {
        await c.refresh();
      }
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  Future<void> _goal([String? initial]) async {
    final revision = _edit;
    final goal = Map<String, dynamic>.from(c.task?['goal'] as Map? ?? {}),
        objective = TextEditingController(
          text: initial ?? field(goal, 'objective'),
        ),
        budget = TextEditingController(text: field(goal, 'tokenBudget'));
    String? error;
    bool busy = false;
    await showDialog<void>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialog) {
          Future<void> update(
            String operation, {
            String? status,
            bool save = false,
          }) async {
            if (busy) return;
            setDialog(() => busy = true);
            try {
              await c.command(
                'manage/$operation',
                data: operation == 'goal-set'
                    ? {
                        'goal': {
                          'objective': save ? objective.text : null,
                          'status': status,
                          'token_budget': save && budget.text.isNotEmpty
                              ? int.parse(budget.text)
                              : null,
                        },
                      }
                    : {},
              );
              if (save && mounted && initial != null && _edit == revision) {
                _prompt.clear();
              }
              if (context.mounted) Navigator.pop(context);
            } catch (e) {
              if (context.mounted) setDialog(() => error = e.toString());
            } finally {
              if (context.mounted) setDialog(() => busy = false);
            }
          }

          return AlertDialog(
            title: const Text('Goal 目标'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (goal.isNotEmpty)
                    Text(
                      '${goal['status']} · ${goal['tokensUsed']} tokens · ${goal['timeUsedSeconds']}s',
                    ),
                  TextField(
                    controller: objective,
                    minLines: 2,
                    maxLines: 5,
                    decoration: const InputDecoration(labelText: '目标'),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: budget,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(
                      labelText: 'Token 预算（可选）',
                    ),
                  ),
                  const Text('启用目标可能开始持续执行；暂停目标不会代替停止当前回合。'),
                  if (error != null)
                    Text(
                      error!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: busy ? null : () => Navigator.pop(context),
                child: const Text('取消'),
              ),
              if (goal.isNotEmpty) ...[
                TextButton(
                  onPressed: busy ? null : () => update('goal-clear'),
                  child: const Text('清除'),
                ),
                TextButton(
                  onPressed: busy
                      ? null
                      : () => update('goal-set', status: 'paused'),
                  child: const Text('暂停'),
                ),
                TextButton(
                  onPressed: busy
                      ? null
                      : () => update('goal-set', status: 'complete'),
                  child: const Text('完成'),
                ),
              ],
              FilledButton(
                onPressed: busy
                    ? null
                    : () => update('goal-set', status: 'active', save: true),
                child: Text(busy ? '正在提交…' : '保存并启用'),
              ),
            ],
          );
        },
      ),
    );
    objective.dispose();
    budget.dispose();
  }

  Future<void> _timeline() async {
    String? cursor, failure;
    var turns = <Json>[];
    var busy = true;
    final id = c.selected!;
    await showDialog<void>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, update) {
          Future<void> load() async {
            try {
              final page = await c.transport.request(
                '/v1/tasks/${Uri.encodeComponent(id)}/turns${cursor == null ? '' : '?${Uri(queryParameters: {'cursor': cursor!}).query}'}',
              );
              if (context.mounted)
                update(() {
                  turns = objects(page['data']);
                  cursor = page['nextCursor']?.toString();
                  busy = false;
                });
            } catch (e) {
              if (context.mounted)
                update(() {
                  failure = e.toString();
                  busy = false;
                });
            }
          }

          if (busy && turns.isEmpty && failure == null) {
            failure = '';
            load();
          }
          return AlertDialog(
            title: const Text('原生回合时间线'),
            content: SizedBox(
              width: 520,
              height: 420,
              child: busy
                  ? const Center(child: CircularProgressIndicator())
                  : ListView(
                      children: [
                        if (failure != null && failure!.isNotEmpty)
                          Text(failure!),
                        for (final turn in turns)
                          ListTile(
                            title: SelectableText(field(turn, 'id')),
                            subtitle: Text(field(turn, 'status')),
                            trailing: TextButton(
                              onPressed:
                                  c.control &&
                                      c.connected &&
                                      !c.running &&
                                      c.requests.isEmpty
                                  ? () async {
                                      final yes = await showDialog<bool>(
                                        context: context,
                                        builder: (context) => AlertDialog(
                                          title: const Text('回退对话'),
                                          content: Text(
                                            '将移除 ${turn['id']} 及之后的对话。工作区文件保持当前状态，需另行检查。',
                                          ),
                                          actions: [
                                            TextButton(
                                              onPressed: () =>
                                                  Navigator.pop(context, false),
                                              child: const Text('取消'),
                                            ),
                                            FilledButton(
                                              onPressed: () =>
                                                  Navigator.pop(context, true),
                                              child: const Text('确认回退对话'),
                                            ),
                                          ],
                                        ),
                                      );
                                      if (yes != true || !context.mounted)
                                        return;
                                      update(() => busy = true);
                                      try {
                                        await c.command(
                                          'manage/revert',
                                          data: {'turn_id': turn['id']},
                                        );
                                        if (context.mounted)
                                          Navigator.pop(context);
                                      } catch (e) {
                                        if (context.mounted)
                                          update(() {
                                            busy = false;
                                            failure = e.toString();
                                          });
                                      }
                                    }
                                  : null,
                              child: const Text('回退到此前'),
                            ),
                          ),
                        if (cursor != null)
                          TextButton(
                            onPressed: () {
                              update(() => busy = true);
                              load();
                            },
                            child: const Text('更早回合'),
                          ),
                      ],
                    ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('关闭'),
              ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _settings(Json patch) async {
    if (patch.isEmpty) return;
    if (c.capability('thread_settings')) {
      try {
        await c.command('manage/settings', data: patch);
        if (mounted) setState(() => _error = null);
      } catch (e) {
        if (mounted) setState(() => _error = e.toString());
      }
    } else {
      setState(() {
        if (patch.containsKey('model')) {
          _model = patch['model'];
          _effort = null;
          _fast = null;
        }
        if (patch.containsKey('effort')) _effort = patch['effort'];
        if (patch.containsKey('fast')) _fast = patch['fast'];
        if (patch.containsKey('collaboration_mode'))
          _mode = patch['collaboration_mode'];
      });
    }
  }

  String _modelLabel(Json task) {
    final model = _model ?? field(task, 'model');
    final selected = catalogModel(objects(c.catalog['models']), model);
    final changed = model != field(task, 'model');
    final tier = changed ? (selected?['default_tier']) : task['service_tier'];
    final effort =
        _effort ??
        (changed ? null : task['effort']) ??
        selected?['default_effort'];
    return [
      if ((_mode ?? task['collaboration_mode']) == 'plan') '规划',
      model.isEmpty ? '默认模型' : model,
      if (effort != null) effort,
      if (_fast ?? fastEnabled(selected, tier)) 'Fast',
    ].join(' · ');
  }

  Future<void> _modelSettings(Json task) async {
    String? model, effort;
    bool? fast;
    final patch = await showModalBottomSheet<Json>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      constraints: const BoxConstraints(maxWidth: 540),
      builder: (sheet) => StatefulBuilder(
        builder: (ctx, update) => ListenableBuilder(
          listenable: c,
          builder: (ctx, _) {
            final current = c.task ?? task;
            final models = objects(c.catalog['models']);
            final actual = model ?? _model ?? field(current, 'model');
            final selected = catalogModel(models, actual);
            final changed = actual != field(current, 'model');
            final strength =
                effort ??
                (model == null ? _effort : null) ??
                (!changed ? current['effort'] as String? : null);
            final enabled =
                fast ??
                (model == null ? _fast : null) ??
                fastEnabled(
                  selected,
                  changed
                      ? (selected?['default_tier'])
                      : current['service_tier'],
                );
            return SafeArea(
              top: false,
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text('模型与推理', style: Theme.of(ctx).textTheme.titleLarge),
                    if (c.running)
                      const Padding(
                        padding: EdgeInsets.only(top: 6),
                        child: Text('执行中 · 更改从下一回合生效'),
                      ),
                    if (models.isNotEmpty)
                      ChoiceRow(
                        Icons.layers_outlined,
                        '模型',
                        actual.isEmpty ? '默认模型' : actual,
                        () async {
                          final value = await pickOption(ctx, '模型', [
                            for (final m in models)
                              option(
                                field(m, 'id'),
                                field(m, 'name', field(m, 'id')),
                              ),
                          ], selected: actual);
                          if (ctx.mounted && value != null && value != actual)
                            update(() {
                              model = value;
                              effort = null;
                              fast = null;
                            });
                        },
                      )
                    else ...[
                      if (actual.isNotEmpty)
                        ListTile(
                          title: const Text('模型'),
                          subtitle: Text(actual),
                        ),
                      Text(field(c.catalog, 'error', '暂无可选模型')),
                    ],
                    ReasoningControls(
                      model: selected,
                      effort: strength,
                      fast: enabled,
                      onEffort: (value) => update(() => effort = value),
                      onFast: (value) => update(() => fast = value),
                    ),
                    const SizedBox(height: 12),
                    FilledButton(
                      onPressed: !c.connected || c.sending
                          ? null
                          : () => Navigator.pop(sheet, <String, dynamic>{
                              if (model != null) 'model': model,
                              if (effort != null) 'effort': effort,
                              if (fast != null) 'fast': fast,
                            }),
                      child: const Text('完成'),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
    if (patch != null && mounted && task['id'] == c.task?['id'])
      await _settings(patch);
  }

  Future<void> _chooseMode(Json task) async {
    final value = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      useSafeArea: true,
      builder: (sheet) => ListenableBuilder(
        listenable: c,
        builder: (ctx, _) {
          final selected = _mode ?? c.task?['collaboration_mode'];
          return SafeArea(
            top: false,
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text('会话模式', style: Theme.of(ctx).textTheme.titleLarge),
                  if (c.running)
                    const Padding(
                      padding: EdgeInsets.only(top: 6),
                      child: Text('执行中 · 更改从下一回合生效'),
                    ),
                  const SizedBox(height: 16),
                  SegmentedButton<String>(
                    segments: const [
                      ButtonSegment(
                        value: 'default',
                        label: Text('执行'),
                        icon: Icon(Icons.bolt_rounded),
                      ),
                      ButtonSegment(
                        value: 'plan',
                        label: Text('Plan 规划'),
                        icon: Icon(Icons.alt_route_rounded),
                      ),
                    ],
                    selected: {
                      if (selected == 'plan' || selected == 'default')
                        selected as String,
                    },
                    emptySelectionAllowed: true,
                    showSelectedIcon: false,
                    onSelectionChanged: (values) =>
                        Navigator.pop(sheet, values.firstOrNull),
                  ),
                  if (c.capability('goals'))
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.flag_outlined),
                      title: const Text('Goal · 会话目标'),
                      subtitle: c.task?['goal']?['objective'] == null
                          ? null
                          : Text(
                              c.task!['goal']['objective'].toString(),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      onTap: () => Navigator.pop(sheet, 'goal'),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    );
    if (!mounted || task['id'] != c.task?['id'] || value == null) return;
    if (value == 'goal') return _goal();
    await _settings({'collaboration_mode': value});
  }

  Map<String, String> get _commands => {
    if (c.capability('compact')) '/compact': '压缩上下文',
    if (c.capability('goals')) '/goal': '会话目标',
    '/model': '模型与推理',
    '/usage': 'Token 用量',
    if (c.capability('plan_mode')) '/mode': '切换会话模式',
    if (c.capability('plan_mode')) ...{'/plan': '规划', '/default': '执行'},
    '/files': '文件与产物',
    if (c.capability('revert')) '/timeline': '时间线与回退',
    if (c.capability('rename')) '/rename': '修改名称',
    if (c.capability('fork')) '/fork': '创建分支',
    '/copy': '复制会话 ID',
    if (c.capability('archive')) '/archive': '归档会话',
    '/help': '全部指令',
    ...codexCommands,
  };

  Future<void> _commandMenu() async {
    final taskId = c.selected;
    final command = await slashPalette(context, direct: _commands);
    if (mounted && command != null && taskId == c.selected) {
      await _shortcut(command, keepDraft: true);
    }
  }

  Future<void> _shortcut(
    String name, {
    bool keepDraft = false,
    String? argument,
  }) async {
    final task = c.task;
    final nativeName = name.startsWith('/native:')
        ? name.substring('/native:'.length)
        : null;
    if (nativeName != null) {
      if (codexCommands.containsKey(nativeName))
        return _nativeSlash(nativeName, argument);
      return;
    }
    if (task == null ||
        !_commands.containsKey(name) ||
        _uploading ||
        c.sending ||
        (!c.live && !const {'/resume', '/unarchive'}.contains(name)) ||
        !c.control ||
        !c.connected)
      return;
    const management = {
      '/compact',
      '/rename',
      '/fork',
      '/archive',
      '/delete',
      '/review',
    };
    if (name == '/clean') name = '/stop';
    const local = {
      '/compact',
      '/goal',
      '/model',
      '/usage',
      '/mode',
      '/plan',
      '/default',
      '/files',
      '/timeline',
      '/rename',
      '/fork',
      '/archive',
      '/delete',
      '/review',
      '/stop',
      '/agents',
      '/subagents',
      '/resume',
      '/unarchive',
      '/voice',
      '/copy',
      '/help',
      '/status',
      '/fast',
      '/clear',
      '/new',
    };
    if (!local.contains(name)) return _nativeSlash(name, argument);
    if (const {'/clear', '/new'}.contains(name)) return _freshSession(argument);
    if (name == '/review') return _manage('review');
    if (name == '/stop') {
      final turn = field(task, 'turn_id');
      if (c.running && turn.isNotEmpty)
        return _action('interrupt', data: {'turn_id': turn});
      return _nativeSlash(name, argument);
    }
    if (name == '/voice') return _voice();
    if (const {'/agents', '/subagents'}.contains(name)) return _agents(task);
    if (name == '/resume') {
      if (field(task, 'status') == 'offline' && c.capability('cold_resume'))
        return _action('resume');
      return _nativeSlash(name, argument);
    }
    if (name == '/unarchive') return _manage('unarchive');
    if (name == '/status') {
      return showSessionUsage(
        context,
        c,
        model: _modelLabel(task),
        status: statusLabel(field(task, 'status')),
      );
    }
    if (name == '/fast') {
      final selected = catalogModel(
        objects(c.catalog['models']),
        _model ?? field(task, 'model'),
      );
      return _settings({'fast': !fastEnabled(selected, task['service_tier'])});
    }
    if (management.contains(name) && (c.running || c.requests.isNotEmpty)) {
      setState(() => _error = '请等本轮结束并处理待办后再使用 $name');
      return;
    }
    if (_error != null) setState(() => _error = null);
    if (!keepDraft) _prompt.clear();
    _focus.unfocus();
    if (management.contains(name)) {
      return _manage(
        name.substring(1),
        initialText: name == '/rename' ? argument : null,
      );
    }
    switch (name) {
      case '/usage':
        return showSessionUsage(context, c);
      case '/copy':
        return Clipboard.setData(ClipboardData(text: field(task, 'id')));
      case '/mode':
        return _chooseMode(task);
      case '/help':
        return _commandMenu();
      case '/model':
        if (argument != null && argument.isNotEmpty) {
          final model = catalogModel(objects(c.catalog['models']), argument);
          if (model == null) {
            if (mounted) setState(() => _error = '未找到模型：$argument');
            return;
          }
          return _settings({'model': argument});
        }
        return _modelSettings(task);
      case '/goal':
        return _goal(argument);
      case '/files':
        await Navigator.push(
          context,
          MaterialPageRoute<void>(builder: (_) => FilesPage(controller: c)),
        );
        return;
      case '/timeline':
        return _timeline();
      case '/plan':
      case '/default':
        return _settings({'collaboration_mode': name.substring(1)});
    }
  }

  Future<void> _freshSession([String? title]) async {
    final task = c.task;
    final workspace = (task?['workspace'] as Map?)?.cast<String, dynamic>();
    final path = field(workspace ?? const {}, 'path');
    if (path.isEmpty || c.sending || !c.control || !c.connected) return;
    try {
      final receipt = await c.command(
        'fresh',
        data: {'workspace_id': 'dir:$path'},
      );
      await c.refresh();
      if (mounted && field(receipt, 'task_id').isNotEmpty) {
        await c.select(field(receipt, 'task_id'));
        final name = title?.trim();
        if (name != null && name.isNotEmpty && c.task != null) {
          await c.command('manage/rename', data: {'text': name});
        }
      }
    } catch (e) {
      if (mounted) setState(() => _error = '新建会话失败：$e');
    }
  }

  Future<void> _nativeSlash(String name, [String? argument]) async {
    final task = c.task;
    final workspace = (task?['workspace'] as Map?)?.cast<String, dynamic>();
    if (task == null ||
        !c.capability('native_slash') ||
        !c.control ||
        c.running ||
        field(task, 'runtime_epoch').isEmpty ||
        field(task, 'history_generation').isEmpty ||
        field(workspace ?? const {}, 'path').isEmpty) {
      if (mounted) {
        setState(() => _error = '当前会话不能调用原生指令，请打开终端查看支持情况');
      }
      return;
    }
    try {
      final receipt = await c.command(
        'shared_tui',
        data: {
          'workspace_id': 'dir:${field(workspace!, 'path')}',
          'profile': 'codex',
          'name': 'Rove Codex',
          'native_action': 'shared_tui',
          'session_id': c.selected,
          'runtime_epoch': task['runtime_epoch'],
          'history_generation': task['history_generation'],
        },
      );
      if (!mounted || field(receipt, 'id').isEmpty) return;
      final command = [
        name,
        if (argument?.trim().isNotEmpty == true) argument!.trim(),
      ].join(' ');
      await Navigator.push(
        context,
        MaterialPageRoute<void>(
          builder: (_) => TerminalPage(
            controller: c,
            initialPane: field(receipt, 'id'),
            initialCommand: command,
          ),
        ),
      );
    } catch (e) {
      if (mounted) setState(() => _error = '打开原生指令失败：$e');
    }
  }

  Widget _shortcuts() => ValueListenableBuilder<TextEditingValue>(
    valueListenable: _prompt,
    builder: (ctx, value, _) {
      if (!value.text.startsWith('/') ||
          value.text.length > 24 ||
          (value.composing.isValid && !value.composing.isCollapsed))
        return const SizedBox.shrink();
      final matches = _commands.entries
          .where(
            (e) =>
                e.key.startsWith(value.text.toLowerCase()) ||
                e.value.contains(value.text.substring(1)),
          )
          .toList();
      if (matches.isEmpty) return const SizedBox.shrink();
      return ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight:
              (MediaQuery.sizeOf(ctx).height -
                      MediaQuery.viewInsetsOf(ctx).bottom)
                  .clamp(160, 444) /
              3,
        ),
        child: ListView(
          primary: false,
          padding: EdgeInsets.zero,
          shrinkWrap: true,
          children: [
            for (final e in matches)
              ListTile(
                dense: true,
                title: Text(e.key),
                trailing: Text(e.value),
                onTap: () => _shortcut(e.key),
              ),
          ],
        ),
      );
    },
  );

  Future<void> _switchSession(String id) async {
    if (id == c.selected || c.sending || _uploading) return;
    _saveDraft();
    _focus.unfocus();
    _scroll.following = true;
    _stopSpeech();
    try {
      await c.select(id);
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  Future<void> _agents(Json task) async {
    final parentId = (task['subagent'] as Map?)?['parent_id'];
    final parent = c.tasks.where((row) => row['id'] == parentId).firstOrNull;
    final target = await pickOption(context, 'Agent 层级', [
      if (parentId is String)
        option(
          parentId,
          '父会话',
          detail: parent == null ? parentId : sessionTitle(parent),
          icon: Icons.subdirectory_arrow_left_rounded,
        ),
      for (final child in c.tasks)
        if ((child['subagent'] as Map?)?['parent_id'] == task['id'])
          option(
            field(child, 'id'),
            '子 Agent · ${child['subagent']['name']}',
            detail:
                '${statusLabel(field(child, 'status'))} · ${sessionTitle(child)}',
            icon: Icons.subdirectory_arrow_right_rounded,
          ),
    ]);
    if (mounted && target != null && c.selected == task['id'])
      await _switchSession(target);
  }

  Future<void> _actions(Json task) async {
    final editable =
        c.control &&
        c.connected &&
        !c.sending &&
        !c.running &&
        c.requests.isEmpty;
    final options = [
      option('usage', 'Token 用量', icon: Icons.data_usage_rounded),
      if (c.capability('revert'))
        option('timeline', '时间线与回退', icon: Icons.history_rounded),
      if (c.capability('goals') && c.control && c.connected && c.live)
        option(
          'goal',
          '会话目标',
          detail: task['goal']?['objective'] as String?,
          icon: Icons.outlined_flag_rounded,
        ),
      if (editable) ...[
        if (c.capability('compact') && c.live)
          option('compact', '压缩上下文', icon: Icons.compress_rounded),
        if (c.capability('rename'))
          option('rename', '修改名称', icon: Icons.edit_outlined),
        if (c.capability('fork'))
          option('fork', '创建分支', icon: Icons.call_split_rounded),
        if (task['status'] == 'archived' || c.archiveView)
          option('unarchive', '取消归档', icon: Icons.unarchive_outlined)
        else if (c.capability('archive'))
          option('archive', '归档', icon: Icons.archive_outlined),
      ],
      option('copy', '复制会话 ID', icon: Icons.copy_rounded),
    ];
    final value = await pickOption(
      context,
      '会话操作',
      options,
      note: c.running ? '本轮结束后可修改名称、创建分支或归档' : null,
    );
    if (!mounted || value == null || c.task?['id'] != task['id']) return;
    if (value == 'copy') {
      await Clipboard.setData(ClipboardData(text: field(task, 'id')));
      return;
    }
    if (value == 'usage') return showSessionUsage(context, c);
    if (value == 'timeline') return _timeline();
    if (value == 'goal') return _goal();
    if (!c.running &&
        c.control &&
        c.connected &&
        !c.sending &&
        c.requests.isEmpty)
      return _manage(value);
  }

  Widget _modeControl(Json task) {
    final plan = (_mode ?? task['collaboration_mode']) == 'plan';
    return IconButton(
      tooltip: '会话模式',
      onPressed: () => _chooseMode(task),
      icon: Icon(
        plan ? Icons.alt_route_rounded : Icons.bolt_rounded,
        color: plan ? Theme.of(context).colorScheme.primary : null,
      ),
    );
  }

  Duration get _motion => MediaQuery.disableAnimationsOf(context)
      ? Duration.zero
      : const Duration(milliseconds: 180);

  Widget _editor(bool canSend) => CallbackShortcuts(
    bindings: {
      for (final key in const [
        SingleActivator(LogicalKeyboardKey.enter, control: true),
        SingleActivator(LogicalKeyboardKey.enter, meta: true),
      ])
        key: () {
          if (canSend && !_prompt.value.composing.isValid) _send();
        },
    },
    child: TextField(
      key: const ValueKey('chat-editor'),
      controller: _prompt,
      focusNode: _focus,
      enabled: c.control,
      inputFormatters: [Utf8DraftLimit(_overflow)],
      enableInteractiveSelection: true,
      onTap: () => _anchorPart = null,
      keyboardType: TextInputType.multiline,
      textInputAction: TextInputAction.newline,
      minLines: 1,
      maxLines: 6,
      style: Theme.of(context).textTheme.bodyLarge?.copyWith(
        fontSize: 16,
        height: 1.45,
        letterSpacing: 0,
      ),
      decoration: InputDecoration(
        isDense: true,
        hintMaxLines: 1,
        hintText: !c.control
            ? '仅查看'
            : c.running
            ? '补充…'
            : '发消息…',
        border: InputBorder.none,
        enabledBorder: InputBorder.none,
        focusedBorder: InputBorder.none,
        fillColor: Colors.transparent,
        contentPadding: const EdgeInsets.fromLTRB(12, 12, 12, 6),
      ),
    ),
  );

  Future<void> _moreInput(bool canSend, Json task, bool showMode) async {
    final choice = await pickOption(context, '添加与工具', [
      if (canSend) option('image', '选择图片', icon: Icons.photo_library_outlined),
      if (canSend) option('file', '选择文件', icon: Icons.attach_file_rounded),
      if (showMode) option('mode', '会话模式', icon: Icons.alt_route_rounded),
      option('shortcuts', '快捷指令', icon: Icons.terminal_rounded),
    ]);
    if (!mounted || task['id'] != c.selected) return;
    switch (choice) {
      case 'image':
        await _attach(photosOnly: true);
      case 'file':
        await _attach();
      case 'mode':
        await _chooseMode(task);
      case 'shortcuts':
        await _commandMenu();
    }
  }

  Widget _tools(Json task, bool canSend) =>
      ValueListenableBuilder<TextEditingValue>(
        valueListenable: _prompt,
        builder: (context, value, _) => LayoutBuilder(
          builder: (context, constraints) {
            final filled = value.text.trim().isNotEmpty || _parts.isNotEmpty;
            final voice = !kIsWeb && canSend && !_talk;
            final showMic = voice && !filled;
            final wide = constraints.maxWidth >= 560;
            final compact =
                constraints.maxWidth < (voice && filled ? 365 : 320);
            final plan = c.capability('plan_mode') && c.control;
            return Row(
              children: [
                if (c.control && !wide)
                  IconButton(
                    tooltip: '添加与工具',
                    onPressed: () => _moreInput(canSend, task, plan && compact),
                    icon: const Icon(Icons.add_rounded),
                  ),
                if (wide && c.control) ...[
                  IconButton(
                    tooltip: '选择图片',
                    onPressed: canSend ? () => _attach(photosOnly: true) : null,
                    icon: const Icon(Icons.photo_library_outlined),
                  ),
                  IconButton(
                    tooltip: '选择文件',
                    onPressed: canSend ? () => _attach() : null,
                    icon: const Icon(Icons.attach_file_rounded),
                  ),
                  IconButton(
                    tooltip: '快捷指令',
                    onPressed: c.sending || _uploading || !c.connected
                        ? null
                        : _commandMenu,
                    icon: const Icon(Icons.terminal_rounded),
                  ),
                ],
                if (c.control)
                  IconButton(
                    tooltip: '粘贴',
                    onPressed: _paste,
                    icon: const Icon(Icons.content_paste_rounded, size: 20),
                  ),
                Expanded(
                  child: Tooltip(
                    message: '模型与推理设置',
                    child: InkWell(
                      borderRadius: BorderRadius.circular(14),
                      onTap: c.control && !c.sending
                          ? () => _modelSettings(task)
                          : null,
                      child: Container(
                        constraints: const BoxConstraints(minHeight: 48),
                        alignment: Alignment.centerLeft,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Flexible(
                              child: Text(
                                _modelLabel(task),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.labelMedium
                                    ?.copyWith(fontSize: 13, letterSpacing: 0),
                              ),
                            ),
                            if (c.control)
                              const Icon(
                                Icons.keyboard_arrow_down_rounded,
                                size: 16,
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                if (plan && !compact) _modeControl(task),
                if (voice && filled)
                  IconButton(
                    tooltip: '语音输入',
                    onPressed: _voice,
                    icon: const Icon(Icons.mic_none_rounded),
                  ),
                IconButton.filled(
                  tooltip: showMic ? '语音输入' : '发送',
                  onPressed: showMic
                      ? _voice
                      : canSend && filled
                      ? _send
                      : null,
                  icon: AnimatedSwitcher(
                    duration: _motion,
                    switchInCurve: Curves.easeOutCubic,
                    transitionBuilder: (child, animation) => FadeTransition(
                      opacity: animation,
                      child: ScaleTransition(scale: animation, child: child),
                    ),
                    child: c.sending
                        ? const SizedBox.square(
                            dimension: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Icon(
                            showMic
                                ? Icons.mic_rounded
                                : Icons.arrow_upward_rounded,
                            key: ValueKey(showMic),
                          ),
                  ),
                ),
              ],
            );
          },
        ),
      );

  Widget _composer(Json task, bool canSend) {
    final scheme = Theme.of(context).colorScheme;
    final room =
        MediaQuery.sizeOf(context).height -
        MediaQuery.viewInsetsOf(context).bottom;
    final limit = (room * .60).clamp(120.0, 480.0);
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: limit),
        child: ListenableBuilder(
          listenable: _focus,
          builder: (context, child) => AnimatedContainer(
            duration: _motion,
            curve: Curves.easeOutCubic,
            margin: EdgeInsets.fromLTRB(
              _focus.hasFocus ? 8 : 12,
              4,
              _focus.hasFocus ? 8 : 12,
              8,
            ),
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
            decoration: BoxDecoration(
              color: scheme.surface,
              borderRadius: BorderRadius.circular(_focus.hasFocus ? 18 : 22),
              border: Border.all(
                color: _focus.hasFocus
                    ? scheme.primary.withValues(alpha: .68)
                    : scheme.outlineVariant,
              ),
            ),
            child: child,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Flexible(
                child: SingleChildScrollView(
                  primary: false,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_talk)
                        Row(
                          children: [
                            IconButton(
                              tooltip: '继续说话',
                              onPressed: canSend ? _voice : null,
                              icon: const Icon(Icons.mic_outlined),
                            ),
                            Expanded(
                              child: Text(
                                _speaker.active
                                    ? '正在朗读'
                                    : _awaiting != null
                                    ? '等待本轮答复'
                                    : '对话朗读',
                              ),
                            ),
                            IconButton(
                              tooltip: '退出语音对话',
                              onPressed: () => setState(() {
                                _talk = false;
                                _stopSpeech();
                              }),
                              icon: const Icon(Icons.close),
                            ),
                          ],
                        ),
                      if (_parts.isNotEmpty)
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxHeight: 160),
                          child: ListView(
                            shrinkWrap: true,
                            children: _parts.map((part) {
                              if (part['type'] == 'text') {
                                final id = field(part, 'draft_id');
                                final text = _texts.putIfAbsent(
                                  id,
                                  () => TextEditingController(
                                    text: field(part, 'text'),
                                  ),
                                );
                                return TextField(
                                  controller: text,
                                  inputFormatters: [Utf8DraftLimit(_overflow)],
                                  onTap: () => _anchorPart = id,
                                  maxLines: null,
                                  onChanged: (value) {
                                    part['text'] = value;
                                    _edited();
                                  },
                                  decoration: const InputDecoration(
                                    labelText: '图片之间的文字',
                                  ),
                                );
                              }
                              return Row(
                                children: [
                                  if (part['type'] == 'image')
                                    SizedBox(
                                      width: 72,
                                      height: 72,
                                      child: AuthImage(
                                        transport: c.transport,
                                        taskId: c.selected!,
                                        source: 'artifact:${part['file_id']}',
                                      ),
                                    )
                                  else
                                    const Icon(Icons.attach_file),
                                  Expanded(
                                    child: Text(field(part, 'name', '附件')),
                                  ),
                                  IconButton(
                                    tooltip: '移除附件',
                                    onPressed: c.sending
                                        ? null
                                        : () => _removePart(part),
                                    icon: const Icon(Icons.close),
                                  ),
                                ],
                              );
                            }).toList(),
                          ),
                        ),
                      if (_uploading)
                        Row(
                          children: [
                            const Expanded(child: LinearProgressIndicator()),
                            TextButton(
                              onPressed: () =>
                                  setState(() => _cancelUpload = true),
                              child: const Text('取消上传'),
                            ),
                          ],
                        ),
                      if (c.control)
                        AnimatedSize(
                          duration: _motion,
                          alignment: Alignment.bottomCenter,
                          curve: Curves.easeOutCubic,
                          child: _shortcuts(),
                        ),
                    ],
                  ),
                ),
              ),
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: (limit - 72).clamp(46.0, room * .34 + 46),
                ),
                child: _editor(canSend),
              ),
              _tools(task, canSend),
            ],
          ),
        ),
      ),
    );
  }

  Widget _diagnostic(String message) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
      padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
      decoration: BoxDecoration(
        color: colors.errorContainer,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: [
          Expanded(
            child: SelectableText(
              message,
              maxLines: 3,
              style: TextStyle(color: colors.onErrorContainer),
            ),
          ),
          IconButton(
            tooltip: '复制错误',
            icon: const Icon(Icons.copy_outlined, size: 18),
            onPressed: () => Clipboard.setData(ClipboardData(text: message)),
          ),
        ],
      ),
    );
  }

  Widget _activity(Json task) {
    final last = c.items[c.itemIds.lastOrNull];
    Widget phase(Json? item) {
      final active =
          item != null &&
          const {'running', 'starting', 'inProgress'}.contains(item['status']);
      final label = task['status'] == 'starting'
          ? '正在启动'
          : active && item['kind'] == 'command'
          ? ['执行中', commandSummary(item)].where((s) => s.isNotEmpty).join(' · ')
          : active && item['kind'] == 'file'
          ? '正在修改文件'
          : active && item['kind'] == 'tool'
          ? '正在调用工具'
          : active && const {'assistant', 'plan'}.contains(item['kind'])
          ? '正在回复'
          : '思考中';
      return Semantics(
        liveRegion: true,
        child: Text(
          label,
          style: Theme.of(context).textTheme.labelLarge,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 0, 12, 0),
      child: Row(
        children: [
          Icon(
            Icons.equalizer_rounded,
            size: 18,
            color: Theme.of(context).colorScheme.primary,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: last == null
                ? phase(null)
                : ValueListenableBuilder<Json>(
                    valueListenable: last,
                    builder: (_, item, _) => phase(item),
                  ),
          ),
          if (c.control)
            IconButton(
              tooltip: '停止本轮',
              onPressed: c.sending
                  ? null
                  : () => _action(
                      'interrupt',
                      data: {'turn_id': task['turn_id']},
                    ),
              icon: const Icon(Icons.stop_circle_outlined),
            ),
        ],
      ),
    );
  }

  Widget _sessionSidebar() {
    final rows = sessionTree([
      for (final task in c.tasks) (owner: c, data: task),
    ]);
    return Container(
      width: 260,
      margin: const EdgeInsets.fromLTRB(16, 0, 0, 16),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.all(20),
            child: Text('最近会话', style: Theme.of(context).textTheme.titleMedium),
          ),
          Expanded(
            child: ListView.builder(
              itemCount: rows.length,
              itemBuilder: (context, index) {
                final row = rows[index].data,
                    selected = row['id'] == c.selected;
                return Padding(
                  key: ValueKey(row['id']),
                  padding: EdgeInsets.fromLTRB(
                    8 + rows[index].depth.clamp(0, 4) * 14.0,
                    0,
                    8,
                    4,
                  ),
                  child: ListTile(
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                    selected: selected,
                    selectedTileColor: Theme.of(
                      context,
                    ).colorScheme.secondaryContainer,
                    title: Text(
                      field(row, 'title', '原生会话'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      [
                        if (row['subagent'] != null) row['subagent']['name'],
                        statusLabel(field(row, 'status')),
                      ].join(' · '),
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    onTap: selected || c.sending || _uploading
                        ? null
                        : () => _switchSession(field(row, 'id')),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (ModalRoute.isCurrentOf(context) == true && _scroll.following)
      _scheduleRead();
    final task = c.task,
        ready = task != null,
        canSend =
            c.connected &&
            c.control &&
            c.live &&
            !_uploading &&
            !c.sending &&
            c.requests.isEmpty &&
            (!c.running || c.capability('steer'));
    final progress = c.transientStatus;
    final problem = _error ?? c.error ?? (progress ? null : c.operationStatus);
    final subtitle = [
      if (!c.connected) c.error ?? '连接中断' else if (progress) c.operationStatus,
      if (widget.machineName != null) widget.machineName,
      if (task?['subagent'] != null) '子 Agent · ${task!['subagent']['name']}',
      if (task?['workspace']?['name'] != task?['title'])
        task?['workspace']?['name'],
    ].whereType<String>().where((s) => s.isNotEmpty).join(' · ');
    return PopScope(
      canPop: !_uploading && !c.sending,
      child: Scaffold(
        appBar: AppBar(
          toolbarHeight: MediaQuery.textScalerOf(context).scale(14) > 21
              ? 88
              : 64,
          titleSpacing: 8,
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                task == null ? '正在接回会话…' : field(task, 'title'),
                style: Theme.of(context).textTheme.titleMedium,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              if (subtitle.isNotEmpty)
                Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
            ],
          ),
          actions: [
            if (ready &&
                (task['subagent'] != null ||
                    c.tasks.any(
                      (row) =>
                          (row['subagent'] as Map?)?['parent_id'] == task['id'],
                    )))
              IconButton(
                tooltip: 'Agent 层级',
                onPressed: c.sending || _uploading ? null : () => _agents(task),
                icon: const Icon(Icons.account_tree_outlined),
              ),
            if (ready)
              ListenableBuilder(
                listenable: _focus,
                builder: (context, child) => AnimatedSwitcher(
                  duration: _motion,
                  child: _focus.hasFocus
                      ? IconButton(
                          key: const ValueKey('hide-keyboard'),
                          tooltip: '收起键盘',
                          icon: const Icon(Icons.keyboard_hide_outlined),
                          onPressed: _focus.unfocus,
                        )
                      : child,
                ),
                child: IconButton(
                  tooltip: '文件与产物',
                  onPressed: () => Navigator.push(
                    context,
                    MaterialPageRoute<void>(
                      builder: (_) => FilesPage(controller: c),
                    ),
                  ),
                  icon: const Icon(Icons.folder_open),
                ),
              ),
            if (ready)
              IconButton(
                tooltip: '会话操作',
                onPressed: () => _actions(task),
                icon: const Icon(Icons.more_horiz_rounded),
              ),
          ],
        ),
        body: Row(
          children: [
            if (MediaQuery.sizeOf(context).width >= 1180) _sessionSidebar(),
            Expanded(
              child: RovePageWidth(
                maxWidth: 940,
                child: Column(
                  children: [
                    if (c.launchMessage != null)
                      Padding(
                        padding: const EdgeInsets.all(12),
                        child: Row(
                          children: [
                            Expanded(child: Text(c.launchMessage!)),
                            TextButton(
                              onPressed: c.leaveNotification,
                              child: const Text('查看会话'),
                            ),
                          ],
                        ),
                      ),
                    if (task != null && !c.live)
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                _modelLabel(task),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            RoveStatus(
                              statusLabel(field(task, 'status')),
                              active: false,
                            ),
                          ],
                        ),
                      ),
                    if (problem != null && (c.connected || problem != c.error))
                      _diagnostic(problem),
                    Expanded(
                      child: !ready
                          ? const Center(child: CircularProgressIndicator())
                          : NotificationListener<ScrollMetricsNotification>(
                              onNotification: _metricsChanged,
                              child: Stack(
                                children: [
                                  Transcript(
                                    key: ValueKey((
                                      c.selected,
                                      task['history_generation'],
                                    )),
                                    controller: c,
                                    runtimeEpoch: task['runtime_epoch'],
                                    scroll: _scroll,
                                    onExpand: _toggleInline,
                                    historyCursor:
                                        task['history_cursor'] as String?,
                                  ),
                                  if (!_scroll.following && _newOutput)
                                    Positioned(
                                      right: 16,
                                      bottom: 8,
                                      child: FilledButton.tonalIcon(
                                        onPressed: () {
                                          setState(() {
                                            _scroll.following = true;
                                            _newOutput = false;
                                          });
                                          _scroll.jumpTo(
                                            _scroll.position.maxScrollExtent,
                                          );
                                        },
                                        icon: const Icon(Icons.arrow_downward),
                                        label: const Text('最新输出'),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                    ),
                    if (task != null &&
                        (field(task, 'error').isNotEmpty ||
                            task['status'] == 'failed'))
                      _diagnostic(
                        [
                          if (task['status'] == 'failed') '本轮失败',
                          if (field(task, 'error').trim().isNotEmpty)
                            field(task, 'error')
                          else
                            '原生端未提供失败原因，请查看电脑端日志',
                        ].join(' · '),
                      ),
                    if (task != null &&
                        c.live &&
                        c.connected &&
                        c.running &&
                        c.requests.isEmpty)
                      _activity(task),
                    RequestBar(c),
                    if (ready &&
                        task['status'] == 'offline' &&
                        !c.archiveView &&
                        c.capability('cold_resume'))
                      Padding(
                        padding: const EdgeInsets.all(12),
                        child: FilledButton.tonal(
                          onPressed: c.control && c.connected && !c.sending
                              ? () => _action('resume')
                              : null,
                          child: const Text('恢复此原生会话'),
                        ),
                      ),
                    if (ready && c.live && c.requests.isEmpty)
                      _composer(task, canSend),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
