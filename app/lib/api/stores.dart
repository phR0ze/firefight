import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpClient;

import 'package:flutter/foundation.dart';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../models.dart';
import 'server_url.dart';

/// Tracks the offset between a remote clock and ours from `server_now` samples.
class ClockSync {
  Duration _offset = Duration.zero;
  bool _seeded = false;

  void observe(String? serverNow) {
    if (serverNow == null) return;
    final sample = DateTime.parse(serverNow).difference(DateTime.now());
    // Exponential smoothing keeps one slow message from jerking the display.
    _offset = _seeded ? _offset * 0.8 + sample * 0.2 : sample;
    _seeded = true;
  }

  DateTime now() => DateTime.now().toUtc().add(_offset);
}

/// A WebSocket that reconnects on failure and hands decoded JSON objects to [onEvent].
abstract class _LiveSocket extends ChangeNotifier {
  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _sub;
  Timer? _retry;
  int _quickRetries = 0;
  bool _disposed = false;
  bool connected = false;
  String? error;
  final clock = ClockSync();

  Uri get uri;
  Map<String, dynamic>? get headers => null;

  /// Client the socket connects through, or null for the default.
  HttpClient? createHttpClient() => null;
  HttpClient? _httpClient;
  void onEvent(Map<String, dynamic> ev);
  void onDisconnected() {}

  void connect() {
    _retry?.cancel();
    final Uri target;
    try {
      target = uri;
      _httpClient ??= createHttpClient();
    } on FormatException catch (e) {
      error = e.message;
      notifyListeners();
      return;
    }
    final channel = IOWebSocketChannel.connect(
      target,
      headers: headers,
      pingInterval: const Duration(seconds: 15),
      customClient: _httpClient,
    );
    _channel = channel;
    channel.ready.then((_) {
      if (_disposed || _channel != channel) return;
      connected = true;
      error = null;
      _quickRetries = 0;
      notifyListeners();
    }, onError: (Object e) => _closed(channel, e));
    _sub = channel.stream.listen(
      (data) {
        final ev = jsonDecode(data as String) as Map<String, dynamic>;
        clock.observe(ev['server_now'] as String?);
        onEvent(ev);
        notifyListeners();
      },
      onError: (Object e) => _closed(channel, e),
      onDone: () => _closed(channel, channel.closeReason ?? 'connection closed'),
      cancelOnError: true,
    );
  }

  /// Drop the current socket, which may have silently died while the app was
  /// suspended, and connect again right away.
  ///
  /// The network can take a moment to come back after a resume, so the next
  /// few failures retry quickly without surfacing an error.
  void reconnect() {
    if (_disposed) return;
    _retry?.cancel();
    _sub?.cancel();
    _channel?.sink.close();
    _channel = null;
    connected = false;
    error = null;
    _quickRetries = 6;
    notifyListeners();
    connect();
  }

  void _closed(WebSocketChannel channel, Object reason) {
    // Ignore late errors from a socket [reconnect] already replaced.
    if (_disposed || _channel != channel) return;
    _sub?.cancel();
    final wasConnected = connected;
    connected = false;
    _retry?.cancel();
    if (_quickRetries > 0) {
      _quickRetries--;
      _retry = Timer(const Duration(milliseconds: 500), connect);
    } else {
      error = _describe(reason);
      _retry = Timer(Duration(seconds: wasConnected ? 1 : 3), connect);
    }
    onDisconnected();
    notifyListeners();
  }

  String _describe(Object e) {
    final s = e.toString();
    if (s.contains('401')) return 'invalid admin token';
    if (s.contains('Connection refused')) return 'connection refused';
    final public = RegExp('plain HTTP refused: .*').firstMatch(s);
    if (public != null) return public[0]!;
    return s.length > 120 ? '${s.substring(0, 120)}…' : s;
  }

  void send(Map<String, dynamic> msg) => _channel?.sink.add(jsonEncode(msg));

  @override
  void dispose() {
    _disposed = true;
    _retry?.cancel();
    _sub?.cancel();
    _channel?.sink.close();
    _httpClient?.close(force: true);
    super.dispose();
  }
}

/// Live state of the server, for the control deck.
class DeckStore extends _LiveSocket {
  DeckStore({required this.server, required this.token});

