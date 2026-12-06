import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/connection/connection_manager.dart';
import '../../core/connection/connection_latency.dart';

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

  /// 清除本地自定义名称：改名已写入服务端后调用，避免本地遗留旧名覆盖服务端标题。
  Future<void> clearCustomName(String sessionId) async {
    final names = Map<String, String>.from(state.customNames);
    if (!names.containsKey(sessionId)) return;
    names.remove(sessionId);
    state = state.copyWith(names: names);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_namesKey, jsonEncode(names));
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

class _SessionListScreenState extends ConsumerState<SessionListScreen>
    with WidgetsBindingObserver {
  List<dynamic> _sessions = <dynamic>[];
  bool _loading = false;
  Map<String, Map<String, dynamic>> _metaById = {};
  bool _creating = false;
  /// 刚新建的会话 ID：排序时强制排在置顶会话下面第一个。
  String? _justCreatedId;
  String? _error;
  bool? _lastConnected;
  bool _initialLoadDone = false;
  /// 当前连接 id，用于缓存键隔离。
  String? _connectionId;
  /// 缓存的会话清单（按连接 id 隔离），打开界面时优先显示。
  List<dynamic> _cachedSessions = <dynamic>[];

  /// 每 10 秒静默拉取一次服务端会话元数据，Desktop 改置顶后自动跟随（无需手工下拉）。
  Timer? _syncTimer;
  /// 上一次列表内容指纹，用于判断静默同步是否需要重建 UI。
  String _lastSignature = '';

  /// 会话清单缓存 key（带连接 id 做隔离，不同连接互不干扰）。
  String _sessionsCacheKey(String connectionId) =>
      'hermes_go_sessions_cache_$connectionId';

  /// 读取指定连接的会话清单缓存（含置顶/隐藏/归档元数据）。
  /// 返回 (会话清单, 元数据)；旧版纯数组缓存兼容为 (清单, 空元数据)。
  Future<(List<dynamic>, Map<String, Map<String, dynamic>>)>
      _readSessionCache(String connectionId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_sessionsCacheKey(connectionId));
      if (raw == null) return (<dynamic>[], <String, Map<String, dynamic>>{});
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        // 旧版缓存：只有会话清单，无元数据。
        return (decoded.cast<dynamic>(), <String, Map<String, dynamic>>{});
      }
      final map = decoded as Map;
      final sessions = ((map['sessions'] ?? []) as List).cast<dynamic>();
      final meta = <String, Map<String, dynamic>>{};
      ((map['meta'] ?? {}) as Map).forEach((k, v) {
        if (v is Map) {
          meta[k.toString()] =
              v.map((mk, mv) => MapEntry(mk.toString(), mv));
        }
      });
      return (sessions, meta);
    } catch (_) {
      return (<dynamic>[], <String, Map<String, dynamic>>{});
    }
  }

  /// 将指定连接的会话清单 + 置顶/隐藏/归档元数据写入缓存（最多保留最近 200 条），
  /// 离线或下次打开时通过缓存也能看到置顶清单。
  Future<void> _writeSessionCache(String connectionId, List<dynamic> sessions,
      Map<String, Map<String, dynamic>> metaById) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final payload = {
        'v': 2,
        'sessions': sessions.take(200).toList(),
        'meta': metaById,
      };
      await prefs.setString(
          _sessionsCacheKey(connectionId), jsonEncode(payload));
    } catch (_) {
      // 缓存写入失败不影响主流程。
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    Future.microtask(_loadSessions);
    // 定时静默同步：Desktop 端改置顶/改名后，这里自动跟随，不需要手工下拉。
    _syncTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      if (mounted && ref.read(connectionProvider).isConnected) {
        _loadSessions(silent: true);
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _syncTimer?.cancel();
    super.dispose();
  }

  /// 从后台切回前台时立刻同步一次，避免看到过期的置顶状态。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        mounted &&
        ref.read(connectionProvider).isConnected) {
      _loadSessions(silent: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final manager = ref.watch(connectionProvider);
    final pinned = ref.watch(pinnedSessionsProvider);
    final sessionMeta = ref.watch(sessionMetaProvider);

    final latencyMs = ref.watch(connectionLatencyProvider);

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
    // 在线状态：已连接显示时延（如 12ms），未测到时显示 …；未连接显示状态文字
    final statusText = connected
        ? (latencyMs != null ? '${latencyMs}ms' : '…')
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
        // 网络状态紧跟标题，保证时延始终可见；新建会话按钮独占右侧。
        title: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('Hermes go'),
            const SizedBox(width: 10),
            Icon(Icons.circle, size: 10, color: statusColor),
            const SizedBox(width: 6),
            Text(
              statusText,
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.normal),
            ),
          ],
        ),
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
        ],
      ),
      body: _buildBody(connected, pinned, sessionMeta),
    );
  }

  Widget _buildBody(bool connected, Set<String> pinned, SessionMeta sessionMeta) {
    // 不可达时若有缓存清单，优先显示缓存（列表不为空），并以标题提示“显示离线缓存”。
    final showCache = !connected && _cachedSessions.isNotEmpty;
    final displaySessions = showCache ? _cachedSessions : _sessions;

    if (!connected && !showCache) {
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
    final visibleSessions = displaySessions
        .where((s) => !sessionMeta.archived.contains(_sessionId(s)))
        .toList();
    final sortedSessions = _sortSessions(visibleSessions, pinned);

    return Column(
      children: [
        if (_error != null)
          Container(
            width: double.infinity,
            // 主题感知柔和底色，避免深色主题下淡红底刺眼。
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    _error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                      fontSize: 12,
                    ),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close, size: 16),
                  onPressed: () => setState(() => _error = null),
                ),
              ],
            ),
          ),
        if (showCache)
          Container(
            width: double.infinity,
            // 离线缓存提示条改为主题感知配色，避免深色主题下出现刺眼的米黄色块。
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '显示离线缓存的会话清单（网络恢复后自动刷新）',
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                      fontSize: 12,
                    ),
                  ),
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
    final customName = sessionMeta.customNames[sessionId];
    // 显示优先级：服务端 title > 本地 customName > 会话自带标题。
    // 改名现已写入服务端，服务端标题是真相来源；本地 customName 仅作离线兜底，
    // 若仍让本地旧名优先，会盖住 Desktop 端的新名字。
    final displayTitle = (serverTitle != null && serverTitle.toString().trim().isNotEmpty)
        ? serverTitle.toString()
        : ((customName != null && customName.isNotEmpty)
            ? customName
            : _sessionTitle(session));
    final tile = Container(
      // 置顶底色改为主题感知的极淡主色薄雾，避免深色主题下出现刺眼米黄色块。
      color: isPinned
          ? Theme.of(context).colorScheme.primary.withAlpha(20)
          : null,
      child: ListTile(
        leading: IconButton(
          icon: Icon(
            isPinned ? Icons.star : Icons.star_border,
            // 星标保留 amber 黄色，仅调整整块背景与文字颜色。
            color: isPinned ? Colors.amber : Colors.grey,
            size: 22,
          ),
          tooltip: isPinned ? '取消置顶' : '置顶',
          onPressed:
              sessionId.isEmpty ? null : () => _togglePinned(sessionId, isPinned),
        ),
        // 会话名与时间均跟随主题文字色，不再硬编码浅灰。
        title: Text(
          displayTitle,
          style: TextStyle(
            color: Theme.of(context).textTheme.bodyLarge?.color,
          ),
        ),
        subtitle: Text(
          _lastActiveText(session),
          style: TextStyle(
            color: Theme.of(context).textTheme.bodySmall?.color,
          ),
        ),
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
        // 归档仍为本地状态（不在本次范围）；改名已改走服务端写入，见 _renameSession。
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

  /// 改名：乐观更新列表显示，写服务端（Desktop 同源），失败回滚并提示。
  Future<void> _renameSession(String sessionId, String name) async {
    final manager = ref.read(connectionProvider);
    final oldMeta = _metaById[sessionId];
    setState(() {
      final meta = Map<String, dynamic>.from(oldMeta ?? <String, dynamic>{});
      meta['title'] = name;
      _metaById[sessionId] = meta;
    });
    try {
      if (!manager.isConnected) throw StateError('未连接');
      await manager.setSessionTitle(sessionId, name);
      // 服务端已生效：清掉本地旧自定义名，避免旧名覆盖服务端标题。
      ref.read(sessionMetaProvider.notifier).clearCustomName(sessionId);
      await _loadSessions();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('会话名称已同步到 Desktop')),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        if (oldMeta != null) {
          _metaById[sessionId] = oldMeta;
        } else {
          _metaById.remove(sessionId);
        }
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('$e')),
      );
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
            onPressed: () async {
              final name = controller.text.trim();
              // 先关闭对话框再发起写入，避免 await 期间 ctx 失效。
              Navigator.of(ctx).pop();
              if (name.isNotEmpty) {
                await _renameSession(sessionId, name);
              }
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

  Future<void> _loadSessions({bool silent = false}) async {
    final manager = ref.read(connectionProvider);
    final connectionId = _connectionIdForManager(manager);
    if (connectionId != null && _connectionId != connectionId) {
      // 连接切换：先加载该连接的缓存清单（含置顶元数据），立即显示，不为空。
      _connectionId = connectionId;
      final (cached, cachedMeta) = await _readSessionCache(connectionId);
      if (mounted && cached.isNotEmpty) {
        setState(() {
          _cachedSessions = cached;
          _sessions = cached;
          _metaById = cachedMeta;
          _error = null;
        });
      }
    }

    if (!manager.isConnected) {
      if (mounted) {
        setState(() {
          // 缓存清单在不可达时保留显示，不清空。
          _loading = false;
          _error = null;
        });
      }
      return;
    }

    if (mounted && !silent) setState(() => _loading = true);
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
      // 静默同步时只在内容真的变了才重建，避免每 10 秒无谓刷新/闪烁。
      if (silent && _signature(sessions, metaById) == _lastSignature) {
        return;
      }
      _lastSignature = _signature(sessions, metaById);
      // 将最新清单 + 置顶元数据写入缓存（按连接 id 隔离），供下次打开优先显示。
      if (connectionId != null) {
        unawaited(_writeSessionCache(connectionId, sessions, metaById));
      }
      setState(() {
        _sessions = sessions;
        _cachedSessions = sessions;
        _metaById = metaById;
        _error = null;
        _initialLoadDone = true;
      });
    } catch (e) {
      if (!mounted) return;
      // 静默同步失败不打扰用户（保留当前列表/缓存），下次定时或下拉再试。
      if (!silent) setState(() => _error = '加载会话失败: $e');
    } finally {
      if (mounted && !silent) setState(() => _loading = false);
    }
  }

  /// 从 ConnectionManager 推断当前连接 id（配置的 host:port 作为隔离键）。
  String? _connectionIdForManager(ConnectionManager manager) {
    final config = manager.config;
    if (config == null) return null;
    return '${config.host}:${config.port}';
  }

  /// 列表内容指纹：会话 id/标题 + 服务端置顶/隐藏/归档/最近活跃。
  /// Desktop 改置顶会改变指纹，从而触发自动刷新。
  String _signature(
    List<dynamic> sessions,
    Map<String, Map<String, dynamic>> metaById,
  ) {
    final parts = <String>[];
    for (final session in sessions) {
      final id = _sessionId(session);
      final meta = metaById[id];
      parts.add('$id|${_sessionTitle(session)}|${meta?['pinned']}|'
          '${meta?['hidden']}|${meta?['archived']}|${meta?['last_active']}');
    }
    return parts.join(';');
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
