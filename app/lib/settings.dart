import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

enum AppMode { server, client }

/// Seals the admin token with a key held in the Android Keystore (AES-256-GCM, see
/// `TokenVault` in MainActivity.kt), so the copy in app.json is useless off this install.
class TokenVault {
  static const _channel = MethodChannel('org.firefight.app/vault');

  static Future<String> seal(String token) async => (await _channel.invokeMethod<String>('seal', token))!;

  /// The token, or null when it can't be opened, e.g. after the Keystore key was lost.
  static Future<String?> open(String sealed) async {
    try {
      return await _channel.invokeMethod<String>('open', sealed);
    } on PlatformException {
      return null;
    }
  }
}

/// Persisted app settings: `$XDG_CONFIG_HOME/firefight/app.json` on Linux, the
/// app-private support directory on Android. Only connection details live here;
/// tasks and hosts are always read from the server.
class AppSettings {
  AppSettings({this.mode, this.server = 'localhost:7878', this.adminToken, this.agentPort = 7879});

  AppMode? mode;
  String server;
  String? adminToken;
  int agentPort;

  /// Android runs only the control deck: the client display needs a local
  /// firefight-agent, which is Linux only.
  static bool get deckOnly => Platform.isAndroid;

  /// Whether the admin token is stored sealed by [TokenVault] rather than in plain text.
  @visibleForTesting
  static bool sealToken = Platform.isAndroid;

  /// Settings file to use instead of the platform default.
  @visibleForTesting
  static File? fileOverride;

  static Future<File> _file() async => fileOverride ?? await _defaultFile();

  static Future<File> _defaultFile() async => Platform.isAndroid
      ? File('${(await getApplicationSupportDirectory()).path}/app.json')
      : File('${_xdg('XDG_CONFIG_HOME', '.config')}/firefight/app.json');

  static String _xdg(String env, String fallback) =>
      Platform.environment[env] ?? '${Platform.environment['HOME'] ?? '.'}/$fallback';

  /// Admin token written by a server running on this machine, if any.
  static String? localAdminToken() {
    if (Platform.isAndroid) return null;
    final f = File('${_xdg('XDG_DATA_HOME', '.local/share')}/firefight/admin_token');
    try {
      final t = f.readAsStringSync().trim();
      return t.isEmpty ? null : t;
    } on FileSystemException {
      return null;
    }
  }

  static Future<AppSettings> load() async {
    AppSettings s;
    var unsealed = false;
    try {
      final j = jsonDecode(await (await _file()).readAsString()) as Map<String, dynamic>;
      final sealed = j['admin_token_sealed'] as String?;
      final plain = j['admin_token'] as String?;
      unsealed = sealToken && plain != null;
      s = AppSettings(
        mode: j['mode'] == null ? null : AppMode.values.byName(j['mode'] as String),
        server: j['server'] as String? ?? 'localhost:7878',
        adminToken: sealed != null ? await TokenVault.open(sealed) : plain,
        agentPort: j['agent_port'] as int? ?? 7879,
      );
    } on Object {
      // A phone never runs the server itself, so don't suggest localhost there.
      s = deckOnly ? AppSettings(server: '') : AppSettings();
    }
    if (deckOnly) s.mode = AppMode.server;
    if (unsealed) {
      // Seal a token that an earlier version stored in plain text.
      try {
        await s.save();
      } on Object {
        // Keep using it; the next save tries again.
      }
    }
    return s;
  }

  Future<void> save() async {
    final f = await _file();
    await f.parent.create(recursive: true);
    // The file may hold the admin token, so it is made 0600 while still empty and then renamed into
    // place; it is never readable by others. Android's app directory is already private, and there the
    // token is sealed by [TokenVault] too.
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsString('');
    if (!Platform.isAndroid) await Process.run('chmod', ['600', tmp.path]);
    final token = adminToken;
    await tmp.writeAsString(
      const JsonEncoder.withIndent('  ').convert({
        'mode': mode?.name,
        'server': server,
        if (sealToken && token != null) 'admin_token_sealed': await TokenVault.seal(token) else 'admin_token': token,
        'agent_port': agentPort,
      }),
      flush: true,
    );
    await tmp.rename(f.path);
  }

  /// Apply `--mode=`, `--server=`, `--token=`, `--token-file=` and `--agent-port=` overrides.
  /// `--token-file` reads the token from a file (e.g. a deployed secret) so it stays out of the
  /// process arguments.
  void applyArgs(List<String> args) {
    for (final a in args) {
      final i = a.indexOf('=');
      if (!a.startsWith('--') || i < 0) continue;
      final (k, v) = (a.substring(2, i), a.substring(i + 1));
      switch (k) {
        case 'mode':
          mode = AppMode.values.asNameMap()[v] ?? mode;
        case 'server':
          server = v;
        case 'token':
          adminToken = v;
        case 'token-file':
          try {
            final t = File(v).readAsStringSync().trim();
            if (t.isNotEmpty) adminToken = t;
          } on FileSystemException {
            // Leave the saved token; the deck will report it can't authenticate.
          }
        case 'agent-port':
          agentPort = int.tryParse(v) ?? agentPort;
      }
    }
  }
}
