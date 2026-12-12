import 'dart:io';

import 'package:firefight/api/server_url.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/io_client.dart';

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

  test('plain HTTP is allowed on the local network only', () {
    for (final s in [
      'deck-host:7878',
      'deck-host.local:7878',
      'deck-host.lan:7878',
      'deck-host.home.arpa:7878',
      '10.0.0.2:7878',
      '172.16.0.2:7878',
      '172.31.255.2:7878',
      '192.168.0.2:7878',
      '169.254.0.2:7878',
      'http://[fd00::2]:7878',
      'http://[fe80::2]:7878',
    ]) {
      expect(ServerUrl.parse(s).isLan, isTrue, reason: s);
    }
    for (final s in [
      'firefight.example.com:7878',
      'http://firefight.example.com',
      'ws://firefight.example.com',
      '203.0.113.2:7878',
      '172.32.0.2:7878',
      'http://[2001:db8::2]:7878',
    ]) {
      expect(() => ServerUrl.parse(s), throwsFormatException, reason: s);
    }
    expect(ServerUrl.parse('https://203.0.113.2').secure, isTrue, reason: 'TLS is fine anywhere');
  });

  test('other schemes and missing hosts are rejected', () {
    expect(ServerUrl.tryParse('ftp://deck-host'), isNull);
    expect(ServerUrl.tryParse('https://'), isNull);
    expect(() => ServerUrl.parse('ftp://deck-host'), throwsFormatException);
  });

  test('a name is only used if every address it resolves to is private', () async {
    Future<List<InternetAddress>> resolvesTo(List<String> ips) async => [for (final ip in ips) InternetAddress(ip)];

    final lan = await ServerUrl.vetAddress('deck-host', lookup: (_) => resolvesTo(['192.168.1.2', 'fd00::2']));
    expect(lan.address, '192.168.1.2');
    for (final ips in [
      ['203.0.113.2'],
      ['192.168.1.2', '203.0.113.2'],
      ['::ffff:203.0.113.2'],
      ['2001:db8::2'],
    ]) {
      await expectLater(
        ServerUrl.vetAddress('deck-host.lan', lookup: (_) => resolvesTo(ips)),
        throwsA(isA<PublicAddressException>()),
        reason: '$ips',
      );
    }
    expect(ServerUrl.isPrivateAddress(InternetAddress('::ffff:10.0.0.2')), isTrue);
    expect(ServerUrl.isPrivateAddress(InternetAddress('::1')), isTrue);
  });

  test('the plain HTTP client connects to a vetted local server', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen(
      (req) => req.response
        ..write('ok')
        ..close(),
    );

    final client = IOClient(ServerUrl.parse('localhost:${server.port}').httpClient());
    addTearDown(client.close);
    final res = await client.get(ServerUrl.parse('localhost:${server.port}').http('/api/health'));
    expect(res.body, 'ok');
  });
}
