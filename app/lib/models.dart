// Mirrors of the Rust types in crates/core (JSON wire format).

import 'package:uuid/uuid.dart';

const _uuid = Uuid();
String newId() => _uuid.v4();

enum Weekday { mon, tue, wed, thu, fri, sat, sun }

extension WeekdayJson on Weekday {
  String get json => const ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'][index];
  String get short => json;
  static Weekday parse(String s) => Weekday.values[const ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'].indexOf(s)];
}

sealed class Repeat {
  const Repeat();
  Map<String, dynamic> toJson();
  String get label;

  static Repeat fromJson(Map<String, dynamic> j) => switch (j['type']) {
    'once' => const RepeatOnce(),
    'daily' => const RepeatDaily(),
    'weekdays' => const RepeatWeekdays(),
    'days' => RepeatDays((j['days'] as List).map((d) => WeekdayJson.parse(d as String)).toSet()),
    final t => throw FormatException('unknown repeat $t'),
  };
}

class RepeatOnce extends Repeat {
  const RepeatOnce();
  @override
  Map<String, dynamic> toJson() => {'type': 'once'};
  @override
  String get label => 'once';
}

class RepeatDaily extends Repeat {
  const RepeatDaily();
  @override
  Map<String, dynamic> toJson() => {'type': 'daily'};
  @override
  String get label => 'daily';
}

class RepeatWeekdays extends Repeat {
  const RepeatWeekdays();
  @override
  Map<String, dynamic> toJson() => {'type': 'weekdays'};
  @override
  String get label => 'weekdays';
}

class RepeatDays extends Repeat {
  const RepeatDays(this.days);
  final Set<Weekday> days;
  @override
  Map<String, dynamic> toJson() => {
    'type': 'days',
    'days': (days.toList()..sort((a, b) => a.index.compareTo(b.index))).map((d) => d.json).toList(),
  };
  @override
  String get label => (days.toList()..sort((a, b) => a.index.compareTo(b.index))).map((d) => d.short).join(' ');
}

sealed class TaskKind {
  const TaskKind();
  Map<String, dynamic> toJson();

  static TaskKind fromJson(Map<String, dynamic> j) => switch (j['type']) {
    'countdown' => Countdown(Duration(seconds: j['duration_secs'] as int)),
    'at_time' => AtTime(_parseHhmm(j['time'] as String), Repeat.fromJson(j['repeat'] as Map<String, dynamic>)),
    final t => throw FormatException('unknown task kind $t'),
  };
}

class Countdown extends TaskKind {
  const Countdown(this.duration);
  final Duration duration;
  @override
  Map<String, dynamic> toJson() => {'type': 'countdown', 'duration_secs': duration.inSeconds};
}

/// Wall-clock time of day (hour, minute).
typedef TimeOfDayHm = ({int hour, int minute});

TimeOfDayHm _parseHhmm(String s) {
  final parts = s.split(':');
  return (hour: int.parse(parts[0]), minute: int.parse(parts[1]));
}

String formatHm(TimeOfDayHm t) => '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

class AtTime extends TaskKind {
  const AtTime(this.time, this.repeat);
  final TimeOfDayHm time;
  final Repeat repeat;
  @override
  Map<String, dynamic> toJson() => {'type': 'at_time', 'time': formatHm(time), 'repeat': repeat.toJson()};
}

enum ActionMode { parallel, afterPrevious }

sealed class ActionKind {
  const ActionKind();
  Map<String, dynamic> toJson();

  static ActionKind fromJson(Map<String, dynamic> j) => switch (j['type']) {
    'sound' => SoundAction(
      sound: j['sound'] as String,
      volume: (j['volume'] as num).toDouble(),
      durationSecs: j['duration_secs'] as int?,
    ),
    'command' => CommandAction(j['cmd'] as String),
    'login' => const LoginAction(),
    'logout' => const LogoutAction(),
    'lock' => const LockAction(),
    'unlock' => const UnlockAction(),
    'shutdown' => const ShutdownAction(),
    final t => throw FormatException('unknown action $t'),
  };
}

class SoundAction extends ActionKind {
  const SoundAction({required this.sound, this.volume = 0.8, this.durationSecs = 10});
  final String sound;
  final double volume;

