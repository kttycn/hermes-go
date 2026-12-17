# Hermes go

Hermes go 是 Hermes Agent 的 Flutter Android 客户端，可在手机上管理连接、查看会话并进行实时对话。

hermes go交流群:1138184536

## 首页截图

<p align="center"><img src="docs/screenshots/21_conn_list_light.png" width="80%" alt=""/></p>
<p align="center"><img src="docs/screenshots/23_sessions_light.png" width="80%" alt=""/></p>
<p align="center"><img src="docs/screenshots/24_chat_light.png" width="80%" alt=""/></p>

## 功能

- 多连接管理：登录、编辑、删除，显示在线状态、实时时延和服务端 Hermes 版本号。
- 连接不通时在对应卡片内提示，2 秒后自动消失。
- 会话清单、消息缓存与输入草稿。
- 会话实时同步，展示流式回复、推理过程和工具调用。
- 聊天状态栏两行：第一行为模型与实时时延；第二行为上下文大小、上下文水位、缓存命中率和 token/sec。
- 消息文字可选择、复制，文本选择菜单支持中文。
- 断链自动重连与前后台保活，后台保持连接 5 分钟。
- 深色、浅色双主题与中文本地化。

## 使用说明

### 一、启动 Hermes Dashboard

hermes-go 客户端通过 HTTP 连接到 Hermes Agent 的 Dashboard 服务（默认端口 9119）。使用前需要先在主机上启动 Dashboard。

**启动命令：**

```bash
hermes dashboard --host 0.0.0.0 --port 9119 --no-open --skip-build
```

- `--host 0.0.0.0`：监听所有网络接口，允许局域网内手机访问。
- `--port 9119`：Dashboard 监听端口（与客户端连接表单中的端口一致）。
- `--no-open`：启动后不自动打开浏览器。
- `--skip-build`：跳过前端构建，加快启动速度（前端已构建时使用）。

启动成功后，在手机端可通过 `http://<主机IP>:9119` 访问 Dashboard。

### 二、设置账号密码

Dashboard 使用 Basic Auth 登录。账号密码配置在主机上的配置文件中：

**配置文件路径：** `C:\Users\admin\AppData\Local\hermes\config.yaml`

在配置文件中设置 `basic_auth.password_hash`，值为 **scrypt 哈希**，非明文密码：

```yaml
basic_auth:
  username: admin
  password_hash: <scrypt哈希值>
```

**设置密码的方式：**

1. 使用 hermes 命令行工具生成哈希并写入配置：

```bash
echo '新密码' | hermes dashboard password --username admin --password-stdin
```

该命令会自动计算 scrypt 哈希并写入 config.yaml 的 `basic_auth.password_hash`。

2. **重要：修改配置后必须重启 Dashboard 进程**。Dashboard 在启动时加载一次密码哈希，运行期间不会重新读取。改完 config.yaml 后需停止当前 dashboard 进程并重新执行启动命令。

**在客户端中填写：** 连接编辑页的「用户名」和「密码」字段分别填入上述设置的用户名和密码。登录失败时客户端会显示友好的中文错误提示，不会暴露原始异常信息。

### 三、获得 API Server 密钥

API Server 密钥用于**会话置顶同步**功能。客户端通过 8642 端口的 API Server 写入置顶/取消置顶操作，需要携带此密钥进行 Bearer 鉴权。

**获取方式：** 在主机的 `.env` 环境变量文件中查找 `API_SERVER_KEY`：

```bash
# 主机 .env 文件
API_SERVER_KEY=<你的密钥值>
```

**在客户端中填写：** 连接编辑页的「API Server 密钥（置顶同步需要）」字段填入此值。如果不填写，客户端仍可正常聊天和查看会话，但**置顶操作无法同步到 Desktop**（会话置顶写入会被 API Server 拒绝）。

## 前后台与网络

- **前台**：应用在前台时保持实时连接，流式回复持续推送。
- **后台**：应用进入后台后，连接保持 5 分钟后自动断开，节省电量。
- **恢复前台**：重新回到前台时立即重连，会话状态自动恢复。
- **断链重连**：网络中断后自动尝试重连，恢复后无需手动操作。

## 版本规则

界面展示版本采用「日期 + 当日 build 序号」，例如 `20261203build1`，显示在连接界面的「Hermes go」标题旁。`pubspec.yaml` 中的 `1.0.0+1` 仍作为 Flutter 内部版本，不随展示版本修改。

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
flutter build apk --release --dart-define=APP_VERSION=20261203build1
```

## 许可证

MIT License
