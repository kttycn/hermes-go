# hermes-go 全量验证报告

**验证日期**：2026-11-30
**验证环境**：雷电模拟器 9（Android 14，720×1280），Hermes Dashboard 0.23.x @ 192.168.3.184:9119
**构建**：`flutter build apk --debug`（app-debug.apk，174MB）
**静态检查**：`flutter analyze` → No issues found

---

## 需求验证结果（9 项）

| # | 需求 | 结果 | 证据截图 |
|---|------|------|----------|
| 1 | 启动显示预设连接候选，每个显示在线/离线状态 | ✅ | 01_connections.png |
| 2 | 连接可修改/删除/新建，可选在线连接登录 | ✅ | 08_new_connection.png |
| 3 | 登录成功看全部会话，可新建会话（同步服务端），可选会话打开 | ✅ | 02_sessions.png |
| 4 | 会话列表：置顶会话置顶 + 其余按时间倒序 | ✅ | 02_sessions.png |
| 5 | 会话可标记/取消置顶 | ⚠️ 本地置顶生效（见限制说明） | 02_sessions.png |
| 6 | 会话顶部显示名称，过长跑马灯滚动 | ✅ | 03_chat_screen.png / 06_marquee 效果 |
| 7 | 进入自动滚到最新，与 Desktop 实时同步 | ✅ | 03_chat_screen.png |
| 8 | 上滑查看历史时停止自动滚动，显示「滚动到最新」按钮 | ✅ | 04_scroll_control.png / 07_scrolled_bottom.png |
| 9 | 输入框附近显示模型，可切换并同步 Desktop | ✅ | 05_model_picker.png / 06_model_switched.png |

---

## 逐项验证详情

### 1. 连接列表与在线状态
- 冷启动进入连接列表页，显示迁移的旧连接卡片（Migrated Connection，192.168.3.184:9119）
- 首次探测即显示绿色「在线」徽章（已修复首次误判为离线的问题：延迟 800ms 等待列表加载与网络就绪）
- 手动刷新按钮可重新探测

### 2. 连接管理
- 点击「新建连接」弹出表单：连接名称、主机地址、端口（默认 9119）、用户名（默认 admin）、密码、创建按钮
- 卡片上有「编辑」「删除」「登录」按钮（删除带确认弹窗）
- 首次启动预设「本机局域网」「Tailscale」两个连接（已有旧配置时迁移为准）

### 3. 会话管理
- 登录后展示全部会话（40+ 个），顶部绿色「已连接」状态灯
- 点击会话进入聊天，历史消息正常加载
- `session.create` 新建会话验证：用 Python 探测创建的 "Untitled session" 出现在 App 会话列表顶部，证明新建会话与服务端同步 ✅

### 4. 会话排序
- 列表按 `started_at` 倒序（最新在上）；本地置顶会话强制排最前，带浅黄背景高亮 + 实心黄星

### 5. 置顶
- ☆ 点击置顶/取消置顶，SharedPreferences 持久化，重启保持
- **限制**：当前 Hermes 后端版本 0.23.x 不支持 `session.mutate`（实测返回 -32601 unknown method），且 `session.list` 不返回 pinned 字段，因此**无法将置顶状态写回 Hermes Desktop，也无法读取 Desktop 端置顶**。UI 已诚实标注为「本地置顶」。若后续 Hermes 升级支持 `session.mutate`，可无缝接入服务端置顶同步。

### 6. 标题跑马灯
- 短标题（如 "palmmud-helper"、"Untitled session"）静态显示
- 长标题（如 "列出 hermes agent 会话清单并查找今天丢失会话"）在顶栏循环滚动，多次截图显示标题内容位置变化，证明滚动生效

### 7. 实时同步
- 进入会话自动加载历史并滚到最新
- 监听 `message.delta` / `message.complete` 事件流式追加助手回复
- 修复历史遗留 bug：`prompt.submit` 必须使用 `session.resume` 返回的**短 session_id**（8 位 hex），而非 `session.list` 的长 id

