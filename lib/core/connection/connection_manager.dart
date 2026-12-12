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

  /// 暴露 Dio 实例供远程文件查询等场景使用（HTTP 请求沿用登录后的 cookie）。
  Dio get http => _dio;

  /// 登录后保存的 Cookie 头，供需要鉴权的 REST 调用（如 /api/fs/*）携带。
  String? get cookieHeader => _cookieHeader;

  /// 设置 Cookie Header（由登录成功后调用，供外部自动登录场景使用）。
  set cookieHeader(String? value) => _cookieHeader = value;

  /// 确保已登录（有有效 Cookie）。如果没有 Cookie 且配置有效，自动登录。
  /// 返回 true 表示已有可用 Cookie，false 表示无法获取。
  Future<bool> ensureAuthenticated() async {
    if (_cookieHeader != null && _cookieHeader!.isNotEmpty) return true;
    final config = _config;
    if (config == null || !config.isValid) return false;
    try {
      final loginResp = await _dio.post(
        '${config.baseUrl}/auth/password-login',
        data: {
          'provider': 'basic',
          'username': config.username,
          'password': config.password,
        },
        options: Options(contentType: 'application/json'),
      );
      if (loginResp.statusCode == 200) {
        final cookies = loginResp.headers['set-cookie'];
        _cookieHeader = cookies == null ? '' : cookies.join('; ');
        return _cookieHeader != null && _cookieHeader!.isNotEmpty;
      }
    } catch (_) {}
    return false;
  }

  /// 检查当前配置的 host 是否为模拟器内无法访问宿主机的 loopback 地址。
  /// Android 模拟器中 127.0.0.1 / localhost 指向模拟器自身，不是宿主机。
  bool get isLoopbackHost {
    final h = _config?.host ?? '';
    return h == '127.0.0.1' || h == 'localhost' || h == '::1';
  }

  ConnectionConfig? _config;
  bool _connected = false;
  bool _manualDisconnect = false;
  bool _disposed = false;
  int _reconnectAttempt = 0;
  Timer? _reconnectTimer;
  /// App 退到后台后的延时断连计时器（5 分钟内保持连接）。
  Timer? _bgDisconnectTimer;
  /// 当前是否处于后台，计时器到期时据此确认仍应断连。
  bool _appInBackground = false;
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

    // === 1.0.0 协议适配：模式检测与登录流程 ===
    // 检测是否为 loopback 模式：
    // - host 为 127.0.0.1 或 localhost 视为 loopback
    // - loopback 模式下：优先使用已保存的 cookie，无需重复登录
    // - non-loopback 模式：必须先登录获取 cookie
    final isLoopback = config.host == '127.0.0.1' || config.host == 'localhost';

    // 对所有模式：确保配置已保存
    try {
      await ConnectionConfig.save(config);
    } catch (_) {
      // 保存失败不应阻断本次连接。
    }

    // 非 loopback 模式：必须登录
    if (!isLoopback) {
      if (!config.isValid) {
        lastError = '请填写完整的主机、用户名和密码';
        _setConnected(false);
        return false;
      }
      // 执行登录
      try {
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
          lastError = '登录失败 (${loginResp.statusCode})';
          _setConnected(false);
          return false;
        }
        // 提取并保存 cookie header，供后续 _connectWithConfig 使用
        final cookies = loginResp.headers['set-cookie'];
        _cookieHeader = cookies == null ? '' : cookies.join('; ');
        // cookie 会自动保存在 Dio 的 BaseOptions 中，
        // 后续请求会自动携带 cookie
      } catch (e) {
        lastError = _friendlyError(e, config);
        _setConnected(false);
        if (!_manualDisconnect && !_disposed) _scheduleReconnect();
        return false;
      }
    }
    // loopback 模式：检查是否已有有效的 cookie（通过 _cookieHeader 成员变量）
    // _cookieHeader 在首次 connect 时为 null，之后的 connect 调用中会被保存
    else {
      // loopback 模式下：如果已有 cookie（_cookieHeader 不为 null 且不为空），则跳过登录
      // 否则，执行登录
      if (_cookieHeader == null || _cookieHeader!.isEmpty) {
        if (!config.isValid) {
          lastError = '请填写完整的主机、用户名和密码';
          _setConnected(false);
          return false;
        }
        // 执行登录
        try {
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
            lastError = '登录失败 (${loginResp.statusCode})';
            _setConnected(false);
            return false;
          }
          // 提取并保存 cookie header，供后续 _connectWithConfig 使用
          final cookies = loginResp.headers['set-cookie'];
          _cookieHeader = cookies == null ? '' : cookies.join('; ');
        } catch (e) {
          lastError = _friendlyError(e, config);
          _setConnected(false);
          if (!_manualDisconnect && !_disposed) _scheduleReconnect();
          return false;
        }
      }
      // 有保存的 cookie：跳过登录，直接使用现有 _cookieHeader
    }
    // === 1.0.0 协议适配结束 ===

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
    // 手动断开同时取消后台断连计时，避免计时器再次触发无意义的断连。
    _bgDisconnectTimer?.cancel();
    _bgDisconnectTimer = null;
    _appInBackground = false;
    rpc.disconnect();
    _setConnected(false);
  }

  /// App 进入后台：启动 5 分钟计时器；到期时若仍处于后台才主动断连。
  /// 5 分钟内的短暂后台切换不会中断连接。
  void onAppBackgrounded() {
    if (_disposed) return;
    _appInBackground = true;
    _bgDisconnectTimer?.cancel();
    _bgDisconnectTimer = Timer(const Duration(minutes: 5), () {
      _bgDisconnectTimer = null;
      // 回到前台后已由 onAppResumed 取消计时，这里直接忽略。
      if (_disposed || !_appInBackground) return;
      _manualDisconnect = true;
      _cancelReconnect();
      rpc.disconnect();
      _setConnected(false);
    });
  }

  /// App 回到前台：取消后台断连计时器；若已保存配置但未连接，
  /// 清除手动断开标记并立即以退避重置的方式发起重连（不等待）。
  void onAppResumed() {
    if (_disposed) return;
    _appInBackground = false;
    _bgDisconnectTimer?.cancel();
    _bgDisconnectTimer = null;
    final config = _config;
    if (config == null || _connected) return;
    connectNow();
  }

  /// 立即重连：供 UI 或生命周期手动触发。
  /// 若从未连接过（无配置），交给 connect()/编辑页处理。
  void connectNow() {
    if (_disposed) return;
    final config = _config;
    if (config == null || !config.isValid) return;
    _manualDisconnect = false;
    _cancelReconnect();
    _reconnectAttempt = 0;
    // fire-and-forget：不阻塞调用方，失败后由 _connectWithConfig 继续退避重试。
    unawaited(_connectWithConfig(config, resetBackoff: true));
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
    // 1.0.0 协议：WS `session.list` 默认 scope=live 只返回活跃会话（通常仅客户端自身连接
    // 建立的那一个），无法展示全部历史会话。改用 REST `/api/sessions`（与 Desktop 侧边栏
    // 同源）作为主数据源，返回全部已存储会话；REST 失败时回退 WS `session.list`。
    final config = _config;
    if (config == null || _cookieHeader == null) return const [];
    try {
      final resp = await _dio.get(
        '${config.baseUrl}/api/sessions',
        queryParameters: {'limit': 100},
        options: Options(headers: {'Cookie': _cookieHeader}),
      );
      if (resp.statusCode != 200) {
        throw StateError('读取会话列表失败 (${resp.statusCode})');
      }
      final data = _stringKeyMap(resp.data);
      return _asList(data['sessions'] ?? data);
    } catch (_) {
      // REST 失败时回退 WS（仅返回活跃会话，可能不完整）。
      final result = _stringKeyMap(await rpc.rpc('session.list', params: {
        'scope': 'live',
        'limit': 200,
      }));
      return _asList(result['sessions']);
    }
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

  /// 设置会话标题并同步到服务端（Desktop 同源 state.db）。
  ///
  /// 与 [setSessionPinned] 同构：优先走 API Server（8642，Bearer apiKey），
  /// 失败回退 Dashboard 网关 PATCH /api/sessions/{id}。两条都失败才抛错。
  Future<void> setSessionTitle(String sessionId, String title) async {
    final config = _config;
    if (config == null || _cookieHeader == null) {
      throw StateError('未连接');
    }
    final apiKey = config.apiKey ?? '';
    if (apiKey.isNotEmpty) {
      try {
        await patchSessionHTTP(sessionId, title: title);
        return;
      } catch (_) {
        // 密钥无效或 8642 不可达，回退到网关
      }
    }
    try {
      await patchSession(sessionId, title: title);
      return;
    } catch (_) {
      // 两条通道都失败
    }
    throw StateError(apiKey.isEmpty
        ? '改名同步失败：当前网关不支持写入。请在「编辑连接」里填写 API Server 密钥（主机 .env 中的 API_SERVER_KEY）'
        : '改名同步失败：网关与 API Server 均拒绝写入，请检查 API Server 密钥是否正确');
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
    // 取消后台延时断连计时器，避免 dispose 后仍触发断连逻辑。
    _bgDisconnectTimer?.cancel();
    _bgDisconnectTimer = null;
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

      // === 1.0.0 协议适配：使用已有的 _cookieHeader 获取 WS ticket ===
      // _cookieHeader 已在 connect() 中根据模式（loopback/non-loopback）设置
      // 直接使用它来请求 WS ticket
      final ticketResp = await _dio.post(
        '${config.baseUrl}/api/auth/ws-ticket',
        options: Options(
          headers: {'Cookie': _cookieHeader ?? ''},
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
      // 连接成功后确保不再残留重连计时器（清理可能的竞态）。
      _cancelReconnect();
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

  /// 从 gateway 获取可用模型列表（经 Dashboard 认证，复用现有 _cookieHeader）
  /// 返回格式为 provider/model 字符串列表，已按约束剔除禁用/付费模型
  Future<List<String>> fetchModelOptions() async {
    if (config == null || _cookieHeader == null) return <String>[];
    try {
      final resp = await _dio.get(
        '${config!.baseUrl}/api/model/options',
        options: Options(
          headers: {'Cookie': _cookieHeader},
          receiveTimeout: const Duration(seconds: 10),
        ),
      );
      if (resp.statusCode != 200) return <String>[];
      final data = resp.data as Map<String, dynamic>?;
      if (data == null) return <String>[];
      final providers = data['providers'] as List<dynamic>? ?? [];
      // 用 Set 去重：同一模型可能挂在多个 provider 下，避免清单出现重复项。
      final models = <String>{};
      for (var p in providers) {
        final ps = p['models'] as List<dynamic>? ?? [];
        for (var m in ps) {
          if (m is String) models.add(m);
        }
      }
      // 按约束剔除已禁用/付费模型（gateway 返回的 id 可能不带 provider 前缀，按短名匹配）
      return models
          .where((m) {
            final id = m.split('/').last;
            // 付费禁用：deepseek-v4.1-flash / deepseek-v4-pro
            if (id == 'deepseek-v4.1-flash' || id == 'deepseek-v4-pro') {
              return false;
            }
            // kiro/glm-5 配额已尽
            if (m.startsWith('kiro/') && id == 'glm-5') return false;
            return true;
          })
          .toList()
        ..sort();
    } catch (_) {
      return <String>[];
    }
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