  /// Repeat the sound for this many seconds; null plays it once.
  final int? durationSecs;
  @override
  Map<String, dynamic> toJson() => {'type': 'sound', 'sound': sound, 'volume': volume, 'duration_secs': durationSecs};
}

class CommandAction extends ActionKind {
  const CommandAction(this.cmd);
  final String cmd;
  @override
  Map<String, dynamic> toJson() => {'type': 'command', 'cmd': cmd};
}

/// Logs a user in at the host's screen with the login command set up on the host itself.
/// Needs the agent running as a system service; skipped if someone is already logged in.
class LoginAction extends ActionKind {
  const LoginAction();
  @override
  Map<String, dynamic> toJson() => {'type': 'login'};
}

/// Logs out the session on the host's screen; skipped if nobody is logged in.
class LogoutAction extends ActionKind {
  const LogoutAction();
  @override
  Map<String, dynamic> toJson() => {'type': 'logout'};
}

/// Locks the session on the host's screen; skipped if nobody is logged in.
class LockAction extends ActionKind {
  const LockAction();
  @override
  Map<String, dynamic> toJson() => {'type': 'lock'};
}

/// Unlocks every locked session on the host.
class UnlockAction extends ActionKind {
  const UnlockAction();
  @override
  Map<String, dynamic> toJson() => {'type': 'unlock'};
}

/// Shuts the host down.
class ShutdownAction extends ActionKind {
  const ShutdownAction();
  @override
  Map<String, dynamic> toJson() => {'type': 'shutdown'};
}

/// Sounds every agent can play without a file path.
const bundledSounds = ['gong', 'chime', 'bell'];

class TaskAction {
  TaskAction({String? id, required this.kind, this.mode = ActionMode.parallel}) : id = id ?? newId();
  final String id;
  final ActionKind kind;
  final ActionMode mode;

  TaskAction copyWith({ActionKind? kind, ActionMode? mode}) =>
      TaskAction(id: id, kind: kind ?? this.kind, mode: mode ?? this.mode);

  factory TaskAction.fromJson(Map<String, dynamic> j) => TaskAction(
    id: j['id'] as String,
    kind: ActionKind.fromJson(j['kind'] as Map<String, dynamic>),
    mode: j['mode'] == 'after_previous' ? ActionMode.afterPrevious : ActionMode.parallel,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'kind': kind.toJson(),
    'mode': mode == ActionMode.afterPrevious ? 'after_previous' : 'parallel',
  };
}

class TaskDef {
  const TaskDef({
    required this.id,
    required this.name,
    required this.kind,
    this.actions = const [],
    this.focusOnFire = true,
  });
  final String id;
  final String name;
  final TaskKind kind;
  final List<TaskAction> actions;

  /// Whether client displays bring their window to the front when the task starts firing.
  final bool focusOnFire;

  factory TaskDef.fromJson(Map<String, dynamic> j) => TaskDef(
    id: j['id'] as String,
    name: j['name'] as String,
    kind: TaskKind.fromJson(j['kind'] as Map<String, dynamic>),
    actions: [for (final a in (j['actions'] as List? ?? [])) TaskAction.fromJson(a as Map<String, dynamic>)],
    focusOnFire: j['focus_on_fire'] as bool? ?? true,
  );

  /// Body for create/update requests (the server owns the id).
  Map<String, dynamic> toDraftJson() => {
    'name': name,
    'kind': kind.toJson(),
    'actions': [for (final a in actions) a.toJson()],
    'focus_on_fire': focusOnFire,
  };

  Map<String, dynamic> toJson() => {'id': id, ...toDraftJson()};

  /// Subtitle such as "Countdown · 15:00" or "At 09:45 · weekdays".
  String get subtitle => switch (kind) {
    Countdown(:final duration) => 'Countdown · ${formatClock(duration)}',
    AtTime(:final time, :final repeat) => 'At ${formatHm(time)} · ${repeat.label}',
  };
}

enum RunState { idle, running, paused, firing }

/// An operation the control deck applies to many tasks at once. Mirrors the
/// server's rules so buttons can be disabled when nothing would change.
enum BulkOp {
  start('Start'),
  pause('Pause'),
  reset('Reset');

