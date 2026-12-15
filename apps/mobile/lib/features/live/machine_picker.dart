import 'package:flutter/material.dart';
import '../../core/controller.dart';
import '../../core/machines.dart';
import '../../design/widgets.dart';

Future<String?> editMachineAlias(
  BuildContext context,
  MachineProfile profile,
  MachineBook book,
) {
  var label = profile.alias;
  final form = GlobalKey<FormState>();
  return showDialog<String>(
    context: context,
    builder: (ctx) {
      void save() {
        if (form.currentState!.validate()) Navigator.pop(ctx, label.trim());
      }

      return AlertDialog(
        scrollable: true,
        title: const Text('电脑备注'),
        content: Form(
          key: form,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SelectableText(
                profile.endpoint,
                style: Theme.of(ctx).textTheme.bodySmall,
              ),
              const SizedBox(height: 16),
              TextFormField(
                initialValue: label,
                autofocus: true,
                maxLength: 24,
                decoration: InputDecoration(
                  hintText: profile.fallbackName,
                  helperText: '留空恢复为「${profile.fallbackName}」',
                  helperMaxLines: 2,
                ),
                onChanged: (value) => label = value,
                onFieldSubmitted: (_) => save(),
                validator: (value) {
                  final name = value?.trim().toLowerCase() ?? '';
                  return name.isNotEmpty &&
                          book.entries.any(
                            (p) =>
                                p.id != profile.id &&
                                p.name.toLowerCase() == name,
                          )
                      ? '已有同名电脑，请使用其他备注'
                      : null;
                },
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(onPressed: save, child: const Text('保存')),
        ],
      );
    },
  );
}

class MachineTile extends StatelessWidget {
  const MachineTile({
    super.key,
    required this.profile,
    required this.onTap,
    required this.label,
    this.active = false,
    this.preferred = false,
    this.status,
    this.error,
    this.trailing,
  });
  final MachineProfile profile;
  final String label;
  final VoidCallback? onTap;
  final bool active, preferred;
  final String? status, error;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Semantics(
      selected: active,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 6, 14),
          child: Row(
            children: [
              RoveIconTile(
                active ? Icons.check_rounded : Icons.computer_rounded,
                size: 40,
                color: active || preferred
                    ? colors.primary
                    : colors.onSurfaceVariant,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.titleMedium,
                          ),
                        ),
                        if (preferred) ...[
                          const SizedBox(width: 6),
                          Text(
                            '默认',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: colors.primary,
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      profile.endpoint,
                      softWrap: false,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        letterSpacing: 0,
                      ),
                    ),
                    if (status != null)
                      Text(
                        status!,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: active ? colors.primary : null,
                        ),
                      ),
                    if (error != null)
                      Text(
                        error!,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.error,
                        ),
                      ),
                  ],
                ),
              ),
              if (trailing != null) trailing!,
            ],
          ),
        ),
      ),
    );
  }
}

enum MachineAction { all, add }

class MachinePicker extends StatefulWidget {
  const MachinePicker({
    super.key,
    required this.fleet,
    required this.current,
    required this.all,
    required this.status,
    this.targetOnly = false,
  });
  final MachineFleet fleet;
  final RoveController current;
  final bool all, targetOnly;
  final String Function(RoveController) status;
  @override
  State<MachinePicker> createState() => _MachinePickerState();
}

class _MachinePickerState extends State<MachinePicker> {
  MachineFleet get fleet => widget.fleet;
  bool _writing = false;
  String? _error;
  String _query = '';

