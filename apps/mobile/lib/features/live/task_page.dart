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
import 'session_usage.dart';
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
  const Utf8DraftLimit();
  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) => utf8.encode(newValue.text).length <= 8192 ? newValue : oldValue;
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
    final choice = await voiceInput(context, c, talk: _talk, valid: valid);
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
      final others =
          _parts
              .where((p) => p['type'] == 'text' && p['draft_id'] != _anchorPart)
              .map((p) => field(p, 'text'))
              .join() +
          (editor == _prompt ? '' : _prompt.text);
      editor.value = insertSpeech(
        snapshot,
        choice.text,
        8192 - utf8.encode(others).length,
      );
      if (editor != _prompt) {
        _parts.firstWhere((p) => p['draft_id'] == _anchorPart)['text'] =
            editor.text;
        _edited();
      }
    } catch (e) {
      setState(() => _error = e.toString());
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
    if (_replyTurn == null || c.notifications.isEmpty) return;
    final notice = c.notifications.first;
    if (notice['id'] == _lastNotice ||
        notice['task_id'] != c.selected ||
        notice['runtime_epoch'] != c.task?['runtime_epoch'] ||
        notice['kind'] != 'completed')
      return;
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
      if (text.isEmpty) return;
      _replyTurn = null;
      _awaiting = null;
      unawaited(
        _speaker.speak(text, (error) {
          if (mounted && generation == _generation)
            setState(() {
              if (error != null && error.isNotEmpty) _error = error;
            });
        }),
      );
      setState(() {});
    } catch (e) {
      if (current()) setState(() => _error = '读取朗读内容失败：$e');
    }
  }

  RoveController get c => widget.controller;
  final _scroll = TranscriptScroll(),
      _prompt = TextEditingController(),
      _focus = FocusNode();
  final _parts = <Json>[];
  final _texts = <String, TextEditingController>{};
  String? _error, _mode, _model, _effort;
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
      _talk = false;
      _newOutput = false;
      _scroll.following = true;
      for (final value in _texts.values) {
        value.dispose();
      }
      _texts.clear();
      _mode = _model = _effort = null;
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
        if (near) _newOutput = false;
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
    final text = _prompt.text.trim();
    if (text.startsWith('/') && c.live && c.connected && c.control) {
      if (_commands.containsKey(text.toLowerCase()))
        return _shortcut(text.toLowerCase());
      if (text.startsWith('/goal ') && _commands.containsKey('/goal'))
        return _goal(text.substring(6).trim());
      if (RegExp(r'^/[a-zA-Z_-]*($|\s)').hasMatch(text)) {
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
          },
        },
      );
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

  Future<void> _manage(String operation) async {
    final task = c.task!;
    final scope = (
      c.selected,
      task['runtime_epoch'],
      task['history_generation'],
    );
    final text = TextEditingController(
      text: operation == 'rename' ? field(task, 'title') : '',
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
      if (operation == 'archive' && mounted) {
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
        }
        if (patch.containsKey('effort')) _effort = patch['effort'];
        if (patch.containsKey('collaboration_mode'))
          _mode = patch['collaboration_mode'];
      });
    }
  }

  Future<void> _modelSettings(Json task) async {
    String? model, effort;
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
            final selected = models.where((m) => m['id'] == actual).firstOrNull;
            final efforts = objects(selected?['efforts']);
            final strength =
                effort ??
                (model == null ? (_effort ?? current['effort']) : null) ??
                selected?['default_effort'];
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
                          if (ctx.mounted && value != null)
                            update(() {
                              model = value;
                              effort = null;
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
                    if (efforts.isNotEmpty)
                      ChoiceRow(
                        Icons.tune_rounded,
                        '推理强度',
                        strength?.toString() ?? '默认',
                        () async {
                          final value = await pickOption(ctx, '推理强度', [
                            for (final e in efforts)
                              option(
                                field(e, 'reasoningEffort'),
                                field(e, 'reasoningEffort'),
                              ),
                          ], selected: strength?.toString());
                          if (ctx.mounted && value != null)
                            update(() => effort = value);
                        },
                      )
                    else if (strength != null)
                      ListTile(
                        title: const Text('推理强度'),
                        subtitle: Text(strength.toString()),
                      ),
                    const SizedBox(height: 12),
                    FilledButton(
                      onPressed: !c.connected || c.sending
                          ? null
                          : () => Navigator.pop(sheet, <String, dynamic>{
                              if (model != null) 'model': model,
                              if (effort != null) 'effort': effort,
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
  };

  Future<void> _commandMenu() async {
    final taskId = c.selected;
    final command = await pickOption(context, '快捷指令', [
      for (final entry in _commands.entries)
        if (entry.key != '/help')
          option(
            entry.key,
            '${entry.key}   ${entry.value}',
            icon: Icons.chevron_right_rounded,
          ),
    ]);
    if (mounted && command != null && taskId == c.selected) {
      await _shortcut(command, keepDraft: true);
    }
  }

  Future<void> _shortcut(String name, {bool keepDraft = false}) async {
    final task = c.task;
    if (task == null ||
        !_commands.containsKey(name) ||
        _uploading ||
        c.sending ||
        !c.live ||
        !c.control ||
        !c.connected)
      return;
    const management = {'/compact', '/rename', '/fork', '/archive'};
    if (management.contains(name) && (c.running || c.requests.isNotEmpty)) {
      setState(() => _error = '请等本轮结束并处理待办后再使用 $name');
      return;
    }
    if (_error != null) setState(() => _error = null);
    if (!keepDraft) _prompt.clear();
    _focus.unfocus();
    if (management.contains(name)) return _manage(name.substring(1));
    switch (name) {
      case '/usage':
        return SessionUsage.show(context, c);
      case '/copy':
        return Clipboard.setData(ClipboardData(text: field(task, 'id')));
      case '/mode':
        return _chooseMode(task);
      case '/help':
        return _commandMenu();
      case '/model':
        return _modelSettings(task);
      case '/goal':
        return _goal();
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

  Future<void> _actions(Json task) async {
    final editable =
        c.control &&
        c.connected &&
        !c.sending &&
        !c.running &&
        c.requests.isEmpty;
    final options = [
      if (c.capability('revert'))
        option('timeline', '时间线与回退', icon: Icons.history_rounded),
      if (c.capability('goals') && c.control && c.connected && c.live)
        option('goal', '会话目标', icon: Icons.outlined_flag_rounded),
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
      inputFormatters: const [Utf8DraftLimit()],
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

  Widget _tools(
    Json task,
    bool canSend,
  ) => ValueListenableBuilder<TextEditingValue>(
    valueListenable: _prompt,
    builder: (context, value, _) {
      final filled = value.text.trim().isNotEmpty || _parts.isNotEmpty;
      final voice = !kIsWeb && canSend && !_talk;
      final showMic = voice && !filled;
      return Row(
        children: [
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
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
                  if (c.control)
                    IconButton(
                      tooltip: '快捷指令',
                      onPressed: c.sending || _uploading || !c.connected
                          ? null
                          : _commandMenu,
                      icon: const Icon(Icons.terminal_rounded),
                    ),
                  if (c.capability('plan_mode') && c.control)
                    _modeControl(task),
                ],
              ),
            ),
          ),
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
                      showMic ? Icons.mic_rounded : Icons.arrow_upward_rounded,
                      key: ValueKey(showMic),
                    ),
            ),
          ),
        ],
      );
    },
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
                              child: Text(_speaker.active ? '正在朗读' : '对话朗读'),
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
                      if (task['goal'] != null)
                        Align(
                          alignment: Alignment.centerLeft,
                          child: Text(
                            'Goal · ${(task['goal'] as Map)['status']} · ${(task['goal'] as Map)['objective']}',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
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
                                  inputFormatters: const [Utf8DraftLimit()],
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
                      if (_mode != null || _model != null || _effort != null)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
                          child: Text(
                            [
                              if (c.running) '下一回合',
                              if (_mode != null) _mode == 'plan' ? '规划' : '执行',
                              if (_model != null) _model!,
                              if (_effort != null) _effort!,
                            ].join(' · '),
                            style: Theme.of(context).textTheme.bodySmall,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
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

  Widget _sessionSidebar() => Container(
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
            itemCount: c.tasks.length,
            itemBuilder: (context, index) {
              final row = c.tasks[index], selected = row['id'] == c.selected;
              return Padding(
                key: ValueKey(row['id']),
                padding: const EdgeInsets.fromLTRB(8, 0, 8, 4),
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
                    statusLabel(field(row, 'status')),
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  onTap: selected || c.sending || _uploading
                      ? null
                      : () async {
                          _saveDraft();
                          _focus.unfocus();
                          _scroll.following = true;
                          try {
                            await c.select(field(row, 'id'));
                          } catch (e) {
                            if (mounted) setState(() => _error = e.toString());
                          }
                        },
                ),
              );
            },
          ),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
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
    final subtitle = !c.connected
        ? (c.error ?? '连接中断')
        : progress
        ? c.operationStatus
        : '已同步';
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
              if (task != null)
                ListenableBuilder(
                  listenable: _focus,
                  builder: (context, child) =>
                      _focus.hasFocus &&
                          !c.running &&
                          c.control &&
                          !progress &&
                          c.connected
                      ? Tooltip(
                          message: '模型与推理设置',
                          child: InkWell(
                            onTap: () => _modelSettings(task),
                            child: Text(
                              [
                                field(task, 'model').isEmpty
                                    ? '默认模型'
                                    : field(task, 'model'),
                                if (field(task, 'effort').isNotEmpty)
                                  field(task, 'effort'),
                              ].join(' · '),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ),
                        )
                      : child!,
                  child: Tooltip(
                    message: subtitle ?? '',
                    child: Text(
                      [
                        if (widget.machineName != null) widget.machineName!,
                        (task['workspace'] as Map?)?['name'] ?? '',
                        subtitle,
                      ].join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                ),
            ],
          ),
          actions: [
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
                    if (task != null)
                      ListenableBuilder(
                        listenable: _focus,
                        builder: (context, child) => AnimatedSize(
                          duration: _motion,
                          alignment: Alignment.topCenter,
                          curve: Curves.easeOutCubic,
                          child: _focus.hasFocus && !c.running
                              ? const SizedBox(width: double.infinity)
                              : child,
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          child: Row(
                            children: [
                              Expanded(
                                child: Tooltip(
                                  message: '模型与推理设置',
                                  child: InkWell(
                                    borderRadius: BorderRadius.circular(12),
                                    onTap: c.control
                                        ? () => _modelSettings(task)
                                        : null,
                                    child: ConstrainedBox(
                                      constraints: const BoxConstraints(
                                        minHeight: 48,
                                      ),
                                      child: Row(
                                        children: [
                                          const SizedBox(width: 4),
                                          Flexible(
                                            child: Text(
                                              [
                                                field(task, 'model').isEmpty
                                                    ? '默认模型'
                                                    : field(task, 'model'),
                                                if (field(
                                                  task,
                                                  'effort',
                                                ).isNotEmpty)
                                                  field(task, 'effort'),
                                              ].join(' · '),
                                              maxLines: 2,
                                              overflow: TextOverflow.ellipsis,
                                              style: Theme.of(context)
                                                  .textTheme
                                                  .labelLarge
                                                  ?.copyWith(
                                                    fontSize: 13,
                                                    letterSpacing: 0,
                                                  ),
                                            ),
                                          ),
                                          if (c.control)
                                            const Icon(
                                              Icons.keyboard_arrow_down_rounded,
                                              size: 18,
                                            ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              SessionUsage(c),
                              RoveStatus(
                                statusLabel(field(task, 'status')),
                                active: c.running,
                              ),
                              if (c.running)
                                IconButton(
                                  tooltip: '停止本轮',
                                  onPressed:
                                      c.control && c.connected && !c.sending
                                      ? () => _action(
                                          'interrupt',
                                          data: {'turn_id': task['turn_id']},
                                        )
                                      : null,
                                  icon: const Icon(Icons.stop_circle_outlined),
                                ),
                            ],
                          ),
                        ),
                      ),
                    if (problem != null && (c.connected || problem != c.error))
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 4,
                        ),
                        child: SelectableText(problem),
                      ),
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
