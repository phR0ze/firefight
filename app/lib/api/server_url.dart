import 'dart:io';

import 'package:flutter/foundation.dart';

/// Thrown when a plain HTTP server name resolves to an address outside the local network.
class PublicAddressException implements Exception {
  PublicAddressException(this.host, this.address);
  final String host;
  final InternetAddress address;

  @override
  String toString() =>
      'plain HTTP refused: $host resolves to public address ${address.address}; use an https:// address';
}

/// The server address setting: `host:port` for plain HTTP (local dev, or a trusted LAN), or a URL
/// such as `https://firefight.example.com` for a server behind a TLS reverse proxy.
///
/// Plain HTTP is refused for anything that isn't on this machine or the local network, so the
/// admin token is never sent in clear text across the internet. [parse] checks the name;
/// [httpClient] checks every address it resolves to when connecting.
class ServerUrl {
  ServerUrl._(this.secure, this._base);

  /// Throws [FormatException] when [server] is neither `host:port` nor an http(s)/ws(s) URL.
  factory ServerUrl.parse(String server) {
    final s = server.trim();
    final scheme = s.contains('://') ? s.substring(0, s.indexOf('://')).toLowerCase() : null;
    final secure = switch (scheme) {
      null || 'http' || 'ws' => false,
      'https' || 'wss' => true,
      _ => throw FormatException('Unsupported scheme "$scheme"; use https:// or host:port'),
    };
    final rest = scheme == null ? s : s.substring(scheme.length + 3);
    final base = Uri.parse('${secure ? 'https' : 'http'}://$rest');
    if (base.host.isEmpty) throw FormatException('No host in "$server"');
    final url = ServerUrl._(secure, base.replace(path: base.path.replaceAll(RegExp(r'/+$'), '')));
    if (!secure && !url.isLocal && !url.isLan) {
      throw FormatException('Plain HTTP is only allowed on the local network; use an https:// address');
    }
    return url;
  }

  /// [ServerUrl.parse], or null when [server] isn't a valid address.
  static ServerUrl? tryParse(String server) {
    try {
      return ServerUrl.parse(server);
    } on FormatException {
      return null;
    }
  }

  /// Whether traffic to the server is encrypted (TLS).
  final bool secure;
  final Uri _base;

  /// HTTP(S) URL of [path] (starting with `/`) on the server.
  Uri http(String path, [Map<String, String>? query]) =>
      _base.replace(path: '${_base.path}$path', queryParameters: query);

  /// WebSocket URL of [path] (starting with `/`) on the server.
  Uri ws(String path) => _base.replace(scheme: secure ? 'wss' : 'ws', path: '${_base.path}$path');

  /// Whether the server is on this machine, where plain HTTP never crosses the network.
  bool get isLocal {
    final h = _base.host;
    return h == 'localhost' || h == '::1' || h.startsWith('127.');
  }

  /// Whether the server's name looks local: a private or link-local address, a name without
  /// dots, or a name under a local-only domain such as `.local` or `.home.arpa`. Names can still
  /// resolve anywhere, so [httpClient] checks the addresses too.
  bool get isLan {
    final h = _base.host.toLowerCase();
    final ip = InternetAddress.tryParse(h);
    if (ip == null) return !h.contains('.') || _lanSuffixes.any(h.endsWith);
    return isPrivateAddress(ip);
  }

  /// Whether [a] is on this machine or the local network: loopback, the private IPv4 ranges,
  /// link-local, or IPv6 unique local. IPv4-mapped IPv6 addresses are judged by their IPv4 part.
  static bool isPrivateAddress(InternetAddress a) {
    var b = a.rawAddress;
    if (a.type == InternetAddressType.IPv6 && b.sublist(0, 10).every((x) => x == 0) && b[10] == 0xff && b[11] == 0xff) {
      b = b.sublist(12);
    }
    if (b.length == 4) {
      return b[0] == 127 ||
          b[0] == 10 ||
          (b[0] == 172 && b[1] & 0xf0 == 16) ||
          (b[0] == 192 && b[1] == 168) ||
          (b[0] == 169 && b[1] == 254);
    }
    // Loopback ::1, unique local fc00::/7 and link-local fe80::/10.
    return a.isLoopback || b[0] & 0xfe == 0xfc || (b[0] == 0xfe && b[1] & 0xc0 == 0x80);
  }

  /// HTTP client for talking to the server. Over plain HTTP it bypasses any proxy, resolves the
  /// name itself and connects only if every address it resolves to is private (see
  /// [vetAddress]), so a name that resolves to a public address never receives the token. The
  /// socket goes to the address that was checked, which leaves no window for DNS to change.
  HttpClient httpClient() {
    final client = HttpClient();
    if (secure) return client;
    return client
      ..findProxy = ((_) => 'DIRECT')
      ..connectionFactory = (uri, _, _) async => Socket.startConnect(await vetAddress(uri.host), uri.port);
  }

  /// Resolve [host] and return an address to connect to, or throw [PublicAddressException] if
  /// any of its addresses is outside the local network.
  @visibleForTesting
  static Future<InternetAddress> vetAddress(
    String host, {
    Future<List<InternetAddress>> Function(String host) lookup = InternetAddress.lookup,
  }) async {
    final addresses = await lookup(host);
    if (addresses.isEmpty) throw SocketException('no address for $host');
    for (final a in addresses) {
      if (!isPrivateAddress(a)) throw PublicAddressException(host, a);
    }
    return addresses.first;
  }

  static const _lanSuffixes = ['.local', '.lan', '.home.arpa', '.internal'];

  /// Plain HTTP to another machine on the local network: the admin token and task commands
  /// cross it unencrypted.
  bool get exposed => !secure && !isLocal;
}
