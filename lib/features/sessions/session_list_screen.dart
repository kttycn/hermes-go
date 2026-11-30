import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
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

  static const _migratedKey = 'hermes_go_meta_migrated_v2';

  SessionMetaNotifier() : super(const SessionMeta()) {
    _load();
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      // 一次性迁移：清除旧版本地改名/归档（测试遗留），让列表与 Desktop 对齐。
      if (!prefs.containsKey(_migratedKey)) {
        await prefs.remove(_namesKey);
        await prefs.remove(_archivedKey);
        await prefs.setBool(_migratedKey, true);
      }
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
  Map<String, Map<String, dynamic>> _metaById = {};
  bool _creating = false;
  /// 刚新建的会话 ID：排序时强制排在置顶会话下面第一个。
  String? _justCreatedId;
  String? _error;
  bool? _lastConnected;
  bool _initialLoadDone = false;

  /// 连接时延（毫秒），null=未知/未连接
  int? _latencyMs;
  /// 每 10 秒测量一次连接时延的定时器
  Timer? _latencyTimer;
  final Dio _latencyDio = Dio()
    ..options.connectTimeout = const Duration(seconds: 3)
    ..options.receiveTimeout = const Duration(seconds: 3);

  @override
  void initState() {
    super.initState();
    Future.microtask(_loadSessions);
    // 进入页面时若已连接，立即启动时延测量（ref.listen 只在状态变化时触发，
    // 已连接状态下进入本页不会触发，导致右上角一直显示 …）。
    Future.delayed(const Duration(milliseconds: 300), () {
      if (!mounted) return;
      if (ref.read(connectionProvider).isConnected) {
        _startLatencyTimer();
      }
    });
  }

  @override
  void dispose() {
    _latencyTimer?.cancel();
    super.dispose();
  }

  /// 启动/重启时延测量定时器（每 10 秒测一次）
  void _startLatencyTimer() {
    _latencyTimer?.cancel();
    _measureLatency();
    _latencyTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      _measureLatency();
    });
  }

  /// 停止时延测量（连接断开时）
  void _stopLatencyTimer() {
    _latencyTimer?.cancel();
    _latencyTimer = null;
  }

  /// 测量 GET /health 的往返毫秒数
  Future<void> _measureLatency() async {
    final manager = ref.read(connectionProvider);
    final config = manager.config;
    if (!manager.isConnected || config == null) {
      if (mounted) setState(() => _latencyMs = null);
      return;
    }
    try {
      final sw = Stopwatch()..start();
      await _latencyDio.get('${config.baseUrl}/health');
      sw.stop();
      if (mounted) setState(() => _latencyMs = sw.elapsedMilliseconds);
    } catch (_) {
      if (mounted) setState(() => _latencyMs = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final manager = ref.watch(connectionProvider);
    final pinned = ref.watch(pinnedSessionsProvider);
    final sessionMeta = ref.watch(sessionMetaProvider);

    ref.listen<ConnectionManager>(connectionProvider, (previous, next) {
      final connected = next.isConnected;
      // 连接状态变化时管理时延定时器：连接启动测量，断开停止。
      if (connected) {
        _startLatencyTimer();
      } else {
        _stopLatencyTimer();
        if (mounted) setState(() => _latencyMs = null);
      }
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
    // 在线状态：已连接显示时延（如 12ms），未测到时显示 …；未连接显示状态文字
    final statusText = connected
        ? (_latencyMs != null ? '${_latencyMs}ms' : '…')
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

    // 本地归档的会话不显示；服务端 hidden/archived 在 _sortSessions 内过滤。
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
                final isPinned = _metaById[id]?['pinned'] == true;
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
    final serverTitle = _metaById[sessionId]?['title'];
    final displayTitle = (serverTitle != null && serverTitle.toString().isNotEmpty)
        ? serverTitle.toString()
        : (sessionMeta.customNames[sessionId] ?? _sessionTitle(session));
    final tile = Container(
      color: isPinned ? Colors.amber.shade50 : null,
      child: ListTile(
        leading: IconButton(
          icon: Icon(
            isPinned ? Icons.star : Icons.star_border,
            color: isPinned ? Colors.amber : Colors.grey,
            size: 22,
          ),
          tooltip: isPinned ? '取消置顶' : '置顶',
          onPressed:
              sessionId.isEmpty ? null : () => _togglePinned(sessionId, isPinned),
        ),
                  title: Text(displayTitle),
                  subtitle: Text(_lastActiveText(session)),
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
        // 运行中的 0.23.x 网关 PATCH /api/sessions 返回 500，服务端写入不可用；
        // 归档先存本地（与上一轮一致），待网关升级后可改走 patchSession 同步。
        await ref.read(sessionMetaProvider.notifier).archive(sessionId);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: const Text('会话已归档隐藏（本地）'),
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

  /// 切换会话置顶状态：写入服务端（Desktop 同源）后刷新列表。
  Future<void> _togglePinned(String sessionId, bool isPinned) async {
    final manager = ref.read(connectionProvider);
    if (!manager.isConnected) return;
    // 先乐观更新本地置顶排序，立即响应点击
    setState(() {
      final meta = _metaById[sessionId];
      if (meta != null) {
        _metaById[sessionId] = {...meta, 'pinned': !isPinned};
      }
    });
    try {
      await manager.setSessionPinned(sessionId, !isPinned);
      await _loadSessions();
    } catch (e) {
      // 失败回滚：重新拉取服务端状态
      if (!mounted) return;
      setState(() => _error = '置顶更新失败: $e');
      await _loadSessions();
    }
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

  List<dynamic> _sortSessions(List<dynamic> sessions, Set<String> pinnedLocal) {
    // 与 Desktop 完全对齐：服务端置顶优先（按 last_active 降序），其次非置顶（按 last_active 降序）。
    // pinnedLocal 仅用于向后兼容本地遗留标记，不再决定排序。
    final pinnedList = <dynamic>[];
    final othersList = <dynamic>[];
    for (final session in sessions) {
      final id = _sessionId(session);
      final meta = _metaById[id];
      final pinned = meta?['pinned'] == true;
      final hidden = meta?['hidden'] == true || meta?['hidden'] == 1;
      final archived = meta?['archived'] == true || meta?['archived'] == 1;
      if (hidden || archived) continue; // 服务端隐藏/归档的会话不显示（与 Desktop 一致）
      if (pinned) {
        pinnedList.add(session);
      } else {
        othersList.add(session);
      }
    }
    // 两组均按 last_active 降序（最近活跃在前）——与 Desktop 侧边栏一致。
    int cmp(dynamic a, dynamic b) {
      final am = _metaById[_sessionId(a)];
      final bm = _metaById[_sessionId(b)];
      final al = (am?['last_active'] is num) ? (am!['last_active'] as num).toDouble() : 0.0;
      final bl = (bm?['last_active'] is num) ? (bm!['last_active'] as num).toDouble() : 0.0;
      return bl.compareTo(al);
    }
    pinnedList.sort(cmp);
    othersList.sort(cmp);
    // 刚新建的会话（lazy，不在 REST 中）强制排在置顶下方第一个。
    final justCreated = _justCreatedId;
    if (justCreated != null) {
      final idx = othersList.indexWhere((s) => _sessionId(s) == justCreated);
      if (idx > 0) {
        final row = othersList.removeAt(idx);
        othersList.insert(0, row);
      } else if (idx == -1 && _sessions.any((s) => _sessionId(s) == justCreated)) {
        // 新会话在 _sessions 中但在 REST 缺失（lazy），插入到 others 首位。
        final row = _sessions.firstWhere((s) => _sessionId(s) == justCreated);
        othersList.insert(0, row);
      }
    }
    return [...pinnedList, ...othersList];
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
      // 与 Desktop 侧边栏同源：REST /api/sessions 提供置顶/隐藏/标题/last_active。
      // WS session.list（运行中的 0.23.x）不返回 pinned。REST 失败时退回纯 WS 列表。
      Map<String, Map<String, dynamic>> metaById = {};
      try {
        final rows = await manager.fetchSessionMeta();
        for (final row in rows) {
          final id = (row['id'] ?? '').toString();
          if (id.isNotEmpty) metaById[id] = row;
        }
      } catch (_) {
        // REST 失败时退回纯 WS 列表（无置顶信息，按 started_at 排序）。
      }
      if (!mounted) return;
      setState(() {
        _sessions = sessions;
        _metaById = metaById;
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

  /// 会话最近活跃时间（优先服务端 last_active，否则 started_at），格式 yyyy-MM-dd HH:mm。
  String _lastActiveText(dynamic session) {
    final map = _asMap(session);
    final id = (map['id'] ?? map['session_id'] ?? '').toString();
    final meta = _metaById[id];
    final raw = meta?['last_active'] ?? map['started_at'];
    double? epoch;
    if (raw is num) {
      epoch = raw.toDouble();
    } else if (raw != null) {
      final d = DateTime.tryParse(raw.toString());
      if (d != null) epoch = d.millisecondsSinceEpoch / 1000.0;
    }
    if (epoch == null || epoch <= 0) return '';
    final local = DateTime.fromMillisecondsSinceEpoch((epoch * 1000).round());
    String two(int v) => v.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}';
  }

  String _sessionTitle(dynamic session) {
    final map = _asMap(session);
    final title = map['title'] ?? map['name'] ?? map['id'] ?? map['session_id'];
    return title == null || title.toString().isEmpty
        ? 'Untitled session'
        : title.toString();
  }
}
