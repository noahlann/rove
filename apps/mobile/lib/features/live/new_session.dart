import 'package:flutter/material.dart';
import '../../core/controller.dart';
import 'choices.dart';
import 'directory_picker.dart';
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
  late Json workspace = initialDirectory(c);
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
    final result = await pickDirectory(context, c, workspace);
    if (mounted && result != null) setState(() => workspace = result);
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
              '工作目录',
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
              onPressed: workspace['id'] == null
                  ? null
                  : () => Navigator.pop(context, <String, dynamic>{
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
