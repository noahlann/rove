import 'dart:async';
import 'dart:convert';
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
  const TaskPage({super.key, required this.controller});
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

class _TaskPageState extends State<TaskPage> {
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
    try {
      await c.command(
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
      if (mounted && revision == _edit) {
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
            if (_cancelUpload || !mounted) throw StateError('上传已取消');
            final end = (offset + 65536).clamp(0, file.bytes.length);
            final result = await c.transport.request(
              '/v1/files/$id/chunks?offset=$offset',
              method: 'PUT',
              bytes: Uint8List.sublistView(file.bytes, offset, end),
            );
            offset = (result['received'] as num).toInt();
            if (result['state'] == 'ready') break;
          }
          if (!mounted) throw StateError('上传页面已关闭');
          setState(
            () => _parts.insert(insertion++, {
              'type': file.image ? 'image' : 'file',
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
                'unarchive': '取消归档',
              }[operation] ??
              operation,
        ),
        content: operation == 'rename'
            ? TextField(controller: text, autofocus: true)
            : Text(
                operation == 'fork'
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
    if (yes != true) return;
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
    if (c.capability('goals')) '/goal': '会话目标',
    '/model': '模型与推理',
    if (c.capability('plan_mode')) ...{'/plan': '规划', '/default': '执行'},
    '/files': '文件与产物',
    if (c.capability('revert')) '/timeline': '时间线与回退',
  };

  Future<void> _shortcut(String name) async {
    final task = c.task;
    if (task == null ||
        !_commands.containsKey(name) ||
        c.sending ||
        !c.live ||
        !c.control ||
        !c.connected)
      return;
    _prompt.clear();
    _focus.unfocus();
    switch (name) {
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
          value.text.length > 12 ||
          value.composing.isValid)
        return const SizedBox.shrink();
      final matches = _commands.entries
          .where((e) => e.key.startsWith(value.text.toLowerCase()))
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
                Tooltip(
                  message: subtitle ?? '',
                  child: Text(
                    '${(task['workspace'] as Map?)?['name'] ?? ''} · $subtitle',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
            ],
          ),
          actions: [
            if (ready)
              IconButton(
                tooltip: '文件与产物',
                onPressed: () => Navigator.push(
                  context,
                  MaterialPageRoute<void>(
                    builder: (_) => FilesPage(controller: c),
                  ),
                ),
                icon: const Icon(Icons.folder_open),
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
                      Padding(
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
                                    scroll: _scroll,
                                    onExpand: _toggleInline,
                                    earlier: task['history_cursor'] == null
                                        ? null
                                        : TextButton(
                                            onPressed: () => Navigator.push(
                                              context,
                                              MaterialPageRoute<void>(
                                                builder: (_) =>
                                                    HistoryItemsPage(
                                                      controller: c,
                                                      cursor: field(
                                                        task,
                                                        'history_cursor',
                                                      ),
                                                    ),
                                              ),
                                            ),
                                            child: const Text('更早的记录'),
                                          ),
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
                      SafeArea(
                        top: false,
                        child: ConstrainedBox(
                          constraints: BoxConstraints(
                            maxHeight:
                                ((MediaQuery.sizeOf(context).height -
                                            MediaQuery.viewInsetsOf(
                                              context,
                                            ).bottom) *
                                        .60)
                                    .clamp(120, 480),
                          ),
                          child: SingleChildScrollView(
                            child: Container(
                              margin: const EdgeInsets.fromLTRB(12, 4, 12, 8),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 4,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: Theme.of(context).colorScheme.surface,
                                borderRadius: BorderRadius.circular(24),
                                border: Border.all(
                                  color: Theme.of(
                                    context,
                                  ).colorScheme.outlineVariant,
                                  width: .7,
                                ),
                              ),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (c.control) _shortcuts(),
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
                                      constraints: const BoxConstraints(
                                        maxHeight: 160,
                                      ),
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
                                              inputFormatters: const [
                                                Utf8DraftLimit(),
                                              ],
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
                                                    source:
                                                        'artifact:${part['file_id']}',
                                                  ),
                                                )
                                              else
                                                const Icon(Icons.attach_file),
                                              Expanded(
                                                child: Text(
                                                  field(part, 'name', '附件'),
                                                ),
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
                                        const Expanded(
                                          child: LinearProgressIndicator(),
                                        ),
                                        TextButton(
                                          onPressed: () => setState(
                                            () => _cancelUpload = true,
                                          ),
                                          child: const Text('取消上传'),
                                        ),
                                      ],
                                    ),
                                  Row(
                                    crossAxisAlignment: CrossAxisAlignment.end,
                                    children: [
                                      IconButton(
                                        tooltip: '选择图片',
                                        onPressed: canSend
                                            ? () => _attach(photosOnly: true)
                                            : null,
                                        icon: const Icon(
                                          Icons.photo_library_outlined,
                                        ),
                                      ),
                                      IconButton(
                                        tooltip: '选择文件',
                                        onPressed: canSend
                                            ? () => _attach()
                                            : null,
                                        icon: const Icon(
                                          Icons.attach_file_rounded,
                                        ),
                                      ),
                                      Expanded(
                                        child: CallbackShortcuts(
                                          bindings: {
                                            const SingleActivator(
                                              LogicalKeyboardKey.enter,
                                              control: true,
                                            ): () {
                                              if (!_prompt
                                                  .value
                                                  .composing
                                                  .isValid)
                                                _send();
                                            },
                                            const SingleActivator(
                                              LogicalKeyboardKey.enter,
                                              meta: true,
                                            ): () {
                                              if (!_prompt
                                                  .value
                                                  .composing
                                                  .isValid)
                                                _send();
                                            },
                                          },
                                          child: TextField(
                                            controller: _prompt,
                                            inputFormatters: const [
                                              Utf8DraftLimit(),
                                            ],
                                            onTap: () => _anchorPart = null,
                                            focusNode: _focus,
                                            minLines: 1,
                                            maxLines: 5,
                                            decoration: InputDecoration(
                                              enabled: c.control,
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
                                              contentPadding:
                                                  const EdgeInsets.fromLTRB(
                                                    8,
                                                    12,
                                                    8,
                                                    8,
                                                  ),
                                            ),
                                          ),
                                        ),
                                      ),
                                      if (c.capability('plan_mode') &&
                                          c.control)
                                        _modeControl(task),
                                      ValueListenableBuilder<TextEditingValue>(
                                        valueListenable: _prompt,
                                        builder: (ctx, value, _) {
                                          final filled =
                                              value.text.trim().isNotEmpty ||
                                              _parts.isNotEmpty;
                                          return IconButton.filled(
                                            tooltip: '发送',
                                            onPressed: canSend && filled
                                                ? _send
                                                : null,
                                            icon: c.sending
                                                ? const SizedBox.square(
                                                    dimension: 18,
                                                    child:
                                                        CircularProgressIndicator(
                                                          strokeWidth: 2,
                                                        ),
                                                  )
                                                : const Icon(
                                                    Icons.arrow_upward_rounded,
                                                  ),
                                          );
                                        },
                                      ),
                                    ],
                                  ),
                                  if (_mode != null ||
                                      _model != null ||
                                      _effort != null)
                                    Padding(
                                      padding: const EdgeInsets.fromLTRB(
                                        12,
                                        0,
                                        12,
                                        6,
                                      ),
                                      child: Text(
                                        [
                                          if (c.running) '下一回合',
                                          if (_mode != null)
                                            _mode == 'plan' ? '规划' : '执行',
                                          if (_model != null) _model!,
                                          if (_effort != null) _effort!,
                                        ].join(' · '),
                                        style: Theme.of(
                                          context,
                                        ).textTheme.bodySmall,
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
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

class HistoryItemsPage extends StatefulWidget {
  const HistoryItemsPage({
    super.key,
    required this.controller,
    required this.cursor,
  });
  final RoveController controller;
  final String cursor;
  @override
  State<HistoryItemsPage> createState() => _HistoryItemsPageState();
}

class _HistoryItemsPageState extends State<HistoryItemsPage> {
  late String? _cursor = widget.cursor;
  List<Json> _items = [];
  String? _error;
  bool _busy = false;
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (_cursor == null) return;
    setState(() => _busy = true);
    try {
      final page = await widget.controller.transport.request(
        '/v1/tasks/${Uri.encodeComponent(widget.controller.selected!)}/history?${Uri(queryParameters: {'cursor': _cursor!}).query}',
      );
      if (mounted)
        setState(() {
          _items = objects(page['items']);
          _cursor = page['next_cursor'] as String?;
        });
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('原生历史记录')),
    body: Column(
      children: [
        if (_busy) const LinearProgressIndicator(),
        if (_error != null) Text(_error!),
        Expanded(
          child: Transcript(controller: widget.controller, history: _items),
        ),
        if (_cursor != null)
          TextButton(
            onPressed: _busy ? null : _load,
            child: const Text('更早一页'),
          ),
      ],
    ),
  );
}
