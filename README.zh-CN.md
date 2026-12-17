<p align="center"><img src="design/assets/rove-icon.png" alt="Rove" width="88"></p>
<h1 align="center">Rove</h1>
<p align="center"><a href="README.md">English</a> · <strong>简体中文</strong></p>
<p align="center">电脑跑着 CLI，手机接着看、接着改。</p>
<p align="center">
  <a href="#快速开始">快速开始</a> ·
  <a href="docs/build.md">构建客户端</a> ·
  <a href="CONTRIBUTING.md">参与共建</a> ·
  <a href="LICENSE">MIT</a>
</p>

离开工位才发现，刚才交给 Codex 的任务一直停在一个问题上。打开 Rove，就能看到它改了哪些文件、在等什么。读完 Diff，回一句话，电脑上的那轮任务继续执行。

Rove 是一个自托管的 CLI 客户端。电脑端服务连接本机的 Agent，手机通过 HTTPS 和 WebSocket 访问它。仓库、工具和模型登录凭据留在电脑上，手机不需要另配模型密钥。电脑需要保持开机且网络可达。

## 在手机上看一次改动

| 选中工作区里的会话 | 展开文件改动 | 对照回归结果 |
| :---: | :---: | :---: |
| [![会话列表](docs/screenshots/sessions.jpg)](docs/screenshots/sessions.jpg) | [![分页组件的行级差异](docs/screenshots/diff.jpg)](docs/screenshots/diff.jpg) | [![表格和代码块](docs/screenshots/chat.jpg)](docs/screenshots/chat.jpg) |

HarmonyOS 真机截图，使用隔离的示例数据。这里修的是搜索结果为空时出现的 `1 / 0`。展开文件可以直接看改动；往上翻时，新输出会留在下方，点「最新输出」才回到底部。

## 能做什么

