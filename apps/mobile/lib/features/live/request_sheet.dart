import 'dart:convert';
import 'package:flutter/material.dart';
import '../../core/controller.dart';
import 'source_view.dart';

String _title(Json r) => switch (r['kind']) {
  'question' => '需要你回答',
  'command' => '批准执行命令？',
  'file' => '批准修改文件？',
  'permissions' => '允许本轮使用权限？',
  _ => '请在电脑端处理',
};

String _summary(Json r) {
  final questions = objects(r['questions']);
  if (questions.isNotEmpty)
    return field(questions.first, 'question', field(questions.first, 'header'));
  return field(r, 'command', field(r, 'reason')).trim();
}

class RequestBar extends StatelessWidget {
  const RequestBar(this.controller, {super.key});
  final RoveController controller;

  Future<void> _open(BuildContext context, List<Json> rows) async {
    final c = controller;
    final identity = (
      c.selected,
      c.task?['runtime_epoch'],
      c.task?['history_generation'],
    );
    FocusScope.of(context).unfocus();
    final request = rows.length == 1
        ? rows.single
        : await showModalBottomSheet<Json>(
            context: context,
            useSafeArea: true,
            showDragHandle: true,
            builder: (ctx) => SafeArea(
              top: false,
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: rows.length,
                itemBuilder: (ctx, i) => ListTile(
                  title: Text(_title(rows[i])),
                  subtitle: Text(
                    _summary(rows[i]),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.pop(ctx, rows[i]),
                ),
              ),
            ),
          );
    if (!context.mounted || request == null) return;
    await showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(ctx).bottom),
        child: SafeArea(
          top: false,
          child: _RequestReview(c, request, identity),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final rows = controller.visibleRequests;
    if (rows.isEmpty) return const SizedBox.shrink();
    final row = rows.first;
    final preview = _summary(row);
    final colors = Theme.of(context).colorScheme;
    return SafeArea(
      top: false,
      minimum: const EdgeInsets.fromLTRB(12, 4, 12, 8),
      child: Material(
        color: colors.primaryContainer,
        borderRadius: BorderRadius.circular(20),
        clipBehavior: Clip.antiAlias,
        child: ListTile(
          onTap: () => _open(context, rows),
          leading: Icon(
            row['kind'] == 'question'
                ? Icons.question_answer_outlined
                : Icons.fact_check_outlined,
            color: colors.primary,
          ),
          title: Text(
            rows.length > 1 ? '${rows.length} 项待处理' : _title(row),
            style: Theme.of(context).textTheme.titleSmall,
          ),
          subtitle: preview.isEmpty
              ? null
              : Text(preview, maxLines: 1, overflow: TextOverflow.ellipsis),
          trailing: Icon(
            Icons.keyboard_arrow_up_rounded,
            color: colors.primary,
          ),
        ),
      ),
    );
  }
}

class _RequestReview extends StatefulWidget {
  const _RequestReview(this.controller, this.request, this.identity);
  final RoveController controller;
  final Json request;
  final (String?, dynamic, dynamic) identity;

  @override
  State<_RequestReview> createState() => _RequestReviewState();
}

class _RequestReviewState extends State<_RequestReview> {
  final _choices = <String, int>{};
  final _custom = <String, String>{};
  String? _error;
  bool _submitted = false;
  Json get request => widget.request;
  RoveController get c => widget.controller;
  late final _questions = objects(request['questions']);

  Json? _current() {
    if (widget.identity !=
            (
              c.selected,
              c.task?['runtime_epoch'],
              c.task?['history_generation'],
            ) ||
        !c.live)
      return null;
    return c.visibleRequests
        .where(
          (r) =>
              r['id'] == request['id'] &&
              r['turn_id'] == request['turn_id'] &&
              r['item_id'] == request['item_id'] &&
              r['kind'] == request['kind'] &&
              r['revision'] == request['revision'] &&
              (r['turn_id'] == null ||
                  c.task?['turn_id'] == null ||
                  r['turn_id'] == c.task?['turn_id']),
        )
        .firstOrNull;
  }

  String _answer(Json q) {
    final id = field(q, 'id');
    final index = _choices[id] ?? -1;
    if (index < 0) return _custom[id] ?? '';
    return field(objects(q['options'])[index], 'label');
  }

  Future<void> _submit([String? decision]) async {
    if (_submitted ||
        _current()?['status'] != 'open' ||
        !c.connected ||
        !c.control ||
        c.sending)
      return;
    setState(() {
      _submitted = true;
      _error = null;
    });
    try {
      await c.command(
        'decision',
        requestId: field(request, 'id'),
        data: {
          if (decision != null)
            'decision': decision
          else
            'answers': {
              for (final q in _questions)
                field(q, 'id'): {
                  'answers': [_answer(q)],
                },
            },
        },
      );
      if (mounted && ModalRoute.of(context)?.isCurrent == true)
        Navigator.pop(context);
    } catch (e) {
      if (mounted)
        setState(() {
          _error = e.toString();
          _submitted = false;
        });
    }
  }

