import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/demo_repository.dart';
import '../design/theme.dart';
import '../domain/view_models.dart';

class WorkspacePage extends StatefulWidget {
  const WorkspacePage({super.key, required this.repository, required this.onToggleTheme});
  final DemoRepository repository;
  final VoidCallback onToggleTheme;

  @override
  State<WorkspacePage> createState() => _WorkspacePageState();
}

class _WorkspacePageState extends State<WorkspacePage> {
  int _tab = 0;
  int _filter = 0;
  String _search = '';
  String _machine = '所有机器';
  final _searchController = TextEditingController();

  @override
  void dispose() { _searchController.dispose(); super.dispose(); }

  Future<void> _openSession(String id) => Navigator.of(context).push<void>(
    MaterialPageRoute(builder: (_) => SessionPage(repository: widget.repository, sessionId: id)),
  );

  Future<void> _notification({bool stale = false}) async {
    const id = 'codex-rove';
    final request = widget.repository.session(id).request!;
    if (stale) widget.repository.resolveOnComputer(id);
    await showModalBottomSheet<void>(context: context, builder: (sheetContext) => SafeArea(
      child: Padding(padding: const EdgeInsets.fromLTRB(24, 0, 24, 28), child: Column(
        mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('演示提醒', style: TextStyle(fontSize: 13)),
          const SizedBox(height: 16),
          Text('Rove · 需要你确认', style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 8),
          const Text('Codex / rove / 工作站'),
          const SizedBox(height: 24),
          FilledButton(onPressed: () {
            Navigator.pop(sheetContext);
            Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => RequestPage(
              repository: widget.repository, sessionId: id,
              expectedEpoch: 'demo-1', expectedRequest: request,
            )));
          }, child: const Text('打开当前请求')),
          const SizedBox(height: 12),
          const Text('这是 App 内演示；系统推送与冷启动尚未接入。', style: TextStyle(fontSize: 13)),
        ],
      )),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final repo = widget.repository;
    return ValueListenableBuilder<List<SessionView>>(
      valueListenable: repo.summaries,
      builder: (context, all, _) {
        final attention = all.where((s) => s.needsAttention).length;
        final sessions = all.where((s) {
          final match = '${s.project} ${s.agent}'.toLowerCase().contains(_search.toLowerCase());
          final filter = switch (_filter) {
            1 => s.phase == SessionPhase.running,
            2 => s.needsAttention,
            3 => s.phase == SessionPhase.idle || s.phase == SessionPhase.stopped,
            _ => true,
          };
          return match && filter && (_machine == '所有机器' || s.machine == _machine);
        }).toList(growable: false);
        return Scaffold(
          appBar: AppBar(
            title: Text(['会话', '待处理', '机器'][_tab], style: Theme.of(context).textTheme.headlineLarge),
            actions: [PopupMenuButton<String>(
              tooltip: '演示设置', icon: const CircleAvatar(radius: 18, child: Text('R')),
              onSelected: (value) {
                switch (value) {
                  case 'notification': unawaited(_notification());
                  case 'stale': unawaited(_notification(stale: true));
                  case 'offline': repo.setOnline(!repo.online.value);
                  case 'theme': widget.onToggleTheme();
                }
              },
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'notification', child: Text('模拟通知')),
                PopupMenuItem(value: 'stale', child: Text('模拟已处理的通知')),
                PopupMenuItem(value: 'offline', child: Text('切换手机连接状态')),
                PopupMenuItem(value: 'theme', child: Text('切换深浅主题')),
              ],
            ), const SizedBox(width: 12)],
          ),
          body: Column(children: [
            ConnectionBanner(repository: repo),
            Expanded(child: switch (_tab) {
              0 => _sessionList(sessions, attention, all),
              1 => _attentionList(all.where((s) => s.needsAttention).toList(growable: false)),
              _ => _machineList(all),
            }),
          ]),
          bottomNavigationBar: NavigationBar(
            selectedIndex: _tab, onDestinationSelected: (value) => setState(() => _tab = value),
            destinations: [
              const NavigationDestination(icon: Icon(Icons.chat_bubble_outline_rounded), selectedIcon: Icon(Icons.chat_bubble_rounded), label: '会话'),
              NavigationDestination(icon: Badge.count(count: attention, isLabelVisible: attention > 0, child: const Icon(Icons.task_alt_rounded)), label: '待处理'),
              const NavigationDestination(icon: Icon(Icons.desktop_windows_outlined), label: '机器'),
            ],
          ),
        );
      },
    );
  }

  Widget _sessionList(List<SessionView> sessions, int attention, List<SessionView> all) => CustomScrollView(key: const PageStorageKey('sessions'), slivers: [
    SliverPadding(padding: const EdgeInsets.fromLTRB(20, 16, 20, 8), sliver: SliverToBoxAdapter(child: Column(children: [
      Material(color: Theme.of(context).colorScheme.secondaryContainer, borderRadius: BorderRadius.circular(24), child: InkWell(
        borderRadius: BorderRadius.circular(24), onTap: () => setState(() => _tab = 1),
        child: Padding(padding: const EdgeInsets.all(20), child: Row(children: [
          const Icon(Icons.task_alt_rounded), const SizedBox(width: 14),
          const Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('待你处理', style: TextStyle(fontSize: 19, fontWeight: FontWeight.w600)),
            SizedBox(height: 4), Text('你的决定，让工作继续', style: TextStyle(fontSize: 13)),
          ])), Text('$attention', style: const TextStyle(fontSize: 30)),
        ])),
      )),
      const SizedBox(height: 16),
      Row(children: [const Icon(Icons.desktop_windows_outlined, size: 18), const SizedBox(width: 8),
        Expanded(child: DropdownButton<String>(value: _machine, isExpanded: true, underline: const SizedBox.shrink(),
          items: ['所有机器', ...all.map((s) => s.machine).toSet()].map((name) => DropdownMenuItem(value: name, child: Text(name))).toList(),
          onChanged: (value) => setState(() => _machine = value ?? '所有机器'),
        )),
      ]),
      const SizedBox(height: 8),
      TextField(controller: _searchController, decoration: const InputDecoration(prefixIcon: Icon(Icons.search_rounded), hintText: '搜索项目或 Agent'),
        onChanged: (value) => setState(() => _search = value)),
      const SizedBox(height: 12),
      Align(alignment: Alignment.centerLeft, child: Wrap(spacing: 8, runSpacing: 4, children: List.generate(4, (index) => ChoiceChip(
        label: Text(['全部', '活动', '待处理', '已结束'][index]), selected: _filter == index,
        onSelected: (_) => setState(() => _filter = index), showCheckmark: false,
      )))),
      const SizedBox(height: 8),
    ]))),
    if (sessions.isEmpty) const SliverToBoxAdapter(child: EmptyState(title: '没有匹配的会话', detail: '试试其他筛选条件。')),
    SliverPadding(padding: const EdgeInsets.fromLTRB(20, 0, 20, 24), sliver: SliverList.builder(
      itemCount: sessions.length,
      itemBuilder: (context, index) => Padding(padding: const EdgeInsets.only(bottom: 12), child: SessionCard(
        key: ValueKey(sessions[index].id), session: sessions[index], onTap: () => _openSession(sessions[index].id),
      )),
    )),
  ]);

  Widget _attentionList(List<SessionView> sessions) => sessions.isEmpty
    ? const EmptyState(title: '现在没有待处理事项', detail: '需要审批或回答时，会集中出现在这里。')
    : ListView.builder(key: const PageStorageKey('attention'), padding: const EdgeInsets.all(20), itemCount: sessions.length, itemBuilder: (context, index) {
      final session = sessions[index];
      return Padding(padding: const EdgeInsets.only(bottom: 14), child: Card(child: InkWell(
        borderRadius: BorderRadius.circular(24),
        onTap: () => Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => RequestPage(
          repository: widget.repository, sessionId: session.id, expectedEpoch: session.runtimeEpoch, expectedRequest: session.request!,
        ))),
        child: Padding(padding: const EdgeInsets.all(20), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          PhaseBadge(session: session), const SizedBox(height: 12),
          Text(session.request!.prompt, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 10), Text('${session.agent} / ${session.project} / ${session.machine}'),
        ])),
      )));
    });

  Widget _machineList(List<SessionView> all) {
    final names = all.map((s) => s.machine).toSet().toList(growable: false);
    return ListView.builder(key: const PageStorageKey('machines'), padding: const EdgeInsets.all(20), itemCount: names.length, itemBuilder: (context, index) {
      final name = names[index];
      final count = all.where((s) => s.machine == name).length;
      return Padding(padding: const EdgeInsets.only(bottom: 16), child: Card(child: Padding(padding: const EdgeInsets.all(20), child: Column(
        crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [const Icon(Icons.desktop_windows_rounded, size: 32), const SizedBox(width: 14),
            Expanded(child: Text(name, style: Theme.of(context).textTheme.titleLarge))]),
          const SizedBox(height: 20), Text('$count 个演示会话'),
          const SizedBox(height: 8), const Text('示例机器 · 未建立真实连接'),
          const SizedBox(height: 18), OutlinedButton(onPressed: () => setState(() { _machine = name; _tab = 0; }), child: const Text('查看会话')),
        ],
      ))));
    });
  }
}

