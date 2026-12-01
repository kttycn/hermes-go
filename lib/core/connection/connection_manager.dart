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
  final Dio _dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 5),
    receiveTimeout: const Duration(seconds: 10),
    sendTimeout: const Duration(seconds: 10),
  ));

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

  String? _cookieHeader;

  /// 通过 Dashboard REST 读取服务端会话元数据（置顶/隐藏/标题/最近活跃）。
  /// 运行中的网关 WS `session.list` 不返回 pinned，而 Desktop 侧边栏正是以
  /// `GET /api/sessions` 的 `pinned` + `last_active` 排序，故与之对齐。
  Future<List<Map<String, dynamic>>> fetchSessionMeta() async {
    final config = _config;
    if (config == null || _cookieHeader == null) return const [];
    final resp = await _dio.get(
      '${config.baseUrl}/api/sessions',
      queryParameters: {'limit': 100},
      options: Options(headers: {'Cookie': _cookieHeader}),
    );
    if (resp.statusCode != 200) {
      throw StateError('读取会话元数据失败 (${resp.statusCode})');
    }
    final data = _stringKeyMap(resp.data);
    final rows = _asList(data['sessions'] ?? data);
    return rows.map((r) => _stringKeyMap(r)).toList();
  }

  /// 通过 Dashboard REST 写会话元数据（改名/归档/隐藏/置顶），与 Desktop 同源持久化。
  Future<Map<String, dynamic>> patchSession(
    String sessionId, {
    String? title,
    bool? archived,
    bool? hidden,
    bool? pinned,
  }) async {
    final config = _config;
    if (config == null || _cookieHeader == null) {
      throw StateError('未连接');
    }
    final body = <String, dynamic>{
      if (title != null) 'title': title,
      if (archived != null) 'archived': archived,
      if (hidden != null) 'hidden': hidden,
      if (pinned != null) 'pinned': pinned,
    };
    final resp = await _dio.patch(
      '${config.baseUrl}/api/sessions/$sessionId',
      data: body,
      options: Options(
        headers: {'Cookie': _cookieHeader},
        contentType: 'application/json',
      ),
    );
    if (resp.statusCode != 200) {
      throw StateError('更新会话失败 (${resp.statusCode})');
    }
    return _stringKeyMap(resp.data);
  }

  /// 通过 API Server (8642) 写会话置顶，Bearer apiKey 鉴权。
  Future<Map<String, dynamic>> patchSessionHTTP(
    String sessionId, {
    bool? pinned,
    String? title,
    bool? archived,
    bool? hidden,
  }) async {
    final config = _config;
    if (config == null) {
      throw StateError('未连接');
    }
    final apiKey = config.apiKey ?? '';
    if (apiKey.isEmpty) {
      throw StateError('未配置 API Server 密钥');
    }
    final body = <String, dynamic>{
      if (title != null) 'title': title,
      if (archived != null) 'archived': archived,
      if (hidden != null) 'hidden': hidden,
      if (pinned != null) 'pinned': pinned,
    };
    final resp = await _dio.patch(
      'http://${config.host}:8642/api/sessions/$sessionId',
      data: body,
      options: Options(
        headers: {'Authorization': 'Bearer $apiKey'},
        contentType: 'application/json',
      ),
    );
    if (resp.statusCode != 200) {
      throw StateError('API Server 更新失败 (${resp.statusCode})');
    }
    return _stringKeyMap(resp.data);
  }

  /// 设置会话置顶状态并同步到服务端（Desktop 同源 state.db）。
  ///
  /// 优先走 API Server（8642，Bearer apiKey）——Dashboard 网关（9119）的
  /// PATCH /api/sessions 在 0.23.x 上返回 500，只作为回退。
  Future<void> setSessionPinned(String sessionId, bool pinned) async {
    final config = _config;
    if (config == null || _cookieHeader == null) {
      throw StateError('未连接');
    }
    final apiKey = config.apiKey ?? '';
    if (apiKey.isNotEmpty) {
      try {
        await patchSessionHTTP(sessionId, pinned: pinned);
        return;
      } catch (_) {
        // 密钥无效或 8642 不可达，回退到网关
      }
    }
    try {
      await patchSession(sessionId, pinned: pinned);
      return;
    } catch (_) {
      // 两条通道都失败
    }
    throw StateError(apiKey.isEmpty
        ? '置顶同步失败：当前网关不支持写入。请在「编辑连接」里填写 API Server 密钥（主机 .env 中的 API_SERVER_KEY）'
        : '置顶同步失败：网关与 API Server 均拒绝写入，请检查 API Server 密钥是否正确');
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
      _cookieHeader = cookieHeader;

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
      lastError = _friendlyError(e, config);
      _setConnected(false);
      if (!_manualDisconnect && !_disposed) _scheduleReconnect();
      return false;
    }
  }

  /// 将 Dio/网络异常转化为面向用户的友好中文提示，避免把 Dio 原始异常文本直接展示给用户。
  static String _friendlyError(Object e, ConnectionConfig config) {
    final String networkUnreachable =
        '网络不通：无法连接 ${config.host}:${config.port}，请检查手机网络或 Tailscale 是否在线';

    if (e is DioException) {
      switch (e.type) {
        case DioExceptionType.connectionTimeout:
        case DioExceptionType.sendTimeout:
        case DioExceptionType.receiveTimeout:
        case DioExceptionType.connectionError:
          return networkUnreachable;
        case DioExceptionType.badCertificate:
          return 'HTTPS 证书校验失败';
        case DioExceptionType.badResponse:
          final statusCode = e.response?.statusCode;
          if (statusCode == 401) {
            return '用户名或密码错误';
          }
          if (statusCode == 403) {
            return '登录被拒绝（403）';
          }
          if (statusCode != null) {
            return '服务器错误（HTTP $statusCode）';
          }
          return '网络错误：${e.message ?? e.error ?? '未知'}';
        case DioExceptionType.cancel:
          return '连接已取消';
        default:
          final msg = e.message ?? '';
          if (msg.contains('SocketException') ||
              msg.contains('Connection refused') ||
              msg.contains('Failed host lookup')) {
            return networkUnreachable;
          }
          return '网络错误：${e.message ?? e.error ?? '未知'}';
      }
    }

    if (e is TimeoutException) {
      return networkUnreachable;
    }

    return '连接失败：$e';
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
