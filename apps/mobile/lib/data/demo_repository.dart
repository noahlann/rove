import 'dart:async';

import 'package:flutter/foundation.dart';

import '../domain/view_models.dart';

/// Explicit design fixtures. This class never connects to or executes an agent.
class DemoRepository {
  DemoRepository() {
    final deadline = DateTime.now().add(const Duration(hours: 1));
    final fixtures = [
      SessionView(
        id: 'codex-rove', runtimeEpoch: 'demo-1', project: 'rove',
        agent: 'Codex', machine: '工作站', summary: '验证事件状态与审批一致性',
        phase: SessionPhase.waitingApproval,
        request: RequestView(id: 'approval-1', revision: 1, type: RequestType.approval,
          prompt: '运行核心状态机测试', command: 'cargo test -p rove-core', expiresAt: deadline),
        messages: const [
          MessageView('m1', '补齐审批的重复提交与执行代次校验。', user: true),
          MessageView('m2', '已整理状态转换。接下来运行核心测试，需要你确认本次命令。', code: 'cargo test -p rove-core'),
        ],
      ),
      const SessionView(
        id: 'claude-api', runtimeEpoch: 'demo-2', project: 'api-gateway',
        agent: 'Claude Code', machine: '工作站', summary: '整理错误响应与重试边界',
        phase: SessionPhase.running, access: AccessMode.attached,
        messages: [MessageView('m3', '正在检查请求重试边界。这里是演示记录，不会调用真实工具。')],
      ),
      SessionView(
        id: 'opencode-docs', runtimeEpoch: 'demo-3', project: 'docs-site',
        agent: 'OpenCode', machine: '工作站', summary: '需要确认历史保留策略',
        phase: SessionPhase.waitingInput,
        request: RequestView(id: 'question-1', revision: 1, type: RequestType.input,
          prompt: '会话输出默认保留多久？', choices: const ['7 天', '30 天', '手动清理'], expiresAt: deadline),
        messages: const [MessageView('m4', '文档已更新，需要你选择默认保留范围。')],
      ),
      const SessionView(
        id: 'history-build', runtimeEpoch: 'history', project: 'build-tools',
        agent: 'Codex', machine: '便携电脑', summary: '构建脚本检查完成',
        phase: SessionPhase.idle, access: AccessMode.history,
        messages: [MessageView('m5', '历史导入：构建脚本检查已完成。没有附着运行中的执行。')],
      ),
    ];
    for (final session in fixtures) {
      _sessions[session.id] = ValueNotifier(session);
    }
    summaries.value = List.unmodifiable(fixtures);
  }

  final online = ValueNotifier(true);
  final summaries = ValueNotifier<List<SessionView>>(const []);
  final Map<String, ValueNotifier<SessionView>> _sessions = {};
  final Map<String, String> drafts = {};
  final Set<Timer> _timers = {};
  var _serial = 0;
  bool _disposed = false;

  ValueListenable<SessionView> watch(String id) => _sessions[id]!;
  SessionView session(String id) => _sessions[id]!.value;

  void _publish(SessionView session) {
    if (_disposed) return;
    _sessions[session.id]!.value = session;
    summaries.value = List.unmodifiable(_sessions.values.map((value) => value.value));
  }

  void setOnline(bool value) => online.value = value;

  void submitDecision({required String sessionId, required String epoch, required String requestId, required int revision, required bool approve, String? answer}) {
    final current = session(sessionId);
    final request = current.request;
    if (!online.value) throw StateError('手机已离线，恢复连接后再提交。');
    if (current.runtimeEpoch != epoch || request == null || request.id != requestId || request.revision != revision) {
      throw StateError('请求已经变化，请刷新后查看。');
    }
    if (request.state != DecisionState.open) throw StateError('此请求已提交或处理。');
    if (!DateTime.now().isBefore(request.expiresAt)) throw StateError('请求已过期。');
    if (request.type == RequestType.input && !request.choices.contains(answer)) throw StateError('请选择一个答案。');
    _publish(current.copyWith(request: request.withState(DecisionState.queued)));
    late final Timer timer;
    timer = Timer(const Duration(milliseconds: 1300), () {
      _timers.remove(timer);
      final fresh = session(sessionId);
      if (fresh.runtimeEpoch != epoch || fresh.request?.id != requestId || fresh.request?.state != DecisionState.queued) return;
      _publish(fresh.copyWith(
        phase: SessionPhase.running,
        request: request.withState(DecisionState.resolved),
        messages: List.unmodifiable([...fresh.messages, MessageView('demo-${_serial++}',
          request.type == RequestType.input ? '演示：已收到回答“$answer”，继续处理。' : approve ? '演示：原生端已确认本次审批，继续执行。' : '演示：原生端已收到拒绝，将调整方案。')]),
      ));
    });
    _timers.add(timer);
  }

  void sendPrompt(String sessionId, String text) {
    final current = session(sessionId);
    if (!online.value) throw StateError('手机已离线，草稿已保留。');
    if (!current.writable) throw StateError('这是只读历史。');
    if (current.request?.state == DecisionState.open || current.request?.state == DecisionState.queued) {
      throw StateError('请先处理当前请求。');
    }
    if (text.trim().isEmpty || text.length > 4096) throw StateError('请输入 1–4096 个字符。');
    final messages = [...current.messages,
      MessageView('demo-${_serial++}', text.trim(), user: true),
      MessageView('demo-${_serial++}', '演示：提示词已接收。真实 Agent 适配器尚未接入。'),
    ];
    _publish(current.copyWith(messages: List.unmodifiable(messages.length > 80 ? messages.sublist(messages.length - 80) : messages)));
    drafts.remove(sessionId);
  }

  void resolveOnComputer(String sessionId) {
    final current = session(sessionId);
    if (current.request case final request?) {
      _publish(current.copyWith(phase: SessionPhase.running, request: request.withState(DecisionState.resolved)));
    }
  }

  void dispose() {
    _disposed = true;
    for (final timer in _timers) { timer.cancel(); }
    for (final value in _sessions.values) { value.dispose(); }
    online.dispose();
    summaries.dispose();
  }
}
