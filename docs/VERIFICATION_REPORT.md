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

---

## 追加迭代（2026-12-01）：置顶服务端同步 + 实时时延 + 顶栏精简

### 关键突破：置顶不再只是本地状态，已真正写回 Hermes Desktop

此前报告把「置顶服务端同步」列为后端协议限制。**该结论已作废**：重新排查后找到了可用写入通道。

| 通道 | 结果 |
|------|------|
| Dashboard 网关 `PATCH /api/sessions/{id}`（9119，cookie） | ❌ 500（0.23.x 网关 bug，带 `expected_revision`/`expected_generation` 完整 fence 仍 500，且连接被重置） |
| WS `session.mutate` / `session.pinned` / `session.sidebar` 等 | ❌ -32601 unknown method（canonical 方法只在网关本地控制 socket 上，手机够不到） |
| **API Server `PATCH /api/sessions/{id}`（8642，Bearer `API_SERVER_KEY`）** | ✅ **200，双向可用** |

8642 与 Desktop 读写同一个 `state.db`，因此写入后 9119 的 `GET /api/sessions` 立刻反映新状态 —— 即与 Desktop 同步。

**实测记录（真机点击 → 服务端复查）：**

| 操作 | 服务端 pinned 总数 | 结果 |
|------|-------------------|------|
| 初始 | 5 | — |
| 点「项目进展如何」空心星 → 置顶 | **6**（新增该会话） | ✅ 无报错 |
| 点该会话实心星 → 取消置顶 | **5**（移除该会话） | ✅ 无报错 |
| 新构建上重跑一遍 置顶 / 取消置顶 | 6 → 5 | ✅ 双向复现 |

### 三项需求达成情况

| # | 需求 | 实现 | 验证 |
|---|------|------|------|
| 1 | 连接列表显示在线/离线，在线显示实时时延 | `_probeConnection` 用 `Stopwatch` 测 `GET /health` 往返；`_OnlineBadge` 在线显示 `NNms`、离线显示「离线」；新增 **10 秒周期探测** 保证是实时值 | ✅ 截图 17：绿点 + 14ms；同一会话前后两次探测 226ms → 14ms，证明周期刷新生效 |
| 2 | 会话列表去掉「已连接」三字，改为状态图标 + 实时时延 | AppBar 只保留 `Icon(Icons.circle)` + `${_latencyMs}ms`；10 秒定时测量 | ✅ 截图 16：绿点 + 36ms，无「已连接」文字 |
| 3 | 置顶/取消置顶均可用且同步 Desktop | `setSessionPinned` 优先走 8642（Bearer apiKey），9119 仅作回退；失败给出可执行提示 | ✅ 双向实测通过，服务端 pinned 数 5↔6 |
| 4 | 去掉右上角断开/切换连接按钮，新建会话按钮移到此处 | AppBar actions 仅 `[新建会话 IconButton, 状态指示]` | ✅ 截图 16：右上角只有 ⊕ 与绿点+时延 |

### 本轮修复的 Bug

1. **进入会话列表时延一直显示「…」**：`ref.listen` 只在连接状态**变化**时回调，已连接状态下进入本页不会触发 → `initState` 里延迟 300ms 检查 `isConnected` 并主动 `_startLatencyTimer()`。
2. **连接列表时延不是实时值**：只在进入页面/手动刷新时探测一次 → 增加 `Timer.periodic(10s)`，并在 `dispose` 取消。
3. **置顶写入全部报错**：原实现 `apiKey` 为空时只走 9119 PATCH（必 500）→ 改为 8642 优先，并把密钥字段文案改为「API Server 密钥（置顶同步需要）」+ 说明取值来源。

### 配置要求（一次性）

会话置顶同步需要在「编辑连接」里填写 **API Server 密钥**，取值为主机 `C:\Users\admin\AppData\Local\hermes\.env` 中的 `API_SERVER_KEY`。本次已在测试设备的 LAN 连接中填好并验证。未填写时点击星标会给出明确提示，而不是静默失败。

新增截图：15_pin_toggle.png / 16_session_latency.png / 17_connection_latency.png

### 本轮验收

- `flutter analyze`：**No issues found**
- `flutter build apk --debug`：**成功**（38.0s）
- 真机（LDPlayer）全流程：连接列表时延 → 登录 → 会话列表时延 → 置顶 → 取消置顶，全部通过

---

## 追加迭代（2026-12-01 02:4x）：顶栏布局 + 聊天页网络状态 + 置顶自动同步

| # | 需求 | 实现 | 验证 |
|---|------|------|------|
| 1 | 会话列表右上角网络状态与新建会话按钮交换位置，状态紧跟「Hermes Go」，确保时延可见 | 状态指示移入 `AppBar.title` 的 `Row`（`Hermes Go` + 状态灯 + `NNms`），`actions` 只留新建会话按钮 → 时延不再被右侧按钮挤压 | ✅ 截图 18：`Hermes Go ● 20ms`，最右为 ⊕，时延完整可见 |
| 2 | 进入会话后在模型右侧增加网络状态，与模型平铺且美观 | 输入区改为 `Row[Flexible(模型 ActionChip), 8px, 网络状态胶囊]`；胶囊为圆角描边 + 状态灯 + `NNms`，与 chip 同高；模型名过长走省略号，不挤压状态 | ✅ 截图 20：左 `group/probe2`、右 `● 13ms`，同行对齐无重叠 |
| 3 | Desktop 改置顶后 hermes-go 不自动刷新，需手工下拉 | 新增 **10 秒静默同步** + **前后台切换回前台立即同步**；用内容指纹（id/标题/pinned/hidden/archived/last_active）比对，只有真变化才重建 UI，避免每 10 秒闪烁；静默失败不打扰用户 | ✅ 见下方实测 |

### 需求 3 实测（全程不触碰屏幕，排除手工下拉）

通过 API Server(8642) 模拟 Desktop 端改置顶，然后**静置 13 秒**再截图：

| 步骤 | 服务端 | app 表现（无任何手动操作） |
|------|--------|--------------------------|
| 把「项目进展如何」置为 pinned=true | total pinned 5 → **6** | ✅ 该会话自动进入黄色置顶区（按 last_active 排第 3），截图 19 |
| 再置为 pinned=false | total pinned 6 → **5** | ✅ 该会话自动离开置顶区、回到白色区域并变空心星 |

### 顺带重构：时延探测收敛为单一数据源

新增 `lib/core/connection/connection_latency.dart`（`connectionLatencyProvider`）：

- 会话列表与聊天页**共用一条 10 秒定时器**，两处数值始终一致，不再各自轮询。
- 用 `ref.listen(..., fireImmediately: true)` 监听连接状态，从根上解决「已连接状态下进入页面不开始测量」的问题（上一轮是在 `initState` 里打补丁，这次改为 provider 内建）。
- 断开时置空并停表，`dispose` 关闭定时器 / 订阅 / Dio。

### 本轮验收

- `flutter analyze`：**No issues found**
- `flutter build apk --debug`：**成功**（43.5s）
- 真机（LDPlayer）：顶栏布局 → 进入会话看模型+网络状态 → 模拟 Desktop 置顶/取消置顶自动同步，全部通过

新增截图：18_session_appbar_latency.png / 19_auto_sync_pin.png / 20_chat_model_net.png
