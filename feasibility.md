# hermes-go 可行性分析

## 1. 项目背景

用户当前使用 Ares（formerly Hermes Android）作为 Hermes Agent 的手机客户端，通过 API Server（8642）+ Dashboard（9119）双通道连接。体验上：

- 纯 API Key 模式只能新建会话，无法写入桌面已有会话（权限边界）
- Dashboard WebSocket 通道可写入已有会话，但需要填写 Dashboard 用户名/密码
- 浏览器新建对话时出现 "chat connection interrupted. Reconnecting" 问题
- Ares 的双通道架构（REST API + Dashboard WS）比 dsh-Go 的单通道体验差

用户希望参照 dsh-Go（DeepSeek Harness Go）开发 hermes-go，实现更流畅的手机远程控制体验。

## 2. dsh-Go 架构分析

### 2.1 核心能力

dsh-Go 是 DeepSeek Harness 的手机客户端，核心能力：

1. **本机运行**：内置 Linux 环境（PRoot），手机上运行 DSH 引擎
2. **远程连接**：通过 SSH 或 DSHarness Remote 使用电脑/服务器上的 DSH
3. **聊天与工具**：切换模型、发送图片、语音输入、工具审批、提问
4. **插件界面**：原生工具卡、表单、面板
5. **手机操控**：读取屏幕、点按、输入
6. **分享与外观**：分享、导出、回放对话，主题、图标、桌宠

### 2.2 远程连接模式

dsh-Go 支持两种远程连接：

| 模式 | 协议 | 说明 |
|------|------|------|
| SSH | SSH | 直连远程主机的 SSH 服务 |
| DSHarness Remote | WebSocket | 李国宝老师开发的 ds-harness-remote 协议 |

DSHarness Remote 当前限制：
- 只支持图片附件
- 不能在 App 内打开网页版
- 插件管理限于开关
- 不支持 DS Bot 和对话日志导出

### 2.3 技术栈

- Flutter (Dart) + Android Kotlin + iOS Swift
- packages/dsh_client: DSH Web API 的 Dart 客户端
- packages/dsh_remote: DSH Remote 的 Dart 客户端
- runtime: Android Linux 运行时、引擎补丁

## 3. Hermes 远程连接可行性分析

### 3.1 Hermes 现有远程连接能力

Hermes Agent 已具备完善的远程连接基础设施：

| 能力 | 端口 | 协议 | 说明 |
|------|------|------|------|
| API Server | 8642 | HTTP REST + SSE | OpenAI 兼容，Bearer Token 认证 |
| Dashboard | 9119 | HTTP + WebSocket | 会话管理、聊天、Cron、Skills、Settings |
| Gateway WS | /api/ws | WebSocket (JSON-RPC) | 规范网关协议，ticket 认证 |
| hermes-mobile | 8787 | WebSocket | 官方 WebSocket 适配器插件 |

### 3.2 可行性结论

**✅ 可行。** Hermes 已具备完善的远程连接基础设施，hermes-go 可以在 dsh-Go 的架构基础上，适配 Hermes 的协议栈。

### 3.3 关键差异

| 维度 | dsh-Go (DeepSeek Harness) | hermes-go (Hermes Agent) |
|------|---------------------------|--------------------------|
| 后端协议 | DSH Web API / DSHarness Remote | Hermes Gateway WS (JSON-RPC) + REST API |
| 认证 | SSH 密钥 / DSH Remote token | Dashboard Cookie / API Key / WS Ticket |
| 会话模型 | DSH 会话 | Hermes Session (source: local/gui/desktop/api_server) |
| 权限模型 | 单一用户 | 多主体 (api / basic:admin / sid:xxx) |
| 工具审批 | DSH 工具审批 | Hermes approval pending / clarify |
| 附件 | 图片 | 多类型附件 (staged upload) |
| 跨平台 | Android + iOS | 可复用 Flutter 架构 |

## 4. 需要解决的关键能力

### 4.1 远程连接层（P0）

