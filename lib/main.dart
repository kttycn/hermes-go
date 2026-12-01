import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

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
    // 深色/浅色两套风格：参照 magpie 状态控制台（深底 + 铜色强调；浅底 + 蓝色强调）。
    final darkTheme = ThemeData(
      brightness: Brightness.dark,
      useMaterial3: true,
      colorScheme: ColorScheme.fromSeed(
        seedColor: const Color(0xFFCD7F32),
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
      title: 'Hermes Go',
      debugShowCheckedModeBanner: false,
      theme: lightTheme,
      darkTheme: darkTheme,
      themeMode: themeMode,
      routerConfig: router,
    );
  }
}
