import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/connection/connection_manager.dart';
import '../../core/models/saved_connection.dart';

/// 已保存连接列表的 Provider
final savedConnectionsProvider =
  StateNotifierProvider<SavedConnectionsNotifier, List<SavedConnection>>((ref) {
return SavedConnectionsNotifier(ref);
});

/// 当前活跃连接的 Provider
final activeConnectionProvider = StateProvider<SavedConnection?>((ref) => null);

/// 各连接的服务端 Hermes 版本缓存（key=连接 id）。
/// 拿到一次后不再重复请求 /api/status；离线或失败时移除，UI 显示为空。
final serverVersionsProvider = StateProvider<Map<String, String?>>(
  (ref) => const {},
);

class SavedConnectionsNotifier extends StateNotifier<List<SavedConnection>> {
  final Ref ref;

  /// 已发起版本请求的连接 id，避免同一次轮询内重复登录 + 请求。
  final Set<String> _versionRequestsInFlight = <String>{};

  SavedConnectionsNotifier(this.ref) : super([]) {
    _load();
  }

  Future<void> _load() async {
    final connections = await ConnectionRepository.loadAll();
    state = connections;
  }

  Future<void> add(SavedConnection connection) async {
    await ConnectionRepository.add(connection);
    state = [...state, connection];
  }

  Future<void> update(SavedConnection connection) async {
    await ConnectionRepository.update(connection);
    state = [
      for (final c in state)
        if (c.id == connection.id) connection else c
    ];
  }

  Future<void> delete(String id) async {
    await ConnectionRepository.delete(id);
    state = state.where((c) => c.id != id).toList();
  }

  Future<void> updateOnlineStatus(String id, bool isOnline, {int? latencyMs}) async {
    final index = state.indexWhere((c) => c.id == id);
    if (index < 0) return;

    final updatedList = List<SavedConnection>.from(state);
    final target = updatedList[index];
    // 探测结果落库前先按新状态计算连接模式，与在线状态一同保存。
    final mode = _connectionMode(
      target.copyWith(isOnline: isOnline, latencyMs: isOnline ? latencyMs : null),
    );
    updatedList[index] = target.copyWith(
      isOnline: isOnline,
      latencyMs: isOnline ? latencyMs : null,
      mode: mode,
    );
    state = updatedList;

    // 异步保存到持久化存储
    await ConnectionRepository.saveAll(state);
  }

  /// 根据连接类型和在线状态计算显示模式。
  /// 局域网固定 LAN；Tailscale 按延迟推断（<100ms 视为直连，否则中继）。
  static String _connectionMode(SavedConnection c) {
    if (!c.isOnline) return 'OFFLINE';
    if (c.isTailscale) {
      final latency = c.latencyMs;
      if (latency != null && latency < 100) return 'DIRECT';
      return 'RELAY';
    }
    return 'LAN';
  }

  Future<void> refreshOnlineStatus() async {
    final dio = Dio();
    dio.options.connectTimeout = const Duration(seconds: 3);
    dio.options.receiveTimeout = const Duration(seconds: 3);

    _versionRequestsInFlight.clear();

    for (final connection in state) {
      _probeConnection(connection, dio);
    }
  }

  Future<void> _probeConnection(
      SavedConnection connection, Dio dio) async {
    try {
      final url = 'http://${connection.host}:${connection.port}/health';
      final sw = Stopwatch()..start();
      await dio.get(url);
      sw.stop();
      if (mounted) {
        updateOnlineStatus(connection.id, true, latencyMs: sw.elapsedMilliseconds);
        // 在线探测成功后，若该连接尚无版本缓存且未在请求中，顺带请求 /api/status
        _maybeFetchServerVersion(connection, dio);
      }
    } catch (_) {
      // 尝试探测登录端点
      try {
        final url =
            'http://${connection.host}:${connection.port}/auth/password-login';
        final sw = Stopwatch()..start();
        await dio.post(
          url,
          data: {'provider': 'basic', 'username': 'probe', 'password': 'probe'},
          options: Options(contentType: 'application/json'),
        );
        sw.stop();
        if (mounted) {
          updateOnlineStatus(connection.id, true, latencyMs: sw.elapsedMilliseconds);
          _maybeFetchServerVersion(connection, dio);
        }
      } catch (e) {
        // 任何响应都表示服务在线（即使是401）
        final isOnline = e is DioException &&
            (e.type == DioExceptionType.badResponse ||
                e.response?.statusCode != null);
        if (mounted) {
          updateOnlineStatus(connection.id, isOnline, latencyMs: null);
          if (!isOnline) {
            // 离线则清空版本缓存
            ref.read(serverVersionsProvider.notifier).update((m) => {
              ...m,
              connection.id: null,
            });
          }
        }
      }
    }
  }

