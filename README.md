# Hermes Go

Hermes Go 是一个 Flutter 移动客户端，用于连接 [Hermes Dashboard](https://github.com/opencode-ai/hermes)。它提供了轻量级的会话管理界面，让你可以在手机上查看和继续 Hermes 会话。

## 功能特性

- **多连接管理**：预设/新建/编辑/删除连接，每 10 秒探测在线状态；**在线显示实时时延（如 `14ms`）**，离线显示「离线」
- **连接切换**：选择一个在线连接登录，配置本地持久化
- **会话管理**：登录后查看全部会话，可新建会话（同步到 Hermes 服务端，直接进入新会话并排在置顶下方第一），可打开已有会话
- **置顶自动同步**：Desktop 改置顶后，hermes-go **10 秒内自动跟随**（切回前台立即同步），无需手工下拉；内容无变化时不重建列表，避免闪烁
- **置顶双向同步**：与 Desktop 读写同一份 `state.db`。点 ☆ 置顶、点 ★ 取消置顶都会写回服务端（API Server `PATCH /api/sessions/{id}`，8642 端口），Desktop 侧边栏随即跟随；读取走 REST `/api/sessions` 的 `pinned` + `last_active`，置顶区按最近活跃降序排最前
- **会话操作**：长按改名、左滑归档隐藏（可撤销），☆/★ 星标可直接点击切换置顶状态
- **实时聊天**：加载历史消息，`message.delta` 流式渲染，发送消息 prompt
- **连接状态**：会话列表顶栏「Hermes Go」后紧跟状态灯 + 实时时延（每 10 秒刷新）；聊天页输入框上方与模型并排显示同一时延；均由单一探测源 `connectionLatencyProvider` 提供
- **会话标题**：顶部显示会话名称，过长自动跑马灯循环滚动
- **滚动控制**：进入自动滚到最新；上滑查看历史时停止自动滚动并显示「滚动到最新」按钮
- **模型切换**：输入框旁显示当前模型，点按选择并切换（通过 `/model` 命令同步到 Hermes）
- **自动重连**：WebSocket 断开后指数退避（1s→30s）自动恢复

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

### 1. 连接列表（启动页）

打开 App 首先看到连接列表。首次启动会显示两个预设连接（本机局域网 / Tailscale），旧版单连接配置会自动迁移进来。每个连接卡片显示名称、地址、在线状态徽章（绿=在线 / 灰=离线）：

- **[登录]**：选择一个在线连接登录；离线连接会弹确认框仍可尝试
- **[编辑]**：修改已有连接的名称/主机/端口/用户名/密码
- **[删除]**：删除连接（带确认）
- **[新建连接]**：填写连接名称、主机地址、端口（默认 9119）、用户名（默认 admin）、密码

### 2. 登录

点击「登录」后，应用会：
1. 使用用户名密码登录 Dashboard
2. 获取 WebSocket ticket
3. 建立 WebSocket 连接

成功后进入会话列表，右上角显示绿色状态灯 + 实时时延（如 `36ms`）。

### 3. 会话列表

- 显示全部会话，点击任意会话进入聊天（历史消息自动加载）
- 左侧 ☆/★ **可点击切换置顶**：点 ☆ 置顶、点 ★ 取消置顶，写入服务端并与 Desktop 同步；置顶会话排最前（带浅黄高亮），其余按 `started_at` 倒序（最新在上）
  - 需要在「编辑连接」中填写 **API Server 密钥**（主机 `.env` 里的 `API_SERVER_KEY`）。Dashboard 网关（9119）的 `PATCH /api/sessions` 在 0.23.x 上返回 500，故置顶写入走 API Server（8642）
- 顶栏：`Hermes Go` 后紧跟状态灯 + 实时时延；最右为 ⊕ **新建会话**（调用 `session.create` 在 Hermes 服务端创建，成功后**直接进入该新会话**；返回列表后它排在置顶会话下面第一个
- **长按会话**：修改会话名称
- **左滑会话**：归档并隐藏该会话（带确认 + SnackBar 撤销）
- 左上 ← 返回连接列表切换连接（右上角已移除断开/切换连接按钮）

### 4. 聊天

- **标题**：顶栏显示会话名称，过长自动跑马灯循环滚动（从左到右，到右端后从头开始）
- **历史**：进入后自动加载并滚到最新内容，与 Hermes Desktop 实时同步（`message.delta` / `message.complete` 事件流）
- **滚动控制**：向上滑动查看历史时停止自动滚动，右下出现「滚动到最新」圆形按钮，点击回到最新
- **发送消息**：底部输入框输入 prompt，点击发送；助手回复流式显示
- **模型切换**：输入框上方左侧显示当前模型，点按弹出模型列表，选择后通过 `/model <name>` 命令切换并同步到 Hermes；**右侧并排显示网络状态胶囊**（状态灯 + 实时时延）

## 项目结构

```
lib/
├── main.dart                              # 应用入口和路由
├── core/
│   ├── connection/connection_manager.dart # 连接管理和自动重连
│   ├── models/
│   │   ├── connection_config.dart         # 连接配置
│   │   └── saved_connection.dart          # 多连接模型与持久化仓库
│   └── rpc/gateway_rpc.dart               # WebSocket RPC 客户端
└── features/
    ├── connections/                       # 连接列表 / 新建编辑
    ├── chat/chat_screen.dart              # 聊天（标题跑马灯/滚动控制/模型切换）
    ├── sessions/session_list_screen.dart  # 会话列表（置顶/新建）
    └── settings/connection_config_screen.dart
```

## 截图

| 画面 | 说明 |
|------|------|
| ![连接列表](docs/screenshots/01_connections.png) | 启动页：多连接卡片，在线/离线状态徽章，登录/编辑/删除/新建 |
| ![会话列表](docs/screenshots/02_sessions.png) | 登录后全部会话，☆/★ 置顶、⊕ 新建会话 |
| ![聊天界面](docs/screenshots/03_chat_screen.png) | 会话标题、历史消息气泡、输入框与当前模型 |
| ![滚动控制](docs/screenshots/04_scroll_control.png) | 上滑查看历史时停止自动滚动，出现「滚动到最新」按钮 |
| ![模型选择](docs/screenshots/05_model_picker.png) | 点击模型按钮弹出模型选择列表 |
| ![模型切换](docs/screenshots/06_model_switched.png) | 切换后模型按钮更新 + Toast 提示，同步到 Hermes |
| ![滚动到最新](docs/screenshots/07_scrolled_bottom.png) | 点击按钮后回到会话最新内容 |
| ![新建连接](docs/screenshots/08_new_connection.png) | 新建连接表单（名称/主机/端口/用户名/密码） |
| ![新会话](docs/screenshots/09_new_session_chat.png) | 新建会话后直接进入的新会话空态 |
| ![改名](docs/screenshots/10_rename_dialog.png) | 长按会话弹出「修改会话名称」对话框 |
| ![归档](docs/screenshots/11_archive_swipe.png) | 左滑会话露出红色「归档隐藏」按钮与确认框 |
| ![已归档](docs/screenshots/12_archived_hidden.png) | 归档后会话从列表消失 + SnackBar「会话已归档隐藏／撤销」 |
| ![自动滚动](docs/screenshots/13_auto_scroll_bottom.png) | 进入会话自动滚到最新消息 |
| ![置顶切换](docs/screenshots/15_pin_toggle.png) | 点 ☆ 置顶后该会话进入置顶区（服务端 pinned 已写回，Desktop 同步） |
| ![会话列表时延](docs/screenshots/16_session_latency.png) | 右上角：⊕ 新建会话 + 绿点 + 实时时延 `36ms`（无「已连接」文字、无断开按钮） |
| ![连接列表时延](docs/screenshots/17_connection_latency.png) | 连接卡片在线徽章显示实时时延 `14ms` |
| ![顶栏时延](docs/screenshots/18_session_appbar_latency.png) | 顶栏 `Hermes Go ● 20ms`，新建会话按钮独占最右 |
| ![自动同步](docs/screenshots/19_auto_sync_pin.png) | Desktop 端改置顶后 app 未做任何操作即自动跟随 |
| ![聊天页网络状态](docs/screenshots/20_chat_model_net.png) | 模型 `group/probe2` 与网络状态 `● 13ms` 平铺一行 |

## 依赖

- [flutter_riverpod](https://pub.dev/packages/flutter_riverpod) - 状态管理
- [go_router](https://pub.dev/packages/go_router) - 路由
- [web_socket_channel](https://pub.dev/packages/web_socket_channel) - WebSocket 通信
- [dio](https://pub.dev/packages/dio) - HTTP 客户端
- [shared_preferences](https://pub.dev/packages/shared_preferences) - 本地存储

## 许可证

MIT License
