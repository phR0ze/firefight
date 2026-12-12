import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import '../models.dart';
import 'server_url.dart';

class ApiException implements Exception {
  ApiException(this.status, this.message);
  final int status;
  final String message;
  @override
  String toString() => message;
}

/// REST client for the server's `/api/admin` endpoints.
class AdminApi {
  AdminApi({required this.server, required this.token, http.Client? client})
    : _http = client ?? IOClient(ServerUrl.tryParse(server)?.httpClient());

  final String server;
  final String token;
  final http.Client _http;

  Uri _uri(String path, [Map<String, String>? query]) => ServerUrl.parse(server).http('/api/admin$path', query);

  Map<String, String> get _headers => {'Authorization': 'Bearer $token', 'Content-Type': 'application/json'};

  Future<dynamic> _send(String method, String path, {Object? body, Map<String, String>? query}) async {
    final req = http.Request(method, _uri(path, query))..headers.addAll(_headers);
    if (body != null) req.body = jsonEncode(body);
    final res = await http.Response.fromStream(await _http.send(req));
    if (res.statusCode >= 400) {
      var msg = 'HTTP ${res.statusCode}';
      try {
        msg = (jsonDecode(res.body) as Map<String, dynamic>)['error'] as String? ?? msg;
      } on Object {
        // keep the status text
      }
      throw ApiException(res.statusCode, msg);
    }
    return res.body.isEmpty ? null : jsonDecode(res.body);
  }

  Future<TaskDef> createTask(TaskDef def) async =>
      TaskDef.fromJson(await _send('POST', '/tasks', body: def.toDraftJson()) as Map<String, dynamic>);

  Future<TaskDef> updateTask(TaskDef def) async =>
      TaskDef.fromJson(await _send('PUT', '/tasks/${def.id}', body: def.toDraftJson()) as Map<String, dynamic>);

  Future<void> deleteTask(String id) => _send('DELETE', '/tasks/$id');

  /// `op` is one of start, pause, reset, dismiss, add, subtract. [secs] applies to the last two.
  Future<void> control(String id, String op, {int? secs}) =>
      _send('POST', '/tasks/$id/$op', query: secs == null ? null : {'secs': '$secs'});

  Future<void> approveHost(String id) => _send('POST', '/hosts/$id/approve');

  Future<void> removeHost(String id) => _send('DELETE', '/hosts/$id');

  Future<void> renameHost(String id, String name) => _send('PATCH', '/hosts/$id', body: {'name': name});

  Future<void> setAssignments(String id, List<String> tasks) =>
      _send('PUT', '/hosts/$id/assignments', body: {'tasks': tasks});

  /// Apply [op] to every task assigned to a host.
  Future<void> bulkHost(String id, BulkOp op) => _send('POST', '/hosts/$id/${op.name}');

  /// `op` is reset, dismiss, add or subtract, applied to one of a host's tasks for that host only.
  Future<void> controlHost(String hostId, String taskId, String op, {int? secs}) =>
      _send('POST', '/hosts/$hostId/tasks/$taskId/$op', query: secs == null ? null : {'secs': '$secs'});

  /// Apply [op] to every task assigned to any approved host.
  Future<void> bulkAll(BulkOp op) => _send('POST', '/hosts/${op.name}');

  /// Ask a host's machine to log in, log out, lock, unlock or shut down.
  Future<void> hostOp(String id, HostOp op) => _send('POST', '/hosts/$id/${op.name}');

  /// [hostOp] on every online host it applies to.
  Future<void> hostOpAll(HostOp op) => _send('POST', '/hosts/${op.name}');

  Future<void> testRun(String hostId, List<TaskAction> actions) => _send(
    'POST',
    '/hosts/$hostId/test',
    body: {
      'actions': [for (final a in actions) a.toJson()],
    },
  );
}