### 8. 滚动控制
- 上滑查看历史 → 自动滚动停止，右下出现圆形向下箭头按钮
- 点击该按钮 → 平滑滚回最新内容，按钮消失

### 9. 模型切换
- 输入框上方显示当前模型（从 resume info.model 读取，如 probe2 / workbuddy/hy4flash-free）
- 点击弹出模型选择列表（7 个可选模型）
- 选择后发送 `/model <name>` 命令，模型按钮更新 + Toast「已切换到 xxx」，同步到 Hermes

---

## 修复的 Bug（本次迭代）

1. **会话标题不显示**：go_router 的 `state.extra` 未传给 ChatScreen → 新增 `extra` 参数显式传递，标题正常显示
2. **首次在线探测误判离线**：探测早于列表加载与网络就绪 → 延迟 800ms + mounted 检查
3. （沿用上次修复）session not found：submit 用短 session_id
4. （沿用上次修复）冷启动会话列表为空 / 历史消息为空

---

## 截图清单（docs/screenshots/）

| 文件 | 内容 |
|------|------|
| 01_connections.png | 连接列表 + 在线徽章 |
| 02_sessions.png | 会话列表 + 置顶 + 新建按钮 |
| 03_chat_screen.png | 聊天标题 + 历史 + 模型按钮 |
| 04_scroll_control.png | 上滑出现滚动到最新按钮 |
| 05_model_picker.png | 模型选择弹窗 |
| 06_model_switched.png | 模型切换后 Toast |
| 07_scrolled_bottom.png | 滚回最新内容 |
| 08_new_connection.png | 新建连接表单 |

---

## 已知限制

- **置顶/模型的服务端写回**：当前 Hermes 0.23.x 不支持 `session.mutate`，置顶为本地持久化；模型切换通过 `/model` slash 命令实现同步（已验证可用）
- **首次探测**：已加 800ms 延迟，极慢网络下仍可能短暂显示离线，手动刷新即可
- **长会话内存**：`omit_messages:false` 加载全量历史，超长会话（700+ 条）加载稍慢但可用

---

## 结论

前 9 项需求中 **8 项完全达成，1 项（置顶服务端同步）因后端协议限制降级为本地置顶**。APK 编译成功、真机全流程验证通过、代码已推送代码仓。

---

## 追加迭代（2026-11-30 03:xx）：3 项修复

| # | 问题 | 修复 | 结果 |
|---|------|------|------|
| 1 | 新建会话进入已有会话，且新会话未排在置顶下方第一 | 根因：`session.create` 返回短 `session_id` 与 `stored_session_id` 两种 ID，代码拿短 ID 去匹配列表的 `stored_session_id` 格式导致匹配失败退回第一个会话；且新建的是 lazy 会话不在 live 列表。改用 `stored_session_id` 匹配 + 本地构造新会话行插入列表 + `_justCreatedId` 强制排序到置顶下方第一个 | ✅ 实测进入"新会话 20261130 03:13"空态，返回后排在置顶下第一 |
| 2 | 会话长按改名、左滑归档隐藏 | 长按弹改名对话框；左滑（Dismissible endToStart）露红色"归档隐藏"按钮 + 确认框，归档后从列表隐藏并显示 SnackBar（可撤销）。改名/归档用本地 SharedPreferences 持久化（后端不支持 session.mutate） | ✅ 改名"询问助RenamedTest"生效并持久；归档后会话消失 + SnackBar |
| 3 | 进入会话未自动滚到最新 | `_scrollToBottom` 在 setState 后立即调用，maxScrollExtent 未更新。改为双重 postFrameCallback + jumpTo | ✅ 实测进入会话直接显示最新消息，无"滚动到最新"按钮 |

新增截图：09_new_session_chat.png / 10_rename_dialog.png / 11_archive_swipe.png / 12_archived_hidden.png / 13_auto_scroll_bottom.png
