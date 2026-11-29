# Hermes Go

Hermes Go 是一个 Flutter 移动客户端，用于连接 [Hermes Dashboard](https://github.com/opencode-ai/hermes)。它提供了轻量级的会话管理界面，让你可以在手机上查看和继续 Hermes 会话。

## 功能特性

- 连接 Hermes Dashboard 服务
- 浏览会话列表
- 查看会话历史消息
- 发送新消息并实时接收回复
- 会话置顶功能
- 自动重连

## 架构

Hermes Go 使用单通道 WebSocket 与 Hermes Dashboard 通信：

```
┌─────────────┐      WebSocket (Gateway RPC)      ┌──────────────────┐
│  Hermes Go  │ ◄───────────────────────────────► │ Hermes Dashboard │
│  (Flutter)  │      JSON-RPC over WebSocket       │    (Server)      │
└─────────────┘                                    └──────────────────┘
```

### 协议

所有请求通过 WebSocket 发送，使用 JSON-RPC 2.0 格式：

**请求格式：**
```json
{
  "jsonrpc": "2.0",
  "id": 1,
  "method": "session.list",
  "params": {}
}
```

**主要方法：**

| 方法 | 参数 | 说明 |
|------|------|------|
| `session.list` | `{}` | 获取会话列表 |
| `session.resume` | `{"session_id": "xxx", "omit_messages": false}` | 恢复会话并获取历史消息 |
| `prompt.submit` | `{"session_id": "xxx", "text": "..."}` | 发送消息 |

**事件推送：**

服务端会推送事件到客户端：

```json
{
  "method": "event",
  "params": {
    "type": "message.delta",
    "session_id": "xxx",
    "payload": {"text": "..."}
  }
}
```

事件类型：
- `message.delta` - 流式文本增量
- `message.complete` - 消息完成

## 构建

### 前置要求

- Flutter SDK 3.14.0 或更高版本
- Android SDK（用于构建 Android APK）

### 构建命令

```bash
# 获取依赖
flutter pub get

# 构建 Debug APK
flutter build apk --debug

# 构建 Release APK
flutter build apk --release
```

构建产物位于 `build/app/outputs/flutter-apk/` 目录。

## 使用说明

### 1. 配置连接

首次启动后，点击右上角设置图标进入配置页面：

- **Host**: Hermes Dashboard 服务地址，纯 IP 不带协议（如 `192.168.3.184`）
- **Port**: Dashboard 端口（默认 `9119`）
- **Username**: 登录用户名（`admin`）
- **Password**: 登录密码（如 `<你的密码>`）

### 2. 连接服务

配置完成后点击「Connect」按钮，应用会：

1. 使用用户名密码登录
2. 获取 WebSocket ticket
3. 建立 WebSocket 连接

连接成功后，状态指示器会变绿并显示「已连接」。

### 3. 选择会话

在会话列表中点击任意会话进入聊天界面，历史消息会自动加载。

### 4. 发送消息

在聊天界面底部输入框中输入消息，点击发送按钮即可。助手的回复会实时流式显示。

### 5. 置顶会话

在会话列表中，点击会话左侧的星标图标可以置顶/取消置顶会话。置顶的会话会：

- 显示填充的黄色星标
- 排序到列表顶部
- 带有浅黄色背景高亮

置顶状态保存在本地，重启应用后保持。

## 项目结构

```
lib/
├── main.dart                         # 应用入口和路由配置
├── core/
│   ├── connection/
│   │   └── connection_manager.dart   # 连接管理和自动重连
│   ├── models/
│   │   └── connection_config.dart    # 连接配置模型
│   └── rpc/
│       └── gateway_rpc.dart          # WebSocket RPC 客户端
└── features/
    ├── chat/
    │   └── chat_screen.dart          # 聊天界面
    ├── sessions/
    │   └── session_list_screen.dart  # 会话列表界面
    └── settings/
        └── connection_config_screen.dart  # 设置界面
```

## 截图

### 应用启动

![应用启动](docs/screenshots/01_app_launch.png)

首次启动时的欢迎界面。

### 设置界面

![设置界面](docs/screenshots/02_settings_screen.png)

配置 Hermes Dashboard 连接参数。

### 连接中

![连接中](docs/screenshots/03_connecting.png)

正在建立 WebSocket 连接。

### 会话列表

![会话列表](docs/screenshots/04_connected_sessions.png)

已连接后显示的会话列表，支持置顶功能。

### 聊天界面

![聊天界面](docs/screenshots/05_chat_screen.png)

与助手的对话界面，历史消息自动加载，支持流式显示回复。

### 发送消息与流式回复

![发送消息](docs/screenshots/07_after_send.png)

输入 prompt 发送后，USER 气泡即时显示，ASSISTANT 以流式方式逐字回复并自动滚动到底部。

### 置顶会话

![置顶会话](docs/screenshots/08_pinned.png)

点击 ☆ 置顶常用会话：会话移到列表顶部、显示实心黄星 ★ 并带浅黄高亮，状态本地持久化。

## 依赖

- [flutter_riverpod](https://pub.dev/packages/flutter_riverpod) - 状态管理
- [go_router](https://pub.dev/packages/go_router) - 路由
- [web_socket_channel](https://pub.dev/packages/web_socket_channel) - WebSocket 通信
- [dio](https://pub.dev/packages/dio) - HTTP 客户端
- [shared_preferences](https://pub.dev/packages/shared_preferences) - 本地存储

## 许可证

MIT License