class SessionCard extends StatelessWidget {
  const SessionCard({super.key, required this.session, required this.onTap});
  final SessionView session;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Card(child: InkWell(
    borderRadius: BorderRadius.circular(24), onTap: onTap,
    child: Padding(padding: const EdgeInsets.all(18), child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Container(width: 44, height: 44, decoration: BoxDecoration(color: Theme.of(context).colorScheme.primary, borderRadius: BorderRadius.circular(15)),
        child: Icon(Icons.terminal_rounded, color: Theme.of(context).colorScheme.onPrimary)),
      const SizedBox(width: 14), Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(session.agent, style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 4), Text('${session.project} · ${session.machine}', style: Theme.of(context).textTheme.bodySmall),
        const SizedBox(height: 12), Text(session.summary, maxLines: 2, overflow: TextOverflow.ellipsis),
        const SizedBox(height: 12), PhaseBadge(session: session),
      ])),
    ])),
  ));
}

class SessionPage extends StatefulWidget {
  const SessionPage({super.key, required this.repository, required this.sessionId});
  final DemoRepository repository;
  final String sessionId;

  @override
  State<SessionPage> createState() => _SessionPageState();
}

class _SessionPageState extends State<SessionPage> {
  final _scroll = ScrollController();
  bool _newOutput = false;
  late int _messageCount;