  final String server;
  final String token;

  /// Insertion-ordered so cards keep their position.
  final tasks = <String, TaskDef>{};

  /// Shared run of each task, followed by every host without its own copy.
  final runs = <String, TaskRun>{};

  /// Copies of a task's run that a host follows on its own: host id -> task id -> run.
  final hostRuns = <String, Map<String, TaskRun>>{};
  final hosts = <String, HostView>{};

  /// The run [hostId] follows for [taskId].
  TaskRun? runFor(String hostId, String taskId) => hostRuns[hostId]?[taskId] ?? runs[taskId];

  /// How many hosts follow their own copy of [taskId]'s run.
  int separateCount(String taskId) => hostRuns.values.where((m) => m.containsKey(taskId)).length;

  @override
  Uri get uri => ServerUrl.parse(server).ws('/api/admin/ws');

  @override
  Map<String, dynamic> get headers => {'Authorization': 'Bearer $token'};

  @override
  HttpClient createHttpClient() => ServerUrl.parse(server).httpClient();

  @override
  void onEvent(Map<String, dynamic> ev) {
    switch (ev['type']) {
      case 'snapshot':
        tasks
          ..clear()
          ..addEntries([
            for (final t in ev['tasks'] as List)
              MapEntry((t as Map<String, dynamic>)['id'] as String, TaskDef.fromJson(t)),
          ]);
        runs
          ..clear()
          ..addEntries([
            for (final r in ev['runs'] as List)
              MapEntry((r as Map<String, dynamic>)['task_id'] as String, TaskRun.fromJson(r)),
          ]);
        hostRuns.clear();
        // Absent from servers older than per-host runs.
        for (final cr in ev['host_runs'] as List? ?? const []) {
          _setHostRun(cr as Map<String, dynamic>);
        }
        hosts
          ..clear()
          ..addEntries([
            for (final c in ev['hosts'] as List)
              MapEntry((c as Map<String, dynamic>)['id'] as String, HostView.fromJson(c)),
          ]);
      case 'task_updated':
        final t = TaskDef.fromJson(ev['task'] as Map<String, dynamic>);
        tasks[t.id] = t;
        runs[t.id] = TaskRun.fromJson(ev['run'] as Map<String, dynamic>);
      case 'task_deleted':
        tasks.remove(ev['id']);
        runs.remove(ev['id']);
      case 'run_update':
        final r = TaskRun.fromJson(ev['run'] as Map<String, dynamic>);
        runs[r.taskId] = r;
      case 'host_run_update':
        _setHostRun(ev);
      case 'host_run_removed':
        final id = ev['host_id'] as String;
        hostRuns[id]?.remove(ev['task_id']);
        if (hostRuns[id]?.isEmpty ?? false) hostRuns.remove(id);
      case 'host_updated':
        final c = HostView.fromJson(ev['host'] as Map<String, dynamic>);
        hosts[c.id] = c;
      case 'host_deleted':
        hosts.remove(ev['id']);
        hostRuns.remove(ev['id']);
    }
  }

  void _setHostRun(Map<String, dynamic> j) {
    final r = TaskRun.fromJson(j['run'] as Map<String, dynamic>);
    (hostRuns[j['host_id'] as String] ??= {})[r.taskId] = r;
  }
}

enum AgentStatus { disconnected, pending, approved }

/// State from the local agent, for the client display.
class AgentStore extends _LiveSocket {
  AgentStore({required this.port});

  final int port;
  AgentStatus status = AgentStatus.disconnected;
  String? hostId;
  String name = '';
  List<TaskDef> tasks = [];
  Map<String, TaskRun> runs = {};

  @override
  Uri get uri => Uri.parse('ws://127.0.0.1:$port');

  @override
  void onEvent(Map<String, dynamic> ev) {
    if (ev['type'] != 'state') return;
    status = AgentStatus.values.byName(ev['status'] as String);
    hostId = ev['host_id'] as String?;
    name = ev['name'] as String;
    tasks = [for (final t in ev['tasks'] as List) TaskDef.fromJson(t as Map<String, dynamic>)];
    runs = {for (final r in ev['runs'] as List) (r as Map<String, dynamic>)['task_id'] as String: TaskRun.fromJson(r)};
  }
}
