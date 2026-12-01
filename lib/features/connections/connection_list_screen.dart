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
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final connections = ref.watch(savedConnectionsProvider);
    final connectionManager = ref.watch(connectionProvider);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Hermes Go'),
        actions: [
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
        return _ConnectionCard(
          connection: connection,
          onLogin: () => _handleLogin(connection),
          onEdit: () => context.push('/connections/${connection.id}'),
          onDelete: () => _handleDelete(connection),
        );
      },
    );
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

    // 显示加载对话框
    if (mounted) {
      showDialog(
        context: context,
        barrierDismissible: false,
        builder: (context) => const Center(child: CircularProgressIndicator()),
      );
    }

    final config = connection.toConnectionConfig();
    final manager = ref.read(connectionProvider);
    final success = await manager.connect(config);

    if (!mounted) return;
    Navigator.pop(context); // 关闭加载对话框

    if (success) {
      ref.read(activeConnectionProvider.notifier).state = connection;
      context.go('/sessions');
    } else {
      final lastError = manager.lastError ?? '连接失败';
      final String content;
      final Duration duration;
      if (lastError.startsWith('网络不通')) {
        content = '$lastError\n点「编辑」可修改地址/密码';
        duration = const Duration(seconds: 5);
      } else {
        content = lastError;
        duration = const Duration(seconds: 4);
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(content),
          backgroundColor: Colors.red,
          duration: duration,
        ),
      );
    }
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

  const _ConnectionCard({
    required this.connection,
    required this.onLogin,
    required this.onEdit,
    required this.onDelete,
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
