import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:open_filex/open_filex.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/connection/connection_manager.dart';
import '../../core/connection/connection_latency.dart';
import '../../core/media_tag.dart';

/// 单条会话消息。不可变，流式更新时通过 copyWith 产生新实例。
class ChatMessage {
  const ChatMessage({
    required this.role,
    this.text = '',
    this.reasoning,
    this.rendered,
    this.toolCalls = const [],
    this.isStreaming = false,
    this.status,
  });

  /// 'user' | 'assistant' | 'system' | 'tool'
  final String role;

  /// 普通回复文本（message.delta / message.complete 的 text）
  final String text;

  /// 思考/推理过程文本（reasoning.delta / thinking.delta / reasoning.available）
  final String? reasoning;

  /// message.delta 的 rendered 字段，优先于 text 显示
  final String? rendered;

  /// 工具调用列表（tool.start / tool.complete / tool.progress）
  final List<ToolCall> toolCalls;

  /// 是否正在流式（占位消息或 delta 未完结）
  final bool isStreaming;

  /// 'complete' | 'error' | 'interrupted'
  final String? status;

  ChatMessage copyWith({
    String? role,
    String? text,
    String? reasoning,
    String? rendered,
    List<ToolCall>? toolCalls,
    bool? isStreaming,
    String? status,
  }) {
    return ChatMessage(
      role: role ?? this.role,
      text: text ?? this.text,
      reasoning: reasoning ?? this.reasoning,
      rendered: rendered ?? this.rendered,
      toolCalls: toolCalls ?? this.toolCalls,
      isStreaming: isStreaming ?? this.isStreaming,
      status: status ?? this.status,
    );
  }
}

/// 单个工具调用的完整记录。
class ToolCall {
  const ToolCall({
    required this.toolId,
    required this.name,
    this.args,
    this.argsText,
    this.result,
    this.resultText,
    this.summary,
    this.status = 'generating',
    this.durationS,
    this.imagePath,
  });

  final String toolId;
  final String name;

  /// 参数（Map 或 JSON 字符串）
  final dynamic args;

  /// 参数的文本展现（优先 argsText，其次把 args 序列化）
  final String? argsText;

  /// 工具返回的原始结果
  final dynamic result;

  /// 结果的文本展现
  final String? resultText;

  /// 结果摘要（tool.complete 的 summary）
  final String? summary;

  /// 'generating' | 'running' | 'complete' | 'error'
  final String status;

  /// 耗时（秒）
  final double? durationS;

  /// 工具产生或查看的本地图片路径
  final String? imagePath;

  ToolCall copyWith({
    String? toolId,
    String? name,
    dynamic args,
    String? argsText,
    dynamic result,
    String? resultText,
    String? summary,
    String? status,
    double? durationS,
    String? imagePath,
  }) {
    return ToolCall(
      toolId: toolId ?? this.toolId,
      name: name ?? this.name,
      args: args ?? this.args,
      argsText: argsText ?? this.argsText,
      result: result ?? this.result,
      resultText: resultText ?? this.resultText,
      summary: summary ?? this.summary,
      status: status ?? this.status,
      durationS: durationS ?? this.durationS,
      imagePath: imagePath ?? this.imagePath,
    );
  }

  /// 把 args / result 格式化为可读文本。
  String? _fmt(dynamic value) {
    if (value == null) return null;
    if (value is String) return value;
    try {
      return const JsonEncoder.withIndent('  ').convert(value);
    } catch (_) {
      return value.toString();
    }
  }

  String get argsDisplay => argsText ?? _fmt(args) ?? '';
  String get resultDisplay => resultText ?? _fmt(result) ?? '';
}

/// 状态条胶囊：图标 + 短文本，紧凑内距，支持轻量 pill 样式（两行状态排列）。
class _StatPill extends StatelessWidget {
  const _StatPill({
    required this.color,
    required this.icon,
    required this.iconSize,
    required this.text,
    this.tooltip,
  });

  final Color color;
  final IconData icon;
  final double iconSize;
  final String text;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final pill = Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 6),
      decoration: BoxDecoration(
        color: color.withAlpha(26),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: color.withAlpha(90)),
      ),
      child: Center(
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: iconSize, color: color),
            const SizedBox(width: 3),
            Text(
              text,
              style: TextStyle(
                fontSize: 10.5,
                color: color,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
    if (tooltip == null) return pill;
    return Tooltip(message: tooltip!, child: pill);
  }
}

class ChatScreen extends ConsumerStatefulWidget {
  final String sessionId;
  final Object? extra;
  const ChatScreen({super.key, required this.sessionId, this.extra});

  @override
  ConsumerState<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends ConsumerState<ChatScreen>
    with SingleTickerProviderStateMixin {
  static const _streamMethods = <String>{
    'message.start',
    'message.delta',
    'message.complete',
    'message.interim',
    'agent.text_delta',
    'message.update',
    'reasoning.delta',
    'reasoning.available',
    'thinking.delta',
    'tool.start',
    'tool.complete',
    'tool.progress',
    // 中途用量 tick：tokens_per_s / context_tokens / cache_read_tokens
    'session.usage',
  };

  final _inputController = TextEditingController();

  /// 输入框焦点：拦截物理键盘上/下箭头翻历史。
  final _inputFocus = FocusNode();
  final List<ChatMessage> _messages = <ChatMessage>[];
  final _scrollController = ScrollController();

  /// 消息列表视口 GlobalKey，用于计算 prompt 导航的视口顶部世界坐标。
  final GlobalKey _listViewKey = GlobalKey();

  /// 每条用户 prompt 的 GlobalKey（按 _messages 真实索引）。
  final Map<int, GlobalKey> _promptKeys = <int, GlobalKey>{};

  /// 向下箭头上次点按时间（350ms 内二次点按 = 双击到底部）。
  DateTime? _lastDownTapAt;
  late final AnimationController _marqueeController;

  /// 当前连接 id（host:port）与会话 id，用于缓存键隔离。
  /// 会话消息缓存 key（带会话 id + 连接 id 做隔离）。
  String? _msgCacheKey;

  /// 已从缓存回填的消息条数（用于缓存命中后不再重复回填）。

  /// 输入历史：发送过的消息，最新在前（index 0 = 最近一条），与最近一条相同不重复记录。
  final List<String> _inputHistory = <String>[];

  /// 当前历史浏览位置：-1 = 未在历史中（正常输入/草稿），0 = 最近一条，1 = 上一条…
  int _historyPos = -1;

  /// 进入历史前的草稿，翻回最新（_historyPos 归 -1）时恢复。
  String _draft = '';

  /// 当前会话草稿缓存 key（带会话 id + 连接 id 做隔离）。
  String? _draftCacheKey;

  /// 哪个 reasoning 消息已展开（按消息索引）
  final Set<int> _reasoningExpanded = <int>{};

  /// 哪个 tool 的参数/结果已展开（按 toolId 或 toolId_result）
  final Set<String> _toolArgsExpanded = <String>{};

  StreamSubscription<Map<String, dynamic>>? _eventSubscription;
  String? _error;
  bool _loading = true;
  bool _sending = false;
  int? _streamingIndex;

  /// resume 返回的短 session_id，用于 submitPrompt
    /// session.list 返回长 ID (如 local-acd7da52...)，但 resume 返回短 ID (如 60ece405)
    String? _submitSessionId;

    /// 是否正在从服务端历史同步缺失的 user 消息（防止并发重复拉取）。
    bool _syncingUserPrompts = false;

  /// 进入会话时那次 resume 的 future：发送前要先等它拿到短 submit id。
  Future<void>? _resumeFuture;

  /// 会话标题：来自路由 extra、resume info.title 或 session 列表
  String _sessionTitle = '';

  /// 是否已由用户手动向上滚动（远离底部），为 true 时停止自动滚动
  bool _userScrolledUp = false;

  /// 用户离开底部后新增的消息条数（用于底部中间“N 行新内容”提示）。
  /// 仅累计由流式/新消息事件追加的内容，用户回到底部或点击提示时清零。
  int _newContentLines = 0;

  /// 用户离开底部那一刻的内容总行数基准，用于计算新增行数。
  int _linesAtScrollUp = 0;

  /// 程序化滚动到底部（点击提示条/箭头/加载历史）进行中：
  /// 此期间忽略 _onScroll，避免动画中途又把状态切回“离开底部”。
  bool _scrollingToBottom = false;

  /// 全屏输入模式（全屏输入按钮点开后全屏编辑，点击返回）
  bool _fullScreenInput = false;

  /// 是否显示全屏输入按钮（输入内容达到三行及以上时显示）
  bool _showFullScreenButton = false;

  /// 根据当前输入文本重算“全屏输入按钮”可见性：为空一律隐藏；
  /// 否则按估算行数，三行及以上才显示。任何文本变动都调用它保持同步。
  void _refreshFullScreenButton() {
    final text = _inputController.text;
    final show = text.trim().isNotEmpty && _estimateLineCount(text) >= 3;
    if (show != _showFullScreenButton) {
      setState(() => _showFullScreenButton = show);
    }
  }

  /// 估算输入框实际行数：按字符数折算（CJK 按 1 字符/列，其余按 0.6 字符/列），
  /// 兼容自动折行场景，使三行及以上时才显示全屏输入按钮。
  /// 用码点区间直接判断，避免每字符正则开销（本方法会被高频调用）。
  int _estimateLineCount(String text) {
    if (text.isEmpty) return 1;
    var lines = 1;
    var col = 0.0;
    for (final rune in text.runes) {
      // CJK 统一表意文字 / CJK 标点 / 全角字符按 1 列，其余按 0.6 列。
      final isWide =
          (rune >= 0x4e00 && rune <= 0x9fff) ||
          (rune >= 0x3000 && rune <= 0x303f) ||
          (rune >= 0xff00 && rune <= 0xffef);
      col += isWide ? 1.0 : 0.6;
      if (col >= 28) {
        lines++;
        col = 0;
      }
    }
    return lines;
  }

  /// 单段文本的逻辑行数（先按显式换行分段，再对每段做折行估算）。
  int _lineCountOf(String text) {
    if (text.isEmpty) return 0;
    var lines = 0;
    for (final seg in text.split('\n')) {
      if (seg.isEmpty) {
        lines += 1;
      } else {
        lines += _estimateLineCount(seg);
      }
    }
    return lines;
  }

  /// 当前所有消息内容的总行数（正文 + 推理），用于计算离开底部后新增了多少行。
  int _contentLineTotal() {
    var total = 0;
    for (final m in _messages) {
      final text = m.text.isNotEmpty ? m.text : (m.rendered ?? '');
      total += _lineCountOf(text);
      final reasoning = m.reasoning ?? '';
      if (reasoning.isNotEmpty) total += _lineCountOf(reasoning);
    }
    return total;
  }

  /// 当前模型名（来自 resume info.model）
  String _currentModel = 'group/probe2';

  /// 缓存命中率（%）：实时来自 session.usage，初始来自 REST 行累计值
  double? _cacheHitPct;

  /// 每秒输出 token 数（最近一次调用）
  double? _tokensPerSec;

  /// 上下文水位：已用 / 总量
  int? _contextTokens;
  int? _contextLength;

  /// 四项统计的本地缓存 key（连接+会话隔离），用于进入会话时先显示历史数据。
  String? _usageCacheKey;

  @override
  void initState() {
    super.initState();
    _marqueeController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 12),
    )..repeat();
    // 物理键盘上/下箭头在输入框内翻历史（终端行为）；其余按键交给 TextField。
    _inputFocus.onKeyEvent = (node, event) {
      if (event is! KeyDownEvent) return KeyEventResult.ignored;
      if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
        _historyUp();
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
        _historyDown();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    };
    _listenEvents();
    _scrollController.addListener(_onScroll);
    // 输入内容任何变动（打字/清空/历史翻页/发送后清空/草稿恢复）都重算全屏按钮可见性，
    // 确保“输入为空时全屏按钮一律不可见”。
    _inputController.addListener(_refreshFullScreenButton);
    // 先确定连接 id 与缓存 key，再恢复缓存，最后异步拉取最新历史。
    _resolveConnectionId();
    _restoreDraft();
    unawaited(_restoreUsageCache());
    _resumeFuture = Future.microtask(() async {
      await _restoreMsgCache();
      await _resume();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_sessionTitle.isNotEmpty) return;
    // go_router 的 extra 可能不写入 ModalRoute.arguments，优先读显式传入的 widget.extra。
    final extra = widget.extra ?? ModalRoute.of(context)?.settings.arguments;
    if (extra is Map && extra['title'] != null) {
      _sessionTitle = extra['title'].toString();
    }
  }