  Widget _question(Json q, int index, bool enabled) {
    final id = field(q, 'id'), options = objects(q['options']);
    final custom = options.isEmpty || _choices[id] == -1;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          [
            if (_questions.length > 1) '${index + 1}.',
            field(q, 'question', field(q, 'header')),
          ].join(' '),
          style: Theme.of(context).textTheme.titleMedium,
        ),
        const SizedBox(height: 10),
        if (options.isNotEmpty)
          RadioGroup<int>(
            groupValue: _choices[id],
            onChanged: (value) {
              if (enabled && value != null)
                setState(() => _choices[id] = value);
            },
            child: Column(
              children: [
                for (final (i, option) in options.indexed)
                  RadioListTile<int>(
                    value: i,
                    enabled: enabled,
                    contentPadding: EdgeInsets.zero,
                    title: Text(field(option, 'label')),
                    subtitle: field(option, 'description').isEmpty
                        ? null
                        : Text(field(option, 'description')),
                  ),
                if (q['isOther'] == true)
                  RadioListTile<int>(
                    value: -1,
                    enabled: enabled,
                    contentPadding: EdgeInsets.zero,
                    title: const Text('其他回答'),
                  ),
              ],
            ),
          ),
        if (custom)
          TextFormField(
            key: ValueKey(id),
            initialValue: _custom[id],
            enabled: enabled,
            autofocus: options.isNotEmpty,
            minLines: 1,
            maxLines: 4,
            decoration: const InputDecoration(hintText: '你的回答'),
            onChanged: (value) => setState(() => _custom[id] = value),
          ),
        const SizedBox(height: 18),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: c,
    builder: (context, _) {
      final current = _current(), kind = request['kind'];
      final asking = kind == 'question';
      final actionable = const {
        'command',
        'file',
        'permissions',
        'question',
      }.contains(kind);
      final notice = !c.connected
          ? '连接已中断，请等待重新同步'
          : current == null
          ? '请求已处理或已失效'
          : !c.control
          ? '当前连接仅可查看'
          : current['status'] != 'open' || _submitted
          ? '已提交，等待原生端确认'
          : null;
      final enabled = actionable && notice == null && !c.sending;
      final theme = Theme.of(context);
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 20, right: 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    _title(request),
                    style: theme.textTheme.titleMedium,
                  ),
                ),
                IconButton(
                  tooltip: '收起请求',
                  onPressed: () => Navigator.pop(context),
                  icon: const Icon(Icons.keyboard_arrow_down_rounded),
                ),
              ],
            ),
          ),
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (field(request, 'reason').trim().isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: SelectableText(field(request, 'reason')),
                    ),
                  if (request['cwd'] != null)
                    SelectableText('工作目录：${request['cwd']}'),
                  if (request['scope'] != null)
                    SelectableText('授权范围：${request['scope']}'),
                  if (request['command'] != null)
                    CodeBlock(field(request, 'command'), language: 'bash'),
                  if (kind == 'permissions')
                    CodeBlock(
                      const JsonEncoder.withIndent(
                        '  ',
                      ).convert(request['permissions']),
                      language: 'json',
                    ),
                  if (asking)
                    for (final (i, q) in _questions.indexed)
                      _question(q, i, enabled),
                  if (_error != null)
                    Text(
                      _error!,
                      style: TextStyle(color: theme.colorScheme.error),
                    ),
                ],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 14),
            child: notice != null
                ? Text(notice, textAlign: TextAlign.center)
                : !actionable
                ? const SizedBox.shrink()
                : asking
                ? FilledButton(
                    onPressed:
                        enabled &&
                            _questions.isNotEmpty &&
                            _questions.every(
                              (q) => _answer(q).trim().isNotEmpty,
                            )
                        ? () => _submit()
                        : null,
                    child: const Text('提交回答'),
                  )
                : Row(
                    children: [
                      Expanded(
                        flex: 2,
                        child: OutlinedButton(
                          onPressed: enabled ? () => _submit('reject') : null,
                          child: const Text('拒绝'),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        flex: 3,
                        child: FilledButton(
                          onPressed: enabled ? () => _submit('approve') : null,
                          child: Text(
                            kind == 'permissions' ? '仅允许本轮' : '仅批准本次',
                          ),
                        ),
                      ),
                    ],
                  ),
          ),
        ],
      );
    },
  );
}