  /// 若本地尚无该连接的版本缓存且未在请求中，用同一 Dio/Cookie 请求 /api/status 获取 version。
  Future<void> _maybeFetchServerVersion(
      SavedConnection connection, Dio dio) async {
    final versions = ref.read(serverVersionsProvider);
    if (versions[connection.id] != null ||
        _versionRequestsInFlight.contains(connection.id)) {
      return;
    }
    _versionRequestsInFlight.add(connection.id);
    try {
      final url = 'http://${connection.host}:${connection.port}/api/status';
      final resp = await dio.get(
        url,
        options: Options(validateStatus: (s) => s != null && s < 500),
      );
      if (resp.statusCode == 200 && resp.data is Map) {
        final ver = (resp.data as Map)['version']?.toString();
        if (ver != null && ver.isNotEmpty) {
          ref.read(serverVersionsProvider.notifier).update((m) => {
            ...m,
            connection.id: ver,
          });
        }
      }
    } catch (_) {
      // 静默忽略，版本保持 null，UI 显示为空
    } finally {
      _versionRequestsInFlight.remove(connection.id);
    }
  }
}

class ConnectionListScreen extends ConsumerStatefulWidget {
  const ConnectionListScreen({super.key});

  @override
  ConsumerState<ConnectionListScreen> createState() =>
      _ConnectionListScreenState();
}

class _ConnectionListScreenState extends ConsumerState<ConnectionListScreen> {
  /// 每 10 秒重新探测一次在线状态与时延，保证列表显示的是实时值。
  Timer? _probeTimer;

  /// 连接中 UI 状态：当前正在连接的主机/端口、读秒剩余秒数、连接是否已完成。
  String? _connectingHost;
  int? _connectingPort;
  int _connectSecondsLeft = 0;
  Timer? _connectTimer;
  bool _connectCompleted = false;

  /// 连接失败横幅文字：网络不通时在卡片内就地显示，2 秒后自动清空。
  String? _connectFailText;