  @override
  void initState() {
    super.initState();
    _messageCount = widget.repository.session(widget.sessionId).messages.length;
    widget.repository.watch(widget.sessionId).addListener(_onChange);
  }

  void _onChange() {
    final count = widget.repository.session(widget.sessionId).messages.length;
    if (count == _messageCount) return;
    _messageCount = count;
    final follow = !_scroll.hasClients || _scroll.position.extentAfter < 100;
    if (!follow) { setState(() => _newOutput = true); return; }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
  }

  @override
  void dispose() {
    widget.repository.watch(widget.sessionId).removeListener(_onChange);
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<SessionView>(
    valueListenable: widget.repository.watch(widget.sessionId),
    builder: (context, session, _) => Scaffold(
      appBar: AppBar(title: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(session.project), Text('${session.agent} · ${session.machine}', style: Theme.of(context).textTheme.bodySmall),
      ])),
      body: SafeArea(top: false, child: Column(children: [
        ConnectionBanner(repository: widget.repository),
        Padding(padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10), child: Row(children: [
          PhaseBadge(session: session), const SizedBox(width: 12), Flexible(child: Text(switch (session.access) {
            AccessMode.managed => '演示：受管执行', AccessMode.attached => '演示：附着执行', AccessMode.history => '历史导入 · 只读',
          }, style: Theme.of(context).textTheme.bodySmall)),
        ])),
        Expanded(child: ListView.builder(controller: _scroll, padding: const EdgeInsets.all(20), itemCount: session.messages.length,
          itemBuilder: (context, index) => MessageCard(key: ValueKey(session.messages[index].id), message: session.messages[index], agent: session.agent))),
        if (_newOutput) TextButton.icon(onPressed: () {
          _scroll.jumpTo(_scroll.position.maxScrollExtent);
          setState(() => _newOutput = false);
        }, icon: const Icon(Icons.arrow_downward_rounded), label: const Text('有新输出')),
        if (session.request case final request?)
          if (request.state != DecisionState.resolved) Padding(padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8), child: SizedBox(width: double.infinity,
            child: OutlinedButton.icon(icon: const Icon(Icons.task_alt_rounded),
              label: Text(request.state == DecisionState.queued ? '已提交，等待原生端确认' : request.prompt),
              onPressed: () => Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => RequestPage(
                repository: widget.repository, sessionId: session.id, expectedEpoch: session.runtimeEpoch, expectedRequest: request,
              ))),
            ),
          )),
        if (session.writable) PromptComposer(key: ValueKey('composer-${session.id}'), repository: widget.repository, sessionId: session.id)
        else const Padding(padding: EdgeInsets.all(20), child: Text('这是历史记录。恢复会创建新的执行代次；当前演示不提供恢复。')),
      ])),
    ),
  );
}

