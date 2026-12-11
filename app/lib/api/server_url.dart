/// The server address setting: `host:port` for plain HTTP (local dev, or a trusted LAN), or a URL
/// such as `https://firefight.example.com` for a server behind a TLS reverse proxy.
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
    return ServerUrl._(secure, base.replace(path: base.path.replaceAll(RegExp(r'/+$'), '')));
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

  /// Plain HTTP to another machine: the admin token and task commands cross the network unencrypted.
  bool get exposed => !secure && !isLocal;
}