  @override
  void initState() {
    super.initState();
    // 延迟探测：等待连接列表异步加载完成、Dio/网络就绪，避免首次误判为离线。
    Future.delayed(const Duration(milliseconds: 800), () {
      if (mounted) {
        ref.read(savedConnectionsProvider.notifier).refreshOnlineStatus();
      }
    });
    _probeTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      if (mounted) {
        ref.read(savedConnectionsProvider.notifier).refreshOnlineStatus();
      }
    });
  }

  @override
  void dispose() {
    _probeTimer?.cancel();
    _connectTimer?.cancel();
    super.dispose();
  }

  /// 启动“连接中”读秒 UI：显示“尝试连接 host:port (N s)”，读秒 12 秒。
  void _startConnectingUI(String host, int port) {
    _connectingHost = host;
    _connectingPort = port;
    _connectSecondsLeft = 12;
    _connectCompleted = false;
    // 新一次连接尝试：清掉上一次的失败横幅，避免残留误读。
    _connectFailText = null;
    setState(() {});
    _connectTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      setState(() {
        _connectSecondsLeft--;
      });
      if (_connectSecondsLeft <= 0) {
        timer.cancel();
        if (!_connectCompleted && mounted) {
          // 先保存 host/port，避免清空后取到 null；停掉读秒后在卡片内显示失败横幅。
          final host = _connectingHost ?? '';
          final port = _connectingPort ?? 0;
          _stopConnectingUI();
          _showConnectFailBanner(host, port);
        }
      }
    });
  }

  /// 停止“连接中”读秒 UI，标记连接流程已结束。
  void _stopConnectingUI() {
    _connectCompleted = true;
    _connectTimer?.cancel();
    if (mounted) {
      setState(() {
        _connectingHost = null;
        _connectingPort = null;
      });
    }
  }

  /// 显示 SnackBar 并强制 2 秒后关闭。
  /// 带 action 的 SnackBar 在无障碍导航开启时（模拟器/部分 ROM）不会自动消失，
  /// 故不依赖 duration，直接定时 hideCurrentSnackBar。
  void _showSnack2s(SnackBar snack) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(snack);
    Future.delayed(const Duration(seconds: 2), () {
      if (!mounted) return;
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
    });
  }

  /// 连接失败横幅：在对应连接卡片内就地显示“尝试连接 host:port，网络不通”，
  /// 2 秒后自动清空，不再弹 SnackBar 打断操作。
  void _showConnectFailBanner(String host, int port) {
    if (!mounted) return;
    final text = '尝试连接 $host:$port，网络不通';
    setState(() {
      _connectFailText = text;
    });
    Future.delayed(const Duration(seconds: 2), () {
      if (!mounted) return;
      setState(() {
        // 仅清空同一条横幅，避免误清期间新产生的提示。
        if (_connectFailText == text) {
          _connectFailText = null;
        }
      });
    });
  }

  /// 登录失败后的分类错误提示，绝不展示 Dio 原始异常文本。
  /// 网络不通已在连接卡片内用失败横幅提示，这里只处理其余登录错误。
  void _showLoginError(String error) {
    if (!mounted) return;
    String content;
    if (error == '用户名或密码错误') {
      content = '用户名或密码错误';
    } else if (error == '登录被拒绝（403）') {
      content = '登录被拒绝（403）';
    } else if (error.startsWith('服务器错误')) {
      content = error;
    } else {
      content = error;
    }
    _showSnack2s(SnackBar(
        content: Row(
          children: [
            Icon(
              Icons.error_outline,
              color: Theme.of(context).colorScheme.error,
              size: 20,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                content,
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurface,
                ),
              ),
            ),
          ],
        ),
        // 中性浮层底 + 红色图标，两类主题都不刺眼；2 秒自动消失。
        backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
        duration: const Duration(seconds: 2),
      ));
  }

  Future<void> _handleLogin(SavedConnection connection) async {
    if (!connection.isValid) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请先编辑连接，填写完整配置')),
      );
      context.push('/connections/${connection.id}');
      return;
    }

    if (!connection.isOnline) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('连接离线'),
          content: Text('${connection.name} 当前离线，是否仍尝试连接？'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('继续'),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
    }

    // 启动“连接中”读秒 UI（按钮区域/页面底部显示）。
    _startConnectingUI(connection.host, connection.port);

    final config = connection.toConnectionConfig();
    final manager = ref.read(connectionProvider);
    final success = await manager.connect(config);

    _stopConnectingUI();
    if (!mounted) return;

    if (success) {
      // 连接成功：同时清空可能残留的失败横幅。
      setState(() {
        _connectFailText = null;
      });
      ref.read(activeConnectionProvider.notifier).state = connection;
      context.go('/sessions');
    } else {
      final error = manager.lastError ?? '连接失败';
      if (error.startsWith('网络不通')) {
        // 网络不通：停掉读秒，在卡片内就地显示失败横幅，2 秒后自动消失。
        _stopConnectingUI();
        _showConnectFailBanner(connection.host, connection.port);
      } else {
        _showLoginError(error);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final connections = ref.watch(savedConnectionsProvider);
    final connectionManager = ref.watch(connectionProvider);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Hermes go'),
        actions: [
          if (connectionManager.isConnected)
            Padding(
              padding: const EdgeInsets.only(left: 14, right: 16),
              child: Row(
                children: [
                  Container(
                    width: 8,
                    height: 8,
                    decoration: const BoxDecoration(
                      color: Colors.green,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 4),
                  const Text('已连接', style: TextStyle(fontSize: 12)),
                ],
              ),
            ),
          IconButton(
            icon: const Icon(Icons.settings_outlined),
            tooltip: '设置（界面风格）',
            onPressed: () => context.push('/settings'),
          ),
          IconButton(
            icon: const Icon(Icons.refresh),
            onPressed: () {
              ref
                  .read(savedConnectionsProvider.notifier)
                  .refreshOnlineStatus();
            },
          ),
        ],
      ),
      body: connections.isEmpty
          ? _buildEmptyState()
          : _buildConnectionList(connections),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => context.push('/connections/new'),
        icon: const Icon(Icons.add),
        label: const Text('新建连接'),
        // FAB 改为主题主色，适配深/浅色主题。
        backgroundColor: Theme.of(context).colorScheme.primary,
        foregroundColor: Theme.of(context).colorScheme.onPrimary,
      ),
    );
  }

  Widget _buildEmptyState() {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.link_off, size: 64, color: scheme.onSurfaceVariant),
          const SizedBox(height: 16),
          Text(
            '暂无保存的连接',
            style: TextStyle(color: scheme.onSurfaceVariant),
          ),
          const SizedBox(height: 24),
          FilledButton.icon(
            onPressed: () => context.push('/connections/new'),
            icon: const Icon(Icons.add),
            label: const Text('新建连接'),
            // 空状态页的“新建连接”按钮改为主题主色，适配深/浅色主题。
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.primary,
              foregroundColor: Theme.of(context).colorScheme.onPrimary,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildConnectionList(List<SavedConnection> connections) {
    return ListView.builder(
      padding: const EdgeInsets.all(16),
      itemCount: connections.length,
      itemBuilder: (context, index) {
        final connection = connections[index];
        final isConnecting =
            _connectingHost == connection.host && _connectingPort == connection.port;
        // 失败横幅只属于刚才尝试的连接，按 host:port 匹配卡片，避免串到其他卡片。
        final failText = _connectFailText ==
                '尝试连接 ${connection.hostPort}，网络不通'
            ? _connectFailText
            : null;
        return _ConnectionCard(
          connection: connection,
          onLogin: () => _handleLogin(connection),
          onEdit: () => context.push('/connections/${connection.id}'),
          onDelete: () => _handleDelete(connection),
          isConnecting: isConnecting,
          secondsLeft: isConnecting ? _connectSecondsLeft : 0,
          failText: failText,
          serverVersion: ref.watch(serverVersionsProvider)[connection.id],
        );
      },
    );
  }

  Future<void> _handleDelete(SavedConnection connection) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除连接'),
        content: Text('确定删除 "${connection.name}" 吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            // 删除确认按钮改为主题错误色，适配深/浅色主题。
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
              foregroundColor: Theme.of(context).colorScheme.onError,
            ),
            child: const Text('删除'),
          ),
        ],
      ),
    );

    if (confirmed == true) {
      await ref.read(savedConnectionsProvider.notifier).delete(connection.id);
    }
  }
}

