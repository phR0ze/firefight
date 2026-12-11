import 'package:firefight/api/server_url.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('host:port is plain HTTP and WebSocket', () {
    final u = ServerUrl.parse('deck-host:7878');
    expect(u.secure, isFalse);
    expect(u.http('/api/admin/tasks').toString(), 'http://deck-host:7878/api/admin/tasks');
    expect(u.ws('/api/admin/ws').toString(), 'ws://deck-host:7878/api/admin/ws');
    expect(u.exposed, isTrue);
  });

  test('https URL uses TLS for both, keeping any path prefix', () {
    final u = ServerUrl.parse(' https://firefight.example.com/ff/ ');
    expect(u.secure, isTrue);
    expect(
      u.http('/api/admin/tasks', {'secs': '5'}).toString(),
      'https://firefight.example.com/ff/api/admin/tasks?secs=5',
    );
    expect(u.ws('/api/admin/ws').toString(), 'wss://firefight.example.com/ff/api/admin/ws');
    expect(u.exposed, isFalse);
  });

  test('plain HTTP to this machine is not exposed', () {
    for (final s in ['localhost:7878', '127.0.0.1:7878', 'http://[::1]:7878']) {
      expect(ServerUrl.parse(s).exposed, isFalse, reason: s);
    }
  });

  test('other schemes and missing hosts are rejected', () {
    expect(ServerUrl.tryParse('ftp://deck-host'), isNull);
    expect(ServerUrl.tryParse('https://'), isNull);
    expect(() => ServerUrl.parse('ftp://deck-host'), throwsFormatException);
  });
}