  const BulkOp(this.label);
  final String label;

  bool appliesTo(TaskDef def, TaskRun? run) {
    final state = run?.state ?? RunState.idle;
    return switch (this) {
      BulkOp.start => state == RunState.idle || state == RunState.paused,
      BulkOp.pause => state == RunState.running && def.kind is Countdown,
      BulkOp.reset =>
        !(state == RunState.idle &&
            (run == null ||
                run.remainingMs ==
                    switch (def.kind) {
                      Countdown(:final duration) => duration.inMilliseconds,
                      AtTime() => 0,
                    })),
    };
  }

  /// Whether this applies to any of [taskIds], each with the run [runOf] gives.
  bool appliesToAny(Iterable<String> taskIds, Map<String, TaskDef> tasks, TaskRun? Function(String) runOf) =>
      taskIds.any((id) => tasks[id] != null && appliesTo(tasks[id]!, runOf(id)));
}

class TaskRun {
  const TaskRun({
    required this.runId,
    required this.taskId,
    required this.state,
    required this.endsAt,
    required this.remainingMs,
    required this.totalMs,
  });
  final String runId;
  final String taskId;
  final RunState state;
  final DateTime? endsAt;
  final int remainingMs;
  final int totalMs;

  factory TaskRun.fromJson(Map<String, dynamic> j) => TaskRun(
    runId: j['run_id'] as String,
    taskId: j['task_id'] as String,
    state: RunState.values.byName(j['state'] as String),
    endsAt: j['ends_at'] == null ? null : DateTime.parse(j['ends_at'] as String),
    remainingMs: j['remaining_ms'] as int,
    totalMs: j['total_ms'] as int,
  );

  /// Time left given the current server time.
  Duration remainingAt(DateTime serverNow) {
    if (state == RunState.running && endsAt != null) {
      final d = endsAt!.difference(serverNow);
      return d.isNegative ? Duration.zero : d;
    }
    return Duration(milliseconds: remainingMs);
  }

  /// Whether [time] can be taken off: some must be left, so that shortening a task
  /// never sets off its actions. Mirrors the server's rule.
  bool canSubtract(Duration time, DateTime serverNow) => state != RunState.firing && remainingAt(serverNow) > time;

  /// Fraction of time remaining, 0..1.
  double fractionAt(DateTime serverNow) {
    if (totalMs <= 0) return state == RunState.firing ? 1 : 0;
    if (state == RunState.firing) return 1;
    return (remainingAt(serverNow).inMilliseconds / totalMs).clamp(0.0, 1.0);
  }
}

enum HostStatus { pending, approved }

/// The session on a host's screen, as its agent reports it.
class ScreenState {
  const ScreenState({required this.loggedIn, required this.locked, required this.canLogin});

  /// Whether anyone is logged in on the screen.
  final bool loggedIn;
  final bool locked;

  /// Whether the agent can log a user in (system-mode agents with a login command).
  final bool canLogin;

  factory ScreenState.fromJson(Map<String, dynamic> j) =>
      ScreenState(loggedIn: j['logged_in'] as bool, locked: j['locked'] as bool, canLogin: j['can_login'] as bool);
}

/// Something the control deck asks a host's machine to do. Mirrors the server's rules so
/// buttons can be disabled when nothing would change.
enum HostOp {
  login('Log in'),
  logout('Log out'),
  lock('Lock'),
  unlock('Unlock'),
  shutdown('Shut down');

  const HostOp(this.label);
  final String label;

  /// Whether this would do anything on an online host whose screen is in [screen]. Agents
  /// that don't report their screen are too old to take any.
  bool appliesTo(ScreenState? screen) {
    if (screen == null) return false;
    return switch (this) {
      HostOp.login => !screen.loggedIn && screen.canLogin,
      HostOp.logout => screen.loggedIn,
      HostOp.lock => screen.loggedIn && !screen.locked,
      HostOp.unlock => screen.loggedIn && screen.locked,
      HostOp.shutdown => true,
    };
  }
}

class ActionResult {
  const ActionResult({
    required this.taskId,
    required this.actionId,
    required this.ok,
    required this.exitCode,
    required this.message,
    required this.at,
  });
  final String? taskId;
  final String actionId;
  final bool ok;
  final int? exitCode;
  final String message;
  final DateTime at;

