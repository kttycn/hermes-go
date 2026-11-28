# hermes-go — Hermes Agent 手机客户端

> 参照 [dsh-Go](https://github.com/ccch1mneyyy/dsh-Go) 架构，为 Hermes Agent 打造的手机远程客户端。

## 目标

- 远程连接 Hermes Agent（Dashboard WebSocket + REST API）
- 浏览和写入已有会话（解决 Ares 的权限限制）
- 流畅的聊天体验（流式响应、消息队列、插话）
- 工具审批、附件、Cron/Skills/Memory 管理
- Android 优先，iOS 后续

## 目录结构

```
hermes-go/
├── feasibility.md          # 可行性分析
├── key-capabilities.md     # 关键能力清单
├── README.md               # 项目说明
├── app/                    # Flutter 应用
│   ├── lib/                # Dart 源码
│   ├── android/            # Android 原生
│   └── ios/                # iOS 原生
├── packages/
│   ├── hermes_client/      # Hermes Gateway WS + REST 客户端
│   └── hermes_remote/      # 远程连接管理
└── docs/                   # 文档
```

## 快速开始

（待 Flutter 环境就绪后填充）

## 许可证

待定
PY