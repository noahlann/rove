import 'dart:convert';
import 'package:flutter/material.dart';

typedef _Reply = ({String question, String answer});

// Only format complete native reply envelopes, never ordinary pasted JSON or
// examples in code fences. This is display-only and cannot submit a decision.
List<_Reply>? _parse(String text) {
  const start = '<send_user_message_question_reply>';
  const end = '</send_user_message_question_reply>';
  final value = text.trim();
  if (value.length > 65536 || !value.startsWith(start) || !value.endsWith(end))
    return null;
  try {
    final rows = jsonDecode(
      value.substring(start.length, value.length - end.length),
    );
    if (rows is! List || rows.isEmpty || rows.length > 32) return null;
    final result = <_Reply>[];
    for (final row in rows) {
      if (row is! Map) return null;
      final key = row['questionItemId'],
          question = row['question'],
          answer = row['answer'];
      if (key is! String || question is! String || answer is! String)
        return null;
      final id = jsonDecode(key);
      if (id is! List ||
          id.length != 3 ||
          id.first != 'request_user_input_async' ||
          id[1] is! String ||
          id.last is! int)
        return null;
      result.add((question: question, answer: answer));
    }
    return result;
  } on FormatException {
    return null;
  }
}

class QuestionReply extends StatefulWidget {
  const QuestionReply._(this.rows, this.onToggle);
  final List<_Reply> rows;
  final VoidCallback? onToggle;

  static QuestionReply? fromText(String text, {VoidCallback? onToggle}) {
    final rows = _parse(text);
    return rows == null ? null : QuestionReply._(rows, onToggle);
  }

  @override
  State<QuestionReply> createState() => _QuestionReplyState();
}

class _QuestionReplyState extends State<QuestionReply> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final multiple = widget.rows.length > 1;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Semantics(
          expanded: _expanded,
          button: true,
          child: InkWell(
            onTap: () {
              widget.onToggle?.call();
              setState(() => _expanded = !_expanded);
            },
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 44),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.reply_rounded,
                    size: 18,
                    color: theme.colorScheme.primary,
                  ),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      multiple ? '你的回答 · ${widget.rows.length} 项' : '你的回答',
                      style: theme.textTheme.labelLarge?.copyWith(
                        color: theme.colorScheme.primary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Icon(
                    _expanded
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    size: 18,
                    color: theme.colorScheme.primary,
                    semanticLabel: _expanded ? '收起原问题' : '查看原问题',
                  ),
                ],
              ),
            ),
          ),
        ),
        for (final (index, row) in widget.rows.indexed) ...[
          if (index > 0) const Divider(height: 22),
          if (_expanded)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: SelectableText(
                row.question,
                style: theme.textTheme.bodySmall,
              ),
            ),
          SelectableText(
            multiple ? '${index + 1}. ${row.answer}' : row.answer,
            style: theme.textTheme.bodyLarge,
          ),
        ],
      ],
    );
  }
}
