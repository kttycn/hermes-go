import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/connection/connection_manager.dart';

/// 置顶会话 ID 列表的 Provider
final pinnedSessionsProvider =
    StateNotifierProvider<PinnedSessionsNotifier, Set<String>>((ref) {
  return PinnedSessionsNotifier();
});

class PinnedSessionsNotifier extends StateNotifier<Set<String>> {
  static const _key = 'hermes_go_pinned_sessions';

  PinnedSessionsNotifier() : super({}) {
    _load();
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_key);
      if (raw != null) {
        final list = jsonDecode(raw) as List;
        state = list.map((e) => e.toString()).toSet();
      }
    } catch (_) {
      // 忽略加载失败
    }
  }

  Future<void> _save() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_key, jsonEncode(state.toList()));
    } catch (_) {
      // 忽略保存失败
    }
  }

  Future<void> pin(String sessionId) async {
    if (!state.contains(sessionId)) {
      state = {...state, sessionId};
      await _save();
    }
  }

  Future<void> unpin(String sessionId) async {
    if (state.contains(sessionId)) {
      state = state.difference({sessionId});
      await _save();
    }
  }

  Future<void> toggle(String sessionId) async {
    if (state.contains(sessionId)) {
      await unpin(sessionId);
    } else {
      await pin(sessionId);
    }
  }
}

class SessionListScreen extends ConsumerStatefulWidget {
  const SessionListScreen({super.key});

  @override
  ConsumerState<SessionListScreen> createState() => _SessionListScreenState();
}

class _SessionListScreenState extends ConsumerState<SessionListScreen> {
  List<dynamic> _sessions = <dynamic>[];
  bool _loading = false;
  bool _creating = false;
  String? _error;
  bool? _lastConnected;
  bool _initialLoadDone = false;

  @override
  void initState() {
    super.initState();
    Future.microtask(_loadSessions);
  }

  @override
  Widget build(BuildContext context) {
    final manager = ref.watch(connectionProvider);
    final pinned = ref.watch(pinnedSessionsProvider);

    ref.listen<ConnectionManager>(connectionProvider, (previous, next) {
      final connected = next.isConnected;
      if (_lastConnected == null) {
        _lastConnected = connected;
        // 冷启动时，连接状态可能在 WebSocket 完全就绪前就变为 true
        // 添加延迟重试以确保 WS 已准备好
        if (connected && !_initialLoadDone) {
          Future.delayed(const Duration(milliseconds: 800), () {
            if (mounted) _loadSessions();
          });
        }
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
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          onPressed: () => context.go('/'),
        ),
        actions: [
          IconButton(
            icon: _creating
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.add_comment_outlined),
            tooltip: '新建会话',
            onPressed: connected && !_creating ? _createSession : null,
          ),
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
            icon: const Icon(Icons.link),
            tooltip: '切换连接',
            onPressed: () => context.go('/'),
          ),
        ],
      ),
      body: _buildBody(connected, pinned),
    );
  }

  Widget _buildBody(bool connected, Set<String> pinned) {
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

    // 按置顶状态排序会话列表
    final sortedSessions = _sortSessions(_sessions, pinned);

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
              itemCount: sortedSessions.isEmpty ? 1 : sortedSessions.length,
              itemBuilder: (context, index) {
                if (sortedSessions.isEmpty) {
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

                final session = sortedSessions[index];
                final id = _sessionId(session);
                final isPinned = pinned.contains(id);
                return _buildSessionTile(session, id, isPinned);
              },
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildSessionTile(
      dynamic session, String sessionId, bool isPinned) {
    return Container(
      color: isPinned ? Colors.amber.shade50 : null,
      child: ListTile(
        leading: IconButton(
          icon: Icon(
            isPinned ? Icons.star : Icons.star_border,
            color: isPinned ? Colors.amber : Colors.grey,
          ),
          onPressed: sessionId.isEmpty
              ? null
              : () => ref.read(pinnedSessionsProvider.notifier).toggle(sessionId),
          tooltip: isPinned ? '取消本地置顶' : '本地置顶',
        ),
        title: Text(_sessionTitle(session)),
        subtitle: Text(_sessionTimestamp(session)),
        trailing: const Icon(Icons.chevron_right),
        onTap: sessionId.isEmpty
            ? null
            : () => context.push(
                  '/chat/${Uri.encodeComponent(sessionId)}',
                  extra: {'title': _sessionTitle(session)},
                ),
      ),
    );
  }

  List<dynamic> _sortSessions(List<dynamic> sessions, Set<String> pinned) {
    // 置顶会话优先（本地 SharedPreferences），其余按 started_at 降序（最新优先）。
    final pinnedList = <dynamic>[];
    final othersList = <dynamic>[];
    for (final session in sessions) {
      final id = _sessionId(session);
      if (pinned.contains(id)) {
        pinnedList.add(session);
      } else {
        othersList.add(session);
      }
    }
    othersList.sort((a, b) {
      final ta = DateTime.tryParse(_startedAt(a))?.toUtc() ?? DateTime(0);
      final tb = DateTime.tryParse(_startedAt(b))?.toUtc() ?? DateTime(0);
      return tb.compareTo(ta); // DESC
    });
    return [...pinnedList, ...othersList];
  }

  static String _startedAt(dynamic session) {
    final map = _asMap(session);
    final raw = map['started_at'] ?? map['startedAt'] ?? map['created_at'] ?? map['createdAt'];
    return raw == null ? '' : raw.toString();
  }

  /// 新建会话：调用 session.create，成功后将新会话加到列表顶部并进入聊天。
  Future<void> _createSession() async {
    final manager = ref.read(connectionProvider);
    if (!manager.isConnected) return;

    final now = DateTime.now();
    final title = '新会话 ${DateFormat('yyyyMMdd HH:mm').format(now)}';

    if (mounted) setState(() => _creating = true);
    try {
      final result = await manager.createSession(title: title);
      if (!mounted) return;
      final shortId = (result['session_id'] ?? result['id'] ?? '').toString();
      // 重新拉取列表，按返回的 short session_id 找到对应的长 id 行，再跳转聊天。
      await _loadSessions();
      if (!mounted) return;
      final row = _sessions.firstWhere(
        (session) => _sessionId(session) == shortId,
        orElse: () => _sessions.firstOrNull,
      );
      if (row == null) {
        setState(() => _error = '新建会话后未在列表中找到该会话');
        return;
      }
      final sessionId = _sessionId(row);
      final sessionTitle = _sessionTitle(row);
      if (mounted) {
        context.push(
          '/chat/${Uri.encodeComponent(sessionId)}',
          extra: {'title': sessionTitle},
        );
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '新建会话失败: $e');
    } finally {
      if (mounted) setState(() => _creating = false);
    }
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
        _initialLoadDone = true;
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
