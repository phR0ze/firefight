import 'package:firefight/api/stores.dart';
import 'package:firefight/client/host_page.dart';
import 'package:firefight/theme.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('has no settings: the agent runs the display', (tester) async {
    // Port 1 on loopback refuses connections.
    await tester.pumpWidget(MaterialApp(theme: buildTheme(), home: const HostPage(agentPort: 1)));
    expect(find.byTooltip('Settings'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  test('only newly firing runs of focus-on-fire tasks bring the display forward', () {
    Map<String, dynamic> task(String id, {required bool focus}) => {
      'id': id,
      'name': id,
      'kind': {'type': 'countdown', 'duration_secs': 60},
      'focus_on_fire': focus,
    };
    Map<String, dynamic> run(String taskId, String state) => {
      'run_id': 'run-$taskId',
      'task_id': taskId,
      'state': state,
      'ends_at': null,
      'remaining_ms': 0,
      'total_ms': 60000,
    };
    AgentStore storeWith(List<Map<String, dynamic>> runs) => AgentStore(port: 1)
      ..onEvent({
        'type': 'state',
        'status': 'approved',
        'host_id': 'c',
        'name': 'n',
        'tasks': [task('loud', focus: true), task('quiet', focus: false)],
        'runs': runs,
        'server_now': DateTime.utc(2026).toIso8601String(),
      });

    expect(firingNeedsFocus(storeWith([run('quiet', 'firing')]), {}), isFalse);
    expect(firingNeedsFocus(storeWith([run('loud', 'running')]), {}), isFalse);
    expect(firingNeedsFocus(storeWith([run('loud', 'firing')]), {}), isTrue);
    expect(firingNeedsFocus(storeWith([run('loud', 'firing')]), {'run-loud'}), isFalse, reason: 'alerts once');
  });
}
