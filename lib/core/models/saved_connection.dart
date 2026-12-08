import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import 'connection_config.dart';

/// 已保存的连接配置，包含 id、名称和在线状态缓存
class SavedConnection {
  final String id;
  final String name;
  final String host;
  final int port;
  final String username;
  final String password;
  final String apiKey;
  final bool isOnline;
  /// 在线时延（毫秒），null 表示未知
  final int? latencyMs;
  /// 当前连接模式（LAN / DIRECT / RELAY / OFFLINE / UNKNOWN）
  final String? mode;

  const SavedConnection({
    required this.id,
    required this.name,
    required this.host,
    this.port = 9119,
    required this.username,
    this.password = '',
    this.apiKey = '',
    this.isOnline = false,
    this.latencyMs,
    this.mode,
  });

  /// 转换为 ConnectionConfig 用于实际连接
  ConnectionConfig toConnectionConfig() => ConnectionConfig(
        host: host,
        port: port,
        username: username,
        password: password,
        apiKey: apiKey.isEmpty ? null : apiKey,
      );

  String get hostPort => '$host:$port';

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'host': host,
        'port': port,
        'username': username,
        'password': password,
        'apiKey': apiKey,
        'isOnline': isOnline,
        'latencyMs': latencyMs,
        'mode': mode,
      };

  factory SavedConnection.fromJson(Map<String, dynamic> json) => SavedConnection(
        id: json['id'] as String? ?? const Uuid().v4(),
        name: json['name'] as String? ?? 'Unnamed',
        host: json['host'] as String? ?? '',
        port: json['port'] as int? ?? 9119,
        username: json['username'] as String? ?? '',
        password: json['password'] as String? ?? '',
        apiKey: json['apiKey'] as String? ?? '',
        isOnline: json['isOnline'] as bool? ?? false,
        latencyMs: json['latencyMs'] as int?,
        mode: json['mode'] as String?,
      );

  /// 创建副本，允许更新部分字段
  SavedConnection copyWith({
    String? id,
    String? name,
    String? host,
    int? port,
    String? username,
    String? password,
    String? apiKey,
    bool? isOnline,
    int? latencyMs,
    String? mode,
  }) =>
      SavedConnection(
        id: id ?? this.id,
        name: name ?? this.name,
        host: host ?? this.host,
        port: port ?? this.port,
        username: username ?? this.username,
        password: password ?? this.password,
        apiKey: apiKey ?? this.apiKey,
        isOnline: isOnline ?? this.isOnline,
        latencyMs: latencyMs ?? this.latencyMs,
        mode: mode ?? this.mode,
      );

  bool get isValid =>
      host.isNotEmpty && username.isNotEmpty && password.isNotEmpty;

  /// 判断是否为 Tailscale 连接（host 以 "100." 开头即 Tailscale CGNAT 段）
  bool get isTailscale => host.startsWith('100.');
}

/// 连接仓库，管理保存的连接列表
class ConnectionRepository {
  static const _key = 'hermes_go_connections';
  static const _oldKey = 'hermes_go_connection'; // 旧的单连接配置 key

  static Future<List<SavedConnection>> loadAll() async {
    final prefs = await SharedPreferences.getInstance();

    // 尝试迁移旧配置
    await _migrateOldConfig(prefs);

    final json = prefs.getString(_key);
    if (json == null) {
      // 没有保存的连接，返回预设连接
      return _getDefaultConnections();
    }

    try {
      final list = jsonDecode(json) as List;
      final connections =
          list.map((e) => SavedConnection.fromJson(e as Map<String, dynamic>))
                  .toList();
      if (connections.isEmpty) {
        return _getDefaultConnections();
      }
      return connections;
    } catch (_) {
      return _getDefaultConnections();
    }
  }

  static Future<void> saveAll(List<SavedConnection> connections) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _key, jsonEncode(connections.map((c) => c.toJson()).toList()));
  }

  static Future<void> add(SavedConnection connection) async {
    final connections = await loadAll();
    connections.add(connection);
    await saveAll(connections);
  }

  static Future<void> update(SavedConnection connection) async {
    final connections = await loadAll();
    final index = connections.indexWhere((c) => c.id == connection.id);
    if (index >= 0) {
      connections[index] = connection;
      await saveAll(connections);
    }
  }

  static Future<void> delete(String id) async {
    final connections = await loadAll();
    connections.removeWhere((c) => c.id == id);
    await saveAll(connections);
  }

  static Future<void> updateOnlineStatus(
      String id, bool isOnline, int? latencyMs, List<SavedConnection> currentList) async {
    final index = currentList.indexWhere((c) => c.id == id);
    if (index >= 0) {
      currentList[index] = currentList[index]
          .copyWith(isOnline: isOnline, latencyMs: latencyMs);
      await saveAll(currentList);
    }
  }

  /// 迁移旧的单连接配置到新格式
  static Future<void> _migrateOldConfig(SharedPreferences prefs) async {
    final oldJson = prefs.getString(_oldKey);
    if (oldJson == null) return; // 没有旧配置

    final newJson = prefs.getString(_key);
    if (newJson != null) return; // 已经有新配置，不迁移

    try {
      final oldConfig = ConnectionConfig.fromJson(
          jsonDecode(oldJson) as Map<String, dynamic>);
      // 将旧配置迁移为新格式
      final migrated = SavedConnection(
        id: const Uuid().v4(),
        name: 'Migrated Connection',
        host: oldConfig.host,
        port: oldConfig.port,
        username: oldConfig.username,
        password: oldConfig.password,
      );
      await prefs.setString(
          _key, jsonEncode([migrated.toJson()]));
      // 清除旧配置
      await prefs.remove(_oldKey);
    } catch (_) {
      // 迁移失败，忽略
    }
  }

  /// 默认预设连接
  static List<SavedConnection> _getDefaultConnections() => [
        SavedConnection(
          id: const Uuid().v4(),
          name: '本机(局域网)',
          host: '192.168.3.184',
          port: 9119,
          username: 'admin',
          password: '',
        ),
        SavedConnection(
          id: const Uuid().v4(),
          name: 'Tailscale',
          host: '100.92.224.24',
          port: 9119,
          username: 'admin',
          password: '',
        ),
      ];
}
