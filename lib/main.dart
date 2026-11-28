import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import 'features/chat/chat_screen.dart';
import 'features/sessions/session_list_screen.dart';
import 'features/settings/connection_config_screen.dart';

void main() {
  runApp(const ProviderScope(child: HermesGoApp()));
}

class HermesGoApp extends ConsumerWidget {
  const HermesGoApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final router = GoRouter(
      initialLocation: '/sessions',
      routes: [
        GoRoute(
          path: '/sessions',
          builder: (context, state) => const SessionListScreen(),
        ),
        GoRoute(
          path: '/chat/:sessionId',
          builder: (context, state) {
            final id = state.pathParameters['sessionId']!;
            return ChatScreen(sessionId: id);
          },
        ),
        GoRoute(
          path: '/settings',
          builder: (context, state) => const ConnectionConfigScreen(),
        ),
      ],
    );
    return MaterialApp.router(
      title: 'Hermes Go',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFFCD7F32)),
        useMaterial3: true,
      ),
      routerConfig: router,
    );
  }
}
