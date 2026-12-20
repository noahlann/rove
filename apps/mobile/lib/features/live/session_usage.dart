import 'package:flutter/material.dart';
import '../../core/controller.dart';

Future<void> showSessionUsage(
  BuildContext context,
  RoveController controller, {
  String? model,
  String? status,
}) async {
  final id = controller.selected;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (context) => SafeArea(
      top: false,
      child: ListenableBuilder(
        listenable: controller,
        builder: (ctx, _) {
          final task = controller.selected == id ? controller.task : null;
          final usage = task?['token_usage'] as Map?;
          final theme = Theme.of(ctx).textTheme;
          return SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(22, 0, 22, 24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (status != null && task != null) ...[
                  Text('会话状态', style: theme.titleLarge),
                  const SizedBox(height: 10),
                  SelectableText(
                    [
                      status,
                      if (model != null) model,
                      if (task['workspace']?['path'] != null)
                        task['workspace']['path'],
                      'ID  $id',
                      if (task['goal'] != null)
                        '目标  ${task['goal']['objective']}',
                    ].join('\n'),
                  ),
                  const Divider(height: 28),
                ],
                Text('Token 用量', style: theme.titleLarge),
                const SizedBox(height: 8),
                if (!controller.connected) const Text('连接中断，显示上次同步的数据'),
                if (usage == null)
                  const Text('当前会话尚未上报用量')
                else ...[
                  if (usage['modelContextWindow'] != null)
                    Text('上下文上限  ${usage['modelContextWindow']}'),
                  const SizedBox(height: 16),
                  Table(
                    columnWidths: const {0: FlexColumnWidth(1.15)},
                    children: [
                      for (final (title, key) in const [
                        ('', ''),
                        ('总计', 'totalTokens'),
                        ('输入', 'inputTokens'),
                        ('其中缓存', 'cachedInputTokens'),
                        ('输出', 'outputTokens'),
                        ('其中推理', 'reasoningOutputTokens'),
                      ])
                        TableRow(
                          children: [
                            for (final text in [
                              title,
                              key.isEmpty ? '会话累计' : '${usage['total'][key]}',
                              key.isEmpty ? '最近调用' : '${usage['last'][key]}',
                            ])
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 7,
                                ),
                                child: Text(
                                  text,
                                  textAlign: text == title
                                      ? TextAlign.start
                                      : TextAlign.end,
                                  style: key.isEmpty
                                      ? theme.labelMedium
                                      : key == 'totalTokens'
                                      ? theme.titleMedium
                                      : theme.bodyMedium,
                                ),
                              ),
                          ],
                        ),
                    ],
                  ),
                ],
              ],
            ),
          );
        },
      ),
    ),
  );
}