1. **WebSocket 连接管理**
   - 连接建立：Dashboard 登录 → ws-ticket → /api/ws 升级
   - 心跳保活：gateway.ready 心跳
   - 断线重连：指数退避 + session.resume 恢复
   - 后台保活：Android 前台服务维持连接

2. **会话恢复**
   - session.resume(stored_id) → runtime_id 绑定
   - 断线后自动 re-resume
   - 会话列表分页加载

3. **权限适配**
   - Dashboard 通道：basic:admin 主体，可写入所有会话
   - API 通道：api 主体，只能新建会话
   - 需要根据连接配置选择通道

### 4.2 聊天层（P0）

1. **消息发送**
   - prompt.submit(session_id, text) → streaming/queued
   - 流式响应处理（SSE/WS 事件）
   - 消息队列与插话（steer/redirect）

2. **历史加载**
   - 分页加载消息历史
   - Markdown 渲染
   - 代码块高亮

3. **工具审批**
   - approval.pending 事件处理
   - 审批卡片 UI
   - clarify_batch 处理

### 4.3 附件层（P1）

1. **文件上传**
   - staged upload → @file: ref
   - 图片/文件预览
   - 多类型附件支持

2. **文件下载**
   - 生成文件的下载/预览
   - PDF/图片/视频预览

### 4.4 管理层（P1）

1. **Cron 管理**：CRUD 操作
2. **Skills 管理**：浏览/安装
3. **Memory 管理**：查看记忆事实
4. **Settings 管理**：模型切换、配置

### 4.5 手机操控层（P2）

1. **屏幕读取**：无障碍服务
2. **点按/输入**：AccessibilityService
3. **确认机制**：敏感操作确认

## 5. 技术选型建议

| 层 | 技术 | 理由 |
|----|------|------|
| UI 框架 | Flutter (Dart) | dsh-Go 已验证，跨平台 |
| 状态管理 | Riverpod / Bloc | 成熟生态 |
| WebSocket | websockets (Dart) | 原生支持 |
| HTTP | dio | 拦截器、重试 |
| 本地存储 | Hive / SQLite | 离线缓存 |
| Markdown | flutter_markdown | 成熟 |
| 代码高亮 | flutter_highlight | 成熟 |

## 6. 开发路线图

### Phase 1: MVP (2-3 周)
- [ ] 项目脚手架 (Flutter + 目录结构)
- [ ] Dashboard 登录 + WS 连接
- [ ] 会话列表 + 会话恢复
- [ ] 基础聊天 (prompt.submit + 流式响应)
- [ ] 基础 Markdown 渲染

### Phase 2: 完善 (2-3 周)
- [ ] 工具审批卡片
- [ ] 附件上传/下载
- [ ] 消息队列与插话
- [ ] Cron/Skills/Memory 管理
- [ ] 断线重连与后台保活

### Phase 3: 高级 (2-4 周)
- [ ] 手机操控 (AccessibilityService)
- [ ] 主题/图标/外观
- [ ] 分享/导出/回放
- [ ] iOS 适配

## 7. 风险与挑战

1. **WebSocket 稳定性**：移动端网络环境复杂，需要健壮的重连机制
2. **权限模型复杂**：Hermes 的多主体权限比 dsh-Go 的单用户更复杂
3. **附件处理**：Hermes 的 staged upload 机制比 dsh-Go 的图片附件更复杂
4. **iOS 适配**：需要 macOS + Xcode，开发成本高
5. **AGPL-3.0 许可**：dsh-Go 使用 AGPL-3.0，hermes-go 需要遵守许可证条款

## 8. 结论

**hermes-go 项目可行。** Hermes Agent 已具备完善的远程连接基础设施（Dashboard WS + REST API），dsh-Go 提供了成熟的 Flutter 架构参考。关键挑战在于适配 Hermes 的多主体权限模型和 WebSocket 协议，但这些都有明确的技术路径。

建议从 MVP 阶段开始，优先实现核心聊天功能，逐步扩展管理功能。
PY
echo "written"