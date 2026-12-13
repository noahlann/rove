import 'package:flutter/foundation.dart';

enum SessionPhase { running, waitingApproval, waitingInput, idle, stopped }
enum RequestType { approval, input }
enum DecisionState { open, queued, resolved }
enum AccessMode { managed, attached, history }

extension SessionPhaseLabel on SessionPhase {
  String get label => switch (this) {
    SessionPhase.running => '执行中',
    SessionPhase.waitingApproval => '等待审批',
    SessionPhase.waitingInput => '等待回答',
    SessionPhase.idle => '本轮完成',
    SessionPhase.stopped => '已停止',
  };
}

@immutable
class RequestView {
  const RequestView({
    required this.id,
    required this.revision,
    required this.type,
    required this.prompt,
    required this.expiresAt,
    this.command,
    this.choices = const [],
    this.state = DecisionState.open,
  });
  final String id;
  final int revision;
  final RequestType type;
  final String prompt;
  final String? command;
  final List<String> choices;
  final DateTime expiresAt;
  final DecisionState state;

  RequestView withState(DecisionState next) => RequestView(
    id: id, revision: revision, type: type, prompt: prompt,
    expiresAt: expiresAt, command: command, choices: choices, state: next,
  );
}

@immutable
class MessageView {
  const MessageView(this.id, this.text, {this.user = false, this.code});
  final String id;
  final String text;
  final bool user;
  final String? code;
}

@immutable
class SessionView {
  const SessionView({
    required this.id,
    required this.runtimeEpoch,
    required this.project,
    required this.agent,
    required this.machine,
    required this.summary,
    required this.phase,
    required this.messages,
    this.access = AccessMode.managed,
    this.request,
  });
  final String id;
  final String runtimeEpoch;
  final String project;
  final String agent;
  final String machine;
  final String summary;
  final SessionPhase phase;
  final AccessMode access;
  final List<MessageView> messages;
  final RequestView? request;
  bool get needsAttention => request?.state == DecisionState.open;
  bool get writable => access != AccessMode.history;

  SessionView copyWith({SessionPhase? phase, List<MessageView>? messages, RequestView? request}) => SessionView(
    id: id, runtimeEpoch: runtimeEpoch, project: project, agent: agent,
    machine: machine, summary: summary, phase: phase ?? this.phase,
    access: access, messages: messages ?? this.messages, request: request ?? this.request,
  );
}

@immutable
class RequestLink {
  const RequestLink({required this.machineId, required this.sessionId, required this.runtimeEpoch, required this.requestId, required this.revision,this.historyGeneration,this.turnId});
  final String? historyGeneration, turnId;
  final String machineId;
  final String sessionId;
  final String runtimeEpoch;
  final String requestId;
  final int revision;
}