class PromptComposer extends StatefulWidget {
  const PromptComposer({super.key, required this.repository, required this.sessionId});
  final DemoRepository repository;
  final String sessionId;
  @override
  State<PromptComposer> createState() => _PromptComposerState();
}

class _PromptComposerState extends State<PromptComposer> {
  late final _controller = TextEditingController(text: widget.repository.drafts[widget.sessionId] ?? '');
  String? _error;

  void _send() {
    if (_controller.value.composing.isValid && !_controller.value.composing.isCollapsed) return;
    try {
      widget.repository.sendPrompt(widget.sessionId, _controller.text);
      _controller.clear();
      setState(() => _error = null);
    } on StateError catch (error) { setState(() => _error = error.message); }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Padding(padding: const EdgeInsets.fromLTRB(16, 4, 16, 12), child: Column(children: [
    if (_error != null) Padding(padding: const EdgeInsets.only(bottom: 8), child: FeedbackPanel(_error!, error: true)),
    Focus(onKeyEvent: (_, event) {
      if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.enter && (HardwareKeyboard.instance.isControlPressed || HardwareKeyboard.instance.isMetaPressed)) {
        _send(); return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }, child: TextField(controller: _controller, minLines: 2, maxLines: 5, maxLength: 4096,
      textInputAction: TextInputAction.newline,
      onChanged: (value) => widget.repository.drafts[widget.sessionId] = value,
      decoration: InputDecoration(hintText: '继续描述你的想法…', counterText: '',
        suffixIcon: ValueListenableBuilder<bool>(valueListenable: widget.repository.online, builder: (context, online, _) => IconButton.filled(
          tooltip: '发送演示提示词', onPressed: online ? _send : null, icon: const Icon(Icons.arrow_upward_rounded),
        )),
      ),
    )),
    const SizedBox(height: 6), const Text('演示模式 · 不执行真实提示词', style: TextStyle(fontSize: 12)),
  ]));
}

class RequestPage extends StatefulWidget {
  const RequestPage({super.key, required this.repository, required this.sessionId, required this.expectedEpoch, required this.expectedRequest});
  final DemoRepository repository;
  final String sessionId;
  final String expectedEpoch;
  final RequestView expectedRequest;
  @override
  State<RequestPage> createState() => _RequestPageState();
}

class _RequestPageState extends State<RequestPage> {
  String? _answer;
  String? _error;
  Timer? _expiry;

  @override
  void initState() {
    super.initState();
    final remaining = widget.expectedRequest.expiresAt.difference(DateTime.now());
    if (!remaining.isNegative) _expiry = Timer(remaining, () { if (mounted) setState(() {}); });
  }

  void _submit(bool approve) {
    try {
      widget.repository.submitDecision(sessionId: widget.sessionId, epoch: widget.expectedEpoch,
        requestId: widget.expectedRequest.id, revision: widget.expectedRequest.revision,
        approve: approve, answer: _answer);
      setState(() => _error = null);
    } on StateError catch (error) { setState(() => _error = error.message); }
  }

