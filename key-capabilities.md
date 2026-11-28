# hermes-go 关键能力清单

## P0: MVP 必须

### 连接层
- [ ] Dashboard 登录（username/password → cookie）
- [ ] WS Ticket 获取（POST /api/auth/ws-ticket）
- [ ] WebSocket 连接建立（/api/ws + subprotocol）
- [ ] 心跳保活（gateway.ready 事件）
- [ ] 断线重连（指数退避）
- [ ] 会话恢复（session.resume → runtime_id）

### 聊天层
- [ ] 会话列表加载（GET /api/sessions）
- [ ] 会话创建（POST /api/sessions）
- [ ] 消息发送（prompt.submit → streaming）
- [ ] 流式响应渲染
- [ ] 消息历史分页加载
- [ ] Markdown 渲染
- [ ] 代码块高亮

### 基础 UI
- [ ] 连接配置页面
- [ ] 会话列表页面
- [ ] 聊天页面
- [ ] 设置页面

## P1: 完善

### 工具与审批
- [ ] approval.pending 事件处理
- [ ] 审批卡片 UI
- [ ] clarify_batch 处理
- [ ] 工具调用结果展示

### 附件
- [ ] staged upload（POST /api/upload）
- [ ] 图片预览
- [ ] 文件下载/预览

### 管理
- [ ] Cron 管理（CRUD）
- [ ] Skills 浏览
- [ ] Memory 查看
- [ ] 模型切换

### 稳定性
- [ ] 后台保活（Android 前台服务）
- [ ] 断线重连 + session.resume
- [ ] 消息队列与插话（steer/redirect）
- [ ] 离线缓存

## P2: 高级

### 手机操控
- [ ] AccessibilityService 屏幕读取
- [ ] 点按/输入
- [ ] 确认机制

### 外观
- [ ] 主题配色
- [ ] 图标选择
- [ ] 桌宠

### 分享
- [ ] 对话导出
- [ ] 分享链接
- [ ] 回放

### 平台
- [ ] iOS 适配
- [ ] 平板/横屏适配
PY