  /// Reported for a [HostOp] rather than a task's action or a test run.
  bool get fromHostOp => taskId == null && actionId == '00000000-0000-0000-0000-000000000000';

  factory ActionResult.fromJson(Map<String, dynamic> j) => ActionResult(
    taskId: j['task_id'] as String?,
    actionId: j['action_id'] as String,
    ok: j['ok'] as bool,
    exitCode: j['exit_code'] as int?,
    message: j['message'] as String,
    at: DateTime.parse(j['at'] as String),
  );
}

class HostView {
  const HostView({
    required this.id,
    required this.name,
    required this.hostname,
    required this.status,
    required this.online,
    required this.assignedTasks,
    this.lastResult,
    this.screen,
  });
  final String id;
  final String name;
  final String hostname;
  final HostStatus status;
  final bool online;
  final List<String> assignedTasks;
  final ActionResult? lastResult;

  /// Null while offline, or when the agent is too old to report it.
  final ScreenState? screen;

  factory HostView.fromJson(Map<String, dynamic> j) => HostView(
    id: j['id'] as String,
    name: j['name'] as String,
    hostname: j['hostname'] as String,
    status: HostStatus.values.byName(j['status'] as String),
    online: j['online'] as bool,
    assignedTasks: [for (final t in j['assigned_tasks'] as List) t as String],
    lastResult: j['last_result'] == null ? null : ActionResult.fromJson(j['last_result'] as Map<String, dynamic>),
    screen: j['screen'] == null ? null : ScreenState.fromJson(j['screen'] as Map<String, dynamic>),
  );

  /// Whether [op] can be sent to this host now.
  bool canDo(HostOp op) => status == HostStatus.approved && online && op.appliesTo(screen);
}

/// `mm:ss`, or `h:mm:ss` from one hour up.
String formatClock(Duration d) {
  final h = d.inHours;
  final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
  final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
  return h > 0 ? '$h:$m:$s' : '$m:$s';
}

/// Compact display for long waits, e.g. "3h 14m" (the mockup's alarm card).
String formatRemaining(Duration d) {
  // Round up so a task never shows 00:00 before it actually fires.
  final up = Duration(seconds: (d.inMilliseconds / 1000).ceil());
  if (up.inHours >= 1) return '${up.inHours}h ${up.inMinutes.remainder(60).toString().padLeft(2, '0')}m';
  return formatClock(up);
}

/// Longest time left the server accepts when setting one by hand.
const maxTimeLeft = Duration(hours: 99, minutes: 59, seconds: 59);

/// A typed time left: plain minutes (`12`), `m:ss` (`12:30`), `h:mm:ss` (`1:05:00`) or units
/// (`1h30m`, `90s`). Null when it is none of those, or zero.
Duration? parseTimeLeft(String input) {
  final s = input.replaceAll(' ', '').toLowerCase();
  Duration d;
  if (RegExp(r'^\d{1,6}(:\d{1,2}){0,2}$').hasMatch(s)) {
    final p = s.split(':').map(int.parse).toList();
    if (p.skip(1).any((n) => n >= 60)) return null;
    d = switch (p) {
      [final m] => Duration(minutes: m),
      [final m, final sec] => Duration(minutes: m, seconds: sec),
      [final h, final m, final sec] => Duration(hours: h, minutes: m, seconds: sec),
      _ => Duration.zero,
    };
  } else {
    final m = RegExp(r'^(?:(\d{1,6})h)?(?:(\d{1,6})m)?(?:(\d{1,6})s)?$').firstMatch(s);
    if (m == null) return null;
    int g(int i) => int.parse(m.group(i) ?? '0');
    d = Duration(hours: g(1), minutes: g(2), seconds: g(3));
  }
  return d > Duration.zero ? d : null;
}