  @override
  void dispose() { _expiry?.cancel(); super.dispose(); }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<SessionView>(
    valueListenable: widget.repository.watch(widget.sessionId),
    builder: (context, session, _) => ValueListenableBuilder<bool>(
      valueListenable: widget.repository.online,
      builder: (context, online, _) {
        final request = widget.expectedRequest;
        final current = session.request;
        final stale = session.runtimeEpoch != widget.expectedEpoch || current?.id != request.id || current?.revision != request.revision;
        final resolved = !stale && current?.state == DecisionState.resolved;
        final queued = !stale && current?.state == DecisionState.queued;
        final expired = !DateTime.now().isBefore(request.expiresAt);
        final enabled = online && !stale && !resolved && !queued && !expired;
        final status = stale ? '请求已经变化。请返回会话查看最新状态。'
          : resolved ? '此请求已处理。旧提醒不会再次执行操作。'
          : queued ? '已提交，等待原生端确认。电脑端确认后才会继续。'
          : expired ? '请求已过期，不能使用这个旧请求继续操作。'
          : !online ? '手机已离线。恢复连接并刷新当前请求后才能提交。' : null;
        return Scaffold(
          appBar: AppBar(title: Text(request.type == RequestType.approval ? '确认操作' : '回答问题')),
          body: SafeArea(top: false, child: Column(children: [
            Expanded(child: ListView(padding: const EdgeInsets.all(24), children: [
              const Text('演示请求 · 未连接真实 Agent', style: TextStyle(fontSize: 13)),
              const SizedBox(height: 22), Text(request.prompt, style: Theme.of(context).textTheme.headlineSmall),
              const SizedBox(height: 20),
              Card(child: Padding(padding: const EdgeInsets.all(18), child: Column(children: [
                _ContextRow('机器', session.machine), _ContextRow('项目', session.project),
                _ContextRow('Agent', session.agent), const _ContextRow('范围', '仅此请求'),
              ]))),
              const SizedBox(height: 24),
              Row(children: [Text(request.type == RequestType.approval ? '将要执行' : '选择答案', style: Theme.of(context).textTheme.titleMedium),
                IconButton(tooltip: '操作范围说明', onPressed: () => showDialog<void>(context: context, builder: (context) => AlertDialog(
                  title: const Text('仅作用于当前请求'), content: const Text('操作绑定会话、执行代次、请求与版本。通知本身不授予权限。'),
                  actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('知道了'))],
                )), icon: const Icon(Icons.info_outline_rounded, size: 19)),
              ]),
              if (request.command case final command?) CodeBlock(command),
              if (request.type == RequestType.input) Wrap(spacing: 8, runSpacing: 8, children: request.choices.map((choice) => ChoiceChip(
                label: Text(choice), selected: _answer == choice, onSelected: enabled ? (_) => setState(() => _answer = choice) : null,
              )).toList()),
              const SizedBox(height: 20),
              const Text('请确认上述机器、项目与操作内容。提交结果和电脑实际执行结果会分别显示。'),
              if (status != null) Padding(padding: const EdgeInsets.only(top: 20), child: FeedbackPanel(status)),
              if (_error != null) Padding(padding: const EdgeInsets.only(top: 12), child: FeedbackPanel(_error!, error: true)),
            ])),
            Padding(padding: const EdgeInsets.fromLTRB(24, 12, 24, 20), child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              if (!resolved && !stale) FilledButton(onPressed: enabled && (request.type == RequestType.approval || _answer != null) ? () => _submit(true) : null,
                child: Text(queued ? '等待原生端确认' : request.type == RequestType.approval ? '同意本次操作' : '提交回答')),
              if (request.type == RequestType.approval && !resolved && !stale) ...[
                const SizedBox(height: 10), OutlinedButton(onPressed: enabled ? () => _submit(false) : null, child: const Text('拒绝')),
              ],
              if (resolved || stale) FilledButton(onPressed: () => Navigator.of(context).pushReplacement<void, void>(MaterialPageRoute(builder: (_) => SessionPage(
                repository: widget.repository, sessionId: session.id,
              ))), child: const Text('查看会话')),
            ])),
          ])),
        );
      },
    ),
  );
}

