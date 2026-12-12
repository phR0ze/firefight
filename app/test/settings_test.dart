import 'dart:io';

import 'dart:convert';

import 'package:firefight/settings.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('sealed admin token', () {
    late File file;
    setUp(() {
      final dir = Directory.systemTemp.createTempSync('firefight-settings');
      file = File('${dir.path}/app.json');
      AppSettings.fileOverride = file;
      AppSettings.sealToken = true;
      // Stand-in for the Keystore: reversible, and visibly not the plain token.
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('org.firefight.app/vault'),
        (call) async => switch (call.method) {
          'seal' => 'sealed:${base64.encode(utf8.encode(call.arguments as String))}',
          'open' when (call.arguments as String).startsWith('sealed:') => utf8.decode(
            base64.decode((call.arguments as String).substring(7)),
          ),
          _ => throw PlatformException(code: 'vault'),
        },
      );
      addTearDown(() {
        AppSettings.fileOverride = null;
        AppSettings.sealToken = Platform.isAndroid;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('org.firefight.app/vault'),
          null,
        );
        dir.deleteSync(recursive: true);
      });
    });

    test('is never written in plain text and loads back', () async {
      await AppSettings(mode: AppMode.server, server: 'deck-host:7878', adminToken: 'secret-token').save();
      expect(file.readAsStringSync(), isNot(contains('secret-token')));
      expect((await AppSettings.load()).adminToken, 'secret-token');
    });

    test('a plain token from an earlier version is sealed on load', () async {
      file.writeAsStringSync(jsonEncode({'mode': 'server', 'server': 'deck-host:7878', 'admin_token': 'old-token'}));
      expect((await AppSettings.load()).adminToken, 'old-token');
      expect(file.readAsStringSync(), isNot(contains('old-token')));
      expect((await AppSettings.load()).adminToken, 'old-token');
    });

    test('a token that no longer opens is dropped', () async {
      file.writeAsStringSync(jsonEncode({'mode': 'server', 'server': 'deck-host:7878', 'admin_token_sealed': 'junk'}));
      final s = await AppSettings.load();
      expect(s.adminToken, isNull);
      expect(s.server, 'deck-host:7878');
    });
  });

  test('--token-file reads and trims the admin token', () {
    final dir = Directory.systemTemp.createTempSync('firefight-settings');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/token')..writeAsStringSync('  secret-token\n');

    final s = AppSettings()..applyArgs(['--mode=server', '--server=deck-host:7878', '--token-file=${file.path}']);
    expect(s.mode, AppMode.server);
    expect(s.server, 'deck-host:7878');
    expect(s.adminToken, 'secret-token');
  });

  test('a missing or empty --token-file keeps the existing token', () {
    final s = AppSettings(adminToken: 'saved')..applyArgs(['--token-file=/nonexistent/firefight-token']);
    expect(s.adminToken, 'saved');
  });

  test('flags without a value are ignored', () {
    final s = AppSettings(adminToken: 'saved')..applyArgs(['--start-hidden', '--no-tray']);
    expect(s.adminToken, 'saved');
  });
}
