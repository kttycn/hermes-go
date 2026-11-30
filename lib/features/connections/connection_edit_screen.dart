import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:uuid/uuid.dart';

import '../../core/models/saved_connection.dart';
import 'connection_list_screen.dart';

class ConnectionEditScreen extends ConsumerStatefulWidget {
  final String? connectionId;

  const ConnectionEditScreen({super.key, this.connectionId});

  @override
  ConsumerState<ConnectionEditScreen> createState() =>
      _ConnectionEditScreenState();
}

class _ConnectionEditScreenState extends ConsumerState<ConnectionEditScreen> {
  final _formKey = GlobalKey<FormState>();
  final _nameController = TextEditingController();
  final _hostController = TextEditingController();
  final _portController = TextEditingController(text: '9119');
  final _usernameController = TextEditingController(text: 'admin');
  final _passwordController = TextEditingController();
  final _apiKeyController = TextEditingController();

  bool _saving = false;
  bool get _isNew => widget.connectionId == null;
  SavedConnection? _existingConnection;

  @override
  void initState() {
    super.initState();
    if (!_isNew) {
      _loadConnection();
    }
  }

  Future<void> _loadConnection() async {
    final connections = ref.read(savedConnectionsProvider);
    final connection = connections.firstWhere(
      (c) => c.id == widget.connectionId,
      orElse: () => throw StateError('Connection not found'),
    );
    _existingConnection = connection;
    _nameController.text = connection.name;
    _hostController.text = connection.host;
    _portController.text = connection.port.toString();
    _usernameController.text = connection.username;
    _passwordController.text = connection.password;
    _apiKeyController.text = connection.apiKey;
  }

  @override
  void dispose() {
    _nameController.dispose();
    _hostController.dispose();
    _portController.dispose();
    _usernameController.dispose();
    _passwordController.dispose();
    _apiKeyController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(_isNew ? '新建连接' : '编辑连接'),
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Form(
            key: _formKey,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextFormField(
                  controller: _nameController,
                  decoration: const InputDecoration(
                    labelText: '连接名称',
                    hintText: '例如: 办公室服务器',
                  ),
                  validator: (value) {
                    if (value == null || value.trim().isEmpty) {
                      return '请输入连接名称';
                    }
                    return null;
                  },
                ),
                const SizedBox(height: 16),
                TextFormField(
                  controller: _hostController,
                  decoration: const InputDecoration(
                    labelText: '主机地址',
                    hintText: 'IP 或域名',
                  ),
                  keyboardType: TextInputType.url,
                  validator: (value) {
                    if (value == null || value.trim().isEmpty) {
                      return '请输入主机地址';
                    }
                    return null;
                  },
                ),
                const SizedBox(height: 16),
                TextFormField(
                  controller: _portController,
                  decoration: const InputDecoration(
                    labelText: '端口',
                  ),
                  keyboardType: TextInputType.number,
                  validator: (value) {
                    if (value == null || value.trim().isEmpty) {
                      return '请输入端口';
                    }
                    final port = int.tryParse(value.trim());
                    if (port == null || port < 1 || port > 65535) {
                      return '端口必须在 1-65535 之间';
                    }
                    return null;
                  },
                ),
                const SizedBox(height: 16),
                TextFormField(
                  controller: _usernameController,
                  decoration: const InputDecoration(
                    labelText: '用户名',
                  ),
                  validator: (value) {
                    if (value == null || value.trim().isEmpty) {
                      return '请输入用户名';
                    }
                    return null;
                  },
                ),
                const SizedBox(height: 16),
                TextFormField(
                  controller: _passwordController,
                  decoration: const InputDecoration(
                    labelText: '密码',
                  ),
                  obscureText: true,
                  validator: (value) {
                    // 密码可以为空，但保存时提示
                    return null;
                  },
                ),
                const SizedBox(height: 16),
                TextFormField(
                  controller: _apiKeyController,
                  decoration: const InputDecoration(
                    labelText: 'API Server 密钥（置顶同步需要）',
                    hintText: '主机 .env 中的 API_SERVER_KEY',
                    helperText: '会话置顶/取消置顶通过 8642 端口写入，需填写此密钥才能同步到 Desktop',
                  ),
                  obscureText: true,
                ),
                const SizedBox(height: 24),
                FilledButton(
                  onPressed: _saving ? null : _save,
                  child: _saving
                      ? const SizedBox(
                          height: 20,
                          width: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Text(_isNew ? '创建' : '保存'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) return;

    final password = _passwordController.text;
    if (password.isEmpty) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('密码为空'),
          content: const Text('密码为空时将无法自动登录，确定继续保存？'),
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

    setState(() => _saving = true);

    final connection = SavedConnection(
      id: _existingConnection?.id ?? const Uuid().v4(),
      name: _nameController.text.trim(),
      host: _hostController.text.trim(),
      port: int.tryParse(_portController.text.trim()) ?? 9119,
      username: _usernameController.text.trim(),
      password: password,
      apiKey: _apiKeyController.text.trim(),
      isOnline: _existingConnection?.isOnline ?? false,
    );

    final notifier = ref.read(savedConnectionsProvider.notifier);
    if (_isNew) {
      await notifier.add(connection);
    } else {
      await notifier.update(connection);
    }

    if (mounted) {
      setState(() => _saving = false);
      context.pop();
    }
  }
}
