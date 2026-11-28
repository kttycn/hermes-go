import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/connection/connection_manager.dart';

class SessionListScreen extends ConsumerStatefulWidget {
  const SessionListScreen({super.key});

  @override
  ConsumerState<SessionListScreen> createState() => _SessionListScreenState();
}

class _SessionListScreenState extends ConsumerState<SessionListScreen> {
  List<dynamic> _sessions = <dynamic>[];
  bool _loading = false;
  String? _error;
  bool? _lastConnected;

  @override
  void initState() {
    super.initState();
    Future.microtask(_loadSessions);
  }

  @override
  Widget build(BuildContext context) {
    final manager = ref.watch(connectionProvider);

    ref.listen<ConnectionManager>(connectionProvider, (previous, next) {
      final connected = next.isConnected;
      if (_lastConnected == null) {
        _lastConnected = connected;
        return;
      }
      if (_lastConnected != connected) {
        _lastConnected = connected;
        Future.microtask(() {
          if (mounted) _loadSessions();
        });
      }
    });

    final connected = manager.isConnected;
    final statusText = connected
        ? '已连接'
        : manager.isReconnecting
            ? '重连中'
            : '未连接';
    final statusColor = connected
        ? Colors.green
        : manager.isReconnecting
            ? Colors.orange
            : Colors.red;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Hermes Go'),
        actions: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Row(
              children: [
                Icon(Icons.circle, size: 10, color: statusColor),
                const SizedBox(width: 6),
                Text(statusText, style: const TextStyle(fontSize: 12)),
              ],
            ),
          ),
          IconButton(
            icon: const Icon(Icons.settings),
            onPressed: () => context.push('/settings'),
          ),
        ],
      ),
      body: _buildBody(connected),
    );
  }

  Widget _buildBody(bool connected) {
    if (!connected) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.link_off, size: 64, color: Colors.grey),
              const SizedBox(height: 16),
              const Text('尚未连接到 Hermes Dashboard'),
              const SizedBox(height: 16),
              FilledButton.icon(
                onPressed: () => context.push('/settings'),
                icon: const Icon(Icons.link),
                label: const Text('Connect'),
              ),
            ],
          ),
        ),
      );
    }

    return Column(
      children: [
        if (_error != null)
          Container(
            width: double.infinity,
            color: Colors.red.shade50,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    _error!,
                    style: TextStyle(color: Colors.red.shade800, fontSize: 12),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close, size: 16),
                  onPressed: () => setState(() => _error = null),
                ),
              ],
            ),
          ),
        Expanded(
          child: RefreshIndicator(
            onRefresh: _loadSessions,
            child: ListView.builder(
              physics: const AlwaysScrollableScrollPhysics(),
              itemCount: _sessions.isEmpty ? 1 : _sessions.length,
              itemBuilder: (context, index) {
                if (_sessions.isEmpty) {
                  return Padding(
                    padding: const EdgeInsets.only(top: 120),
                    child: Column(
                      children: [
                        if (_loading)
                          const CircularProgressIndicator()
                        else
                          const Icon(Icons.chat_bubble_outline,
                              size: 56, color: Colors.grey),
                        const SizedBox(height: 12),
                        const Text('No sessions yet'),
                      ],
                    ),
                  );
                }

                final session = _sessions[index];
                final id = _sessionId(session);
                return ListTile(
                  title: Text(_sessionTitle(session)),
                  subtitle: Text(_sessionTimestamp(session)),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: id.isEmpty
                      ? null
                      : () => context.push(
                            '/chat/${Uri.encodeComponent(id)}',
                          ),
                );
              },
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _loadSessions() async {
    final manager = ref.read(connectionProvider);
    if (!manager.isConnected) {
      if (mounted) {
        setState(() {
          _sessions = <dynamic>[];
          _error = null;
          _loading = false;
        });
      }
      return;
    }

    if (mounted) setState(() => _loading = true);
    try {
      final sessions = await manager.listSessions();
      if (!mounted) return;
      setState(() {
        _sessions = sessions;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '加载会话失败: $e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  static Map<String, dynamic> _asMap(dynamic value) {
    if (value is! Map) return <String, dynamic>{};
    return value.map(
      (key, dynamicValue) =>
          MapEntry<String, dynamic>(key.toString(), dynamicValue),
    );
  }

  static String _sessionId(dynamic session) {
    final map = _asMap(session);
    return (map['id'] ??
            map['session_id'] ??
            map['sessionId'] ??
            map['stored_id'] ??
            '')
        .toString();
  }

  static String _sessionTitle(dynamic session) {
    final map = _asMap(session);
    final title = map['title'] ?? map['name'] ?? map['id'] ?? map['session_id'];
    return title == null || title.toString().isEmpty
        ? 'Untitled session'
        : title.toString();
  }

  static String _sessionTimestamp(dynamic session) {
    final map = _asMap(session);
    final raw = map['updated_at'] ??
        map['updatedAt'] ??
        map['created_at'] ??
        map['createdAt'] ??
        map['timestamp'];
    if (raw == null) return '';
    final text = raw.toString();
    final date = DateTime.tryParse(text);
    if (date == null) return text;
    final local = date.toLocal();
    String two(int value) => value.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}';
  }
}