class _ConnectionCard extends StatelessWidget {
  final SavedConnection connection;
  final VoidCallback onLogin;
  final VoidCallback onEdit;
  final VoidCallback onDelete;
  /// 当前是否正在对该连接进行“连接中”读秒（与连接列表页共享的 UI 状态）。
  final bool isConnecting;
  final int secondsLeft;

  /// 网络不通时的就地失败横幅文字（仅该连接卡片显示）。
  final String? failText;

  /// 服务端 Hermes 版本号（如 "0.23.5"），来自按连接 ID 缓存的 Provider，与 latencyMs/online 同级。
  final String? serverVersion;

  const _ConnectionCard({
    required this.connection,
    required this.onLogin,
    required this.onEdit,
    required this.onDelete,
    this.isConnecting = false,
    this.secondsLeft = 0,
    this.failText,
    this.serverVersion,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    // 地址与用户名合并为一行，压缩卡片高度。
    final subtitle = connection.username.isEmpty
        ? connection.hostPort
        : '${connection.hostPort} · ${connection.username}';
    return Card(
      // 卡片间距收紧，一屏可完整显示 3 个连接。
      margin: const EdgeInsets.only(bottom: 6),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 名称与在线状态徽章同一行，不再单独占一行。
            Row(
              children: [
                Expanded(
                  child: Text(
                    connection.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.bold,
                        ),
                  ),
                ),
                const SizedBox(width: 8),
                // 服务端 Hermes 版本号（独立文本，不在胶囊内）
                if (serverVersion != null && serverVersion!.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: Text(
                      'v$serverVersion',
                      style: TextStyle(
                        fontSize: 11,
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                _OnlineBadge(
                  isOnline: connection.isOnline,
                  latencyMs: connection.latencyMs,
                  mode: connection.mode,
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    fontSize: 12,
                    color: colorScheme.onSurfaceVariant,
                  ),
            ),
            const SizedBox(height: 6),
            // 连接中读秒：显示“尝试连接 host:port (N s)”，优先展示在按钮区域上方。
            if (isConnecting)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: colorScheme.primaryContainer,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  children: [
                    const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '尝试连接 ${connection.host}:${connection.port} ($secondsLeft s)',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                          color: colorScheme.onPrimaryContainer,
                        ),
                      ),
                    ),
                  ],
                ),
              )
            // 网络不通：复用同一横幅位置，柔和底色 + wifi_off 图标，不显示 spinner。
            else if (failText != null)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: colorScheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: colorScheme.error.withAlpha(120),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.wifi_off,
                      size: 14,
                      color: colorScheme.error,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        failText!,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                          color: colorScheme.error,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 4),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                // 编辑按钮：主题主色前景
                TextButton.icon(
                  onPressed: onEdit,
                  icon: const Icon(Icons.edit, size: 16),
                  label: const Text('编辑'),
                  style: TextButton.styleFrom(
                    foregroundColor: colorScheme.primary,
                    visualDensity: VisualDensity.compact,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  ),
                ),
                const SizedBox(width: 4),
                // 删除按钮：主题错误色（深色下柔和红），不再硬编码亮红
                TextButton.icon(
                  onPressed: onDelete,
                  icon: const Icon(Icons.delete, size: 16),
                  label: const Text('删除'),
                  style: TextButton.styleFrom(
                    foregroundColor: colorScheme.error,
                    visualDensity: VisualDensity.compact,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  ),
                ),
                const SizedBox(width: 4),
                // 登录按钮：主题主色背景+前景，适配深/浅色
                FilledButton.icon(
                  onPressed: onLogin,
                  icon: const Icon(Icons.login, size: 16),
                  label: const Text('登录'),
                  style: FilledButton.styleFrom(
                    backgroundColor: colorScheme.primary,
                    foregroundColor: colorScheme.onPrimary,
                    visualDensity: VisualDensity.compact,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _OnlineBadge extends StatelessWidget {
  final bool isOnline;
  final int? latencyMs;
  /// 当前连接模式（LAN / DIRECT / RELAY / OFFLINE / UNKNOWN），未知时显示 UNKNOWN。
  final String? mode;

  const _OnlineBadge({
    required this.isOnline,
    this.latencyMs,
    this.mode,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: isOnline
            ? Colors.green.shade100.withAlpha(60)
            : Colors.grey.withAlpha(60),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              color: isOnline ? Colors.green : Colors.grey,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 4),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                isOnline
                    ? (latencyMs != null ? '${latencyMs}ms' : '在线')
                    : '离线',
                style: TextStyle(
                  fontSize: 12,
                  color: isOnline ? Colors.green.shade300 : Colors.grey.shade400,
                ),
              ),
              const SizedBox(height: 1),
              Text(
                mode ?? 'UNKNOWN',
                style: TextStyle(
                  fontSize: 10,
                  color: colorScheme.onSurfaceVariant,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
