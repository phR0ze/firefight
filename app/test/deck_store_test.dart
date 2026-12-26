import 'package:firefight/api/admin_api.dart';
import 'package:firefight/api/stores.dart';
import 'package:firefight/deck/host_card.dart';
import 'package:firefight/models.dart';
import 'package:firefight/theme.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> run(String taskId, String state, {String runId = 'r', int remainingMs = 60000}) => {
  'run_id': runId,
  'task_id': taskId,
  'state': state,
  'ends_at': null,
  'remaining_ms': remainingMs,
  'total_ms': 60000,
};

void main() {
  test('hosts follow their own run when they have one, else the shared run', () {
    final store = DeckStore(server: 'unused:1', token: 't');
    addTearDown(store.dispose);
    store.onEvent({
      'type': 'snapshot',
      'tasks': <dynamic>[],
      'runs': [run('t', 'idle')],
      'host_runs': [
        {'host_id': 'a', 'run': run('t', 'paused', runId: 'ra')},
      ],
      'hosts': <dynamic>[],
    });
    expect(store.runFor('a', 't')?.state, RunState.paused);
    expect(store.runFor('b', 't')?.state, RunState.idle);
    expect(store.separateCount('t'), 1);

    store.onEvent({'type': 'host_run_update', 'host_id': 'b', 'run': run('t', 'running', runId: 'rb')});
    expect(store.runFor('b', 't')?.state, RunState.running);
    expect(store.separateCount('t'), 2);

    store.onEvent({'type': 'host_run_removed', 'host_id': 'a', 'task_id': 't'});
    expect(store.runFor('a', 't')?.state, RunState.idle);
    expect(store.hostRuns.containsKey('a'), isFalse);

    store.onEvent({'type': 'host_deleted', 'id': 'b'});
    expect(store.separateCount('t'), 0);
  });

  testWidgets("a host's own running tasks can be paused and reset from its card", (tester) async {
    final store = DeckStore(server: 'unused:1', token: 't');
    addTearDown(store.dispose);
    store.onEvent({
      'type': 'snapshot',
      'tasks': [TaskDef(id: 't', name: 'Alpha', kind: const Countdown(Duration(minutes: 1))).toJson()],
      'runs': [run('t', 'idle')],
      'host_runs': [
        {
          'host_id': 'a',
          'run': {
            ...run('t', 'running', runId: 'ra'),
            'ends_at': DateTime.now().toUtc().add(const Duration(minutes: 1)).toIso8601String(),
          },
        },
      ],
      'hosts': [
        {
          'id': 'a',
          'name': 'A',
          'hostname': 'host',
          'status': 'approved',
          'online': true,
          'last_seen': null,
          'assigned_tasks': ['t'],
          'last_result': null,
        },
      ],
    });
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
    IconButton button(String tooltip) =>
        tester.widget<IconButton>(find.ancestor(of: find.byTooltip(tooltip), matching: find.byType(IconButton)).first);
    expect(find.byTooltip("Start this host's tasks"), findsNothing, reason: 'play turned into pause');
    expect(button("Pause this host's tasks").onPressed, isNotNull);
    expect(button("Reset this host's tasks").onPressed, isNotNull);
  });

  testWidgets("a host's card toggles log in/out and lock/unlock with its screen", (tester) async {
    final store = DeckStore(server: 'unused:1', token: 't');
    addTearDown(store.dispose);
    Map<String, dynamic> host({Map<String, dynamic>? screen, bool online = true}) => {
      'id': 'a',
      'name': 'A',
      'hostname': 'host',
      'status': 'approved',
      'online': online,
      'last_seen': null,
      'assigned_tasks': <dynamic>[],
      'last_result': null,
      'screen': screen,
    };
    store.onEvent({
      'type': 'snapshot',
      'tasks': <dynamic>[],
      'runs': <dynamic>[],
      'host_runs': <dynamic>[],
      'hosts': [
        host(screen: {'logged_in': false, 'locked': false, 'can_login': true}),
      ],
    });
    // Rebuilt by hand: the store only notifies listeners for events from its socket.
    Future<void> show() => tester.pumpWidget(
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
    await show();
    IconButton button(String tooltip) =>
        tester.widget<IconButton>(find.ancestor(of: find.byTooltip(tooltip), matching: find.byType(IconButton)).first);
    expect(button("Start this host's tasks").onPressed, isNull, reason: 'no tasks');
    IconData? icon(String tooltip) => (button(tooltip).icon as Icon).icon;
    expect(button('Logged out — log in').onPressed, isNotNull);
    expect(icon('Logged out — log in'), Icons.person_off_rounded);
    expect(button('Nobody logged in').onPressed, isNull, reason: 'nobody to lock');
    expect(icon('Nobody logged in'), Icons.no_encryption_rounded);
    expect(find.byTooltip('Hold to shut down'), findsOneWidget);

    void update(Map<String, dynamic> c) => store.onEvent({'type': 'host_updated', 'host': c});
    update(host(screen: {'logged_in': true, 'locked': true, 'can_login': true}));
    await show();
    expect(find.byTooltip('Logged out — log in'), findsNothing);
    expect(button('Logged in — log out').onPressed, isNotNull);
    expect(icon('Logged in — log out'), Icons.person_rounded);
    expect(button('Locked — unlock').onPressed, isNotNull);
    expect(button('Locked — unlock').color, Palette.amber);

    update(host(screen: {'logged_in': true, 'locked': false, 'can_login': true}));
    await show();
    expect(button('Unlocked — lock').onPressed, isNotNull);
    expect(icon('Unlocked — lock'), Icons.lock_open_rounded);
    expect(button('Unlocked — lock').color, Palette.green);

    update(host(online: false));
    await show();
    expect(button('Logged out').onPressed, isNull);
    expect(button('Nobody logged in').onPressed, isNull);
    expect(find.byTooltip('Shut down'), findsOneWidget, reason: 'disabled, so no hold hint');
  });

  testWidgets('shutting a host down takes a hold, not a tap', (tester) async {
    final sent = <String>[];
    final api = AdminApi(
      server: 'unused:1',
      token: 't',
      client: MockClient((req) async {
        sent.add('${req.method} ${req.url.path}');
        return http.Response('', 202);
      }),
    );
    final store = DeckStore(server: 'unused:1', token: 't');
    addTearDown(store.dispose);
    store.onEvent({
      'type': 'snapshot',
      'tasks': <dynamic>[],
      'runs': <dynamic>[],
      'host_runs': <dynamic>[],
      'hosts': [
        {
          'id': 'a',
          'name': 'A',
          'hostname': 'host',
          'status': 'approved',
          'online': true,
          'last_seen': null,
          'assigned_tasks': <dynamic>[],
          'last_result': null,
          'screen': {'logged_in': true, 'locked': false, 'can_login': true},
        },
      ],
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: Scaffold(
          body: HostsPanel(store: store, api: api),
        ),
      ),
    );
    final power = find.byTooltip('Hold to shut down');

    await tester.tap(power);
    await tester.pump(const Duration(seconds: 2));
    expect(sent, isEmpty, reason: 'a tap only shows the hint');

    final scroll = await tester.startGesture(tester.getCenter(power));
    await tester.pump();
    await tester.pump(holdToShutDown * 0.3);
    await scroll.moveBy(const Offset(0, -40));
    await tester.pump(holdToShutDown * 2);
    await scroll.up();
    expect(sent, isEmpty, reason: 'moving off, e.g. to scroll, cancels');

    final hold = await tester.startGesture(tester.getCenter(power));
    await tester.pump(); // starts the ring's animation clock
    await tester.pump(holdToShutDown * 0.6);
    expect(sent, isEmpty);
    await tester.pump(holdToShutDown * 0.5);
    await hold.up();
    await tester.pump(const Duration(seconds: 2));
    expect(sent, ['POST /api/admin/hosts/a/shutdown']);
  });

  testWidgets("a task chip opens a panel to adjust the host's run", (tester) async {
    final store = DeckStore(server: 'unused:1', token: 't');
    addTearDown(store.dispose);
    store.onEvent({
      'type': 'snapshot',
      'tasks': [
        TaskDef(id: 'f', name: 'Firing', kind: const Countdown(Duration(minutes: 1))).toJson(),
        TaskDef(id: 'i', name: 'Idle', kind: const Countdown(Duration(minutes: 1))).toJson(),
        TaskDef(id: 'l', name: 'Long', kind: const Countdown(Duration(minutes: 3))).toJson(),
        TaskDef(id: 's', name: 'Sched', kind: const AtTime((hour: 9, minute: 0), RepeatDaily())).toJson(),
      ],
      'runs': [
        run('f', 'idle'),
        run('i', 'idle'),
        run('l', 'idle', remainingMs: 180000),
        run('s', 'idle', remainingMs: 0),
      ],
      // Only this host's own copies are firing and shortened.
      'host_runs': [
        {'host_id': 'a', 'run': run('f', 'firing', runId: 'rf', remainingMs: 0)},
        {'host_id': 'a', 'run': run('l', 'idle', runId: 'rl', remainingMs: 120000)},
      ],
      'hosts': [
        {
          'id': 'a',
          'name': 'A',
          'hostname': 'host',
          'status': 'approved',
          'online': true,
          'last_seen': null,
          'assigned_tasks': ['f', 'i', 'l', 's'],
          'last_result': null,
        },
      ],
    });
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
    bool enabled(String text) => tester
        .widget<ButtonStyleButton>(
          find.ancestor(of: find.text(text), matching: find.byWidgetPredicate((w) => w is ButtonStyleButton)),
        )
        .enabled;
    final timeBox = find.byKey(const ValueKey('adjust-time'));
    Future<void> open(String chip) async {
      await tester.tap(find.widgetWithText(InputChip, chip));
      await tester.pumpAndSettle();
    }

    Future<void> close() async {
      await tester.tapAt(Offset.zero);
      await tester.pumpAndSettle();
    }

    await open('Firing');
    expect(find.text('Snooze'), findsOneWidget);
    expect(enabled('+1m'), isTrue);
    expect(enabled('+5m'), isTrue);
    expect(enabled('−1m'), isFalse);
    expect(enabled('Dismiss'), isTrue);
    expect(timeBox, findsNothing, reason: 'a firing task is snoozed, not set');
    await close();

    await open('Idle');
    expect(enabled('Reset'), isFalse);
    expect(enabled('+1m'), isTrue);
    expect(enabled('−1m'), isFalse, reason: 'would leave no time');
    expect(enabled('Start'), isTrue);
    await tester.tap(timeBox);
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      '01:00',
      reason: 'typing starts from the time left',
    );
    await tester.enterText(find.byType(TextField), 'soon');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.textContaining('Type minutes'), findsOneWidget);
    // The ✓ button checks the input the same way, and ✕ backs out of typing.
    await tester.tap(find.byTooltip('Set time left'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Type minutes'), findsOneWidget);
    await tester.tap(find.byTooltip('Cancel'));
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    expect(find.textContaining('Type minutes'), findsNothing);
    expect(timeBox, findsOneWidget);
    await close();

    await open('Long');
    expect(enabled('Reset'), isTrue, reason: 'idle but its time was changed');
    expect(enabled('−1m'), isTrue);
    expect(enabled('−5m'), isFalse);
    await close();

    await open('Sched');
    expect(enabled('Reset'), isFalse);
    expect(enabled('+1m'), isFalse, reason: 'scheduled tasks only snooze while firing');
    expect(enabled('−1m'), isFalse);
    expect(enabled('Arm'), isTrue);
    expect(timeBox, findsNothing);
    await close();
  });

  test('snapshot from a server without per-host runs', () {
    final store = DeckStore(server: 'unused:1', token: 't');
    addTearDown(store.dispose);
    store.onEvent({
      'type': 'snapshot',
      'tasks': <dynamic>[],
      'runs': [run('t', 'running')],
      'hosts': <dynamic>[],
    });
    expect(store.runFor('a', 't')?.state, RunState.running);
  });
}