class _ContextRow extends StatelessWidget {
  const _ContextRow(this.label, this.value);
  final String label;
  final String value;
  @override
  Widget build(BuildContext context) => Padding(padding: const EdgeInsets.symmetric(vertical: 8), child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
    SizedBox(width: 64, child: Text(label, style: Theme.of(context).textTheme.bodySmall)),
    Expanded(child: Text(value, textAlign: TextAlign.end)),
  ]));
}

class ConnectionBanner extends StatelessWidget {
  const ConnectionBanner({super.key, required this.repository});
  final DemoRepository repository;
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(valueListenable: repository.online, builder: (context, online, _) => Container(
    width: double.infinity, padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
    color: Theme.of(context).colorScheme.secondaryContainer.withValues(alpha: .35),
    child: Text(online ? '演示模式 · 本地示例数据' : '手机已离线 · 电脑任务继续，内容可能不是最新', style: const TextStyle(fontSize: 13)),
  ));
}

class PhaseBadge extends StatelessWidget {
  const PhaseBadge({super.key, required this.session});
  final SessionView session;
  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
    decoration: BoxDecoration(color: session.needsAttention ? RoveTheme.lime : Theme.of(context).colorScheme.surfaceContainerHighest, borderRadius: BorderRadius.circular(10)),
    child: Text(session.request?.state == DecisionState.queued ? '等待原生确认' : session.phase.label,
      style: TextStyle(fontSize: 12, color: session.needsAttention ? RoveTheme.ink : Theme.of(context).colorScheme.onSurface)),
  );
}

class MessageCard extends StatelessWidget {
  const MessageCard({super.key, required this.message, required this.agent});
  final MessageView message;
  final String agent;
  @override
  Widget build(BuildContext context) => Padding(padding: EdgeInsets.only(bottom: 24, left: message.user ? 24 : 0), child: Container(
    padding: message.user ? const EdgeInsets.all(18) : EdgeInsets.zero,
    decoration: message.user ? BoxDecoration(color: Theme.of(context).colorScheme.surfaceContainerHighest, borderRadius: BorderRadius.circular(22)) : null,
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (!message.user) Padding(padding: const EdgeInsets.only(bottom: 8), child: Text(agent, style: Theme.of(context).textTheme.labelMedium)),
      SelectableText(message.text, style: Theme.of(context).textTheme.bodyLarge),
      if (message.code case final code?) Padding(padding: const EdgeInsets.only(top: 14), child: CodeBlock(code)),
    ]),
  ));
}

class CodeBlock extends StatelessWidget {
  const CodeBlock(this.code, {super.key});
  final String code;
  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity, padding: const EdgeInsets.all(18),
    constraints: const BoxConstraints(maxHeight: 240),
    decoration: BoxDecoration(color: const Color(0xFF1D342B), borderRadius: BorderRadius.circular(18)),
    child: SingleChildScrollView(child: SelectableText(code, style: const TextStyle(color: Color(0xFFE7F2DF), fontFamily: 'monospace', fontSize: 14, height: 1.7))),
  );
}

class FeedbackPanel extends StatelessWidget {
  const FeedbackPanel(this.text, {super.key, this.error = false});
  final String text;
  final bool error;
  @override
  Widget build(BuildContext context) => Semantics(liveRegion: true, child: Container(
    width: double.infinity, padding: const EdgeInsets.all(16),
    decoration: BoxDecoration(color: error ? Theme.of(context).colorScheme.errorContainer : Theme.of(context).colorScheme.secondaryContainer.withValues(alpha: .4), borderRadius: BorderRadius.circular(16)),
    child: Text(text, style: TextStyle(color: error ? Theme.of(context).colorScheme.onErrorContainer : Theme.of(context).colorScheme.onSurface)),
  ));
}

class EmptyState extends StatelessWidget {
  const EmptyState({super.key, required this.title, required this.detail});
  final String title;
  final String detail;
  @override
  Widget build(BuildContext context) => Padding(padding: const EdgeInsets.all(32), child: Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
    const Icon(Icons.task_alt_rounded, size: 36), const SizedBox(height: 20),
    Text(title, style: Theme.of(context).textTheme.titleLarge, textAlign: TextAlign.center),
    const SizedBox(height: 10), Text(detail, textAlign: TextAlign.center),
  ])));
}
