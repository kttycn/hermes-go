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

/// 会话自定义名称与归档（隐藏）状态的 Provider，本地持久化。
/// 当前 Hermes 0.23.x 不支持 session.mutate，改名与归档均保存在本地。
final sessionMetaProvider =
    StateNotifierProvider<SessionMetaNotifier, SessionMeta>((ref) {
  return SessionMetaNotifier();
});

class SessionMeta {
  final Map<String, String> customNames;
  final Set<String> archived;
  const SessionMeta({this.customNames = const {}, this.archived = const {}});

  SessionMeta copyWith({Map<String, String>? names, Set<String>? archived}) =>
      SessionMeta(
        customNames: names ?? customNames,
        archived: archived ?? this.archived,
      );
}

class SessionMetaNotifier extends StateNotifier<SessionMeta> {
  static const _namesKey = 'hermes_go_session_names';
  static const _archivedKey = 'hermes_go_archived_sessions';

  SessionMetaNotifier() : super(const SessionMeta()) {
    _load();
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final namesRaw = prefs.getString(_namesKey);
      final archivedRaw = prefs.getString(_archivedKey);
      final names = <String, String>{};
      if (namesRaw != null) {
        (jsonDecode(namesRaw) as Map).forEach((k, v) {
          names[k.toString()] = v.toString();
        });
      }
      final archived = <String>{};
      if (archivedRaw != null) {
        archived.addAll(
          (jsonDecode(archivedRaw) as List).map((e) => e.toString()),
        );
      }
      state = SessionMeta(customNames: names, archived: archived);
    } catch (_) {}
  }

  Future<void> rename(String sessionId, String newName) async {
    final names = Map<String, String>.from(state.customNames);
    names[sessionId] = newName;
    state = state.copyWith(names: names);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_namesKey, jsonEncode(names));
  }

  Future<void> archive(String sessionId) async {
    final archived = {...state.archived, sessionId};
    state = state.copyWith(archived: archived);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_archivedKey, jsonEncode(archived.toList()));
  }

  Future<void> unarchive(String sessionId) async {
    final archived = state.archived.difference({sessionId});
    state = state.copyWith(archived: archived);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_archivedKey, jsonEncode(archived.toList()));
  }
}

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
  /// 刚新建的会话 ID：排序时强制排在置顶会话下面第一个。
  String? _justCreatedId;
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
    final sessionMeta = ref.watch(sessionMetaProvider);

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
      body: _buildBody(connected, pinned, sessionMeta),
    );
  }

  Widget _buildBody(bool connected, Set<String> pinned, SessionMeta sessionMeta) {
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

    // 按置顶状态排序会话列表；归档（隐藏）的会话不显示。
    final visibleSessions = _sessions
        .where((s) => !sessionMeta.archived.contains(_sessionId(s)))
        .toList();
    final sortedSessions = _sortSessions(visibleSessions, pinned);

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
                return _buildSessionTile(session, id, isPinned, sessionMeta);
              },
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildSessionTile(
      dynamic session, String sessionId, bool isPinned, SessionMeta sessionMeta) {
    final displayTitle =
        sessionMeta.customNames[sessionId] ?? _sessionTitle(session);
    final tile = Container(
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
        title: Text(displayTitle),
        subtitle: Text(_sessionTimestamp(session)),
        trailing: const Icon(Icons.chevron_right),
        onTap: sessionId.isEmpty
            ? null
            : () => context.push(
                  '/chat/${Uri.encodeComponent(sessionId)}',
                  extra: {'title': displayTitle},
                ),
        onLongPress: sessionId.isEmpty ? null : () => _showRenameDialog(sessionId, displayTitle),
      ),
    );
    // 左滑显示归档（隐藏）按钮；归档后会话从列表隐藏。
    return Dismissible(
      key: ValueKey('session_$sessionId'),
      direction: DismissDirection.endToStart,
      background: Container(
        color: Colors.red.shade700,
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.only(right: 20),
        child: const Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.archive, color: Colors.white),
            SizedBox(width: 8),
            Text('归档隐藏', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
          ],
        ),
      ),
      confirmDismiss: (_) async {
        final ok = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('归档会话'),
            content: const Text('归档后该会话将从列表隐藏（可在设置中恢复），确定吗？'),
            actions: [
              TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
              TextButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('归档')),
            ],
          ),
        );
        return ok ?? false;
      },
      onDismissed: (_) async {
        await ref.read(sessionMetaProvider.notifier).archive(sessionId);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: const Text('会话已归档隐藏'),
              action: SnackBarAction(
                label: '撤销',
                onPressed: () =>
                    ref.read(sessionMetaProvider.notifier).unarchive(sessionId),
              ),
            ),
          );
        }
      },
      child: tile,
    );
  }

  void _showRenameDialog(String sessionId, String currentTitle) {
    final controller = TextEditingController(text: currentTitle);
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('修改会话名称'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(labelText: '新名称', border: OutlineInputBorder()),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('取消')),
          TextButton(
            onPressed: () {
              final name = controller.text.trim();
              if (name.isNotEmpty) {
                ref.read(sessionMetaProvider.notifier).rename(sessionId, name);
              }
              Navigator.of(ctx).pop();
            },
            child: const Text('保存'),
          ),
        ],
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
    // 刚新建的会话强制排在非置顶会话的第一个（置顶会话下面第一个）。
    final justCreated = _justCreatedId;
    if (justCreated != null) {
      final idx = othersList.indexWhere((s) => _sessionId(s) == justCreated);
      if (idx > 0) {
        final row = othersList.removeAt(idx);
        othersList.insert(0, row);
      }
    }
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
      // 服务端返回两种 ID：session_id 是短 ID（如 c15cc28a），
      // stored_session_id 才是 session.list 里 id 字段的格式（如 20261130_xxx）。
      final storedId = (result['stored_session_id'] ?? '').toString();
      await _loadSessions();
      if (!mounted) return;
      // 新建的是 lazy 会话，可能不在 session.list 的 live 列表里，
      // 本地构造一行插入列表，确保它出现在置顶会话下面第一个。
      final newRow = {
        'id': storedId.isNotEmpty ? storedId : shortId,
        'title': title,
        'preview': '',
        'started_at': now.microsecondsSinceEpoch / 1000000.0,
        'message_count': 0,
        'source': 'local',
      };
      final newId = newRow['id']!.toString();
      if (!_sessions.any((s) => _sessionId(s) == newId)) {
        _sessions = [newRow, ..._sessions];
      }
      String sessionId = newId;
      String sessionTitle = title;
      for (final session in _sessions) {
        final id = _sessionId(session);
        if (id == storedId || (storedId.isEmpty && id == shortId)) {
          sessionId = id;
          sessionTitle = _sessionTitle(session);
          break;
        }
      }
      if (sessionId.isEmpty) {
        setState(() => _error = '新建会话后未获取到会话 ID');
        return;
      }
      if (mounted) {
        setState(() => _justCreatedId = sessionId);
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
