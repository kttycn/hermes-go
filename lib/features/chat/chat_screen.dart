import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/connection/connection_manager.dart';

class ChatMessage {
  const ChatMessage({required this.role, required this.text});

  final String role;
  final String text;
}

class ChatScreen extends ConsumerStatefulWidget {
  final String sessionId;
  const ChatScreen({super.key, required this.sessionId});

  @override
  ConsumerState<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends ConsumerState<ChatScreen> {
  static const _streamMethods = <String>{
    'message.delta',
    'agent.text_delta',
    'message.update',
  };

  final _inputController = TextEditingController();
  final List<ChatMessage> _messages = <ChatMessage>[];

  StreamSubscription<Map<String, dynamic>>? _eventSubscription;
  String? _runtimeId;
  String? _error;
  bool _loading = true;
  bool _sending = false;
  int? _streamingIndex;

  @override
  void initState() {
    super.initState();
    _listenEvents();
    Future.microtask(_resume);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text('Chat · ${_shortId(widget.sessionId)}'),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            onPressed: _resume,
          ),
        ],
      ),
      body: Column(
        children: [
          if (_error != null) _buildErrorBanner(),
          Expanded(child: _buildMessages()),
          _buildInput(),
        ],
      ),
    );
  }

  @override
  void dispose() {
    _eventSubscription?.cancel();
    _inputController.dispose();
    super.dispose();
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

  Widget _buildInput() {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
        child: Row(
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
      ),
    );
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

    final params = _asMap(frame['params']);
    final nested = _asMap(params['event']);

    String? effectiveMethod = method;
    if (!_streamMethods.contains(effectiveMethod)) {
      effectiveMethod =
          params['type']?.toString() ?? nested['type']?.toString();
    }
    if (effectiveMethod == null || !_streamMethods.contains(effectiveMethod)) {
      return;
    }

    if (!_matchesSession(params) && !_matchesSession(nested)) return;

    final payload = nested.isNotEmpty ? nested : params;
    final delta = _extractDelta(payload) ?? _extractDelta(params);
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
  }

  Future<void> _resume() async {
    if (mounted) setState(() => _loading = true);
    try {
      final result = await ref.read(connectionProvider).resumeSession(
            widget.sessionId,
          );
      final runtime = result['runtime_id'] ?? result['runtimeId'] ?? result['id'];
      final rawMessages =
          result['messages'] ?? result['history'] ?? result['result'];
      final messages = _parseMessages(rawMessages);
      if (!mounted) return;
      setState(() {
        _runtimeId = runtime?.toString();
        _messages
          ..clear()
          ..addAll(messages);
        _streamingIndex = null;
        _error = null;
      });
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
      await manager.submitPrompt(widget.sessionId, text);
    } catch (e) {
      _setError('发送失败: $e');
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  void _setError(String message) {
    if (mounted) setState(() => _error = message);
  }

  bool _matchesSession(Map<String, dynamic> map) {
    final ids = <String>{};
    for (final key in const [
      'session_id',
      'sessionId',
      'stored_id',
      'storedId',
    ]) {
      final value = map[key];
      if (value != null) ids.add(value.toString());
    }
    final nested = _asMap(map['message']);
    for (final key in const ['session_id', 'sessionId', 'stored_id']) {
      final value = nested[key];
      if (value != null) ids.add(value.toString());
    }

    if (ids.isEmpty) return true;
    if (ids.contains(widget.sessionId)) return true;
    final runtime = _runtimeId;
    return runtime != null && ids.contains(runtime);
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
