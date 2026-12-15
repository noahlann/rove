import 'package:flutter/material.dart';
import '../../core/controller.dart';
import 'choices.dart';
import 'reasoning.dart';

class NewSessionSheet extends StatefulWidget {
  const NewSessionSheet({
    super.key,
    required this.controller,
    this.machineName,
  });
  final String? machineName;
  final RoveController controller;
  @override
  State<NewSessionSheet> createState() => _NewSessionSheetState();
}

class _NewSessionSheetState extends State<NewSessionSheet> {
  RoveController get c => widget.controller;
  late List<Json> roots = objects(c.workbench['workspaces']);
  late Json workspace = roots.first;
  final providers = {'codex': 'Codex'};
  String agent = 'codex', model = '';
  String? effort;
  bool? fast;
  String? error;
  bool loading = true;
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final data = await c.transport.request('/v1/terminals');
      if (!mounted) return;
      for (final p in objects(data['profiles'])) {
        if (p['installed'] != true ||
            (data['capabilities'] as Map?)?['terminal'] == false)
          continue;
        if (p['id'] == 'claude') providers['claude'] = 'Claude Code';
        if (p['id'] == 'grok') providers['grok'] = 'Grok';
      }
    } catch (e) {
      error = e.toString();
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  Future<void> _choosePath() async {
    final choice = await pickOption(context, '工作区', [
      for (final w in roots)
        option(
          field(w, 'id'),
          field(w, 'name'),
          detail: field(w, 'path'),
          icon: Icons.folder_outlined,
        ),
      option('custom', '指定目录', icon: Icons.create_new_folder_outlined),
      option('refresh', '刷新电脑目录', icon: Icons.refresh_rounded),
    ], selected: field(workspace, 'id'));
    if (!mounted || choice == null) return;
    if (choice == 'refresh') {
      try {
        await c.refresh();
        if (mounted)
          setState(() {
            roots = objects(c.workbench['workspaces']);
            workspace = roots.last;
            error = null;
          });
      } catch (e) {
        if (mounted) setState(() => error = e.toString());
      }
      return;
    }
    if (choice != 'custom') {
      setState(() => workspace = roots.firstWhere((w) => w['id'] == choice));
      return;
    }
    final admin = c.identity['admin'] == true;
    var path = field(workspace, 'path');
    String? message;
    bool saving = false;
    final result = await showModalBottomSheet<Json>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (sheet) => StatefulBuilder(
        builder: (ctx, redraw) => SafeArea(
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(
              20,
              0,
              20,
              MediaQuery.viewInsetsOf(ctx).bottom + 20,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  admin ? '添加工作区' : '指定工作目录',
                  style: Theme.of(ctx).textTheme.titleLarge,
                ),
                const SizedBox(height: 16),
                TextFormField(
                  initialValue: path,
                  enabled: !saving,
                  autocorrect: false,
                  autofocus: true,
                  onChanged: (v) => path = v.trim(),
                  decoration: const InputDecoration(labelText: '电脑上的绝对路径'),
                ),
                if (message != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 10),
                    child: Text(
                      message!,
                      style: TextStyle(color: Theme.of(ctx).colorScheme.error),
                    ),
                  ),
                const SizedBox(height: 18),
                FilledButton(
                  onPressed: saving
                      ? null
                      : () async {
                          if (!path.startsWith('/') ||
                              path.split('/').contains('..')) {
                            redraw(() => message = '请输入不含 .. 的 WSL 绝对路径');
                            return;
                          }
                          path = path.replaceAll(RegExp('/+'), '/');
                          if (path.length > 1 && path.endsWith('/'))
                            path = path.substring(0, path.length - 1);
                          final found = roots
                              .where((w) => w['path'] == path)
                              .firstOrNull;
                          if (found != null) {
                            Navigator.pop(sheet, found);
                            return;
                          }
                          if (roots.any(
                            (w) =>
                                field(w, 'path').isNotEmpty &&
                                path.startsWith('${w['path']}/'),
                          )) {
                            Navigator.pop(sheet, <String, dynamic>{
                              'id': 'dir:$path',
                              'name': path.split('/').last,
                              'path': path,
                            });
                            return;
                          }
                          if (!admin) {
                            redraw(
                              () => message =
                                  '目录不在已授权范围。请在电脑的 Rove 窗口输入 workspace $path，再刷新目录。',
                            );
                            return;
                          }
                          redraw(() => saving = true);
                          try {
                            final v = await c.transport.request(
                              '/v1/workspaces',
                              body: {'path': path, 'name': ''},
                            );
                            final updated = objects(v['workspaces']);
                            final selected =
                                updated
                                    .where((w) => w['path'] == path)
                                    .firstOrNull ??
                                updated.last;
                            await c.refresh();
                            if (sheet.mounted) Navigator.pop(sheet, selected);
                          } catch (e) {
                            if (ctx.mounted)
                              redraw(() {
                                message = e.toString();
                                saving = false;
                              });
                          }
                        },
                  child: const Text('使用此目录'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (result != null && mounted)
      setState(() {
        roots = objects(c.workbench['workspaces']);
        workspace = result;
      });
  }

  @override
  Widget build(BuildContext context) {
    final models = objects(c.catalog['models']);
    final selected = catalogModel(models, model);
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              [
                '新建会话',
                if (widget.machineName != null) widget.machineName,
              ].join(' · '),
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 8),
            ChoiceRow(
              Icons.chat_bubble_outline_rounded,
              '助手',
              providers[agent]!,
              () async {
                final value = await pickOption(context, '选择助手', [
                  for (final entry in providers.entries)
                    option(
                      entry.key,
                      entry.value,
                      detail: entry.key == 'codex' ? '对话' : '原生终端',
                      icon: entry.key == 'codex'
                          ? Icons.chat_outlined
                          : Icons.terminal_rounded,
                    ),
                ], selected: agent);
                if (mounted && value != null) setState(() => agent = value);
              },
            ),
            if (loading) const LinearProgressIndicator(),
            const Divider(),
            ChoiceRow(
              Icons.folder_outlined,
              '工作区',
              field(workspace, 'name'),
              _choosePath,
              detail: field(workspace, 'path'),
            ),
            if (agent == 'codex' && models.isNotEmpty) ...[
              const Divider(),
              ChoiceRow(
                Icons.layers_outlined,
                '模型',
                model.isEmpty
                    ? '默认模型'
                    : field(
                        models.firstWhere((m) => m['id'] == model),
                        'name',
                        model,
                      ),
                () async {
                  final value = await pickOption(context, '模型', [
                    option('', '默认模型'),
                    for (final m in models)
                      option(field(m, 'id'), field(m, 'name', field(m, 'id'))),
                  ], selected: model);
                  if (mounted && value != null && value != model)
                    setState(() {
                      model = value;
                      effort = null;
                      fast = null;
                    });
                },
              ),
              ReasoningControls(
                model: selected,
                effort: effort,
                fast: fast ?? fastEnabled(selected, selected?['default_tier']),
                onEffort: (value) => setState(() => effort = value),
                onFast: (value) => setState(() => fast = value),
              ),
            ],
            if (error != null)
              Text(
                error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            const SizedBox(height: 14),
            FilledButton(
              onPressed: () => Navigator.pop(context, <String, dynamic>{
                'workspace_id': workspace['id'],
                if (agent == 'codex' && model.isNotEmpty) 'model': model,
                if (agent == 'codex' && effort != null) 'effort': effort,
                if (agent == 'codex' && fast != null) 'fast': fast,
                if (agent != 'codex') ...{
                  'profile': agent,
                  'name': 'Rove $agent',
                },
              }),
              child: Text(
                agent == 'codex' ? '创建会话' : '启动 ${providers[agent]} 终端',
              ),
            ),
          ],
        ),
      ),
    );
  }
}
