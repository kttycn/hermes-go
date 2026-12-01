import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import 'core/connection/connection_manager.dart';
import 'features/chat/chat_screen.dart';
import 'features/connections/connection_edit_screen.dart';
import 'features/connections/connection_list_screen.dart';
import 'features/sessions/session_list_screen.dart';
import 'features/settings/settings_screen.dart';

void main() {
  runApp(const ProviderScope(child: HermesGoApp()));
}

class HermesGoApp extends ConsumerWidget {
  const HermesGoApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // 读取持久化的主题偏好
    final themeMode = ref.watch(themeModeProvider);
    final router = GoRouter(
      initialLocation: '/',
      routes: [
        GoRoute(
          path: '/',
          builder: (context, state) => const ConnectionListScreen(),
        ),
        GoRoute(
          path: '/connections/new',
          builder: (context, state) => const ConnectionEditScreen(),
        ),
        GoRoute(
          path: '/connections/:id',
          builder: (context, state) {
            final id = state.pathParameters['id']!;
            return ConnectionEditScreen(connectionId: id);
          },
        ),
        GoRoute(
          path: '/sessions',
          builder: (context, state) => const SessionListScreen(),
        ),
        GoRoute(
          path: '/chat/:sessionId',
          builder: (context, state) {
            final id = state.pathParameters['sessionId']!;
            return ChatScreen(sessionId: id, extra: state.extra);
          },
        ),
        GoRoute(
          path: '/settings',
          builder: (context, state) => const SettingsScreen(),
        ),
      ],
    );
    // 深色/浅色两套风格：参照 magpie 状态控制台（中性深底 + 冷蓝强调；浅底 + 蓝色强调）。
    // 深色 seed 必须用冷色：原铜橙 0xFFCD7F32 会让 primary 变成亮橙，
    // 导致登录/新建/编辑按钮与深色底格格不入、置顶会话整块泛橙。
    final darkTheme = ThemeData(
      brightness: Brightness.dark,
      useMaterial3: true,
      colorScheme: ColorScheme.fromSeed(
        seedColor: const Color(0xFF6E8FB8),
        brightness: Brightness.dark,
      ),
    );
    final lightTheme = ThemeData(
      brightness: Brightness.light,
      useMaterial3: true,
      colorScheme: ColorScheme.fromSeed(
        seedColor: const Color(0xFF1D4ED8),
        brightness: Brightness.light,
      ),
    );
    return MaterialApp.router(
      title: 'Hermes go',
      debugShowCheckedModeBanner: false,
      // 中文本地化：文本选择工具栏、对话框按钮等显示为中文。
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: const [Locale('zh', 'CN'), Locale('en')],
      locale: const Locale('zh', 'CN'),
      theme: lightTheme,
      darkTheme: darkTheme,
      themeMode: themeMode,

      routerConfig: router,
      builder: (context, child) => _LifecycleObserver(child: child!),
    );
  }
}

/// 前后台生命周期观察者：后台启动 5 分钟延时断连，前台立即重连。
/// 不依赖 Riverpod ConsumerState（避免 build 签名冲突），通过
/// ProviderScope.containerOf 读取 connectionProvider。
class _LifecycleObserver extends StatefulWidget {
  final Widget child;
  const _LifecycleObserver({required this.child});

  @override
  State<_LifecycleObserver> createState() => _LifecycleObserverState();
}

class _LifecycleObserverState extends State<_LifecycleObserver>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final conn = ProviderScope.containerOf(context).read(connectionProvider);
    switch (state) {
      case AppLifecycleState.resumed:
        conn.onAppResumed();
        break;
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
        conn.onAppBackgrounded();
        break;
      default:
        break;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
