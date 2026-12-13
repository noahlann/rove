import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rove/app.dart';
import 'package:rove/data/demo_repository.dart';
import 'package:rove/domain/view_models.dart';
import 'package:rove/features/workspace.dart';

void main() {
  testWidgets('queued approval remains waiting until simulated native confirmation', (tester) async {
    final repository = DemoRepository();
    addTearDown(repository.dispose);
    repository.submitDecision(sessionId: 'codex-rove', epoch: 'demo-1', requestId: 'approval-1', revision: 1, approve: true);
    expect(repository.session('codex-rove').phase, SessionPhase.waitingApproval);
    expect(repository.session('codex-rove').request!.state, DecisionState.queued);
    expect(() => repository.submitDecision(sessionId: 'codex-rove', epoch: 'demo-1', requestId: 'approval-1', revision: 1, approve: true), throwsStateError);
    await tester.pump(const Duration(milliseconds: 1400));
    expect(repository.session('codex-rove').phase, SessionPhase.running);
    expect(repository.session('codex-rove').request!.state, DecisionState.resolved);
  });

  testWidgets('opening a resolved request never offers another approval', (tester) async {
    final repository = DemoRepository();
    addTearDown(repository.dispose);
    await tester.pumpWidget(RoveApp(repository: repository));
    await tester.tap(find.text('待处理').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('运行核心状态机测试'));
    await tester.pumpAndSettle();
    expect(find.byType(RequestPage), findsOneWidget);
    repository.resolveOnComputer('codex-rove');
    await tester.pump();
    expect(find.text('同意本次操作'), findsNothing);
    expect(find.text('查看会话'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  test('offline and stale execution do not consume a pending request', () {
    final repository = DemoRepository();
    addTearDown(repository.dispose);
    repository.setOnline(false);
    expect(() => repository.submitDecision(sessionId: 'codex-rove', epoch: 'demo-1', requestId: 'approval-1', revision: 1, approve: true), throwsStateError);
    repository.setOnline(true);
    expect(() => repository.submitDecision(sessionId: 'codex-rove', epoch: 'old-runtime', requestId: 'approval-1', revision: 1, approve: true), throwsStateError);
    expect(repository.session('codex-rove').request!.state, DecisionState.open);
  });
}
