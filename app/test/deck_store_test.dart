import 'package:firefight/api/admin_api.dart';
import 'package:firefight/api/stores.dart';
import 'package:firefight/deck/client_card.dart';
import 'package:firefight/models.dart';
import 'package:firefight/theme.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> run(String timerId, String state, {String runId = 'r', int remainingMs = 60000}) => {
  'run_id': runId,
  'timer_id': timerId,
  'state': state,
  'ends_at': null,
  'remaining_ms': remainingMs,
  'total_ms': 60000,
};

void main() {
  test('clients follow their own run when they have one, else the shared run', () {
    final store = DeckStore(server: 'unused:1', token: 't');
    addTearDown(store.dispose);
    store.onEvent({
      'type': 'snapshot',
      'timers': <dynamic>[],
      'runs': [run('t', 'idle')],
      'client_runs': [
        {'client_id': 'a', 'run': run('t', 'paused', runId: 'ra')},
      ],
      'clients': <dynamic>[],
    });
    expect(store.runFor('a', 't')?.state, RunState.paused);
    expect(store.runFor('b', 't')?.state, RunState.idle);
    expect(store.separateCount('t'), 1);

    store.onEvent({'type': 'client_run_update', 'client_id': 'b', 'run': run('t', 'running', runId: 'rb')});
    expect(store.runFor('b', 't')?.state, RunState.running);
    expect(store.separateCount('t'), 2);

    store.onEvent({'type': 'client_run_removed', 'client_id': 'a', 'timer_id': 't'});
    expect(store.runFor('a', 't')?.state, RunState.idle);
    expect(store.clientRuns.containsKey('a'), isFalse);

    store.onEvent({'type': 'client_deleted', 'id': 'b'});
    expect(store.separateCount('t'), 0);
  });

  testWidgets("a client's own running timers can be paused and reset from its card", (tester) async {
    final store = DeckStore(server: 'unused:1', token: 't');
    addTearDown(store.dispose);
    store.onEvent({
      'type': 'snapshot',
      'timers': [TimerDef(id: 't', name: 'Alpha', kind: const Countdown(Duration(minutes: 1))).toJson()],
      'runs': [run('t', 'idle')],
      'client_runs': [
        {
          'client_id': 'a',
          'run': {
            ...run('t', 'running', runId: 'ra'),
            'ends_at': DateTime.now().toUtc().add(const Duration(minutes: 1)).toIso8601String(),
          },
        },
      ],
      'clients': [
        {
          'id': 'a',
          'name': 'A',
          'hostname': 'host',
          'status': 'approved',
          'online': true,
          'last_seen': null,
          'assigned_timers': ['t'],
          'last_result': null,
        },
      ],
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: Scaffold(
          body: ClientsPanel(
            store: store,
            api: AdminApi(server: 'unused:1', token: 't'),
          ),
        ),
      ),
    );
    IconButton button(String tooltip) =>
        tester.widget<IconButton>(find.ancestor(of: find.byTooltip(tooltip), matching: find.byType(IconButton)).first);
    expect(find.byTooltip("Start this client's timers"), findsNothing, reason: 'play turned into pause');
    expect(button("Pause this client's timers").onPressed, isNotNull);
    expect(button("Reset this client's timers").onPressed, isNotNull);
  });

  testWidgets("a client's card toggles log in/out and lock/unlock with its screen", (tester) async {
    final store = DeckStore(server: 'unused:1', token: 't');
    addTearDown(store.dispose);
    Map<String, dynamic> client({Map<String, dynamic>? screen, bool online = true}) => {
      'id': 'a',
      'name': 'A',
      'hostname': 'host',
      'status': 'approved',
      'online': online,
      'last_seen': null,
      'assigned_timers': <dynamic>[],
      'last_result': null,
      'screen': screen,
    };
    store.onEvent({
      'type': 'snapshot',
      'timers': <dynamic>[],
      'runs': <dynamic>[],
      'client_runs': <dynamic>[],
      'clients': [
        client(screen: {'logged_in': false, 'locked': false, 'can_login': true}),
      ],
    });
    // Rebuilt by hand: the store only notifies listeners for events from its socket.
    Future<void> show() => tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: Scaffold(
          body: ClientsPanel(
            store: store,
            api: AdminApi(server: 'unused:1', token: 't'),
          ),
        ),
      ),
    );
    await show();
    IconButton button(String tooltip) =>
        tester.widget<IconButton>(find.ancestor(of: find.byTooltip(tooltip), matching: find.byType(IconButton)).first);
    expect(button("Start this client's timers").onPressed, isNull, reason: 'no timers');
    expect(button('Log in').onPressed, isNotNull);
    expect(button('Lock the screen').onPressed, isNull, reason: 'nobody to lock');
    expect(find.byTooltip('Hold to shut down'), findsOneWidget);

    void update(Map<String, dynamic> c) => store.onEvent({'type': 'client_updated', 'client': c});
    update(client(screen: {'logged_in': true, 'locked': true, 'can_login': true}));
    await show();
    expect(find.byTooltip('Log in'), findsNothing);
    expect(button('Log out').onPressed, isNotNull);
    expect(button('Unlock the screen').onPressed, isNotNull);

    update(client(online: false));
    await show();
    expect(button('Log in').onPressed, isNull);
    expect(button('Lock the screen').onPressed, isNull);
    expect(find.byTooltip('Shut down'), findsOneWidget, reason: 'disabled, so no hold hint');
  });

  testWidgets('shutting a client down takes a hold, not a tap', (tester) async {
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
      'timers': <dynamic>[],
      'runs': <dynamic>[],
      'client_runs': <dynamic>[],
      'clients': [
        {
          'id': 'a',
          'name': 'A',
          'hostname': 'host',
          'status': 'approved',
          'online': true,
          'last_seen': null,
          'assigned_timers': <dynamic>[],
          'last_result': null,
          'screen': {'logged_in': true, 'locked': false, 'can_login': true},
        },
      ],
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: Scaffold(
          body: ClientsPanel(store: store, api: api),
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
    expect(sent, ['POST /api/admin/clients/a/shutdown']);
  });

  testWidgets("a timer chip opens a panel to adjust the client's run", (tester) async {
    final store = DeckStore(server: 'unused:1', token: 't');
    addTearDown(store.dispose);
    store.onEvent({
      'type': 'snapshot',
      'timers': [
        TimerDef(id: 'f', name: 'Firing', kind: const Countdown(Duration(minutes: 1))).toJson(),
        TimerDef(id: 'i', name: 'Idle', kind: const Countdown(Duration(minutes: 1))).toJson(),
        TimerDef(id: 'l', name: 'Long', kind: const Countdown(Duration(minutes: 3))).toJson(),
        TimerDef(id: 's', name: 'Sched', kind: const AtTime((hour: 9, minute: 0), RepeatDaily())).toJson(),
      ],
      'runs': [
        run('f', 'idle'),
        run('i', 'idle'),
        run('l', 'idle', remainingMs: 180000),
        run('s', 'idle', remainingMs: 0),
      ],
      // Only this client's own copies are firing and shortened.
      'client_runs': [
        {'client_id': 'a', 'run': run('f', 'firing', runId: 'rf', remainingMs: 0)},
        {'client_id': 'a', 'run': run('l', 'idle', runId: 'rl', remainingMs: 120000)},
      ],
      'clients': [
        {
          'id': 'a',
          'name': 'A',
          'hostname': 'host',
          'status': 'approved',
          'online': true,
          'last_seen': null,
          'assigned_timers': ['f', 'i', 'l', 's'],
          'last_result': null,
        },
      ],
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: Scaffold(
          body: ClientsPanel(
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
    expect(timeBox, findsNothing, reason: 'a firing timer is snoozed, not set');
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
    expect(enabled('+1m'), isFalse, reason: 'scheduled timers only snooze while firing');
    expect(enabled('−1m'), isFalse);
    expect(enabled('Arm'), isTrue);
    expect(timeBox, findsNothing);
    await close();
  });

  test('snapshot from a server without per-client runs', () {
    final store = DeckStore(server: 'unused:1', token: 't');
    addTearDown(store.dispose);
    store.onEvent({
      'type': 'snapshot',
      'timers': <dynamic>[],
      'runs': [run('t', 'running')],
      'clients': <dynamic>[],
    });
    expect(store.runFor('a', 't')?.state, RunState.running);
  });
}
