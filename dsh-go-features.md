# dsh-Go 功能总结与 hermes-go 同步支持清单

## dsh-Go 核心功能（按 README）

### A. 运行模式
| # | 功能 | 说明 |
|---|------|------|
| 1 | 本机运行 | 内置 Linux 环境（PRoot），免 Root/免 Termux，安装 Ubuntu + Node.js + DSH 引擎 |
| 2 | 远程连接 | SSH 或 DSHarness Remote 协议连接电脑/服务器上的 DSH |
| 3 | 连接切换 | 本机/远程一键切换，停在同一段对话 |

### B. 聊天与交互
| # | 功能 | 说明 |
|---|------|------|
| 4 | 模型切换 | 切换不同模型 |
| 5 | 发送图片 | 图片附件 |
| 6 | 语音输入 | 语音转文字 |
| 7 | 工具审批 | 处理工具审批和提问 |
| 8 | 插话/打断 | 生成中排队消息，随时「立即发送」 |
| 9 | 过程折叠 | 做完的过程折叠成一行 |
| 10 | 网页版切换 | 原生界面 ↔ 网页版一键切换，停在同一段对话 |
| 11 | 聊天界面 | 原生 UI + Markdown 渲染 |

### C. 插件与扩展
| # | 功能 | 说明 |
|---|------|------|
| 12 | 插件界面 | 原生工具卡、表单、面板 |
| 13 | 插件管理 | 开关插件 |
| 14 | SDK/教程 | 插件开发 SDK 和示例 |

### D. 手机操控
| # | 功能 | 说明 |
|---|------|------|
| 15 | 屏幕读取 | 读取屏幕内容 |
| 16 | 点按/输入 | 远程操控手机 |
| 17 | 确认机制 | 三档确认，敏感操作交还用户 |
| 18 | 无障碍权限 | Android 无障碍服务 |

### E. 分享与外观
| # | 功能 | 说明 |
|---|------|------|
| 19 | 分享卡 | 回复一键做成分享卡 |
| 20 | 对话回放 | 整段对话生成链接，浏览器回放，端到端加密 |
| 21 | 导出 | 导出对话 |
| 22 | 主题配色 | 六套主题色，跟随壁纸或自选 |
| 23 | 桌面图标 | 四款桌面图标，三种功能图标风格 |
| 24 | 桌宠 | Deepy 小鲸鱼和鲸娘，App 外显示 |
| 25 | 横屏/平板 | 侧栏常驻，内容居中 |
| 26 | 中英文切换 | 全部界面支持英文 |

### F. 系统
| # | 功能 | 说明 |
|---|------|------|
| 27 | 后台保活 | 省电策略提醒，直达放行设置 |
| 28 | 匿名统计 | 默认开启，可关闭 |
| 29 | 数据与权限 | 模型请求发给配置的提供方 |

---

## hermes-go 同步支持清单

### P0: MVP 必须（对应 dsh-Go 的 A+B 核心）

| dsh-Go 功能 | hermes-go 对应 | Hermes 能力 | 优先级 |
|-------------|---------------|-------------|--------|
| 远程连接 | Dashboard WS 单通道连接 | /api/ws + ws-ticket | P0 |
| 聊天界面 | 原生聊天 UI + Markdown | prompt.submit + streaming | P0 |
| 模型切换 | 模型选择器 | session model lock / config | P0 |
| 发送图片 | 图片附件 | staged upload → @file: ref | P0 |
| 工具审批 | 审批卡片 | approval.pending 事件 | P0 |
| 会话列表 | 会话列表 + 分页 | GET /api/sessions | P0 |
| 会话恢复 | 断线重连 + session.resume | runtime_id 绑定 | P0 |
| 中英文切换 | i18n | Flutter intl | P0 |

### P1: 完善（对应 dsh-Go 的 C+D+E 核心）

| dsh-Go 功能 | hermes-go 对应 | Hermes 能力 | 优先级 |
|-------------|---------------|-------------|--------|
| 插件界面 | 工具卡/表单/面板 | tool results + approval cards | P1 |
| 手机操控 | AccessibilityService | 屏幕读取/点按/输入 | P1 |
| 主题配色 | 6+ 主题色 | Flutter theme | P1 |
| 分享卡 | 回复分享 | 导出/分享 | P1 |
| 对话回放 | 分享链接 | 端到端加密链接 | P1 |
| 横屏/平板 | 自适应布局 | Flutter responsive | P1 |
| 后台保活 | 前台服务 | Android foreground service | P1 |
| 语音输入 | 语音转文字 | STT 集成 | P1 |
| 过程折叠 | 工具调用折叠 | tool group collapse | P1 |
| 插话/打断 | 消息队列 + steer | prompt.submit queued/steer | P1 |

### P2: 高级（对应 dsh-Go 的 D+E+F 扩展）

| dsh-Go 功能 | hermes-go 对应 | Hermes 能力 | 优先级 |
|-------------|---------------|-------------|--------|
| 桌宠 | Deepy/鲸娘 | ❌ Hermes 无此功能 | P2 (可选) |
| 桌面图标 | 多款图标 | Flutter launcher icons | P2 |
| Cron 管理 | Cron CRUD | /api/cron/jobs | P2 |
| Skills 管理 | Skills 浏览/安装 | /api/skills | P2 |
| Memory 管理 | Memory 事实查看 | /api/memory | P2 |
| 文件浏览器 | 远程文件打开 | session.attach_file + 预览 | P2 |
| Projects 管理 | 项目管理 | /api/projects | P2 |
| Activity 追踪 | 活动面板 | turn tracking | P2 |
| iOS 适配 | iOS 版本 | Flutter iOS | P2 |
| 导出对话 | 导出 | 会话导出 | P2 |

### Hermes 独有功能（dsh-Go 没有，hermes-go 需要支持）

| 功能 | 说明 | 优先级 |
|------|------|--------|
| 多 Profile | 切换 Hermes profile | P1 |
| Skills 系统 | 浏览/安装/管理 skills | P2 |
| Memory 系统 | 查看/编辑记忆事实 | P2 |
| Cron 调度 | 定时任务管理 | P2 |
| MCP 服务器 | MCP 工具管理 | P2 |
| 终端命令 | 远程执行命令 | P2 |
| 会话 Fork | 分叉会话 | P2 |
| 会话压缩 | 自动/手动压缩 | P2 |
| 审批模式 | yolo/smart/manual | P1 |
| 多平台网关 | Telegram/Discord 等 | P3 (仅查看) |

---

## 关键结论

1. **hermes-go 应该同步 dsh-Go 的 P0+P1 功能**（聊天、模型切换、图片、审批、主题、分享、横屏、后台保活、语音、插话、过程折叠）
2. **hermes-go 需要额外支持 Hermes 独有能力**（Skills、Memory、Cron、MCP、多 Profile、终端、会话 Fork/压缩）
3. **手机操控（AccessibilityService）** 是 dsh-Go 的亮点，hermes-go 应同步支持
4. **桌宠** 是 dsh-Go 的特色但非核心，hermes-go 可选支持
5. **iOS 适配** 放在 P2，Android 优先

## 开发优先级排序

```
P0 (MVP, 2-3周): 连接 + 聊天 + 模型切换 + 图片 + 审批 + Markdown + i18n
P1 (完善, 2-3周): 工具卡 + 附件 + 消息队列 + 主题 + 分享 + 后台保活 + 语音 + 手机操控
P2 (高级, 2-4周): Cron + Skills + Memory + 文件浏览器 + Projects + iOS + 桌宠
```
PY
echo "written"