  Future<void> _edit(String action, MachineProfile profile) async {
    if (_writing) return;
    setState(() {
      _writing = true;
      _error = null;
    });
    try {
      final book = fleet.book;
      final list = book.entries.toList();
      final index = list.indexOf(profile);
      var preferred = book.preferred;
      switch (action) {
        case 'name':
          final result = await editMachineAlias(context, profile, book);
          if (result == null || !mounted) return;
          list[index] = profile.withAlias(result);
        case 'up':
          list.insert(index - 1, list.removeAt(index));
        case 'down':
          list.insert(index + 1, list.removeAt(index));
        case 'default':
          preferred = preferred == profile.id ? '' : profile.id;
        case 'remove':
          final confirm = await showDialog<bool>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: Text('移除 ${profile.name}？'),
              content: const Text('清除此设备上的连接和草稿，不停止电脑上的任务。离线时请在电脑端撤销授权和推送。'),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('取消'),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(ctx, true),
                  child: const Text('移除'),
                ),
              ],
            ),
          );
          if (!mounted ||
              confirm != true ||
              ModalRoute.of(context)?.isCurrent != true)
            return;
          Navigator.pop(context, profile);
          return;
      }
      if (fleet.book != book) throw StateError('电脑列表已变化，请重试');
      await fleet.replaceBook(MachineBook(list, preferred));
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _writing = false);
    }
  }

  Future<void> _pick(MachineProfile profile, RoveController? owner) async {
    try {
      final target = owner ?? await fleet.ensure(profile);
      if (!target.connected && owner != null) await target.resume();
      if (mounted && ModalRoute.of(context)?.isCurrent == true)
        Navigator.pop(context, target);
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  Widget _entry(MachineProfile p, {required bool saved}) {
    final owner = fleet.find(p.id);
    final active =
        owner == widget.current && (!widget.all || widget.targetOnly);
    final busy = fleet.connecting(p);
    final index = fleet.book.entries.indexOf(p);
    final status = [
      if (busy) '连接中' else if (owner?.connected == true) '在线' else '离线',
      if (owner != null && owner.unreadCount > 0) '${owner.unreadCount} 未读',
      if (owner != null && !owner.control) '只读',
      if (!saved) '本次连接',
      if (owner != null &&
          !widget.targetOnly &&
          widget.status(owner).isNotEmpty)
        widget.status(owner),
    ];
    return MachineTile(
      key: ValueKey(p.endpoint),
      profile: p,
      label: owner == null ? fleet.book.label(p) : fleet.name(owner),
      active: active,
      preferred: p.id.isNotEmpty && p.id == fleet.book.preferred,
      status: status.join(' · '),
      error: fleet.errors[p.endpoint],
      onTap: _writing || busy || (widget.targetOnly && owner?.control == false)
          ? null
          : () => _pick(p, owner),
      trailing: !saved || widget.targetOnly
          ? null
          : PopupMenuButton<String>(
              tooltip: '管理 ${p.name}',
              enabled: !_writing && !busy,
              onSelected: (action) => _edit(action, p),
              itemBuilder: (ctx) => [
                const PopupMenuItem(value: 'name', child: Text('修改备注')),
                PopupMenuItem(
                  value: 'default',
                  child: Text(fleet.book.preferred == p.id ? '取消默认' : '设为默认'),
                ),
                if (index > 0)
                  const PopupMenuItem(value: 'up', child: Text('上移')),
                if (index + 1 < fleet.book.entries.length)
                  const PopupMenuItem(value: 'down', child: Text('下移')),
                const PopupMenuItem(value: 'remove', child: Text('移除电脑')),
              ],
            ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: fleet,
    builder: (context, _) {
      final rows = [
        ...fleet.book.entries,
        for (final owner in fleet.connected)
          if (fleet.book.byId(fleet.idOf(owner)) == null)
            MachineProfile.temporary(owner),
      ];
      final filter = _query.trim().toLowerCase();
      if (filter.isNotEmpty)
        rows.removeWhere(
          (p) => !'${p.name} ${p.machineName} ${p.endpoint} #${p.id}'
              .toLowerCase()
              .contains(filter),
        );
      return SafeArea(
        top: false,
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            8,
            0,
            8,
            MediaQuery.viewInsetsOf(context).bottom,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        widget.targetOnly ? '选择执行电脑' : '切换电脑',
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                    ),
                    if (!widget.targetOnly)
                      TextButton.icon(
                        onPressed: _writing
                            ? null
                            : () => Navigator.pop(context, MachineAction.add),
                        icon: const Icon(Icons.add_rounded),
                        label: const Text('添加电脑'),
                      ),
                  ],
                ),
              ),
              if (fleet.size > 4 || _query.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
                  child: TextField(
                    onChanged: (value) => setState(() => _query = value),
                    decoration: const InputDecoration(
                      prefixIcon: Icon(Icons.search_rounded),
                      hintText: '搜索电脑名、地址或短码',
                    ),
                  ),
                ),
              if (_error != null || fleet.nameSaveError != null)
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: Text(
                    _error ?? fleet.nameSaveError!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  padding: const EdgeInsets.only(bottom: 16),
                  keyboardDismissBehavior:
                      ScrollViewKeyboardDismissBehavior.onDrag,
                  itemCount: rows.length + 1,
                  itemBuilder: (context, i) {
                    if (i == 0) {
                      if (rows.isEmpty)
                        return const ListTile(title: Text('没有匹配的电脑'));
                      if (widget.targetOnly || filter.isNotEmpty)
                        return const SizedBox.shrink();
                      return ListTile(
                        leading: const Icon(Icons.devices_rounded),
                        title: const Text('全部电脑'),
                        selected: widget.all,
                        onTap: _writing
                            ? null
                            : () => Navigator.pop(context, MachineAction.all),
                      );
                    }
                    final profile = rows[i - 1];
                    return _entry(profile, saved: profile.token.isNotEmpty);
                  },
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
}
