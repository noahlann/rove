import 'package:flutter/material.dart';

typedef Option = ({String id, String label, String? detail, IconData? icon});

Option option(String id, String label, {String? detail, IconData? icon}) =>
    (id: id, label: label, detail: detail, icon: icon);

Future<String?> pickOption(
  BuildContext context,
  String title,
  List<Option> options, {
  String? selected,
  String? note,
}) {
  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    constraints: const BoxConstraints(maxWidth: 540),
    builder: (ctx) => SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(ctx).height * .72,
        ),
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 16),
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
              child: Text(title, style: Theme.of(ctx).textTheme.titleLarge),
            ),
            if (note != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                child: Text(note, style: Theme.of(ctx).textTheme.bodySmall),
              ),
            for (final item in options)
              ListTile(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                ),
                selected: item.id == selected,
                selectedTileColor: Theme.of(ctx).colorScheme.primaryContainer,
                leading: item.icon == null ? null : Icon(item.icon),
                title: Text(item.label),
                subtitle: item.detail == null
                    ? null
                    : Text(
                        item.detail!,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                      ),
                trailing: item.id == selected
                    ? const Icon(Icons.check_rounded)
                    : null,
                onTap: () => Navigator.pop(ctx, item.id),
              ),
          ],
        ),
      ),
    ),
  );
}

class ChoiceRow extends StatelessWidget {
  const ChoiceRow(
    this.icon,
    this.title,
    this.value,
    this.onTap, {
    super.key,
    this.detail,
  });
  final IconData icon;
  final String title, value;
  final String? detail;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) => ListTile(
    contentPadding: const EdgeInsets.symmetric(horizontal: 6),
    minLeadingWidth: 24,
    horizontalTitleGap: 12,
    leading: Icon(icon, size: 22),
    title: Text(title, style: Theme.of(context).textTheme.bodySmall),
    subtitle: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          value,
          style: Theme.of(context).textTheme.titleMedium,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        if (detail != null)
          Text(
            detail!,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodySmall,
          ),
      ],
    ),
    trailing: const Icon(Icons.chevron_right_rounded),
    onTap: onTap,
  );
}
