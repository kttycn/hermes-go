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
  return SavedConnectionsNotifier();
});

/// 当前活跃连接的 Provider
final activeConnectionProvider = StateProvider<SavedConnection?>((ref) => null);

class SavedConnectionsNotifier extends StateNotifier<List<SavedConnection>> {
  SavedConnectionsNotifier() : super([]) {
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
    updatedList[index] = updatedList[index]
        .copyWith(isOnline: isOnline, latencyMs: isOnline ? latencyMs : null);
    state = updatedList;
    
    // 异步保存到持久化存储
    await ConnectionRepository.saveAll(state);
  }

  Future<void> refreshOnlineStatus() async {
    final dio = Dio();
    dio.options.connectTimeout = const Duration(seconds: 3);
    dio.options.receiveTimeout = const Duration(seconds: 3);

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
        }
      } catch (e) {
        // 任何响应都表示服务在线（即使是401）
        final isOnline = e is DioException &&
            (e.type == DioExceptionType.badResponse ||
                e.response?.statusCode != null);
        if (mounted) {
          updateOnlineStatus(connection.id, isOnline, latencyMs: null);
        }
      }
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
          // 先保存 host/port，避免清空后取到 null；清掉读秒 UI 再提示。
          final host = _connectingHost ?? '';
          final port = _connectingPort ?? 0;
          setState(() {
            _connectingHost = null;
            _connectingPort = null;
          });
          _showConnectionUnreachable(host, port);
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

  /// 读秒结束后仍不可达：显示明显提示，并给“编辑”入口。
  void _showConnectionUnreachable(String host, int port) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Row(
          children: [
            const Icon(Icons.error_outline, color: Colors.white, size: 20),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                '连接不通：无法连接 $host:$port，请检查手机网络或 Tailscale 是否在线',
              ),
            ),
          ],
        ),
        backgroundColor: Colors.red.shade700,
        duration: const Duration(seconds: 6),
        action: SnackBarAction(
          label: '编辑',
          onPressed: () {
            // 从 provider 读取当前连接列表，找到匹配地址的连接跳转到编辑页。
            final all = ref.read(savedConnectionsProvider);
            final idx = all.indexWhere(
              (c) => c.host == host && c.port == port,
            );
            if (idx >= 0) {
              context.push('/connections/${all[idx].id}');
            }
          },
        ),
      ));
  }

  /// 登录失败后的分类错误提示，绝不展示 Dio 原始异常文本。
  void _showLoginError(SavedConnection connection, String error) {
    if (!mounted) return;
    String content;
    Duration duration;
    bool showEdit = false;
    if (error.startsWith('网络不通')) {
      content =
          '连接不通：无法连接 ${connection.host}:${connection.port}，请检查手机网络或 Tailscale 是否在线';
      duration = const Duration(seconds: 6);
      showEdit = true;
    } else if (error == '用户名或密码错误') {
      content = '用户名或密码错误';
      duration = const Duration(seconds: 4);
    } else if (error == '登录被拒绝（403）') {
      content = '登录被拒绝（403）';
      duration = const Duration(seconds: 4);
    } else if (error.startsWith('服务器错误')) {
      content = error;
      duration = const Duration(seconds: 4);
    } else {
      content = error;
      duration = const Duration(seconds: 4);
    }
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Row(
          children: [
            const Icon(Icons.error_outline, color: Colors.white, size: 20),
            const SizedBox(width: 12),
            Expanded(child: Text(content)),
          ],
        ),
        backgroundColor: Colors.red.shade700,
        duration: duration,
        action: showEdit
            ? SnackBarAction(
                label: '编辑',
                onPressed: () => context.push('/connections/${connection.id}'),
              )
            : null,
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
      ref.read(activeConnectionProvider.notifier).state = connection;
      context.go('/sessions');
    } else {
      _showLoginError(connection, manager.lastError ?? '连接失败');
    }
  }

  @override
  Widget build(BuildContext context) {
    final connections = ref.watch(savedConnectionsProvider);
    final connectionManager = ref.watch(connectionProvider);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Hermes Go'),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: Text(
              '1.0.0',
              style: const TextStyle(fontSize: 11, color: Colors.grey),
            ),
          ),
          if (connectionManager.isConnected)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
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
      ),
    );
  }

  Widget _buildEmptyState() {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.link_off, size: 64, color: Colors.grey.shade400),
          const SizedBox(height: 16),
          Text(
            '暂无保存的连接',
            style: TextStyle(color: Colors.grey.shade600),
          ),
          const SizedBox(height: 24),
          FilledButton.icon(
            onPressed: () => context.push('/connections/new'),
            icon: const Icon(Icons.add),
            label: const Text('新建连接'),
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
        return _ConnectionCard(
          connection: connection,
          onLogin: () => _handleLogin(connection),
          onEdit: () => context.push('/connections/${connection.id}'),
          onDelete: () => _handleDelete(connection),
          isConnecting: isConnecting,
          secondsLeft: isConnecting ? _connectSecondsLeft : 0,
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
            style: FilledButton.styleFrom(
              backgroundColor: Colors.red,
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

  const _ConnectionCard({
    required this.connection,
    required this.onLogin,
    required this.onEdit,
    required this.onDelete,
    this.isConnecting = false,
    this.secondsLeft = 0,
  });

  @override
  Widget build(BuildContext context) {
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    connection.name,
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.bold,
                        ),
                  ),
                ),
                _OnlineBadge(isOnline: connection.isOnline, latencyMs: connection.latencyMs),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              connection.hostPort,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: Colors.grey.shade600,
                  ),
            ),
            const SizedBox(height: 4),
            Text(
              connection.username,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Colors.grey.shade500,
                  ),
            ),
            const SizedBox(height: 12),
            // 连接中读秒：显示“尝试连接 host:port (N s)”，优先展示在按钮区域上方。
            if (isConnecting)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                decoration: BoxDecoration(
                  color: Colors.blue.shade50,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: Colors.blue.shade200),
                ),
                child: Row(
                  children: [
                    const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '尝试连接 ${connection.host}:${connection.port} ($secondsLeft s)',
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w500,
                          color: Colors.blue,
                        ),
                      ),
                    ),
                  ],
                ),
              )
            // 连接失败后的明显提示（由登录失败后的 SnackBar 承担，此处不再重复）。
            ,
            const SizedBox(height: 12),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton.icon(
                  onPressed: onEdit,
                  icon: const Icon(Icons.edit, size: 18),
                  label: const Text('编辑'),
                ),
                const SizedBox(width: 8),
                TextButton.icon(
                  onPressed: onDelete,
                  icon: const Icon(Icons.delete, size: 18),
                  style: TextButton.styleFrom(
                    foregroundColor: Colors.red,
                  ),
                  label: const Text('删除'),
                ),
                const SizedBox(width: 8),
                FilledButton.icon(
                  onPressed: onLogin,
                  icon: const Icon(Icons.login, size: 18),
                  label: const Text('登录'),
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

  const _OnlineBadge({required this.isOnline, this.latencyMs});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: isOnline ? Colors.green.shade100 : Colors.grey.shade200,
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
          Text(
            isOnline
                ? (latencyMs != null ? '${latencyMs}ms' : '在线')
                : '离线',
            style: TextStyle(
              fontSize: 12,
              color: isOnline ? Colors.green.shade800 : Colors.grey.shade600,
            ),
          ),
        ],
      ),
    );
  }
}
