import 'package:flutter/material.dart';

class RoveMark extends StatelessWidget {
  const RoveMark({super.key, this.size = 40});
  final double size;
  @override
  Widget build(BuildContext context) => Image.asset(
    'assets/rove.png',
    width: size,
    height: size,
    semanticLabel: 'Rove',
    color: Theme.of(context).brightness == Brightness.dark
        ? const Color(0xFFF1F2EF)
        : const Color(0xFF090A0B),
    filterQuality: FilterQuality.medium,
  );
}

class RovePageWidth extends StatelessWidget {
  const RovePageWidth({super.key, required this.child, this.maxWidth = 960});
  final Widget child;
  final double maxWidth;
  @override
  Widget build(BuildContext context) => Align(
    alignment: Alignment.topCenter,
    child: ConstrainedBox(
      constraints: BoxConstraints(maxWidth: maxWidth),
      child: child,
    ),
  );
}

class RoveIconTile extends StatelessWidget {
  const RoveIconTile(this.icon, {super.key, this.size = 44, this.color});
  final IconData icon;
  final double size;
  final Color? color;
  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: (color ?? scheme.primary).withValues(alpha: .09),
        borderRadius: BorderRadius.circular(size * .3),
      ),
      child: Icon(icon, size: size * .5, color: color ?? scheme.primary),
    );
  }
}

class RoveStatus extends StatelessWidget {
  const RoveStatus(
    this.label, {
    super.key,
    this.active = false,
    this.attention = false,
  });
  final String label;
  final bool active, attention;
  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final color = attention
        ? (dark ? const Color(0xFFF0C47E) : const Color(0xFF956014))
        : active
        ? (dark ? const Color(0xFF85D3AC) : const Color(0xFF238359))
        : Theme.of(context).colorScheme.onSurfaceVariant;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: .09),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: color,
          fontSize: 12,
          fontWeight: FontWeight.w500,
        ),
      ),
    );
  }
}

class RoveEmptyState extends StatelessWidget {
  const RoveEmptyState({
    super.key,
    required this.icon,
    required this.title,
    required this.message,
  });
  final IconData icon;
  final String title, message;
  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          RoveIconTile(icon, size: 64),
          const SizedBox(height: 20),
          Text(
            title,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          Text(
            message,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
    ),
  );
}

class RoveSegmentedChoice<T> extends StatelessWidget {
  const RoveSegmentedChoice({
    super.key,
    required this.values,
    required this.selected,
    required this.onChanged,
  });
  final Map<T, String> values;
  final T selected;
  final ValueChanged<T>? onChanged;
  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: .65),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: values.entries
            .map(
              (entry) => Expanded(
                child: Semantics(
                  selected: selected == entry.key,
                  child: TextButton(
                    onPressed: onChanged == null
                        ? null
                        : () => onChanged!(entry.key),
                    style: TextButton.styleFrom(
                      minimumSize: const Size(48, 48),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 10,
                      ),
                      backgroundColor: selected == entry.key
                          ? scheme.surface
                          : Colors.transparent,
                      foregroundColor: selected == entry.key
                          ? scheme.onSurface
                          : scheme.onSurfaceVariant,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10),
                      ),
                    ),
                    child: Text(entry.value, textAlign: TextAlign.center),
                  ),
                ),
              ),
            )
            .toList(),
      ),
    );
  }
}