- **接着工作**：查看当前、历史和归档会话，指定工作区新建任务。共享 Codex 支持跟随已有执行；模型、推理强度、Plan 和 Goal 取决于连接的 CLI 能力。
- **看清再决定**：阅读 Markdown、代码、图片和文件差异，发送文字或附件，回答问题、批准或拒绝请求。过期通知不能授权已经结束的请求。
- **在同一页继续对话**：点击「更早的记录」向上翻页，草稿留在输入框里。输入 `/` 查看当前会话支持的操作；共享 Codex 空闲时可用 `/compact` 压缩上下文。手机端还可[听写或朗读答复](docs/build.md#语音输入)。
- **离开聊天页**：在「待处理」查看结果摘要，标为已读或清理历史。支持 HarmonyOS Push Kit、Windows 桌面提醒，以及 Android 和浏览器在线提醒。可[单独关闭通知声音](docs/build.md#通知)，保留通知栏消息。
- **其他 CLI**：Claude Code、Grok 可通过本机 Hook 报告活动，通过 tmux 查看或控制终端。读取记录、从历史恢复和连接仍在运行的终端是三种不同操作。

## 快速开始

从 [GitHub Releases](https://github.com/noahlann/rove/releases/latest) 下载对应架构的服务端和手机端。服务端包内含 Web 客户端，无需 Rust 或 Flutter。使用预编译包仍需 Node.js 22.12+ 和已配置的 Codex CLI。

### 安装为后台服务

在带有 `rove` 入口的 Linux x64 / ARM64 包中，以平时运行 Codex 的用户进入解压目录。需要可用的 `systemctl --user`。把项目目录和 HTTPS 地址换成自己的，转发配置见下方第 2 步。

```bash
./rove install --workspace "/absolute/path/to/project" --origin https://rove.example.com --name "Studio"
export PATH="$HOME/.local/bin:$PATH"
rove status
rove pair
```

所有安装参数均可省略。默认等待共享 Codex，启动电脑上的 Codex 后用 `rove status` 确认 `shared_codex` 和 `history=true`。每台电脑各用一个可访问的地址。设置地址后用 `rove pair` 生成只读码，需要交互权限用 `rove pair --control`。二维码五分钟内有效，只可使用一次。

用 `rove config` 查看配置。编辑 [服务配置示例](config/service.env.example) 对应的 `~/.config/rove/desktop.env` 后执行 `rove restart`。留空工作区会使用独立的空目录。推送仍读取 `~/.config/rove/push.env`。日常管理用 `rove start`、`rove stop`、`rove logs`。卸载前先移除自行安装的 Hook，再运行 `rove uninstall`，配置和 `~/.local/share/rove/desktop` 下的配对与数据库会保留。

服务随 systemd 用户管理器启动。WSL 需要启用 systemd，安装器不会设置 Windows 登录启动或保活。已有手写服务会保留。前台启动的数据库位于原目录的 `.rove/emulator`，与安装版独立，切换方式前先停止旧实例，新数据库需要重新配对。旧版发行包可用下方前台命令。

### 服务端在线更新

适用于 `rove install` 安装的 Linux / WSL 用户服务，需要 GNU tar 和 `flock`。旧版命令里没有 `update` 时，先在支持更新的新包中执行一次 `./rove install`，这一步会重启服务。

```bash
rove update --check       # 只比较本机版本与 GitHub 最新稳定版
rove update               # 校验并安装新版，保留配置、配对和数据库
rove auto-update on       # 开启每日自动更新，默认关闭
rove auto-update status   # 查看开关和下次运行时间
rove auto-update off      # 关闭自动更新
```

更新会短暂断开客户端。共享 Codex 正忙、有待处理请求或连接异常时会暂缓，自动更新在下个周期重试。`managed` 和 `auto` 模式请等任务结束后依次执行 `rove stop`、`rove update`、`rove start`。自动更新跳过已停止的服务。校验、回退和日志见[更新说明](docs/build.md#服务端在线更新)。

### 1. 前台启动电脑端

使用安装版可跳过这一步。旧版预编译包解压后，设置 `ROVE_WORKSPACE_ROOT` 为已有项目的绝对路径，运行 `scripts/rove-desktop start --no-push`。

推荐 Linux 或 Windows + WSL 2。需要 Git、Rust（使用 rustup 读取仓库的工具链版本）、C 编译工具、Node.js 22.12+，以及已登录、可运行 `codex app-server` 的 Codex CLI。以下命令在 Linux 或 WSL 内执行。

```bash
git clone https://github.com/noahlann/rove.git
cd rove
cargo build --locked -p rove-daemon
export ROVE_WORKSPACE_ROOT="$PWD"
scripts/rove-desktop start --no-push
```

首次运行以 Rove 自己的仓库为工作区。要换项目，把 `ROVE_WORKSPACE_ROOT` 改成已有目录的绝对路径。另开一个终端执行 `curl -fsS http://127.0.0.1:19527/health`，返回的 `service` 应为 `rove`。

默认优先使用已有的 Codex 控制套接字；找不到时启动受管的 app-server。只想连接原来的执行，可在启动前设 `ROVE_CODEX_MODE=shared`，没有共享服务时会明确报错。

### 2. 让手机连上电脑

准备一个手机能访问的 HTTPS 地址，通过自己的反向代理或隧道转发到电脑的 `127.0.0.1:19527`，保留 WebSocket 升级和认证头。Rove 不提供公共中转服务。不要直接把本地 HTTP 端口暴露到公网。

安装版配置好地址后执行 `rove pair`。以下操作只适用于前台版。先在运行服务的窗口输入 `quit`，再用实际域名替换下面的示例地址：

```bash
export ROVE_PUBLIC_ORIGIN=https://rove.example.com
scripts/rove-desktop start --no-push
```

也可以按 [配置示例](config/desktop.env.example) 在本地创建 `.rove/desktop.env`，环境变量优先。Windows 可用 `scripts\Rove.cmd` 启动 WSL 服务。

1. 在服务窗口输入 `qr` 生成只读邀请。需要发送消息、操作终端或审批时，输入 `control`。
2. 在[自行构建的鸿蒙客户端](docs/build.md#harmonyos-next)选择「扫码配对」，核对地址和权限，再确认。二维码仅能使用一次，五分钟后失效。
3. 进入「会话」。如需添加项目，在电脑服务窗口输入 `workspace /absolute/path/to/project`，然后在手机刷新工作区。

只把控制权限授予可信设备。配对二维码相当于短期凭据，不要把它放进工单或录屏。

### 多台手机和电脑互联

从 v1.0.2 起，一部手机可以同时连接多台电脑，每台电脑也可以配对多部手机。

在每台电脑上独立运行 Rove，每次配对使用新的单次邀请。手机点左上角电脑名，选「添加电脑」，扫码或手动输入票据，勾选「安全保存连接」。可按备注、地址或短码搜索电脑，也可以调整顺序、设为默认或移除连接。

新版两端均不按台数限制配对。实际容量取决于设备的安全存储、内存和网络。每份配对单独授权，撤销其中一份不会断开其他设备。会话、审批和通知已读状态由所属电脑上的各客户端共享。

选「全部电脑」能按时间查看各台电脑的会话、历史、请求和通知。打开已有会话时，操作发往它所属的电脑；新建会话或接回终端时，先选执行电脑。电脑暂时离线时，其他连接仍然可用。

鸿蒙后台提醒需要[逐台配置 Push Kit](docs/build.md#harmonyos-next)。切换当前电脑不会关闭其他电脑的推送。Android 暂只有在线系统提醒，Web 只连接当前站点。

### 3. 按需接入其他 CLI

```bash
scripts/rove-desktop hooks status
scripts/rove-desktop hooks install claude
scripts/rove-desktop cli claude
```

终端接入需要 tmux。可把 `claude` 换成 `grok` 或 `codex`。安装提醒 Hook 会备份当前用户的 CLI 配置，重启 CLI 后根据原生提示启用；卸载用 `scripts/rove-desktop hooks remove claude`。提醒 Hook 不会自动批准请求，也不能把独立运行的终端变成 tmux 会话。

## 构建与平台

| 平台 | 当前状态 |
| --- | --- |
| HarmonyOS NEXT | Release 提供 ARM64 真机和 x64 模拟器的未签名 HAP，安装前需自行签名。此前在真机调试签名版验证过配对、会话、Diff、追加输出和图片横屏缩放。Push Kit 需使用自己的应用身份与服务账号。 |
| Android | ARM64 APK，Android 7.0 起。已完成 release 构建与签名校验，**未进行 Android 真机测试**。暂用手动连接。 |
| iOS | **未提供 iOS 宿主，未进行 iOS 构建或真机测试。** |
| Web | 电脑端内置轻量工作台。Flutter Web 需另行打包，入口为 `/client/`。 |
| Windows | 通过 WSL 启动服务，可接收桌面通知；没有原生 Windows 执行后端。 |

```bash
# 在准备好对应 SDK 后，从仓库根目录执行
bash scripts/assemble-ohos.sh arm64   # 生成鸿蒙 AOT 和 Rust 库，随后用 DevEco 打包签名
bash scripts/build-android.sh         # 构建 Android ARM64 调试包
```

完整工具链、签名、推送配置和构建步骤见 [构建指南](docs/build.md)。

## 技术栈

| 部分 | 实现 |
| --- | --- |
| [电脑端服务](crates/rove-daemon) | Rust、Tokio、Axum；通过 REST 和 WebSocket 提供会话、请求、文件和终端操作 |
| [存储](crates/rove-store) | SQLite；保存会话状态、命令回执和通知记录 |
| [会话同步](crates/rove-core) · [跨端接口](crates/rove-ffi) | Rust 处理事件顺序和状态更新；移动端通过 C ABI，浏览器通过 WebAssembly 调用 |
| [客户端](apps/mobile) | Flutter / Dart；ArkTS 和 Kotlin 处理系统通知、凭据存储与文件选择等平台能力 |

## 参与共建

欢迎提交 [Issue](https://github.com/noahlann/rove/issues) 或 Pull Request。反馈会话不同步时，请说明 CLI 版本、接入方式，以及问题出现在电脑还是手机。不要贴原始会话、连接密钥或带个人信息的截图。复现和测试约定见 [贡献指南](CONTRIBUTING.md)。

## 开源协议

Rove 采用 [MIT 许可证](LICENSE)。随附的[字体](apps/mobile/assets/fonts/README.md)和 [Web 依赖](apps/web/vendor/README.md)保留各自的许可证。
