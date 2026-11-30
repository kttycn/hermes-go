import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

class ConnectionConfig {
  final String host;
  final int port;
  final String username;
  final String password;
  final String? apiKey;

  const ConnectionConfig({
    required this.host,
    this.port = 9119,
    required this.username,
    required this.password,
    this.apiKey,
  });

  String get baseUrl => 'http://$host:$port';

  String get wsUrl => 'ws://$host:$port/api/ws';

  Map<String, dynamic> toJson() => {
        'host': host,
        'port': port,
        'username': username,
        'password': password,
        'apiKey': apiKey,
      };

  factory ConnectionConfig.fromJson(Map<String, dynamic> json) => ConnectionConfig(
        host: json['host'] as String,
        port: json['port'] as int? ?? 9119,
        username: json['username'] as String,
        password: json['password'] as String,
        apiKey: json['apiKey'] as String?,
      );

  bool get isValid => host.isNotEmpty && username.isNotEmpty && password.isNotEmpty;

  static const _key = 'hermes_go_connection';

  static Future<ConnectionConfig?> load() async {
    final prefs = await SharedPreferences.getInstance();
    final json = prefs.getString(_key);
    if (json == null) return null;
    try {
      return ConnectionConfig.fromJson(
          jsonDecode(json) as Map<String, dynamic>);
    } catch (_) {
      return null;
    }
  }

  static Future<void> save(ConnectionConfig config) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key, jsonEncode(config.toJson()));
  }
}
