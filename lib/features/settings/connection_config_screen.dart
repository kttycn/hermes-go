import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/connection/connection_manager.dart';
import '../../core/models/connection_config.dart';

class ConnectionConfigScreen extends ConsumerStatefulWidget {
  const ConnectionConfigScreen({super.key});

  @override
  ConsumerState<ConnectionConfigScreen> createState() =>
      _ConnectionConfigScreenState();
}

class _ConnectionConfigScreenState
    extends ConsumerState<ConnectionConfigScreen> {
  final _hostController = TextEditingController(text: '192.168.3.184');
  final _portController = TextEditingController(text: '9119');
  final _usernameController = TextEditingController(text: 'admin');
  final _passwordController = TextEditingController();

  bool _connecting = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _loadConfig();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Connection Settings')),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: _hostController,
                decoration: const InputDecoration(labelText: 'Host'),
              ),
              TextField(
                controller: _portController,
                decoration: const InputDecoration(labelText: 'Port'),
                keyboardType: TextInputType.number,
              ),
              TextField(
                controller: _usernameController,
                decoration: const InputDecoration(labelText: 'Username'),
              ),
              TextField(
                controller: _passwordController,
                decoration: const InputDecoration(labelText: 'Password'),
                obscureText: true,
              ),
              const SizedBox(height: 24),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Text(
                    _error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              FilledButton(
                onPressed: _connecting ? null : _connect,
                child: _connecting
                    ? const SizedBox(
                        height: 20,
                        width: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Text('Connect'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    _hostController.dispose();
    _portController.dispose();
    _usernameController.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  Future<void> _loadConfig() async {
    try {
      final config = await ref.read(configProvider.future);
      if (!mounted || config == null) return;
      setState(() {
        _hostController.text = config.host;
        _portController.text = config.port.toString();
        _usernameController.text = config.username;
        _passwordController.text = config.password;
      });
    } catch (_) {
      // 读取失败时保留默认表单值。
    }
  }

  Future<void> _connect() async {
    final config = ConnectionConfig(
      host: _hostController.text.trim(),
      port: int.tryParse(_portController.text.trim()) ?? 9119,
      username: _usernameController.text.trim(),
      password: _passwordController.text,
    );

    if (!config.isValid) {
      setState(() => _error = '请填写完整的主机、用户名和密码');
      return;
    }

    setState(() {
      _connecting = true;
      _error = null;
    });

    final manager = ref.read(connectionProvider);
    final success = await manager.connect(config);
    try {
      await ConnectionConfig.save(config);
      ref.invalidate(configProvider);
    } catch (_) {
      // 连接已处理过保存失败；这里不影响连接结果。
    }

    if (!mounted) return;
    if (success) {
      context.go('/sessions');
      return;
    }
    setState(() {
      _connecting = false;
      _error = manager.lastError ?? '连接失败，请检查配置和服务状态';
    });
  }
}