  @override
  void dispose() {
    _marqueeController.dispose();
    _eventSubscription?.cancel();
    _inputController.removeListener(_refreshFullScreenButton);
    _inputController.dispose();
    _inputFocus.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  /// 解析当前连接 id（host:port）并构建消息缓存 key、草稿缓存 key。
  /// 同步赋值，保证紧跟其后的缓存恢复能读到有效的 key。
  void _resolveConnectionId() {
    final manager = ref.read(connectionProvider);
    final config = manager.config;
    if (config == null) return;
    final connectionId = '${config.host}:${config.port}';
    // v2：时间线结构（工具调用为独立条目），与旧版纯文本缓存不兼容，故换 key 作废旧缓存。
    _msgCacheKey = 'hermes_go_msg_cache_v2_${connectionId}_${widget.sessionId}';
    _draftCacheKey = 'hermes_go_draft_${connectionId}_${widget.sessionId}';
    _usageCacheKey = 'hermes_go_usage_${connectionId}_${widget.sessionId}';
  }

  /// 恢复上次的统计值（上下文大小/水位/缓存命中率/token-sec），
  /// 打开会话即显示历史数据，收到新的 session.usage 事件后再刷新。
  Future<void> _restoreUsageCache() async {
    if (_usageCacheKey == null) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_usageCacheKey!);
      if (raw == null) return;
      final map = jsonDecode(raw) as Map<String, dynamic>;
      if (!mounted) return;
      setState(() {
        _contextLength = _toInt(map['contextLength']) ?? _contextLength;
        _contextTokens = _toInt(map['contextTokens']) ?? _contextTokens;
        _tokensPerSec = _toDouble(map['tokensPerSec']) ?? _tokensPerSec;
        _cacheHitPct = _toDouble(map['cacheHitPct']) ?? _cacheHitPct;
      });
    } catch (_) {
      // 读取失败不影响主流程，等 session.usage 事件刷新。
    }
  }

  /// 保存当前统计值，供下次进入会话时先显示历史数据。
  Future<void> _writeUsageCache() async {
    if (_usageCacheKey == null) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _usageCacheKey!,
        jsonEncode({
          'contextLength': _contextLength,
          'contextTokens': _contextTokens,
          'tokensPerSec': _tokensPerSec,
          'cacheHitPct': _cacheHitPct,
        }),
      );
    } catch (_) {
      // 写入失败不影响主流程。
    }
  }

  /// 从 shared_preferences 恢复会话消息缓存，先显示缓存内容（不为空白）。
  Future<void> _restoreMsgCache() async {
    if (_msgCacheKey == null) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_msgCacheKey!);
      if (raw == null) return;
      final list = jsonDecode(raw) as List;
      final cached = list
          .cast<Map<String, dynamic>>()
          .map(_messageFromCache)
          .where(
            (m) =>
                (m.text.isNotEmpty ||
                    (m.reasoning?.isNotEmpty ?? false) ||
                    m.toolCalls.isNotEmpty) &&
                !_isSyntheticUserMessage(m),
          )
          .toList();
      if (!mounted) return;
      if (cached.isNotEmpty) {
        setState(() {
          _messages
            ..clear()
            ..addAll(cached);
          _promptKeys.clear();
          _loading = false;
        });
      }
    } catch (_) {
      // 缓存读取失败不影响主流程，等 resume 返回。
    }
  }

  /// 将当前时间线写入缓存（最近 120 条，含工具条目），供下次打开优先显示。
  Future<void> _writeMsgCache() async {
    if (_msgCacheKey == null) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final toSave = _messages.reversed.take(120).toList().reversed.toList();
      await prefs.setString(
        _msgCacheKey!,
        jsonEncode(toSave.map((m) => _msgToJson(m)).toList()),
      );
    } catch (_) {
      // 缓存写入失败不影响主流程。
    }
  }

  /// 把 ChatMessage 序列化为 JSON 可写入 shared_preferences 的 Map。
  Map<String, dynamic> _msgToJson(ChatMessage m) => {
    'role': m.role,
    'text': m.text,
    'reasoning': m.reasoning,
    'rendered': m.rendered,
    'isStreaming': m.isStreaming,
    'status': m.status,
    'toolCalls': m.toolCalls
        .map(
          (tc) => {
            'toolId': tc.toolId,
            'name': tc.name,
            'args': tc.args,
            'argsText': tc.argsText,
            'result': tc.result,
            'resultText': tc.resultText,
            'summary': tc.summary,
            'status': tc.status,
            'durationS': tc.durationS,
            'imagePath': tc.imagePath,
          },
        )
        .toList(),
  };

  /// 从 v2 缓存还原一条时间线条目（完整字段：文本/推理/工具调用）。
  static ChatMessage _messageFromCache(Map<String, dynamic> map) {
    final tools =
        (map['toolCalls'] is List ? map['toolCalls'] as List : const [])
            .whereType<Map>()
            .map((t) => _toolCallFromCache(_asMap(t)))
            .toList();
    return ChatMessage(
      role: (map['role'] ?? 'assistant').toString(),
      text: (map['text'] ?? '').toString(),
      reasoning: map['reasoning']?.toString(),
      rendered: map['rendered']?.toString(),
      status: map['status']?.toString(),
      isStreaming: false, // 缓存恢复的一律视为已结束，避免残留"生成中"光标
      toolCalls: tools,
    );
  }

  static ToolCall _toolCallFromCache(Map<String, dynamic> map) {
    return ToolCall(
      toolId: (map['toolId'] ?? '').toString(),
      name: (map['name'] ?? '').toString(),
      args: map['args'],
      argsText: map['argsText']?.toString(),
      result: map['result'],
      resultText: map['resultText']?.toString(),
      summary: map['summary']?.toString(),
      status: (map['status'] ?? 'complete').toString(),
      durationS: _toDouble(map['durationS']),
      imagePath: map['imagePath']?.toString(),
    );
  }

  /// 恢复该会话的输入框草稿。
  Future<void> _restoreDraft() async {
    if (_draftCacheKey == null) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final draft = prefs.getString(_draftCacheKey!) ?? '';
      if (!mounted) return;
      if (draft.isNotEmpty) {
        _inputController.text = draft;
        _inputController.selection = TextSelection.collapsed(
          offset: draft.length,
        );
      }
    } catch (_) {
      // 草稿读取失败不影响主流程。
    }
  }

  /// 保存该会话的输入框草稿到 shared_preferences。
  Future<void> _saveDraft(String text) async {
    if (_draftCacheKey == null) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_draftCacheKey!, text);
    } catch (_) {
      // 草稿保存失败不影响主流程。
    }
  }

  /// 清除该会话的输入框草稿（发送成功后调用）。
  Future<void> _clearDraft() async {
    if (_draftCacheKey == null) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_draftCacheKey!);
    } catch (_) {
      // 忽略
    }
  }

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    // 程序化滚动到底部进行中：忽略本帧回调，避免动画中途误判为“离开底部”。
    if (_scrollingToBottom) return;
    final pixels = _scrollController.position.pixels;
    // reverse 列表：pixels == 0 即最底部；向上滚动 pixels 增大。
    final atBottom = pixels <= 100;
    if (atBottom) {
      // 回到底部：恢复自动滚动并清除“新内容”提示。
      if (_userScrolledUp || _newContentLines != 0) {
        _userScrolledUp = false;
        _newContentLines = 0;
        setState(() {});
      }
    } else {
      // 离开底部：首次进入时记录当前内容总行数作为基准。
      if (!_userScrolledUp) {
        _userScrolledUp = true;
        _linesAtScrollUp = _contentLineTotal();
        setState(() {});
      }
    }
  }

  /// 标题马队：文本过长时在 ClipRect 中左右往复平移；否则静态居中显示。
  Widget _buildTitle() {
    final title = _sessionTitle.isNotEmpty
        ? _sessionTitle
        : 'Chat · ${_shortId(widget.sessionId)}';
    final textPainter = TextPainter(
      text: TextSpan(text: title, style: const TextStyle(fontSize: 18)),
      maxLines: 1,
      textDirection: TextDirection.ltr,
    )..layout();
    final fits = textPainter.width <= MediaQuery.of(context).size.width - 120;

    if (fits) {
      return Text(
        title,
        style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
        overflow: TextOverflow.ellipsis,
      );
    }

    return ClipRect(
      child: SizedBox(
        width: MediaQuery.of(context).size.width - 120,
        child: AnimatedBuilder(
          animation: _marqueeController,
          builder: (context, child) {
            return Transform.translate(
              offset: Offset(
                -(textPainter.width + 24) * _marqueeController.value,
                0,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    style: const TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(width: 24),
                  Text(
                    title,
                    style: const TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: _buildTitle(),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: '重新加载历史',
            onPressed: _resume,
          ),
        ],
      ),
      body: Stack(
        children: [
          Column(
            children: [
              if (_error != null) _buildErrorBanner(),
              Expanded(child: _buildMessages()),
              _buildInput(),
            ],
          ),
          if (_userScrolledUp)
            Positioned(
              right: 16,
              bottom: 160,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  FloatingActionButton.small(
                    heroTag: 'navUp',
                    onPressed: () => _scrollToPrompt(-1),
                    tooltip: '上一条 prompt',
                    child: const Icon(Icons.keyboard_arrow_up, size: 20),
                  ),
                  const SizedBox(height: 6),
                  FloatingActionButton.small(
                    heroTag: 'navDown',
                    onPressed: _handleDownArrow,
                    tooltip: '下一条 prompt（双击到底部）',
                    child: const Icon(Icons.keyboard_arrow_down, size: 20),
                  ),
                ],
              ),
            ),
          if (_userScrolledUp && _newContentLines > 0)
            Positioned(
              left: 0,
              right: 0,
              bottom: 210,
              child: Center(
                child: Material(
                  color: Theme.of(context).colorScheme.primary,
                  borderRadius: BorderRadius.circular(20),
                  elevation: 3,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(20),
                    onTap: _scrollToBottomAndReset,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 8,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.arrow_downward,
                            size: 16,
                            color: Theme.of(context).colorScheme.onPrimary,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            '$_newContentLines 行新内容',
                            style: TextStyle(
                              color: Theme.of(context).colorScheme.onPrimary,
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          if (_fullScreenInput)
            Positioned.fill(
              child: Container(
                color: Theme.of(context).colorScheme.surface,
                child: Column(
                  children: [
                    Row(
                      children: [
                        IconButton(
                          icon: const Icon(Icons.close),
                          tooltip: '退出全屏',
                          onPressed: () =>
                              setState(() => _fullScreenInput = false),
                        ),
                        Expanded(
                          child: Text(
                            '全屏输入',
                            style: const TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.send),
                          tooltip: '发送',
                          onPressed: _sending ? null : _send,
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Expanded(
                      child: TextField(
                        controller: _inputController,
                        focusNode: _inputFocus,
                        enabled: !_sending,
                        maxLines: null,
                        expands: true,
                        textInputAction: TextInputAction.send,
                        onSubmitted: (_) => _send(),
                        decoration: const InputDecoration(
                          hintText: '在此输入长消息……',
                          border: InputBorder.none,
                          contentPadding: EdgeInsets.all(16),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 上一条/下一条 prompt 导航：把目标用户消息滚动到视口顶部。
  /// direction: -1 = 上一条（更早），+1 = 下一条（更新）。
  void _scrollToPrompt(int direction) {
    if (!_scrollController.hasClients) return;
    final viewportBox =
        _listViewKey.currentContext?.findRenderObject() as RenderBox?;
    if (viewportBox == null || !viewportBox.attached) return;
    final viewportTop = viewportBox.localToGlobal(Offset.zero).dy;

    // 收集所有 prompt 当前屏幕纵坐标（世界坐标 dy）。
    final prompts = <MapEntry<int, double>>[];
    _promptKeys.forEach((index, key) {
      final box = key.currentContext?.findRenderObject() as RenderBox?;
      if (box != null && box.attached && box.hasSize) {
        prompts.add(MapEntry(index, box.localToGlobal(Offset.zero).dy));
      }
    });
    if (prompts.isEmpty) return;

    MapEntry<int, double>? target;
    if (direction > 0) {
      // 下一条：屏幕位置在视口顶部下方，且最靠近顶部。
      final below = prompts.where((e) => e.value > viewportTop + 6).toList()
        ..sort((a, b) => a.value.compareTo(b.value));
      if (below.isNotEmpty) target = below.first;
    } else {
      // 上一条：屏幕位置在视口顶部上方，且最靠近顶部。
      final above = prompts.where((e) => e.value < viewportTop - 6).toList()
        ..sort((a, b) => b.value.compareTo(a.value));
      if (above.isNotEmpty) target = above.first;
    }

    if (target == null) {
      // 没有更多 prompt：向下则直接到底部。
      if (direction > 0) _scrollToBottomAndReset();
      return;
    }

    // reverse 列表：屏幕位置 dy = viewportBottom - H + pixels，
    // 故把某条滚到视口顶部所需 pixels 增量 = viewportTop - 当前 dy。
    final position = _scrollController.position;
    final targetPixels = (position.pixels - (target.value - viewportTop)).clamp(
      0.0,
      position.maxScrollExtent,
    );
    _scrollController.animateTo(
      targetPixels,
      duration: const Duration(milliseconds: 280),
      curve: Curves.easeOut,
    );
  }

  /// 向下箭头：单击立即 → 下一条 prompt（当前已是最后一条时 → 最底下）；
  /// 双击（350ms 内第二次点按）→ 直接滚到最底下。单击不等待，保证"快速"。
  void _handleDownArrow() {
    final now = DateTime.now();
    if (_lastDownTapAt != null &&
        now.difference(_lastDownTapAt!) < const Duration(milliseconds: 350)) {
      _lastDownTapAt = null;
      _scrollToBottomAndReset();
      return;
    }
    _lastDownTapAt = now;
    _scrollToPrompt(1);
  }

  /// 双击向下箭头：直接滚动到底部
  void _scrollToBottomAndReset() {
    if (mounted) {
      setState(() {
        _userScrolledUp = false;
        _newContentLines = 0;
      });
    }
    if (_scrollController.hasClients) {
      _scrollingToBottom = true;
      _scrollController
          .animateTo(
            0,
            duration: const Duration(milliseconds: 300),
            curve: Curves.easeOut,
          )
          .then((_) {
            if (mounted) setState(() => _scrollingToBottom = false);
          });
    } else {
      _scrollingToBottom = false;
    }
  }

  Widget _buildErrorBanner() {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      color: scheme.errorContainer,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Row(
        children: [
          Expanded(
            child: Text(
              _error!,
              style: TextStyle(color: scheme.onErrorContainer, fontSize: 12),
            ),
          ),
          IconButton(
            icon: Icon(Icons.close, size: 16, color: scheme.onErrorContainer),
            onPressed: () => setState(() => _error = null),
          ),
        ],
      ),
    );
  }

  Widget _buildMessages() {
    if (_loading && _messages.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_messages.isEmpty) {
      return const Center(child: Text('暂无消息，发送一条消息开始对话'));
    }

    // reverse 列表：index 0 固定在视口底部，进入会话天然就在最新消息处，
    // 新消息/流式追加也自动贴底 —— 无需依赖任何 scroll 计算时序。
    return ListView.builder(
      key: _listViewKey,
      controller: _scrollController,
      padding: const EdgeInsets.symmetric(vertical: 8),
      reverse: true,
      // 加大缓存范围：让视口上/下若干屏内的 prompt 也被构建，
      // 供 GlobalKey 定位实现「上一条/下一条 prompt」导航（懒列表默认只建可见项）。
      cacheExtent: 20000,
      itemCount: _messages.length,
      itemBuilder: (context, index) {
        final realIndex = _messages.length - 1 - index;
        final message = _messages[realIndex];
        final role = message.role.toLowerCase();
        final isUser = role == 'user' || role == 'human';
        final child = _buildMessage(message, realIndex);
        if (isUser) {
          return KeyedSubtree(
            key: _promptKeys.putIfAbsent(realIndex, () => GlobalKey()),
            child: child,
          );
        }
        return child;
      },
    );
  }

  Widget _buildMessage(ChatMessage message, int index) {
    final role = message.role.toLowerCase();
    final isUser = role == 'user' || role == 'human';
    final scheme = Theme.of(context).colorScheme;

    // 工具调用是独立时间线条目：紧凑卡片，不占 assistant 气泡，保证阅读顺序 = 真实执行顺序。
    if (role == 'tool') {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: Column(
          children: [
            for (final tc in message.toolCalls)
              _buildToolCallBlock(message, tc, index),
          ],
        ),
      );
    }

    // 空消息不过滤 user；assistant 同时检查 text 与 rendered，避免历史 MD 内容被误吞。
    final hasRendered = message.rendered?.isNotEmpty ?? false;
    if (!isUser &&
        message.text.isEmpty &&
        !hasRendered &&
        (message.reasoning?.isEmpty ?? true)) {
      return const SizedBox.shrink();
    }

    return Align(
      alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          // 接近满宽：屏幕宽 - 16，让每行能容纳更多文字。
          maxWidth: MediaQuery.of(context).size.width - 16,
        ),
        child: Card(
          color: isUser ? scheme.primaryContainer : Theme.of(context).cardColor,
          elevation: 0,
          margin: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // 角色标签
                Text(
                  message.role.toUpperCase(),
                  style: TextStyle(
                    fontSize: 10,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 6),
                // 推理过程块
                if (message.reasoning != null && message.reasoning!.isNotEmpty)
                  _buildReasoningBlock(message, index),
                // 普通文本气泡（优先 rendered，其次 text）
                if (message.text.isNotEmpty ||
                    (message.rendered != null && message.rendered!.isNotEmpty))
                  _buildTextBlock(message, index),
                // 工具调用块
                for (final tc in message.toolCalls)
                  _buildToolCallBlock(message, tc, index),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 推理过程块：灰色背景，可折叠（点击标题展开/收起），标题显示推理意图摘要（推理内容首行），完整推理保持可折叠。
  Widget _buildReasoningBlock(ChatMessage message, int index) {
    final scheme = Theme.of(context).colorScheme;
    final expanded = _reasoningExpanded.contains(index);
    final reasoning = message.reasoning!;
    // 取推理首行作为意图，长度超过 100 字截断；若为空则显示「思考过程」
    final intent = reasoning.split('\n').first.trim();
    final intentLabel = intent.isEmpty ? '思考过程' : '推理意图：$intent';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: () {
            setState(() {
              if (expanded) {
                _reasoningExpanded.remove(index);
              } else {
                _reasoningExpanded.add(index);
              }
            });
          },
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: scheme.outlineVariant),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Icon(
                  expanded ? Icons.expand_less : Icons.expand_more,
                  size: 16,
                  color: scheme.onSurfaceVariant,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        intentLabel,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: scheme.onSurface,
                        ),
                        softWrap: true,
                        overflow: TextOverflow.visible,
                      ),
                      if (!expanded && intentLabel.length > 60)
                        const SizedBox(height: 2),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      message.isStreaming ? '推理中…' : '${reasoning.length} 字',
                      style: TextStyle(
                        fontSize: 11,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        if (expanded) ...[
          const SizedBox(height: 8),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: scheme.outlineVariant),
            ),
            child: MarkdownBody(
              styleSheet: MarkdownStyleSheet.fromTheme(Theme.of(context))
                  .copyWith(
                p: TextStyle(
                  fontSize: 13,
                  height: 1.5,
                  color: scheme.onSurface,
                  fontFamily: 'monospace',
                ),
                code: TextStyle(
                  fontSize: 13,
                  height: 1.5,
                  color: scheme.onSurface,
                  fontFamily: 'monospace',
                  backgroundColor: scheme.surfaceContainerHighest,
                ),
                codeblockDecoration: BoxDecoration(
                  color: scheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(6),
                ),
                blockquoteDecoration: BoxDecoration(
                  color: scheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(6),
                ),
                blockquote: TextStyle(
                  fontSize: 13,
                  height: 1.5,
                  color: scheme.onSurface,
                ),
                a: TextStyle(color: scheme.primary),
                tableBorder: TableBorder.all(color: scheme.outlineVariant),
              ),
              data: reasoning,
            ),
          ),
        ],
      ],
    );
  }

  /// 普通文本气泡：优先显示 rendered，其次 text；流式中显示光标。
  /// 普通文本气泡：优先显示 rendered，其次 text；流式中显示光标。
  /// assistant 历史内容按 Markdown 渲染（*、# 等与 Desktop 一致）；
  /// user 输入不解析 Markdown，保持原样可复制。
  Widget _buildTextBlock(ChatMessage message, int index) {
    final displayText = message.rendered != null && message.rendered!.isNotEmpty
        ? message.rendered!
        : message.text;
    final showCursor = message.isStreaming && displayText.isEmpty;
    final role = message.role.toLowerCase();
    final isUser = role == 'user' || role == 'human';

    // user 消息与流式中的 assistant 消息：纯文本（流式结束后整体渲染 Markdown）。
    if (isUser || message.isStreaming || displayText.isEmpty) {
      return SelectableText(
        showCursor ? '…' : displayText,
        style: const TextStyle(fontSize: 14, height: 1.5),
      );
    }

    // assistant 历史/完成后的消息：按 Markdown 渲染（MarkdownBody 无自带滚动视口，
    // 可安全嵌入消息 ListView）。

    // MEDIA: 标签：在 Markdown 气泡后渲染可点击的文件卡片，避免裸文本重复
    final mediaTags = MediaTagHandler.extractTags(displayText);
    final meta = MediaTagHandler.extractCaptionAndSize(displayText);

    // 从 displayText 中剥离 MEDIA: 行，只保留普通文本用于 Markdown 渲染
    final cleanText = _stripMediaTags(displayText);

    if (mediaTags.isEmpty) {
      return _buildMarkdownBody(displayText);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // 只用剥离后的文本渲染 Markdown，避免 MEDIA: 行作为裸文本出现
        if (cleanText.trim().isNotEmpty) _buildMarkdownBody(cleanText),
        for (final tag in mediaTags)
          _buildMediaFileCard(tag, meta: meta),
      ],
    );
  }

  /// Markdown 正文渲染：统一气泡内 Markdown 样式。
  Widget _buildMarkdownBody(String data) {
    final scheme = Theme.of(context).colorScheme;
    return MarkdownBody(
      data: data,
      styleSheet: MarkdownStyleSheet.fromTheme(Theme.of(context)).copyWith(
        a: TextStyle(color: scheme.primary),
        p: TextStyle(fontSize: 14, height: 1.5, color: scheme.onSurface),
        code: TextStyle(
          fontSize: 13,
          fontFamily: 'monospace',
          color: scheme.onSurface,
        ),
        blockquote: TextStyle(
          color: scheme.onSurface,
          fontSize: 14,
          height: 1.5,
        ),
        codeblockDecoration: BoxDecoration(
          color: scheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(6),
        ),
        blockquoteDecoration: BoxDecoration(
          color: scheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(6),
        ),
        tableBorder: TableBorder.all(color: scheme.outlineVariant),
      ),
    );
  }

  /// 从文本中移除 MEDIA: 所在的行，返回清理后的文本
  String _stripMediaTags(String text) {
    final regex = RegExp(r'^MEDIA:[^\s]+\s*', multiLine: true);
    return text.replaceAllMapped(regex, (_) => '');
  }

  /// 远程文件卡片：展示 MEDIA: 标签指向的文件，点击后打开文件查看器。
  Widget _buildMediaFileCard(MediaTag tag, {Map<String, dynamic>? meta}) {
    final scheme = Theme.of(context).colorScheme;
    final name = MediaTagHandler.fileName(tag.path);
    final mime = MediaTagHandler.mimeForPath(tag.path);
    final caption = meta?['caption'] as String?;
    final size = meta?['size'] as int?;

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: () => _openRemoteFile(tag.path),
        child: Row(
          children: [
            Icon(_mediaFileIcon(mime), size: 22, color: scheme.primary),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    name,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                      color: scheme.onSurface,
                    ),
                  ),
                  if (caption != null)
                    Text(
                      caption,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 10,
                        fontStyle: FontStyle.italic,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  if (size != null)
                    Text(
                      _formatSize(size),
                      style: TextStyle(
                        fontSize: 10,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  if (caption == null && size == null)
                    Text(
                      mime,
                      style: TextStyle(
                        fontSize: 11,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                ],
              ),
            ),
            Icon(Icons.open_in_new, size: 18, color: scheme.primary),
          ],
        ),
      ),
    );
  }

  /// 文件类型图标
  IconData _mediaFileIcon(String mime) {
    if (mime.contains('pdf')) return Icons.picture_as_pdf;
    if (mime.contains('markdown') || mime.contains('text')) return Icons.description;
    if (mime.contains('apk')) return Icons.android;
    if (mime.contains('json')) return Icons.code;
    if (mime.contains('image')) return Icons.image;
    if (mime.contains('html')) return Icons.language;
    return Icons.insert_drive_file;
  }

  /// 打开远程文件：通过当前连接的网关查询文件信息，再打开查看器。
  Future<void> _openRemoteFile(String path) async {
    final manager = ref.read(connectionProvider);
    final config = manager.config;
    if (config == null || !manager.isConnected) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('未连接到服务器，无法打开文件')),
      );
      return;
    }

    // 检查 host 是否为模拟器内无法访问宿主机的 loopback 地址。
    // Android 模拟器中 127.0.0.1 / localhost 指向模拟器自身，不是宿主机。
    // 检测到 loopback host 时提示改用 10.0.2.2 或局域网 IP，否则 /api/fs/* 请求 404。
    if (manager.isLoopbackHost) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          duration: Duration(seconds: 8),
          content: Text(
              '当前主机为 127.0.0.1，模拟器内无法访问宿主机。'
              '请在设置中将主机改为 10.0.2.2（模拟器访问宿主机）'
              '或宿主机局域网 IP（如 192.168.x.x），改好后重新连接。'),
        ),
      );
      return;
    }

    // 确保有有效的 Cookie：如果 cookieHeader 为空且配置有效（host/username/password 非空），
    // 尝试自动登录，确保 /api/fs/* 等有鉴权的 REST 调用能成功（返回 200 而非 401）。
    if (manager.cookieHeader == null || manager.cookieHeader!.isEmpty) {
      if (config.isValid) {
        // 配置完整，尝试自动登录
        try {
          final loginResp = await manager.http.post(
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
            manager.cookieHeader = cookies == null ? '' : cookies.join('; ');
          } else {
            // 登录失败，显示提示
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('登录失败，无法打开远程文件')),
            );
            return;
          }
        } catch (e) {
          // 登录异常，显示提示
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('登录异常：$e')),
          );
          return;
        }
      } else {
        // 配置不完整，显示明确引导
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
                '未连接到服务器，且未配置登录信息。请先在设置中配置主机、用户名和密码。'),
          ),
        );
        return;
      }
    }

    try {
      // 通过 dashboard /api/fs/read-text 探测文件可读性（必须携带登录 Cookie）
      final resp = await manager.http.get(
        '${config.baseUrl}/api/fs/read-text',
        queryParameters: {'path': path},
        options: Options(
          headers: {'Cookie': manager.cookieHeader ?? ''},
          validateStatus: (s) => s != null && s >= 200 && s < 300,
        ),
      );
      if (resp.statusCode != 200 || resp.data is! Map) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('无法获取文件信息，可能路径不存在或无访问权限')),
        );
        return;
      }

      final name = resp.data['name'] as String? ?? MediaTagHandler.fileName(path);
      final size = resp.data['byteSize'] as int? ?? 0;
      final mime = resp.data['mimeType'] as String? ?? MediaTagHandler.mimeForPath(path);
      final text = resp.data['text'] as String? ?? '';
      final isBinary = resp.data['binary'] as bool? ?? false;
      final truncated = resp.data['truncated'] as bool? ?? false;

      final ctx = context;
      await showModalBottomSheet(
        context: ctx,
        showDragHandle: true,
        builder: (BuildContext context) {
          final scheme = Theme.of(context).colorScheme;
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Icon(_mediaFileIcon(mime), size: 28, color: scheme.primary),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              name,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w600,
                                color: scheme.onSurface,
                              ),
                            ),
                            Text(
                              _formatSize(size),
                              style: TextStyle(
                                fontSize: 13,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  if (!isBinary) ...[
                    FilledButton.icon(
                      onPressed: () {
                        Navigator.pop(context);
                        _showFileContentDialog(name, text, truncated, mime);
                      },
                      icon: const Icon(Icons.visibility),
                      label: const Text('预览'),
                    ),
                    const SizedBox(height: 8),
                  ],
                  // 图片文件：read-text 会标记为 binary，这里提供「查看图片」入口
                  if (_isViewableImage(mime)) ...[
                    FilledButton.icon(
                      onPressed: () {
                        Navigator.pop(context);
                        _viewRemoteImage(path, name, config.baseUrl, manager);
                      },
                      icon: const Icon(Icons.image),
                      label: const Text('查看图片'),
                    ),
                    const SizedBox(height: 8),
                  ],
                  FilledButton.icon(
                    onPressed: () {
                      Navigator.pop(context);
                      _downloadFile(path, name, config.baseUrl, manager);
                    },
                    icon: const Icon(Icons.download),
                    label: const Text('下载'),
                  ),
                  const SizedBox(height: 8),
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('取消'),
                  ),
                ],
              ),
            ),
          );
        },
      );
    } catch (e) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('打开失败：$e')),
      );
    }
  }

  /// 是否为可直接预览的图片类型（SVG 走文本渲染，不在此列）。
  bool _isViewableImage(String mime) {
    if (!mime.startsWith('image/')) return false;
    return mime != 'image/svg+xml';
  }

  /// 查看远程图片：下载字节写入临时文件，再打开全屏图片预览页（支持缩放/平移）。
  Future<void> _viewRemoteImage(
    String path,
    String name,
    String baseUrl,
    ConnectionManager manager,
  ) async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      // 确保登录 Cookie 有效，否则 /api/fs/download 会返回 401。
      if (manager.cookieHeader == null || manager.cookieHeader!.isEmpty) {
        final ok = await manager.ensureAuthenticated();
        if (!ok) {
          if (!mounted) return;
          messenger.showSnackBar(
            const SnackBar(content: Text('登录已失效，请重新连接后再查看图片')),
          );
          return;
        }
      }

      final resp = await manager.http.get(
        '$baseUrl/api/fs/download',
        queryParameters: {'path': path},
        options: Options(
          headers: {'Cookie': manager.cookieHeader ?? ''},
          responseType: ResponseType.bytes,
          validateStatus: (s) => s != null && s >= 200 && s < 300,
        ),
      );
      if (resp.statusCode != 200 || resp.data is! List<int>) {
        if (!mounted) return;
        messenger.showSnackBar(
          const SnackBar(content: Text('图片下载失败，无法预览')),
        );
        return;
      }
      final bytes = resp.data as List<int>;

      // 写入系统临时目录，带时间戳避免同名覆盖
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final safeName = name.replaceAll(RegExp(r'[^\w.\-]'), '_');
      final tempPath = '${Directory.systemTemp.path}${Platform.pathSeparator}${stamp}_$safeName';
      final file = File(tempPath);
      await file.writeAsBytes(bytes);

      if (!mounted) return;
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (BuildContext ctx) => Scaffold(
            backgroundColor: Colors.black,
            appBar: AppBar(
              backgroundColor: Colors.black54,
              foregroundColor: Colors.white,
              leading: IconButton(
                icon: const Icon(Icons.close),
                onPressed: () => Navigator.pop(ctx),
              ),
              title: Text(name),
            ),
            body: Center(
              child: InteractiveViewer(
                maxScale: 6,
                child: Image.file(
                  file,
                  fit: BoxFit.contain,
                  errorBuilder: (context, error, stackTrace) =>
                      const Text('图片加载失败', style: TextStyle(color: Colors.white)),
                ),
              ),
            ),
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      messenger.showSnackBar(SnackBar(content: Text('图片预览失败：$e')));
    }
  }

  /// 格式文件大小
  String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }

  /// 显示文本预览：Markdown 文件按 Markdown 渲染，可全屏查看；其余按纯文本显示。
  Future<void> _showFileContentDialog(String name, String text, bool truncated, String mime) async {
    final isMarkdown = mime.contains('markdown') || name.toLowerCase().endsWith('.md');
    if (isMarkdown) {
      await _showMarkdownPreview(name, text, truncated);
      return;
    }
    // HTML 没有内置渲染器（不引入 webview 依赖），以源码形式展示并加标签说明
    final isHtml = mime == 'text/html' || name.toLowerCase().endsWith('.html') || name.toLowerCase().endsWith('.htm');
    final scheme = Theme.of(context).colorScheme;
    await showDialog<void>(
      context: context,
      builder: (BuildContext context) {
        return AlertDialog(
          title: Row(
            children: [
              Icon(_mediaFileIcon(mime), size: 20, color: scheme.primary),
              const SizedBox(width: 8),
              Expanded(child: Text(name, overflow: TextOverflow.ellipsis)),
              if (isHtml) ...[
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: scheme.secondaryContainer,
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Text(
                    'HTML 源码',
                    style: TextStyle(
                      fontSize: 10,
                      color: scheme.onSecondaryContainer,
                    ),
                  ),
                ),
              ],
            ],
          ),
          content: SingleChildScrollView(
            child: SelectableText(
              truncated ? '$text\n… [截断]' : text,
              style: TextStyle(
                fontSize: 13,
                fontFamily: 'monospace',
                color: scheme.onSurface,
              ),
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context), child: const Text('关闭')),
          ],
        );
      },
    );
  }

  /// Markdown 全屏预览页：使用 MarkdownBody 渲染 + 顶部工具栏（复制、退出）。
  Future<void> _showMarkdownPreview(String name, String text, bool truncated) async {
    final scheme = Theme.of(context).colorScheme;
    final displayText = truncated ? '$text\n\n… [内容已截断]' : text;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext routeContext) {
          return Scaffold(
            appBar: AppBar(
              leading: IconButton(
                icon: const Icon(Icons.close),
                onPressed: () => Navigator.pop(routeContext),
              ),
              title: Text(name, style: const TextStyle(fontWeight: FontWeight.w500)),
              centerTitle: false,
              actions: [
                IconButton(
                  icon: const Icon(Icons.copy),
                  onPressed: () {
                    Clipboard.setData(ClipboardData(text: displayText));
                    ScaffoldMessenger.of(routeContext).showSnackBar(
                      const SnackBar(content: Text('Markdown 内容已复制')),
                    );
                  },
                ),
              ],
            ),
            body: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: MarkdownBody(
                data: displayText,
                styleSheet: MarkdownStyleSheet(
                  p: TextStyle(fontSize: 15, height: 1.6, color: scheme.onSurface),
                  h1: TextStyle(
                    fontSize: 24,
                    fontWeight: FontWeight.bold,
                    color: scheme.onSurface,
                  ),
                  h2: TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.bold,
                    color: scheme.onSurface,
                  ),
                  h3: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.bold,
                    color: scheme.onSurface,
                  ),
                  code: TextStyle(
                    fontSize: 13,
                    fontFamily: 'monospace',
                    backgroundColor: scheme.surfaceContainerHighest.withAlpha(80),
                  ),
                  strong: TextStyle(fontWeight: FontWeight.bold),
                  em: TextStyle(fontStyle: FontStyle.italic),
                  a: TextStyle(color: scheme.primary, fontWeight: FontWeight.w600),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  /// 下载文件：通过 Dio 携带 Cookie 下载到本地目录，完成后提供「打开/复制路径」快捷入口。
  Future<void> _downloadFile(String path, String name, String baseUrl, ConnectionManager manager) async {
    // 模拟器内 127.0.0.1 指向模拟器自身，下载请求打不到宿主机。
    if (manager.isLoopbackHost) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          duration: Duration(seconds: 8),
          content: Text(
              '当前主机为 127.0.0.1，模拟器内无法访问宿主机。'
              '请在设置中将主机改为 10.0.2.2（模拟器访问宿主机）'
              '或宿主机局域网 IP（如 192.168.x.x），改好后重新连接。'),
        ),
      );
      return;
    }

    // 确保登录 Cookie 有效，否则 /api/fs/download 会返回 401。
    if (manager.cookieHeader == null || manager.cookieHeader!.isEmpty) {
      final ok = await manager.ensureAuthenticated();
      if (!ok) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('登录已失效，请重新连接后再下载')),
        );
        return;
      }
    }

    try {
      final resp = await manager.http.get(
        '$baseUrl/api/fs/download',
        queryParameters: {'path': path},
        options: Options(
          headers: {'Cookie': manager.cookieHeader ?? ''},
          responseType: ResponseType.bytes,
          validateStatus: (s) => s != null && s >= 200 && s < 300,
        ),
      );
      if (resp.statusCode == 401 || resp.statusCode == 403) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('登录已失效，请重新连接后再下载')),
        );
        return;
      }
      if (resp.statusCode != 200 || resp.data is! List<int>) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('下载失败：服务器未返回文件数据')),
        );
        return;
      }
      final bytes = resp.data as List<int>;
      // 保存到临时目录（确保有读权限），面板里再做平台打开
      final savePath = '${Directory.systemTemp.path}/$name';
      final file = File(savePath);
      await file.writeAsBytes(bytes);

      if (!mounted) return;
      await _showDownloadedFileSheet(savePath, name);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('下载失败：$e')),
      );
    }
  }

  /// 下载完成面板：提供「打开」「复制路径」「关闭」快捷操作。
  Future<void> _showDownloadedFileSheet(String path, String name) async {
    final scheme = Theme.of(context).colorScheme;
    final ctx = context;
    await showModalBottomSheet(
      context: ctx,
      showDragHandle: true,
      builder: (BuildContext sheetContext) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Icon(Icons.check_circle, size: 24, color: Colors.green.shade300),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '下载完成',
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w600,
                              color: scheme.onSurface,
                            ),
                          ),
                          Text(
                            name,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  path,
                  style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 16),
                FilledButton.icon(
                  onPressed: () async {
                    // 无论 mounted 如何，均尝试打开，防止静默失败
                    try {
                      if (!mounted) {};
                      Navigator.pop(sheetContext);
                    } catch (_) {}
                    await _openDownloadedFileWithSnack(path);
                  },
                  icon: const Icon(Icons.open_in_new),
                  label: const Text('打开文件'),
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  onPressed: () async {
                    try { if (!mounted) {} } catch (_) {}
                    Navigator.pop(sheetContext);
                    try { if (!mounted) {} } catch (_) {}
                    // 始终尝试复制路径，即使mounted为false也显示提示
                    try {
                      await Clipboard.setData(ClipboardData(text: path));
                      // 即使mounted为false也尝试显示 SnackBar（部分 Flutter 版本此处会因挂断而无效，但我们尽力而为）
                      if (mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('文件路径已复制')),
                        );
                      }
                    } catch (_) {}
                  },
                  icon: const Icon(Icons.copy),
                  label: const Text('复制路径'),
                ),
                const SizedBox(height: 8),
                TextButton(
                  onPressed: () => Navigator.pop(sheetContext),
                  child: const Text('关闭'),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  /// 通过 SnackBar 始终告知打开结果，不依赖 mounted 检查
  Future<void> _openDownloadedFileWithSnack(String filePath) async {
    try {
      final result = await OpenFilex.open(filePath);
      if (result.type == ResultType.done) {
        // 成功打开，此处可选：可在 SnackBar 中告知
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('已用系统应用打开')),
        );
      } else {
        // 未找到匹配应用
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('没有可以打开该文件的应用，已复制路径到剪贴板')),
        );
        // 始终尝试复制路径
        try {
          await Clipboard.setData(ClipboardData(text: filePath));
        } catch (_) {}
      }
    } catch (e) {
      // 任何异常一律通过 SnackBar 显示，防止静默失败
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('打开失败：$e')),
      );
    }
  }

  /// 用系统应用打开已下载的文件；无匹配应用时给出提示并复制路径。
  Future<void> _openDownloadedFile(String filePath) async {
    try {
      final result = await OpenFilex.open(filePath);
      if (result.type != ResultType.done) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('没有可以打开该文件的应用，已复制路径到剪贴板')),
        );
        await Clipboard.setData(ClipboardData(text: filePath));
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('打开失败：$e')),
      );
    }
  }

  /// 工具调用卡片：标题（图标+名称+状态+耗时）+ 一行意图 + 一行结果摘要，
  /// 参数与完整输出默认折叠，点击卡片展开。长处理过程只占两三行，不再是杂乱文本。
  Widget _buildToolCallBlock(ChatMessage message, ToolCall tc, int index) {
    final expanded = _toolArgsExpanded.contains(tc.toolId);
    final statusColor = switch (tc.status) {
      'complete' => Colors.green,
      'error' => Colors.red,
      'running' => Colors.orange,
      _ => Colors.grey,
    };
    final intent = _toolIntent(tc);
    final outcome = _toolOutcome(tc);
    final scheme = Theme.of(context).colorScheme;

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.symmetric(vertical: 3),
      decoration: BoxDecoration(
        color: statusColor.withAlpha(18),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: statusColor.withAlpha(70)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () {
              setState(() {
                if (expanded) {
                  _toolArgsExpanded.remove(tc.toolId);
                } else {
                  _toolArgsExpanded.add(tc.toolId);
                }
              });
            },
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(_toolIcon(tc.name), size: 15, color: statusColor),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          tc.name,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: scheme.onSurface,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        _statusLabel(tc.status),
                        style: TextStyle(
                          fontSize: 10,
                          color: statusColor,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      if (tc.durationS != null) ...[
                        const SizedBox(width: 6),
                        Text(
                          '${tc.durationS!.toStringAsFixed(1)}s',
                          style: TextStyle(
                            fontSize: 10,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                      const Spacer(),
                      Icon(
                        expanded ? Icons.expand_less : Icons.expand_more,
                        size: 15,
                        color: scheme.onSurfaceVariant,
                      ),
                    ],
                  ),
                  if (intent.isNotEmpty) ...[
                    const SizedBox(height: 3),
                    Text(
                      intent,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        height: 1.35,
                        color: scheme.onSurface,
                      ),
                    ),
                  ],
                  if (outcome != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      outcome,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        height: 1.35,
                        color: tc.status == 'error'
                            ? scheme.error
                            : scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          if (expanded) ...[
            if (tc.argsDisplay.trim().isNotEmpty)
              _buildToolDetail('参数', tc.argsDisplay),
            // 完整输出：剥离 MEDIA: 行，避免路径以裸文本重复出现（多余链接），
            // 改为渲染可点击的文件卡片。
            if (tc.resultDisplay.trim().isNotEmpty)
              ..._buildResultDetailWithMedia(tc.resultDisplay),
          ],
          if (tc.imagePath != null && tc.imagePath!.isNotEmpty)
            Padding(
              padding: const EdgeInsets.all(8),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Image.file(
                  File(tc.imagePath!),
                  width: 200,
                  height: 120,
                  fit: BoxFit.cover,
                  errorBuilder: (context, error, stackTrace) =>
                      Text('图片加载失败: ${tc.imagePath}'),
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 工具展开时「完整输出」区块：若结果含 MEDIA: 标签，先剥离标签行，
  /// 再渲染可点击的文件卡片，避免路径以裸文本重复出现（多余链接）。
  List<Widget> _buildResultDetailWithMedia(String content) {
    final tags = MediaTagHandler.extractTags(content);
    if (tags.isEmpty) {
      return [_buildToolDetail('完整输出', content)];
    }
    final meta = MediaTagHandler.extractCaptionAndSize(content);
    return [
      _buildToolDetail('完整输出', _stripMediaTags(content)),
      for (final tag in tags) _buildMediaFileCard(tag, meta: meta),
    ];
  }

  /// 展开后的参数/输出详情：等宽字体、可选中复制，限高内部滚动避免撑爆时间线。
  Widget _buildToolDetail(String label, String content) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(8, 0, 8, 8),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: 10,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 4),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 260),
            child: SingleChildScrollView(
              child: SelectableText(
                content,
                style: TextStyle(
                  fontSize: 11.5,
                  height: 1.4,
                  fontFamily: 'monospace',
                  color: Theme.of(context).colorScheme.onSurface,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 工具意图：优先服务端 context/summary（人话描述），否则按工具类型从参数提取。
  String _toolIntent(ToolCall tc) {
    final s = tc.summary?.trim();
    if (s != null && s.isNotEmpty) return s;
    final args = tc.args;
    if (args is Map) {
      for (final key in const [
        'command',
        'path',
        'pattern',
        'url',
        'file_path',
        'query',
        'prompt',
      ]) {
        final v = args[key];
        if (v is String && v.isNotEmpty) return v.split('\n').first;
      }
    }
    final text = tc.argsDisplay.trim();
    if (text.isEmpty) return '';
    final first = text.split('\n').first;
    return first.length > 120 ? '${first.substring(0, 120)}…' : first;
  }

  /// 结果摘要：成功取结果首行，失败取错误首行；无输出且成功则不显示结果行。
  String? _toolOutcome(ToolCall tc) {
    if (tc.status != 'complete' && tc.status != 'error') return null;
    final text = tc.resultDisplay.trim();
    if (text.isEmpty) {
      return tc.status == 'error' ? '失败：无错误详情' : null;
    }
    final lines = text.split('\n').where((l) => l.trim().isNotEmpty).toList();
    if (lines.isEmpty) return null;
    var first = lines.first.trim();
    if (first.length > 140) first = '${first.substring(0, 140)}…';
    final more = lines.length > 1 ? '（共 ${lines.length} 行）' : '';
    return '${tc.status == 'error' ? '失败：' : '结果：'}$first$more';
  }

  IconData _toolIcon(String name) {
    final n = name.toLowerCase();
    if (n.contains('file') || n.contains('read') || n.contains('write')) {
      return Icons.description;
    }
    if (n.contains('shell') || n.contains('terminal') || n.contains('cmd')) {
      return Icons.terminal;
    }
    if (n.contains('browser') || n.contains('web')) {
      return Icons.web;
    }
    if (n.contains('image') || n.contains('photo')) {
      return Icons.image;
    }
    if (n.contains('search') || n.contains('grep')) {
      return Icons.search;
    }
    return Icons.build;
  }

  String _statusLabel(String status) {
    switch (status) {
      case 'generating':
        return '生成中';
      case 'running':
        return '运行中';
      case 'complete':
        return '已完成';
      case 'error':
        return '出错';
      default:
        return status;
    }
  }

  /// 是否已从 gateway 成功获取过模型列表（首次打开模型面板时拉取）。
  bool _modelsFetched = false;

  /// 当前可用模型列表（来自 config.yaml providers.magpie.models）。
  /// 本后端版本无 session.mutate，切换模型通过 Hermes 斜杠命令 `/model <name>` 实现。
  List<String> _availableModels = <String>[
    'group/probe2',
    'magpie/magpie-free-token/probe2-auto',
    'magpie/deepseek/deepseek-flash',
    'opencode-zen/big-pickle',
    'opencode-zen/gpt-5.2',
    'opencode-zen/gemini-3.8-flash',
    'opencode-zen/claude-sonnet-4.5',
    'opencode-zen/claude-opus-4.6',
    'opencode-zen/gemini-3.1-pro',
    'opencode-zen/qwen-3.5-coder',
    'opencode-zen/minimax-m2.5',
    'opencode-zen/kimi-k2.6',
    'opencode-zen/glm-5',
    'opencode-zen/grok-code',
  ];

  Widget _buildInput() {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 状态栏：第一行模型 + 时延；第二行四项数据（上下文大小、水位、缓存命中率、token/sec）。
            // 状态栏第一行：模型 chip 与实时时延胶囊平铺整行（时延宽度 = 第二行 token/sec 胶囊宽度）。
            LayoutBuilder(
              builder: (context, constraints) {
                // 第二行四胶囊等分：可用宽度 = 行宽 - 3 个 4px 间距；每个胶囊宽度 = 该值 / 4。
                final pillWidth = (constraints.maxWidth - 12) / 4;
                return Row(
                  children: [
                    Expanded(child: _buildModelChip()),
                    const SizedBox(width: 4),
                    SizedBox(width: pillWidth, child: _buildLatencyPill()),
                  ],
                );
              },
            ),
            const SizedBox(height: 4),
            // 第二行：四个信息（上下文大小 / 水位 / 缓存命中率 / token/sec），
            // 各自 Expanded 等分整行宽度，胶囊内容居中，4px 小间隔。
            Row(
              children: [
                Expanded(child: _buildContextSizePill()),
                const SizedBox(width: 4),
                Expanded(child: _buildContextPill()),
                const SizedBox(width: 4),
                Expanded(child: _buildHitPill()),
                const SizedBox(width: 4),
                Expanded(child: _buildTpsPill()),
              ],
            ),
            const SizedBox(height: 6),
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Expanded(
                  child: TextField(
                    controller: _inputController,
                    focusNode: _inputFocus,
                    enabled: !_sending,
                    maxLines: 5,
                    minLines: 1,
                    decoration: InputDecoration(
                      hintText: '输入消息…（↑/↓ 翻历史）',
                      border: OutlineInputBorder(),
                      isDense: true,
                      // 文本非空时显示一键清除按钮，点击即空
                      suffixIcon: _inputController.text.isNotEmpty
                          ? IconButton(
                              icon: const Icon(Icons.clear, size: 20),
                              tooltip: '清空',
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(),
                              onPressed: () {
                                _inputController.clear();
                                _inputFocus.requestFocus();
                                unawaited(_saveDraft(''));
                                if (_historyPos >= 0) _historyPos = -1;
                                setState(() => _showFullScreenButton = false);
                              },
                            )
                          : null,
                    ),
                    textInputAction: TextInputAction.send,
                    onSubmitted: (_) => _send(),
                    // 用户手动编辑时退出历史浏览态，并始终保存当前文本为草稿。
                    onChanged: (_) {
                      if (_historyPos >= 0) {
                        _historyPos = -1;
                      }
                      unawaited(_saveDraft(_inputController.text));
                      setState(() {
                        _showFullScreenButton =
                            _estimateLineCount(_inputController.text) >= 3;
                      });
                    },
                  ),
                ),
                Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (_showFullScreenButton)
                      IconButton(
                        icon: const Icon(Icons.fullscreen),
                        tooltip: '全屏输入',
                        onPressed: () => setState(
                          () => _fullScreenInput = !_fullScreenInput,
                        ),
                      ),
                    IconButton(
                      icon: const Icon(Icons.send),
                      tooltip: '发送',
                      onPressed: _sending ? null : _send,
                    ),
                  ],
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// 模型 chip：与实时时延胶囊平铺整行，背景胶囊占满自身槽位，文字过长省略。
  Widget _buildModelChip() {
    return SizedBox(
      width: double.infinity,
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: _showModelPicker,
        child: Container(
          height: 28,
          width: double.infinity,
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(
              color: Theme.of(context).colorScheme.outlineVariant,
            ),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 10),
          child: Row(
            children: [
              const Icon(Icons.memory, size: 15),
              const SizedBox(width: 8),
              Expanded(
                child: Tooltip(
                  message: '当前模型：$_currentModel（点击切换）',
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final painter = TextPainter(
                        text: TextSpan(
                          text: _currentModel,
                          style: const TextStyle(fontSize: 11.5),
                        ),
                        maxLines: 1,
                        textDirection: TextDirection.ltr,
                      )..layout();
                      // 仅当模型名超出胶囊可显示宽度时才跑马灯滚动。
                      if (painter.width <= constraints.maxWidth) {
                        return Text(
                          _currentModel,
                          style: const TextStyle(fontSize: 11.5),
                          overflow: TextOverflow.ellipsis,
                          maxLines: 1,
                        );
                      }
                      return ClipRect(
                        child: AnimatedBuilder(
                          animation: _marqueeController,
                          builder: (context, child) => Transform.translate(
                            offset: Offset(
                              -(painter.width + 24) * _marqueeController.value,
                              0,
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  _currentModel,
                                  style: const TextStyle(fontSize: 11.5),
                                ),
                                const SizedBox(width: 24),
                                Text(
                                  _currentModel,
                                  style: const TextStyle(fontSize: 11.5),
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 实时时延胶囊：格式与第二行数据胶囊一致（_StatPill），宽度与 token/sec 相同，内容上下左右居中。
  Widget _buildLatencyPill() {
    final manager = ref.watch(connectionProvider);
    final latencyMs = ref.watch(connectionLatencyProvider);
    final connected = manager.isConnected;
    final color = connected
        ? Colors.green
        : manager.isReconnecting
        ? Colors.orange
        : Colors.red;
    final text = connected
        ? (latencyMs != null ? '${latencyMs}ms' : '…')
        : manager.isReconnecting
        ? '重连中'
        : '离线';
    return _StatPill(
      color: color,
      icon: Icons.circle,
      iconSize: 8,
      text: text,
      tooltip: '实时时延',
    );
  }

  /// 缓存命中率胶囊（session.usage 实时 / REST 行累计兜底）。
  Widget _buildHitPill() {
    final hit = _cacheHitPct;
    final color = hit == null
        ? Colors.grey
        : hit >= 50
        ? Colors.green
        : hit >= 20
        ? Colors.orange
        : Colors.red;
    return SizedBox(
      width: double.infinity,
      child: _StatPill(
        color: color,
        icon: Icons.bolt,
        iconSize: 10,
        text: hit == null ? '--' : '${hit.round()}%',
        tooltip: '缓存命中率（最近一次调用）',
      ),
    );
  }

  /// 每秒输出 token 数胶囊。
  Widget _buildTpsPill() {
    final tps = _tokensPerSec;
    return SizedBox(
      width: double.infinity,
      child: _StatPill(
        color: tps == null
            ? Colors.grey
            : Theme.of(context).colorScheme.primary,
        icon: Icons.speed,
        iconSize: 10,
        text: tps == null
            ? '--'
            : '${tps < 10 ? tps.toStringAsFixed(1) : tps.round()} t/s',
        tooltip: '生成速度（token/秒）',
      ),
    );
  }

  Widget _buildContextSizePill() {
    final total = _contextLength;
    return SizedBox(
      width: double.infinity,
      child: _StatPill(
        color: Theme.of(context).colorScheme.primary,
        icon: Icons.memory,
        iconSize: 10,
        text: total == null || total <= 0 ? '--' : _fmtK(total),
        tooltip: '上下文大小',
      ),
    );
  }

  /// 上下文水位胶囊：已用/总量，颜色随水位升高。
  Widget _buildContextPill() {
    final used = _contextTokens;
    final total = _contextLength;
    double? pct;
    if (used != null && total != null && total > 0) pct = used / total * 100;
    final color = pct == null
        ? Colors.grey
        : pct >= 80
        ? Colors.red
        : pct >= 50
        ? Colors.orange
        : Theme.of(context).colorScheme.primary;
    final tooltip = (used != null && total != null)
        ? '上下文水位 ${_fmtK(used)} / ${_fmtK(total)} tokens'
        : '上下文水位';
    return SizedBox(
      width: double.infinity,
      child: _StatPill(
        color: color,
        icon: Icons.water_drop,
        iconSize: 10,
        text: pct == null ? '--' : '${pct.round()}%',
        tooltip: tooltip,
      ),
    );
  }

  /// 上下文大小格式化：按 1024 进制规整为 1M / 512K / 200K 这样的短标签。
  static String _fmtK(int tokens) {
    if (tokens >= 1048576) return '${(tokens / 1048576).round()}M';
    if (tokens >= 1024) return '${(tokens / 1024).round()}K';
    return '$tokens';
  }

  Future<void> _showModelPicker() async {
    // 首次打开时从 gateway 实时获取模型列表（经 Dashboard 认证，复用现有 _cookieHeader）。
    if (!_modelsFetched) {
      final manager = ref.read(connectionProvider);
      final models = await manager.fetchModelOptions();
      if (!mounted) return;
      if (models.isNotEmpty) {
        setState(() {
          _availableModels = models;
          _modelsFetched = true;
        });
      }
    }
    if (!mounted) return;
    final selected = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      builder: (context) => _ModelPickerSheet(
        currentModel: _currentModel,
        availableModels: _availableModels,
      ),
    );
    if (selected == null || !mounted) return;
    if (selected == _currentModel) return;
    await _switchModel(selected);
  }

  /// 通过 Hermes 斜杠命令切换模型（本后端版本无 session.mutate 能力）。
  Future<void> _switchModel(String model) async {
    final manager = ref.read(connectionProvider);
    if (!manager.isConnected) {
      _showToast('尚未连接，无法切换模型');
      return;
    }
    try {
      await _submitWithRecovery('/model $model');
      if (!mounted) return;
      setState(() {
        _currentModel = model;
      });
      _showToast('已切换到 $model');
    } catch (e) {
      _showToast('切换模型失败: $e');
    }
  }

  void _showToast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  void _listenEvents() {
    _eventSubscription = ref
        .read(connectionProvider)
        .rpc
        .events
        .listen(_onEvent, onError: (Object e) => _setError('事件流错误: $e'));
  }

  /// 工具条目在时间线中的下标（按 toolId 查找，未找到返回 -1）。
  int _toolMessageIndex(String toolId) {
    for (var i = 0; i < _messages.length; i++) {
      final m = _messages[i];
      if (m.role == 'tool' && m.toolCalls.any((t) => t.toolId == toolId)) {
        return i;
      }
    }
    return -1;
  }

  /// 结束当前流式 assistant 段：有内容则标记结束，空白占位则移除。
  /// 工具调用开始时调用，让后续文本另起新段，保证最终回答排在处理过程之后。
  void _closeStreamingSegment() {
    final index = _streamingIndex;
    if (index == null || index >= _messages.length) {
      _streamingIndex = null;
      return;
    }
    final m = _messages[index];
    final empty =
        m.text.isEmpty && (m.reasoning?.isEmpty ?? true) && m.toolCalls.isEmpty;
    if (empty) {
      _messages.removeAt(index);
    } else {
      _messages[index] = m.copyWith(isStreaming: false);
    }
    _streamingIndex = null;
  }

  void _onEvent(Map<String, dynamic> frame) {
    final method = frame['method']?.toString() ?? '';
    if (method == '_rpc_error') {
      _setError(frame['error']?.toString() ?? 'WebSocket 错误');
      return;
    }
    if (method == '_disconnected') {
      _setError('连接已断开，正在重连…');
      return;
    }

    // 事件格式: {"method":"event","params":{"type":"message.delta|message.complete|...","session_id":...,"payload":{...}}}
    final params = _asMap(frame['params']);
    final eventType = params['type']?.toString();

    // 检查是否是本会话的事件
    // 服务器事件可能使用短 ID (resume 返回的) 或长 ID (session_key)
    final eventSessionId = params['session_id']?.toString();
    if (eventSessionId != null &&
        eventSessionId != widget.sessionId &&
        eventSessionId != _submitSessionId) {
      return; // 不是本会话的事件，忽略
    }

    if (eventType == null || !_streamMethods.contains(eventType)) {
      return;
    }

    final payload = _asMap(params['payload']);

    if (eventType == 'session.usage') {
      _applyUsage(payload);
      return;
    }

    if (eventType == 'message.start') {
      // 新一轮流式开始：创建 assistant 占位消息（若当前已有流式占位则复用）
      if (!mounted) return;
      setState(() {
        if (_streamingIndex != null &&
            _streamingIndex! < _messages.length &&
            _messages[_streamingIndex!].role == 'assistant' &&
            _messages[_streamingIndex!].isStreaming &&
            _messages[_streamingIndex!].text.isEmpty) {
          // 复用已有空占位
        } else {
          _messages.add(
            const ChatMessage(role: 'assistant', text: '', isStreaming: true),
          );
          _streamingIndex = _messages.length - 1;
        }
      });
      unawaited(_writeMsgCache());
      _scrollToBottom();
      // 服务器不广播 user.message 事件：从会话历史补齐本端缺失的 user prompt，
      // 这样其它客户端（如 Desktop）发出的 prompt 在本端也能看到。
      unawaited(_syncUserPromptsFromHistory());
      return;
    }

    if (eventType == 'message.delta') {
      // 流式增量文本
      final delta = _extractDelta(payload);
      if (delta == null || delta.isEmpty) return;

      if (!mounted) return;
      setState(() {
        final index = _streamingIndex;
        if (index != null && index < _messages.length) {
          final current = _messages[index];
          final rendered = payload['rendered'];
          _messages[index] = current.copyWith(
            text: current.text + delta,
            rendered: rendered is String ? rendered : current.rendered,
            isStreaming: true,
          );
        } else {
          _messages.add(ChatMessage(role: 'assistant', text: delta));
          _streamingIndex = _messages.length - 1;
        }
      });
      unawaited(_writeMsgCache());
      _scrollToBottom();
    } else if (eventType == 'reasoning.delta' ||
        eventType == 'thinking.delta') {
      // 推理/思考增量：追加到当前流式消息的 reasoning
      final delta = _extractDelta(payload);
      if (delta == null || delta.isEmpty) return;

      if (!mounted) return;
      setState(() {
        final index = _streamingIndex;
        if (index != null && index < _messages.length) {
          final current = _messages[index];
          _messages[index] = current.copyWith(
            reasoning: (current.reasoning ?? '') + delta,
            isStreaming: true,
          );
        } else {
          _messages.add(
            ChatMessage(
              role: 'assistant',
              text: '',
              reasoning: delta,
              isStreaming: true,
            ),
          );
          _streamingIndex = _messages.length - 1;
        }
      });
      unawaited(_writeMsgCache());
      _scrollToBottom();
    } else if (eventType == 'reasoning.available') {
      // 非流式提供商的完成推理块
      final text = _extractDelta(payload);
      if (text == null) return;

      if (!mounted) return;
      setState(() {
        final index = _streamingIndex;
        if (index != null && index < _messages.length) {
          final current = _messages[index];
          _messages[index] = current.copyWith(
            reasoning: text,
            isStreaming: false,
          );
        } else {
          _messages.add(
            ChatMessage(role: 'assistant', text: '', reasoning: text),
          );
          _streamingIndex = _messages.length - 1;
        }
      });
      unawaited(_writeMsgCache());
      _scrollToBottom();
    } else if (eventType == 'tool.start') {
      // 工具调用开始：追加独立时间线条目，并结束当前文本段。
      final toolId = payload['tool_id']?.toString();
      final name = payload['name']?.toString() ?? '';
      if (toolId == null || toolId.isEmpty) return;

      if (!mounted) return;
      setState(() {
        final toolCall = ToolCall(
          toolId: toolId,
          name: name,
          args: payload['args'],
          argsText: payload['args_text']?.toString(),
          summary: (payload['context'] ?? payload['summary'])?.toString(),
          status: 'running',
        );
        final existing = _toolMessageIndex(toolId);
        if (existing >= 0) {
          _messages[existing] = _messages[existing].copyWith(
            toolCalls: [toolCall],
          );
        } else {
          _closeStreamingSegment();
          _messages.add(ChatMessage(role: 'tool', toolCalls: [toolCall]));
        }
      });
      unawaited(_writeMsgCache());
      _scrollToBottom();
    } else if (eventType == 'tool.progress') {
      // 工具进度：按 toolId 在时间线上定位并更新
      final toolId = payload['tool_id']?.toString();
      if (toolId == null || toolId.isEmpty) return;

      if (!mounted) return;
      setState(() {
        final index = _toolMessageIndex(toolId);
        if (index < 0) return;
        final tc = _messages[index].toolCalls.first;
        _messages[index] = _messages[index].copyWith(
          toolCalls: [
            tc.copyWith(status: 'running', args: payload['args'] ?? tc.args),
          ],
        );
      });
      unawaited(_writeMsgCache());
    } else if (eventType == 'tool.complete') {
      // 工具调用完成：更新结果、摘要与耗时
      final toolId = payload['tool_id']?.toString();
      if (toolId == null || toolId.isEmpty) return;

      if (!mounted) return;
      setState(() {
        final index = _toolMessageIndex(toolId);
        if (index < 0) return;
        final tc = _messages[index].toolCalls.first;
        _messages[index] = _messages[index].copyWith(
          toolCalls: [
            tc.copyWith(
              status: (payload['status']?.toString() ?? 'complete'),
              result: payload['result'],
              summary:
                  (payload['context'] ?? payload['summary'])?.toString() ??
                  tc.summary,
              resultText: (payload['result_text'] ?? payload['content'])
                  ?.toString(),
              durationS: _toDouble(payload['duration_s']),
              imagePath: payload['image_path']?.toString(),
            ),
          ],
        );
      });
      unawaited(_writeMsgCache());
    } else if (eventType == 'message.interim') {
      // 独立的 interim 消息块（role='assistant'，标记为 interim）
      final text = _stringFrom(payload['text']);
      if (text == null || text.isEmpty) return;

      if (!mounted) return;
      setState(() {
        _messages.add(
          ChatMessage(role: 'assistant', text: text, isStreaming: false),
        );
        _streamingIndex = null;
      });
      unawaited(_writeMsgCache());
      _scrollToBottom();
    } else if (eventType == 'message.complete') {
      // 消息完成：最终化当前流式消息
      final completeText = _extractText(payload);
      final reasoning = payload['reasoning']?.toString();
      final status = payload['status']?.toString();

      if (!mounted) return;
      setState(() {
        final index = _streamingIndex;
        if (index != null && index < _messages.length) {
          final current = _messages[index];
          _messages[index] = current.copyWith(
            text: completeText ?? current.text,
            reasoning: reasoning ?? current.reasoning,
            isStreaming: false,
            status: status,
          );
        } else {
          _messages.add(
            ChatMessage(
              role: 'assistant',
              text: completeText ?? '',
              reasoning: reasoning,
              isStreaming: false,
              status: status,
            ),
          );
        }
        _streamingIndex = null;
              });
              unawaited(_writeMsgCache());
              _scrollToBottom();
              // turn 结束：再从历史同步一次，确保本轮缺失的 user prompt 被补齐
              // （message.start 时历史可能还没落盘）。
              unawaited(_syncUserPromptsFromHistory());
            }
          }

  /// session.usage 事件：tokens_per_s / context_tokens / context_length / cache_hit_pct 等。
  /// 字段可能平铺在 payload，也可能嵌在 payload.usage（状态栏视图）里。
  void _applyUsage(Map<String, dynamic> payload) {
    final u = _asMap(payload['usage']);
    dynamic pick(String key) => payload[key] ?? u[key];

    // 上下文相关：优先使用 context_max / context_used，回退到旧字段
    final contextMax = _toInt(pick('context_max'));
    final contextUsed = _toInt(pick('context_used'));
    final contextLength = contextMax ?? _toInt(pick('context_length'));
    final contextTokens = contextUsed ?? _toInt(pick('context_tokens'));

    // TPS：优先 avg_tps，回退 tokens_per_s
    final tokensPerSec =
        _toDouble(pick('avg_tps')) ?? _toDouble(pick('tokens_per_s'));

    // 缓存命中率：优先 cache_hit_pct，否则沿用原有 cache_read/prompt 计算
    final cacheHitPct =
        _toDouble(pick('cache_hit_pct')) ??
        (_toInt(pick('cache_read_tokens')) != null &&
                _toInt(pick('last_prompt_tokens')) != null &&
                _toInt(pick('last_prompt_tokens'))! > 0
            ? (_toInt(pick('cache_read_tokens'))! /
                      _toInt(pick('last_prompt_tokens'))!) *
                  100
            : null);

    if (!mounted) return;
    setState(() {
      if (tokensPerSec != null && tokensPerSec > 0) {
        _tokensPerSec = tokensPerSec;
      }
      if (contextTokens != null) _contextTokens = contextTokens;
      if (contextLength != null && contextLength > 0) {
        _contextLength = contextLength;
      }
      if (cacheHitPct != null) _cacheHitPct = cacheHitPct;
    });
    // 保存统计值，下次进入会话先显示历史数据。
    unawaited(_writeUsageCache());
  }

  /// 进入会话时的初始统计：REST 行的累计 cache_read/input tokens 得出命中率。
  /// context/tps 无累计口径，等第一次 session.usage 事件到达后填充。
  Future<void> _loadUsageMeta() async {
    try {
      final rows = await ref.read(connectionProvider).fetchSessionMeta();
      final row = rows.where((r) => r['id'] == widget.sessionId).firstOrNull;
      if (row == null) return;
      final cacheRead = _toInt(row['cache_read_tokens']);
      final input = _toInt(row['input_tokens']);
      if (cacheRead != null && input != null && cacheRead + input > 0) {
        if (!mounted) return;
        setState(() => _cacheHitPct = (cacheRead / (cacheRead + input)) * 100);
      }
    } catch (_) {
      // 统计是附加信息，拿不到就等 session.usage 事件，不打扰主流程。
    }
  }

  static int? _toInt(dynamic value) {
    if (value is int) return value;
    if (value is double) return value.round();
    if (value is String) return int.tryParse(value);
    return null;
  }

  static double? _toDouble(dynamic value) {
    if (value is double) return value;
    if (value is int) return value.toDouble();
    if (value is String) return double.tryParse(value);
    return null;
  }

  void _scrollToBottom({bool force = false}) {
    // 用户手动向上滚动后，停止对新增事件的自动滚动（历史加载/点击按钮时强制滚动），
    // 改为累加“底部中间 N 行新内容”提示数字，便于阅读时不被打断。
    if (_userScrolledUp && !force) {
      final total = _contentLineTotal();
      final added = total - _linesAtScrollUp;
      if (added > 0 && added != _newContentLines) {
        setState(() => _newContentLines = added);
      }
      // 阅读位置锚定：reverse 列表底部内容增长（流式 delta 追加/新消息插入）
      // 会把上方可见内容整体向上推，导致视口被拖向新内容。这里记录本帧前
      // 的 maxScrollExtent，帧后按内容增量把 scroll offset 等量回滚，
      // 使可见内容保持不动，真正做到“非底部追加内容不滚动”。
      if (_scrollController.hasClients) {
        final position = _scrollController.position;
        final oldPixels = position.pixels;
        final oldMax = position.maxScrollExtent;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !_scrollController.hasClients) return;
          final newMax = _scrollController.position.maxScrollExtent;
          final delta = newMax - oldMax;
          if (delta > 0.5) {
            _scrollController.jumpTo((oldPixels + delta).clamp(0.0, newMax));
          }
        });
      }
      return;
    }
    // reverse 列表底部即 offset 0；postFrame 等 ListView 完成重建。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      if (_scrollController.position.pixels <= 0.5) return;
      _scrollController.jumpTo(0);
    });
  }

  /// 从服务端会话历史中同步本地缺失的 user 消息。
  ///
  /// 服务器的 WebSocket 事件流只广播 assistant 侧的事件
  /// （message.start / message.delta / message.complete / reasoning.* / tool.*），
  /// **不广播 user.message 事件**。因此其它客户端（如 Hermes Desktop）发出的
  /// prompt 在本端不会自动出现——本端只能看到 agent 的处理过程与输出。
  ///
  /// 但 `session.resume` 返回的完整会话历史里包含 user 消息，所以在每个新
  /// turn 开始（message.start）和 turn 结束（message.complete）时主动拉一次
  /// 历史，把本地缺失的 user prompt 补进来，实现跨客户端的 prompt 可见性。
  Future<void> _syncUserPromptsFromHistory() async {
    if (_syncingUserPrompts) return;
    _syncingUserPrompts = true;
    try {
      final manager = ref.read(connectionProvider);
      final result = await manager.resumeSession(widget.sessionId);
      final rawMessages =
          result['messages'] ?? result['history'] ?? result['result'];
      final history = _parseMessages(rawMessages);
      if (history.isEmpty) return;

      // 只关心 user 角色的消息，且过滤掉网关注入的机器通知（后台进程/异步完成等）。
      final userPrompts = history.where((m) {
        final role = m.role.toLowerCase();
        return (role == 'user' || role == 'human') &&
            m.text.isNotEmpty &&
            !_isSyntheticUserNotification(m.text);
      }).toList();
      if (userPrompts.isEmpty) return;
      if (!mounted) return;

      var inserted = 0;
      setState(() {
        for (final prompt in userPrompts) {
          // 本地已有同文案的 user 消息则跳过（自己发的 prompt 已在本地记录）。
          final exists = _messages.any((m) {
            final role = m.role.toLowerCase();
            return (role == 'user' || role == 'human') && m.text == prompt.text;
          });
          if (exists) continue;
          // 插到流式 assistant 消息之前，保持 user → assistant 的顺序。
          final insertAt = (_streamingIndex ?? _messages.length)
              .clamp(0, _messages.length);
          _messages.insert(insertAt, prompt);
          // 插入后流式索引后移一位。
          if (_streamingIndex != null) _streamingIndex = _streamingIndex! + 1;
          inserted++;
        }
      });
      if (inserted > 0) {
        unawaited(_writeMsgCache());
        _scrollToBottom();
      }
    } catch (_) {
      // 同步失败不影响主流程：assistant 的处理过程与输出照常显示。
    } finally {
      _syncingUserPrompts = false;
    }
  }

  Future<void> _resume() async {
    if (mounted) setState(() => _loading = true);
    try {
      final result = await ref
          .read(connectionProvider)
          .resumeSession(widget.sessionId);
      // resume 返回短 session_id，用于 submitPrompt
      final shortSessionId = result['session_id']?.toString();
      if (shortSessionId != null && shortSessionId.isNotEmpty) {
        _submitSessionId = shortSessionId;
      }
      // 从 resume info 中补充标题和当前模型（若路由 extra 未提供标题）。
      final info = _asMap(result['info']);
      final infoTitle = (info['title'] ?? result['title'])?.toString();
      final infoModel = (info['model'] ?? result['model'])?.toString();
      final rawMessages =
          result['messages'] ?? result['history'] ?? result['result'];
      final messages = _parseMessages(rawMessages);
      if (!mounted) return;
      setState(() {
        if (_sessionTitle.isEmpty &&
            infoTitle != null &&
            infoTitle.isNotEmpty) {
          _sessionTitle = infoTitle;
        }
        if (infoModel != null && infoModel.isNotEmpty) {
          _currentModel = infoModel;
        }
        // resume 返回的最新内容替换显示（缓存内容已先展示，此处替换为最新）。
        _messages
          ..clear()
          ..addAll(messages);
        _promptKeys.clear();
        _streamingIndex = null;
        _error = null;
        _userScrolledUp = false;
      });
      // 把最新内容写入缓存（按会话 id + 连接 id 隔离）。
      unawaited(_writeMsgCache());
      // 加载完历史消息后滚动到底部（强制，忽略用户滚动状态）
      _scrollToBottom(force: true);
      // 初始统计（命中率等）异步补齐，不阻塞首屏
      unawaited(_loadUsageMeta());
    } catch (e) {
      _setError('加载会话失败: $e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  /// 是否是“需要重新 resume 才能恢复”的 JSON-RPC 错误：
  /// 4001 session not found（长 id / 会话已失效）或 4001 permission_denied（重连后未订阅）。
  static bool _needsResumeRetry(Object error) {
    final text = error is Map
        ? '${error['code']} ${error['message']} ${error['data']}'
        : error.toString();
    if (!text.contains('4001')) return false;
    return text.contains('session not found') ||
        text.contains('not_found') ||
        text.contains('permission_denied');
  }

  /// JSON-RPC 错误对象转成可读文案（Map 直接插值会显示成 {code: ...}）。
  static String _errorText(Object error) {
    if (error is Map) {
      final message = error['message']?.toString();
      final code = error['code']?.toString();
      if (message != null && message.isNotEmpty) {
        return code == null ? message : '$message（$code）';
      }
    }
    return error.toString();
  }

  /// 只重新解析 submit 用的短 session_id，不改动消息列表、不动 loading 状态。
  Future<bool> _refreshSubmitSessionId() async {
    try {
      final result = await ref
          .read(connectionProvider)
          .resumeSession(widget.sessionId);
      final short = result['session_id']?.toString();
      if (short != null && short.isNotEmpty) {
        _submitSessionId = short;
        return true;
      }
    } catch (_) {
      // 解析失败交给调用方决定是否重试/报错。
    }
    return false;
  }

  /// 发送前等待进入会话时那次 resume 完成，最多等 [timeout]，
  /// 避免历史很长时 resume 未完成就用长 id 提交导致 4001。
  Future<void> _awaitResumeReady({
    Duration timeout = const Duration(seconds: 20),
  }) async {
    if (_submitSessionId != null) return;
    final pending = _resumeFuture;
    if (pending == null) return;
    try {
      await pending.timeout(timeout);
    } catch (_) {
      // 超时或 resume 抛错都继续走：下面还会做一次 4001 重试兜底。
    }
  }

  /// 统一提交入口：先确保短 id 就绪；拿到 4001 时重新解析短 id 并重试一次。
  Future<void> _submitWithRecovery(String text) async {
    await _awaitResumeReady();
    final manager = ref.read(connectionProvider);
    final firstId = _submitSessionId ?? widget.sessionId;
    try {
      await manager.submitPrompt(firstId, text);
      return;
    } catch (e) {
      if (!_needsResumeRetry(e)) rethrow;
      final refreshed = await _refreshSubmitSessionId();
      final retryId = _submitSessionId ?? widget.sessionId;
      if (!refreshed || retryId == firstId) rethrow;
      await manager.submitPrompt(retryId, text);
    }
  }

  /// 上一条历史：↑ / 顶部箭头。首次进入历史时把当前草稿暂存。
  void _historyUp() {
    if (_inputHistory.isEmpty) return;
    if (_historyPos < 0) {
      _draft = _inputController.text;
      _historyPos = 0;
    } else if (_historyPos < _inputHistory.length - 1) {
      _historyPos++;
    }
    final text = _inputHistory[_historyPos];
    _inputController.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
  }

  /// 下一条历史：↓ / 底部箭头。越过最新一条后恢复进入历史前的草稿。
  void _historyDown() {
    if (_historyPos < 0) return;
    if (_historyPos > 0) {
      _historyPos--;
      final text = _inputHistory[_historyPos];
      _inputController.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
    } else {
      _historyPos = -1;
      _inputController.value = TextEditingValue(
        text: _draft,
        selection: TextSelection.collapsed(offset: _draft.length),
      );
    }
  }

  Future<void> _send() async {
    final text = _inputController.text.trim();
    if (text.isEmpty) return;

    final manager = ref.read(connectionProvider);
    if (!manager.isConnected) {
      _setError('尚未连接，请先连接 Hermes Dashboard');
      return;
    }

    // 历史记录：最新在前，与最近一条相同不重复追加。
    if (_inputHistory.isEmpty || _inputHistory.first != text) {
      _inputHistory.insert(0, text);
    }
    _historyPos = -1;
    _draft = '';
    // 发送成功后清空该会话草稿。
    unawaited(_clearDraft());

    // 已发送内容：保留在输入框并处于全选状态，直接输入即可覆盖重发；
    // 按退格可清除后重新编辑，按 ↑/↓ 可翻历史。
    _inputController.value = TextEditingValue(
      text: text,
      selection: TextSelection(baseOffset: 0, extentOffset: text.length),
    );

    setState(() {
      _messages.add(ChatMessage(role: 'user', text: text));
      // 先放一个空的助手消息，后续 delta 事件会持续追加到这里。
      _messages.add(
        const ChatMessage(role: 'assistant', text: '', isStreaming: true),
      );
      _streamingIndex = _messages.length - 1;
      _sending = true;
      _error = null;
    });

    try {
      await _submitWithRecovery(text);
    } catch (e) {
      _setError(
        _needsResumeRetry(e)
            ? '发送失败：会话不存在或已失效（4001），请返回列表刷新后重试'
            : '发送失败: ${_errorText(e)}',
      );
    } finally {
      if (mounted) setState(() => _sending = false);
      // 发送后输入框置空，草稿已持久化清空。
      _inputController.clear();
      // 全屏输入模式提交后自动退出全屏，回到普通输入模式。
      if (_fullScreenInput) setState(() => _fullScreenInput = false);
    }
  }

  void _setError(String message) {
    if (mounted) setState(() => _error = message);
  }

  static String? _extractDelta(Map<String, dynamic> payload) {
    for (final key in const ['delta', 'text', 'content', 'token', 'value']) {
      final text = _stringFrom(payload[key]);
      if (text != null && text.isNotEmpty) return text;
    }
    for (final key in const ['message', 'result', 'data', 'payload']) {
      final text = _stringFrom(payload[key]);
      if (text != null && text.isNotEmpty) return text;
    }
    return null;
  }

  /// 解析 resume 的历史消息。服务端按时间顺序返回三类条目：
  /// - {role:'assistant'|'user', text, reasoning?, reasoning_content?, timestamp, row_id}
  /// - {role:'tool', name, context, tool_call_id, args, content?, timestamp}
  /// 工具条目转成独立时间线消息，最终回答自然排在处理过程之后。
  /// 判断是否为 Hermes 网关/桌面注入的机器生成通知（后台进程退出、异步委托完成、
  /// 内部通知脚注等），这些消息在后端以 role=user 写入会话历史，但**不是人类输入**，
  /// 客户端必须过滤，避免把「处理过程」错误渲染成用户 prompt。
  static final RegExp _syntheticAsyncRegex = RegExp(
    r'^\[ASYNC (?:DELEGATION )?(?:BATCH )?COMPLETE\b',
    caseSensitive: false,
  );

  static bool _isSyntheticUserNotification(String text) {
    final t = text.trimLeft();
    if (t.isEmpty) return false;
    if (t.startsWith('[IMPORTANT: Background process ') ||
        t.startsWith('A background fan-out of ') ||
        t.startsWith(
            'A background subagent you dispatched earlier has finished') ||
        _syntheticAsyncRegex.hasMatch(t)) {
      return true;
    }
    // 内部通知脚注：后端明确标注「由网关生成，非人类输入」。
    if (t.contains(
        '[INTERNAL NOTIFICATION — generated by the Hermes gateway, not written by a human user')) {
      return true;
    }
    return false;
  }

  static bool _isSyntheticUserMessage(ChatMessage m) {
    final role = m.role.toLowerCase();
    final isUser = role == 'user' || role == 'human';
    return isUser && _isSyntheticUserNotification(m.text);
  }

  static List<ChatMessage> _parseMessages(dynamic raw) {
    if (raw is List) {
      return raw
          .map(
            (item) => item is String
                ? ChatMessage(role: 'assistant', text: item)
                : _parseResumeEntry(_asMap(item)),
          )
          .where(
            (m) =>
                (m.text.isNotEmpty ||
                    (m.reasoning?.isNotEmpty ?? false) ||
                    m.toolCalls.isNotEmpty) &&
                !_isSyntheticUserMessage(m),
          )
          .toList();
    }
    if (raw is Map) {
      final map = _asMap(raw);
      for (final key in const ['messages', 'history', 'items']) {
        final value = map[key];
        if (value is List) return _parseMessages(value);
      }
    }
    return <ChatMessage>[];
  }

  static ChatMessage _parseResumeEntry(Map<String, dynamic> map) {
    final role = (map['role'] ?? map['author'] ?? 'assistant').toString();
    if (role == 'tool') {
      final args = map['args'];
      return ChatMessage(
        role: 'tool',
        toolCalls: [
          ToolCall(
            toolId: (map['tool_call_id'] ?? '').toString(),
            name: (map['name'] ?? '').toString(),
            args: args,
            argsText: args == null ? null : jsonEncode(args),
            // context 是服务端给的人话描述（如 "cat ~/.hermes/config.yaml + 1 条命令"），用作意图
            summary: map['context']?.toString(),
            resultText: map['content']?.toString(),
            status: 'complete',
          ),
        ],
      );
    }
    return ChatMessage(
      role: role,
      text: _extractText(map) ?? '',
      reasoning: (map['reasoning'] ?? map['reasoning_content'])?.toString(),
    );
  }

  static String? _extractText(Map<String, dynamic> map) {
    for (final key in const ['content', 'text', 'message', 'body', 'delta']) {
      final text = _stringFrom(map[key]);
      if (text != null && text.isNotEmpty) return text;
    }
    return null;
  }

  static String? _stringFrom(dynamic value, {int depth = 0}) {
    if (depth > 3) return null;
    if (value is String) return value;
    if (value is num) return value.toString();
    if (value is List) {
      return value
          .map((item) => _stringFrom(item, depth: depth + 1) ?? '')
          .join();
    }
    if (value is Map) {
      final map = _asMap(value);
      for (final key in const ['text', 'content', 'delta', 'token', 'value']) {
        final text = _stringFrom(map[key], depth: depth + 1);
        if (text != null && text.isNotEmpty) return text;
      }
    }
    return null;
  }

  static Map<String, dynamic> _asMap(Object? value) {
    if (value is! Map) return <String, dynamic>{};
    return value.map(
      (key, dynamicValue) =>
          MapEntry<String, dynamic>(key.toString(), dynamicValue),
    );
  }

  static String _shortId(String id) {
    return id.length > 8 ? '${id.substring(0, 8)}…' : id;
  }
}

/// 模型选择底部面板（带过滤文本框）。
///
/// 独立 StatefulWidget：过滤文本框的 controller / focus 生命周期由本组件管理，
/// 关闭面板即 dispose，避免跨弹窗残留；再次打开时过滤为空。
/// 模型列表来自 gateway 实时获取（传入 availableModels），不读取本地文件 / 仓。
class _ModelPickerSheet extends StatefulWidget {
  const _ModelPickerSheet({
    required this.currentModel,
    required this.availableModels,
  });

  /// 当前会话已选模型，用于渲染选中态。
  final String currentModel;

  /// 可选模型列表（provider/model 格式），为空时回退硬编码默认值。
  final List<String> availableModels;

  @override
  State<_ModelPickerSheet> createState() => _ModelPickerSheetState();
}

class _ModelPickerSheetState extends State<_ModelPickerSheet> {
  final TextEditingController _filterController = TextEditingController();
  final FocusNode _filterFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    // 默认不预设过滤文本，保持空过滤（显示全部模型）。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _filterFocus.requestFocus();
    });
  }

  @override
  void dispose() {
    _filterController.dispose();
    _filterFocus.dispose();
    super.dispose();
  }

  /// 过滤规则：忽略大小写，按关键字 contains 匹配；空文本显示全部。
  List<String> get _filteredModels {
    final models = widget.availableModels;
    final query = _filterController.text.trim().toLowerCase();
    if (query.isEmpty) return models;
    return models
        .where((model) => model.toLowerCase().contains(query))
        .toList();
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final keyboard = media.viewInsets.bottom;
    // 高度上限预留键盘空间；列表过长时内部滚动。
    final maxHeight = (media.size.height - keyboard) * 0.75;
    final filtered = _filteredModels;
    return Padding(
      padding: EdgeInsets.only(bottom: keyboard),
      child: SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // 固定在顶部：标题 + 过滤框，不随列表滚动。
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '选择模型',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _filterController,
                      focusNode: _filterFocus,
                      textInputAction: TextInputAction.done,
                      decoration: InputDecoration(
                        hintText: '输入关键字过滤模型',
                        prefixIcon: const Icon(Icons.search, size: 20),
                        // 文本非空时显示清除按钮，点击清空并保持焦点。
                        suffixIcon: _filterController.text.isEmpty
                            ? null
                            : IconButton(
                                icon: const Icon(Icons.clear),
                                tooltip: '清除过滤',
                                onPressed: () {
                                  _filterController.clear();
                                  setState(() {});
                                  _filterFocus.requestFocus();
                                },
                              ),
                        isDense: true,
                        border: const OutlineInputBorder(),
                      ),
                      onChanged: (_) => setState(() {}),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              // 过滤后的模型列表，过长时可滚动。
              Flexible(
                child: filtered.isEmpty
                    ? _buildEmptyState()
                    : ListView.builder(
                        shrinkWrap: true,
                        itemCount: filtered.length,
                        itemBuilder: (context, index) {
                          final model = filtered[index];
                          return ListTile(
                            dense: true,
                            leading: Icon(
                              model == widget.currentModel
                                  ? Icons.radio_button_checked
                                  : Icons.radio_button_unchecked,
                              size: 20,
                            ),
                            title: Text(model),
                            onTap: () => Navigator.of(context).pop(model),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 过滤后无匹配时的空状态。
  Widget _buildEmptyState() {
    final query = _filterController.text.trim();
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 32, horizontal: 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.search_off, size: 48),
            const SizedBox(height: 12),
            Text('没有匹配「$query」的模型'),
            const SizedBox(height: 4),
            Text(
              '尝试其他关键字，或清除过滤条件',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      ),
    );
  }
}
