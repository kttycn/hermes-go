import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/connection_config.dart';
import '../rpc/gateway_rpc.dart';

/// 全局连接实例。ConnectionManager 继承 ChangeNotifier，状态变化会驱动 UI 刷新。
final connectionProvider =
    ChangeNotifierProvider<ConnectionManager>((ref) => ConnectionManager());

/// 已保存的连接配置。保存后调用 ref.invalidate(configProvider) 可重新读取。
final configProvider =
    FutureProvider<ConnectionConfig?>((ref) => ConnectionConfig.load());

class ConnectionManager extends ChangeNotifier {
  ConnectionManager() {
    _eventSubscription = rpc.events.listen(_onRpcEvent);
  }

  final GatewayRpc rpc = GatewayRpc();
  final Dio _dio = Dio();

  ConnectionConfig? _config;
  bool _connected = false;
  bool _manualDisconnect = false;
  bool _disposed = false;
  int _reconnectAttempt = 0;
  Timer? _reconnectTimer;
  StreamSubscription<Map<String, dynamic>>? _eventSubscription;

  String? lastError;

  bool get isConnected => _connected;
  bool get isReconnecting => _reconnectTimer != null;
  ConnectionConfig? get config => _config;

  Future<bool> connect(ConnectionConfig config) async {
    _manualDisconnect = false;
    _cancelReconnect();
    _reconnectAttempt = 0;
    _config = config;
    lastError = null;

    try {
      await ConnectionConfig.save(config);
    } catch (_) {
      // 保存失败不应阻断本次连接。
    }

    if (!config.isValid) {
      lastError = '请填写完整的主机、用户名和密码';
      _setConnected(false);
      return false;
    }

    return _connectWithConfig(config, resetBackoff: true);
  }

  Future<void> disconnect() async {
    _manualDisconnect = true;
    _cancelReconnect();
    _reconnectAttempt = 0;
    rpc.disconnect();
    _setConnected(false);
  }

  Future<Map<String, dynamic>> resumeSession(String sessionId) async {
    // session.resume 接受 session_id 参数，omit_messages: false 返回历史消息
    final result = await rpc.rpc('session.resume', params: {
      'session_id': sessionId,
      'omit_messages': false,
    });
    return _stringKeyMap(result);
  }

  Future<Map<String, dynamic>> submitPrompt(
    String sessionId,
    String text,
  ) async {
    final result = await rpc.rpc('prompt.submit', params: {
      'session_id': sessionId,
      'text': text,
    });
    return _stringKeyMap(result);
  }

  Future<List<dynamic>> listSessions() async {
    final result = _stringKeyMap(await rpc.rpc('session.list', params: {}));
    final sessions = _asList(result['sessions']);
    return sessions;
  }

  Future<Map<String, dynamic>> createSession({String? title}) async {
    final result = await rpc.rpc('session.create', params: {
      if (title != null && title.isNotEmpty) 'title': title,
    });
    return _stringKeyMap(result);
  }

  @override
  void dispose() {
    _disposed = true;
    _cancelReconnect();
    _eventSubscription?.cancel();
    rpc.dispose();
    super.dispose();
  }

  void _onRpcEvent(Map<String, dynamic> frame) {
    final method = frame['method']?.toString();
    if (method != '_disconnected' && method != '_rpc_error') return;

    if (method == '_rpc_error') {
      lastError = frame['error']?.toString() ?? 'WebSocket 连接错误';
    }
    _setConnected(false);
    _scheduleReconnect();
  }

  Future<bool> _connectWithConfig(
    ConnectionConfig config, {
    required bool resetBackoff,
  }) async {
    try {
      // 重连前先彻底关闭旧 socket，避免旧的 onDone 事件干扰。
      rpc.disconnect();

      final loginResp = await _dio.post(
        '${config.baseUrl}/auth/password-login',
        data: {
          'provider': 'basic',
          'username': config.username,
          'password': config.password,
        },
        options: Options(contentType: 'application/json'),
      );
      if (loginResp.statusCode != 200) {
        throw StateError('登录失败 (${loginResp.statusCode})');
      }

      final cookies = loginResp.headers['set-cookie'];
      final cookieHeader = cookies == null ? '' : cookies.join('; ');

      final ticketResp = await _dio.post(
        '${config.baseUrl}/api/auth/ws-ticket',
        options: Options(
          headers: {'Cookie': cookieHeader},
          contentType: 'application/json',
        ),
      );
      if (ticketResp.statusCode != 200) {
        throw StateError('获取 WS ticket 失败 (${ticketResp.statusCode})');
      }
      final ticket = _stringKeyMap(ticketResp.data)['ticket']?.toString() ?? '';
      if (ticket.isEmpty) throw StateError('服务未返回 WS ticket');

      await rpc.connect(
        config.wsUrl,
        ['hermes-gateway-v1', 'hermes-gateway-ticket.$ticket'],
      );

      _config = config;
      if (resetBackoff) _reconnectAttempt = 0;
      lastError = null;
      _setConnected(true);
      return true;
    } catch (e) {
      lastError = e.toString();
      _setConnected(false);
      if (!_manualDisconnect && !_disposed) _scheduleReconnect();
      return false;
    }
  }

  /// 指数退避重连：1s -> 2s -> 4s -> 8s -> 16s -> 30s（最大 30s）。
  void _scheduleReconnect() {
    if (_disposed || _manualDisconnect || _reconnectTimer != null) return;

    final delaySeconds = _reconnectAttempt >= 5 ? 30 : 1 << _reconnectAttempt;
    _reconnectAttempt++;

    _reconnectTimer = Timer(Duration(seconds: delaySeconds), () async {
      _reconnectTimer = null;
      if (_disposed || _manualDisconnect) return;

      try {
        final saved = await ConnectionConfig.load();
        final target = saved ?? _config;
        if (target == null || !target.isValid) return;
        _config = target;
        await _connectWithConfig(target, resetBackoff: false);
      } catch (e) {
        lastError = e.toString();
        _setConnected(false);
        _scheduleReconnect();
      }
      _safeNotify();
    });
    _safeNotify();
  }

  void _cancelReconnect() {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
  }

  void _setConnected(bool value) {
    if (_connected == value) return;
    _connected = value;
    _safeNotify();
  }

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  static Map<String, dynamic> _stringKeyMap(Object? value) {
    if (value is! Map) return <String, dynamic>{};
    return value.map(
      (key, dynamicValue) =>
          MapEntry<String, dynamic>(key.toString(), dynamicValue),
    );
  }

  static List<dynamic> _asList(dynamic value) {
    if (value is List) return value;
    if (value is Map) {
      for (final key in ['sessions', 'items', 'data', 'list']) {
        final v = value[key];
        if (v is List) return v;
      }
    }
    return <dynamic>[];
  }
}
