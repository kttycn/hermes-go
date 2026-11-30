import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/connection/connection_manager.dart';
import '../../core/connection/connection_latency.dart';

class ChatMessage {
  const ChatMessage({required this.role, required this.text});

  final String role;
  final String text;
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
    'message.delta',
    'message.complete',
    'agent.text_delta',
    'message.update',
  };

  final _inputController = TextEditingController();
  final List<ChatMessage> _messages = <ChatMessage>[];
  final _scrollController = ScrollController();
  late final AnimationController _marqueeController;

  StreamSubscription<Map<String, dynamic>>? _eventSubscription;
  String? _error;
  bool _loading = true;
  bool _sending = false;
  int? _streamingIndex;

  /// resume 返回的短 session_id，用于 submitPrompt
  /// session.list 返回长 ID (如 local-acd7da52...)，但 resume 返回短 ID (如 60ece405)
  String? _submitSessionId;

  /// 会话标题：来自路由 extra、resume info.title 或 session 列表
  String _sessionTitle = '';

  /// 是否已由用户手动向上滚动（远离底部），为 true 时停止自动滚动
  bool _userScrolledUp = false;

  /// 当前模型名（来自 resume info.model）
  String _currentModel = 'group/probe2';

  @override
  void initState() {
    super.initState();
    _marqueeController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 12),
    )..repeat(reverse: true, period: const Duration(seconds: 16));
    _listenEvents();
    _scrollController.addListener(_onScroll);
    Future.microtask(_resume);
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
    _inputController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    final max = _scrollController.position.maxScrollExtent;
    final pixels = _scrollController.position.pixels;
    final atBottom = max <= 0 || max - pixels <= 100;
    if (atBottom) {
      _userScrolledUp = false;
    } else if (max - pixels > 100) {
      _userScrolledUp = true;
    }
    setState(() {});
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
      return Text(title,
          style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
          overflow: TextOverflow.ellipsis);
    }

    return ClipRect(
      child: SizedBox(
        width: MediaQuery.of(context).size.width - 120,
        child: AnimatedBuilder(
          animation: _marqueeController,
          builder: (context, child) {
            return Transform.translate(
              offset: Offset(-textPainter.width * _marqueeController.value, 0),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(title,
                      style: const TextStyle(
                          fontSize: 18, fontWeight: FontWeight.w600)),
                  const SizedBox(width: 24),
                  Text(title,
                      style: const TextStyle(
                          fontSize: 18, fontWeight: FontWeight.w600)),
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
              bottom: 80,
              child: FloatingActionButton.small(
                heroTag: 'scrollToBottom',
                onPressed: _scrollToBottomAndReset,
                tooltip: '滚动到最新',
                child: const Icon(Icons.arrow_downward),
              ),
            ),
        ],
      ),
    );
  }

  void _scrollToBottomAndReset() {
    if (_scrollController.hasClients) {
      _scrollController.animateTo(
        _scrollController.position.maxScrollExtent,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeOut,
      );
    }
    if (mounted) setState(() => _userScrolledUp = false);
  }

  Widget _buildErrorBanner() {
    return Container(
      width: double.infinity,
      color: Colors.red.shade50,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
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
    );
  }

  Widget _buildMessages() {
    if (_loading && _messages.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_messages.isEmpty) {
      return const Center(child: Text('暂无消息，发送一条消息开始对话'));
    }

    return ListView.builder(
      controller: _scrollController,
      padding: const EdgeInsets.symmetric(vertical: 8),
      itemCount: _messages.length,
      itemBuilder: (context, index) => _buildMessage(_messages[index], index),
    );
  }

  Widget _buildMessage(ChatMessage message, int index) {
    final role = message.role.toLowerCase();
    final isUser = role == 'user' || role == 'human';
    final scheme = Theme.of(context).colorScheme;

    return Align(
      alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: MediaQuery.of(context).size.width * 0.82,
        ),
        child: Card(
          color: isUser ? scheme.primaryContainer : Theme.of(context).cardColor,
          elevation: 0,
          margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  message.role.toUpperCase(),
                  style: TextStyle(
                    fontSize: 10,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  message.text.isEmpty && index == _streamingIndex
                      ? '…'
                      : message.text,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 当前可用模型列表（来自 config.yaml providers.magpie.models）。
  /// 本后端版本无 session.mutate，切换模型通过 Hermes 斜杠命令 `/model <name>` 实现。
  static const List<String> _availableModels = <String>[
    'group/probe2',
    'deepseek/deepseek-flash',
    'deepseek/deepseek-v4-pro',
    'opencode-zen/big-pickle',
    'opencode-zen/glm-5.3',
    'opencode-zen/gpt-5.2',
    'opencode-zen/gemini-3.8-flash',
  ];

  Widget _buildInput() {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 模型与网络状态平铺一行：模型占剩余宽度（长名省略号），状态固定靠右。
            Row(
              children: [
                Flexible(child: _buildModelChip()),
                const SizedBox(width: 8),
                _buildNetChip(),
              ],
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _inputController,
                    enabled: !_sending,
                    decoration: const InputDecoration(
                      hintText: '输入消息…',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                    textInputAction: TextInputAction.send,
                    onSubmitted: (_) => _send(),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton(
                  icon: const Icon(Icons.send),
                  tooltip: '发送',
                  onPressed: _sending ? null : _send,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildModelChip() {
    return ActionChip(
      avatar: const Icon(Icons.memory, size: 16),
      label: Text(
        _currentModel,
        style: const TextStyle(fontSize: 12),
        overflow: TextOverflow.ellipsis,
        maxLines: 1,
      ),
      visualDensity: VisualDensity.compact,
      tooltip: '切换模型',
      onPressed: _showModelPicker,
    );
  }

  /// 网络状态胶囊：状态灯 + 实时时延，与模型 chip 同高平铺。
  Widget _buildNetChip() {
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
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: color.withAlpha(26),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: color.withAlpha(90)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.circle, size: 8, color: color),
          const SizedBox(width: 6),
          Text(
            text,
            style: TextStyle(
              fontSize: 12,
              color: color,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _showModelPicker() async {
    final selected = await showModalBottomSheet<String>(
      context: context,
      builder: (context) {
        return SafeArea(
          child: ListView(
            shrinkWrap: true,
            children: [
              const Padding(
                padding: EdgeInsets.all(16),
                child: Text('选择模型',
                    style: TextStyle(fontWeight: FontWeight.bold)),
              ),
              for (final model in _availableModels)
                ListTile(
                  dense: true,
                  leading: Icon(
                    model == _currentModel
                        ? Icons.radio_button_checked
                        : Icons.radio_button_unchecked,
                    size: 20,
                  ),
                  title: Text(model),
                  onTap: () => Navigator.of(context).pop(model),
                ),
            ],
          ),
        );
      },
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
    final sessionId = _submitSessionId ?? widget.sessionId;
    try {
      await manager.submitPrompt(sessionId, '/model $model');
      if (!mounted) return;
      setState(() => _currentModel = model);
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

    if (eventType == 'message.delta') {
      // 流式增量文本
      final delta = _extractDelta(payload);
      if (delta == null || delta.isEmpty) return;

      if (!mounted) return;
      setState(() {
        final index = _streamingIndex;
        if (index != null && index < _messages.length) {
          final current = _messages[index];
          _messages[index] = ChatMessage(
            role: current.role,
            text: current.text + delta,
          );
        } else {
          _messages.add(ChatMessage(role: 'assistant', text: delta));
          _streamingIndex = _messages.length - 1;
        }
      });
      _scrollToBottom();
    } else if (eventType == 'message.complete') {
      // 消息完成，替换流式内容为完整文本
      final completeText = _extractText(payload);
      if (completeText == null) return;

      if (!mounted) return;
      setState(() {
        final index = _streamingIndex;
        if (index != null && index < _messages.length) {
          _messages[index] = ChatMessage(role: 'assistant', text: completeText);
        } else {
          _messages.add(ChatMessage(role: 'assistant', text: completeText));
        }
        _streamingIndex = null;
      });
      _scrollToBottom();
    }
  }

  void _scrollToBottom({bool force = false}) {
    // 用户手动向上滚动后，停止对新增事件的自动滚动（历史加载/点击按钮时强制滚动）。
    if (_userScrolledUp && !force) return;
    // 双重 postFrame：第一帧等 ListView 用新消息重建，第二帧拿到更新后的 maxScrollExtent。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_scrollController.hasClients) return;
        _scrollController.jumpTo(_scrollController.position.maxScrollExtent);
      });
    });
  }

  Future<void> _resume() async {
    if (mounted) setState(() => _loading = true);
    try {
      final result = await ref.read(connectionProvider).resumeSession(
            widget.sessionId,
          );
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
        if (_sessionTitle.isEmpty && infoTitle != null && infoTitle.isNotEmpty) {
          _sessionTitle = infoTitle;
        }
        if (infoModel != null && infoModel.isNotEmpty) {
          _currentModel = infoModel;
        }
        _messages
          ..clear()
          ..addAll(messages);
        _streamingIndex = null;
        _error = null;
        _userScrolledUp = false;
      });
      // 加载完历史消息后滚动到底部（强制，忽略用户滚动状态）
      _scrollToBottom(force: true);
    } catch (e) {
      _setError('加载会话失败: $e');
    } finally {
      if (mounted) setState(() => _loading = false);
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

    _inputController.clear();
    setState(() {
      _messages.add(ChatMessage(role: 'user', text: text));
      // 先放一个空的助手消息，后续 delta 事件会持续追加到这里。
      _messages.add(const ChatMessage(role: 'assistant', text: ''));
      _streamingIndex = _messages.length - 1;
      _sending = true;
      _error = null;
    });

    try {
      // 使用 resume 返回的短 ID，否则回退到 widget.sessionId
      final sessionId = _submitSessionId ?? widget.sessionId;
      await manager.submitPrompt(sessionId, text);
    } catch (e) {
      _setError('发送失败: $e');
    } finally {
      if (mounted) setState(() => _sending = false);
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

  static List<ChatMessage> _parseMessages(dynamic raw) {
    if (raw is List) {
      return raw
          .map(
            (item) => item is String
                ? ChatMessage(role: 'assistant', text: item)
                : _parseMessage(_asMap(item)),
          )
          .where((message) => message.text.isNotEmpty)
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

  static ChatMessage _parseMessage(Map<String, dynamic> map) {
    final role = (map['role'] ?? map['author'] ?? 'assistant').toString();
    return ChatMessage(
      role: role,
      text: _extractText(map) ?? '',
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
