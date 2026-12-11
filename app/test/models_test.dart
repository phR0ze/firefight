import 'dart:convert';

import 'package:firefight/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  // Shape produced by serde for crates/core TaskDef.
  const serverJson = '''
  {
    "id": "8f0c3a8e-1f7a-4b7e-9c55-0a4f1c2b3d4e",
    "name": "Stand-up",
    "kind": {"type": "at_time", "time": "09:45", "repeat": {"type": "days", "days": ["Mon", "Wed"]}},
    "actions": [
      {"id": "a1", "kind": {"type": "sound", "sound": "gong", "volume": 0.8, "duration_secs": 10}, "mode": "parallel"},
      {"id": "a2", "kind": {"type": "command", "cmd": "loginctl lock-session"}, "mode": "after_previous"}
    ]
  }''';

  test('TaskDef parses server JSON and round-trips', () {
    final def = TaskDef.fromJson(jsonDecode(serverJson) as Map<String, dynamic>);
    expect(def.name, 'Stand-up');
    final kind = def.kind as AtTime;
    expect(kind.time, (hour: 9, minute: 45));
    expect((kind.repeat as RepeatDays).days, {Weekday.mon, Weekday.wed});
    expect(def.actions[1].mode, ActionMode.afterPrevious);
    expect(def.subtitle, 'At 09:45 · Mon Wed');

    final again = TaskDef.fromJson(jsonDecode(jsonEncode(def.toJson())) as Map<String, dynamic>);
    expect(jsonEncode(again.toJson()), jsonEncode(def.toJson()));
  });

  test('built-in actions round-trip as bare tags', () {
    for (final json in [
      {'type': 'login'},
      {'type': 'logout'},
      {'type': 'lock'},
      {'type': 'unlock'},
      {'type': 'shutdown'},
    ]) {
      expect(ActionKind.fromJson(json).toJson(), json);
    }
    expect(ActionKind.fromJson({'type': 'login'}), isA<LoginAction>());
  });

  test('countdown draft JSON matches the server API', () {
    final def = TaskDef(id: '', name: 'Tea', kind: const Countdown(Duration(minutes: 4)));
    expect(def.toDraftJson(), {
      'name': 'Tea',
      'kind': {'type': 'countdown', 'duration_secs': 240},
      'actions': <dynamic>[],
      'focus_on_fire': true,
    });
  });

  test('TaskRun remaining and fraction', () {
    final now = DateTime.utc(2026, 11, 9, 12);
    final run = TaskRun.fromJson({
      'run_id': 'r',
      'task_id': 't',
      'state': 'running',
      'ends_at': now.add(const Duration(seconds: 30)).toIso8601String(),
      'remaining_ms': 60000,
      'total_ms': 60000,
    });
    expect(run.remainingAt(now), const Duration(seconds: 30));
    expect(run.fractionAt(now), closeTo(0.5, 1e-9));
    expect(run.remainingAt(now.add(const Duration(minutes: 5))), Duration.zero);
  });

  test('time formatting', () {
    expect(formatClock(const Duration(minutes: 15)), '15:00');
    expect(formatClock(const Duration(hours: 1, minutes: 2, seconds: 3)), '1:02:03');
    expect(formatRemaining(const Duration(hours: 3, minutes: 14)), '3h 14m');
    // Rounds up so the display never shows 00:00 early.
    expect(formatRemaining(const Duration(milliseconds: 200)), '00:01');
  });

  test('time can only be subtracted while some would be left', () {
    final now = DateTime.utc(2030);
    TaskRun run(RunState state, int ms) => TaskRun(
      runId: 'r',
      taskId: 't',
      state: state,
      endsAt: state == RunState.running ? now.add(Duration(milliseconds: ms)) : null,
      remainingMs: ms,
      totalMs: 300000,
    );
    const minute = Duration(minutes: 1);
    for (final state in [RunState.idle, RunState.running, RunState.paused]) {
      expect(run(state, 60001).canSubtract(minute, now), isTrue);
      expect(run(state, 60000).canSubtract(minute, now), isFalse);
    }
    expect(run(RunState.running, 90000).canSubtract(minute, now.add(const Duration(seconds: 30))), isFalse);
    expect(run(RunState.firing, 0).canSubtract(minute, now), isFalse);
  });

  test('BulkOp matches the server rules', () {
    final countdown = TaskDef(id: 'c', name: 'c', kind: const Countdown(Duration(seconds: 10)));
    final scheduled = TaskDef(id: 's', name: 's', kind: const AtTime((hour: 9, minute: 0), RepeatDaily()));
    TaskRun run(RunState state, {int remainingMs = 10000}) =>
        TaskRun(runId: 'r', taskId: 'c', state: state, endsAt: null, remainingMs: remainingMs, totalMs: 10000);

    expect(BulkOp.start.appliesTo(countdown, run(RunState.idle)), isTrue);
    expect(BulkOp.start.appliesTo(countdown, run(RunState.paused)), isTrue);
    expect(BulkOp.start.appliesTo(countdown, run(RunState.running)), isFalse);

    expect(BulkOp.pause.appliesTo(countdown, run(RunState.running)), isTrue);
    expect(BulkOp.pause.appliesTo(scheduled, run(RunState.running)), isFalse, reason: 'scheduled cannot pause');

    expect(BulkOp.reset.appliesTo(countdown, run(RunState.idle)), isFalse, reason: 'already at start');
    expect(BulkOp.reset.appliesTo(countdown, run(RunState.idle, remainingMs: 70000)), isTrue, reason: '+1m added');
    expect(BulkOp.reset.appliesTo(countdown, run(RunState.firing, remainingMs: 0)), isTrue);
    expect(BulkOp.reset.appliesTo(scheduled, run(RunState.running)), isTrue);
  });

  test('HostOp matches the server rules', () {
    ScreenState screen({bool loggedIn = false, bool locked = false, bool canLogin = true}) =>
        ScreenState(loggedIn: loggedIn, locked: locked, canLogin: canLogin);
    List<HostOp> applies(ScreenState? s) => [
      for (final op in HostOp.values)
        if (op.appliesTo(s)) op,
    ];

    expect(applies(null), isEmpty, reason: 'agent too old to report its screen');
    expect(applies(screen()), [HostOp.login, HostOp.shutdown]);
    expect(applies(screen(canLogin: false)), [HostOp.shutdown]);
    expect(applies(screen(loggedIn: true)), [HostOp.logout, HostOp.lock, HostOp.shutdown]);
    expect(applies(screen(loggedIn: true, locked: true)), [HostOp.logout, HostOp.unlock, HostOp.shutdown]);

    final view = HostView.fromJson({
      'id': 'a',
      'name': 'A',
      'hostname': 'h',
      'status': 'approved',
      'online': true,
      'assigned_tasks': <dynamic>[],
      'last_result': {
        'task_id': null,
        'action_id': '00000000-0000-0000-0000-000000000000',
        'ok': true,
        'exit_code': 0,
        'message': 'locked the screen',
        'at': '2026-01-01T00:00:00Z',
      },
      'screen': {'logged_in': true, 'locked': false, 'can_login': true},
    });
    expect(view.canDo(HostOp.lock), isTrue);
    expect(view.canDo(HostOp.login), isFalse);
    expect(view.lastResult!.fromHostOp, isTrue);
  });

  test('parseTimeLeft takes minutes, clock times and units', () {
    expect(parseTimeLeft('12'), const Duration(minutes: 12));
    expect(parseTimeLeft(' 12:30 '), const Duration(minutes: 12, seconds: 30));
    expect(parseTimeLeft('1:05:00'), const Duration(hours: 1, minutes: 5));
    expect(parseTimeLeft('1h30m'), const Duration(hours: 1, minutes: 30));
    expect(parseTimeLeft('90s'), const Duration(seconds: 90));
    expect(parseTimeLeft('1H 5M'), const Duration(hours: 1, minutes: 5));
    for (final bad in ['', '0', '0:00', '12:60', '1:2:3:4', 'soon', 'h', '-5', '1234567']) {
      expect(parseTimeLeft(bad), isNull, reason: bad);
    }
  });
}
