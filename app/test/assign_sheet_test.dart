import 'package:firefight/api/admin_api.dart';
import 'package:firefight/api/stores.dart';
import 'package:firefight/deck/host_card.dart';
import 'package:firefight/models.dart';
import 'package:firefight/theme.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('assign sheet toggles tasks and returns them in deck order', (tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final tasks = [
      TaskDef(id: 'a', name: 'Alpha', kind: const Countdown(Duration(minutes: 1))),
      TaskDef(id: 'b', name: 'Bravo', kind: const Countdown(Duration(minutes: 2))),
      TaskDef(id: 'c', name: 'Charlie', kind: const Countdown(Duration(minutes: 3))),
    ];
    const host = HostView(
      id: 'x',
      name: 'Test box',
      hostname: 'host',
      status: HostStatus.approved,
      online: true,
      assignedTasks: ['c'],
    );
    List<String>? result;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: Builder(
          builder: (context) => Scaffold(
            body: FilledButton(
              onPressed: () async => result = await showModalBottomSheet<List<String>>(
                context: context,
                isScrollControlled: true,
                builder: (_) => AssignSheet(host: host, tasks: tasks),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('Tasks for Test box'), findsOneWidget);

    await tester.tap(find.text('Alpha'));
    await tester.tap(find.text('Charlie'));
    await tester.tap(find.text('Bravo'));
    await tester.pump();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(result, ['a', 'b']);
  });

  testWidgets('hosts panel fits a phone and offers Assign tasks', (tester) async {
    tester.view.physicalSize = const Size(360, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final store = DeckStore(server: 'unused:1', token: 't');
    addTearDown(store.dispose);
    store.tasks['a'] = TaskDef(id: 'a', name: 'Alpha', kind: const Countdown(Duration(minutes: 1)));
    store.hosts['x'] = const HostView(
      id: 'x',
      name: 'A host with a fairly long display name',
      hostname: 'host',
      status: HostStatus.approved,
      online: true,
      assignedTasks: ['a'],
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: Scaffold(
          body: HostsPanel(
            store: store,
            api: AdminApi(server: 'unused:1', token: 't'),
          ),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
    await tester.tap(find.byTooltip('More'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Assign tasks…'));
    await tester.pumpAndSettle();
    expect(find.text('Tasks for A host with a fairly long display name'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
