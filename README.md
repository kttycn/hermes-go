# Hermes go

Hermes go 是 Hermes Agent 的 Flutter Android 客户端，可在手机上管理连接、查看会话并进行实时对话。

## 功能

- 多连接管理：登录、编辑、删除，显示在线状态、实时时延和服务端 Hermes 版本号。
- 连接不通时在对应卡片内提示，2 秒后自动消失。
- 会话清单、消息缓存与输入草稿。
- 会话实时同步，展示流式回复、推理过程和工具调用。
- 聊天状态栏两行：第一行为模型与实时时延；第二行为上下文大小、上下文水位、缓存命中率和 token/sec。
- 消息文字可选择、复制，文本选择菜单支持中文。
- 断链自动重连与前后台保活，后台保持连接 5 分钟。
- 深色、浅色双主题与中文本地化。

## 版本规则

界面展示版本采用「日期 + 当日 build 序号」，例如 `20261202build3`，显示在连接界面的「Hermes go」标题旁。`pubspec.yaml` 中的 `1.0.0+1` 仍作为 Flutter 内部版本，不随展示版本修改。

## 构建

运行环境：Flutter stable、Android API 21+。

在 git-bash 中执行发布脚本：

```bash
./tool/build_release.sh
```

脚本自动递增当日 build 号，构建 APK，并将带版本号的产物复制到 `deliverables/`、项目根目录及 Flutter APK 输出目录，同时更新兼容文件名 `hermes-go-1.0.0.apk`。

也可以手动构建并指定展示版本：

```bash
flutter pub get
flutter build apk --release --dart-define=APP_VERSION=20261202build1
```

## 许可证

MIT License
