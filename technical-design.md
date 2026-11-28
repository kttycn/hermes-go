# hermes-go 安卓客户端技术方案

## 目标

仅开发 Android 客户端，基于 Hermes Dashboard WebSocket 通道，实现完整的远程聊天体验。

## 技术栈

| 组件 | 选型 | 理由 |
|------|------|------|
| 框架 | Flutter 3.x (stable) | dsh-Go 验证过的跨平台方案 |
| 状态管理 | Riverpod 2.x | 类型安全、可测试 |
| 路由 | go_router | 声明式路由 |
| WebSocket | web_socket_channel | Flutter 生态标准 |
| HTTP | dio | Cookie 管理、拦截器 |
| 本地存储 | drift (SQLite) | 类型安全 ORM |
| Markdown | flutter_markdown + flutter_highlight | 代码高亮 |
| i18n | flutter intl | 中英文切换 |

## 连接架构（单通道）

```
hermes-go App (Android)
    │
    │ 1. POST /auth/password-login (provider=basic, username, password)
    │    ← Set-Cookie: hermes_session_at/rt/provider
    │
    │ 2. POST /api/auth/ws-ticket (携带 Cookie)
    │    ← {ticket: "...", ttl_seconds: 30}
    │
    │ 3. WS upgrade ws://host:9119/api/ws
    │    subprotocols: [hermes-gateway-v1, hermes-gateway-ticket.<ticket>]
    │
    │ 4. JSON-RPC 2.0 双向通信
    │    → session.resume / prompt.submit / session.create
    │    ← gateway.ready / event frames / RPC results
    │
    ▼
Hermes Dashboard (9119)
```

## 项目结构

```
hermes-go/
├── lib/
│   ├── main.dart                    # 入口
│   ├── app.dart                     # App 配置 + 路由
│   ├── core/
│   │   ├── connection/
│   │   │   ├── connection_manager.dart      # 连接生命周期
│   │   │   ├── dashboard_auth.dart          # 登录 + Cookie
│   │   │   ├── ws_client.dart               # WebSocket + JSON-RPC
│   │   │   └── reconnect_strategy.dart      # 指数退避重连
│   │   ├── models/
│   │   │   ├── session.dart                 # 会话模型
│   │   │   ├── message.dart                 # 消息模型
│   │   │   └── connection_config.dart       # 连接配置
│   │   └── rpc/
│   │       ├── gateway_rpc.dart             # JSON-RPC 封装
│   │       └── methods.dart                 # 方法名常量
│   ├── features/
│   │   ├── chat/
│   │   │   ├── chat_screen.dart
│   │   │   ├── chat_controller.dart         # 消息收发 + 流式
│   │   │   ├── message_bubble.dart
│   │   │   └── streaming_renderer.dart
│   │   ├── sessions/
│   │   │   ├── session_list_screen.dart
│   │   │   └── session_list_controller.dart
│   │   ├── approval/
│   │   │   ├── approval_card.dart
│   │   │   └── approval_controller.dart
│   │   ├── attachment/
│   │   │   ├── attachment_picker.dart
│   │   │   └── attachment_upload.dart
│   │   └── settings/
│   │       ├── settings_screen.dart
│   │       └── connection_config_screen.dart
│   ├── shared/
│   │   ├── widgets/
│   │   │   ├── markdown_view.dart
│   │   │   ├── code_block.dart
│   │   │   └── loading_indicator.dart
│   │   ├── theme/
│   │   │   ├── app_theme.dart
│   │   │   └── colors.dart
│   │   └── utils/
│   │       ├── json_rpc.dart
│   │       └── logger.dart
│   └── l10n/
│       ├── app_zh.arb
│       └── app_en.arb
├── android/
├── pubspec.yaml
└── test/
```

## JSON-RPC 方法清单

| 方法 | 用途 | 方向 |
|------|------|------|
| `gateway.capabilities` | 握手 | → |
| `session.list` | 会话列表 | → |
| `session.resume` | 恢复会话 (stored_id → runtime_id) | → |
| `session.create` | 新建会话 | → |
| `prompt.submit` | 发送消息 (text → streaming/queued) | → |
| `session.attach_file` | 上传文件 | → |
| `session.messages` | 历史消息分页 | → |
| `event` (frame) | 服务端事件推送 | ← |
| `gateway.ready` | 连接就绪事件 | ← |
| `approval.pending` | 工具审批请求 | ← |

## MVP 实现清单

### 1. 连接层
- [x] Dashboard 登录 (Cookie 管理)
- [x] WS Ticket 获取
- [x] WebSocket 连接 + subprotocol
- [x] JSON-RPC 2.0 收发
- [x] 心跳保活 (gateway.ready)
- [x] 断线重连 (指数退避)
- [x] session.resume 恢复

### 2. 聊天层
- [x] 会话列表
- [x] 聚天页面 (流式响应)
- [x] Markdown 渲染 + 代码高亮
- [x] 消息历史分页

### 3. 审批层
- [x] approval.pending 事件处理
- [x] 审批卡片 UI

### 4. 附件层
- [x] 图片上传 (staged upload → @file:)
- [x] 图片预览

### 5. 设置
- [x] 连接配置 (host/port/username/password)
- [x] 中英文切换
PY