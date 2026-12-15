import 'package:flutter/material.dart';
import '../../core/controller.dart';
import 'choices.dart';

Json? catalogModel(List<Json> models, String id) => models
    .where((m) => id.isEmpty ? m['default'] == true : m['id'] == id)
    .firstOrNull;

bool fastEnabled(Json? model, Object? tier) =>
    tier != null &&
    (tier == model?['fast_tier'] || tier == 'fast' || tier == 'priority');

class ReasoningControls extends StatelessWidget {
  const ReasoningControls({
    super.key,
    required this.model,
    required this.effort,
    required this.fast,
    required this.onEffort,
    required this.onFast,
  });
  final Json? model;
  final String? effort;
  final bool fast;
  final ValueChanged<String> onEffort;
  final ValueChanged<bool> onFast;

  @override
  Widget build(BuildContext context) {
    final efforts = objects(model?['efforts']);
    final strength = effort ?? model?['default_effort'] as String?;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (efforts.isNotEmpty)
          ChoiceRow(Icons.tune_rounded, '推理强度', strength ?? '默认', () async {
            final value = await pickOption(context, '推理强度', [
              for (final e in efforts)
                option(
                  field(e, 'reasoningEffort'),
                  field(e, 'reasoningEffort'),
                ),
            ], selected: strength);
            if (context.mounted && value != null) onEffort(value);
          })
        else if (strength != null)
          ListTile(title: const Text('推理强度'), subtitle: Text(strength)),
        if (model?['fast_tier'] != null || fast)
          SwitchListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 6),
            secondary: const Icon(Icons.bolt_rounded),
            title: const Text('Fast'),
            subtitle: const Text('加速响应，可能增加用量'),
            value: fast,
            onChanged: onFast,
          ),
      ],
    );
  }
}
