import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/connection_config.dart';
import 'connection_manager.dart';

/// 全局连接时延（毫秒）。null = 未连接或尚未测到。
///
/// 会话列表与聊天页共用这一个探测源：只有一条 10 秒定时器，两处显示的数值始终一致。
/// 用 `fireImmediately: true` 监听连接状态，因此「已连接状态下才进入页面」也会立刻开始测量
/// —— 普通的 ref.listen 只在状态变化时回调，那种场景会一直显示占位符。
final connectionLatencyProvider =
    StateNotifierProvider<ConnectionLatencyNotifier, int?>(
  (ref) => ConnectionLatencyNotifier(ref),
);

class ConnectionLatencyNotifier extends StateNotifier<int?> {
  ConnectionLatencyNotifier(this._ref) : super(null) {
    _sub = _ref.listen<ConnectionManager>(
      connectionProvider,
      (previous, next) => _sync(next.isConnected),
      fireImmediately: true,
    );
  }

  final Ref _ref;
  ProviderSubscription<ConnectionManager>? _sub;
  Timer? _timer;
  bool _measuring = false;

  final Dio _dio = Dio()
    ..options.connectTimeout = const Duration(seconds: 3)
    ..options.receiveTimeout = const Duration(seconds: 3);

  void _sync(bool connected) {
    if (connected) {
      _start();
    } else {
      _timer?.cancel();
      _timer = null;
      if (mounted) state = null;
    }
  }

  void _start() {
    _timer?.cancel();
    _measure();
    _timer = Timer.periodic(const Duration(seconds: 10), (_) => _measure());
  }

  /// 测量 GET /health 的往返毫秒数。
  Future<void> _measure() async {
    if (_measuring) return;
    final manager = _ref.read(connectionProvider);
    final ConnectionConfig? config = manager.config;
    if (!manager.isConnected || config == null) {
      if (mounted) state = null;
      return;
    }
    _measuring = true;
    try {
      final sw = Stopwatch()..start();
      await _dio.get('${config.baseUrl}/health');
      sw.stop();
      if (mounted) state = sw.elapsedMilliseconds;
    } catch (_) {
      if (mounted) state = null;
    } finally {
      _measuring = false;
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _sub?.close();
    _dio.close(force: true);
    super.dispose();
  }
}