# 从源码构建 Rove

电脑端和手机端可以分开构建。以下命令从仓库根目录执行，Linux 侧以 Ubuntu x86_64 为例。使用 [rustup](https://rustup.rs/) 管理 Rust，仓库固定为 1.94.1。手机端使用 Rust 动态库，不要只把 Flutter 工程导入 IDE 后直接打包。

## 电脑端

```bash
sudo apt install build-essential pkg-config curl git tmux ripgrep unzip clang lld
cargo build --locked -p rove-daemon
```

运行桌面脚本另需 Node.js 22.12+、已登录的 Codex CLI，Grok 配置校验使用 Python 3.11+。默认启动 debug 二进制。要运行 release 版：

```bash
cargo build --release --locked -p rove-daemon
ROVE_DAEMON="$PWD/target/release/rove-daemon" scripts/rove-desktop start --no-push
```

服务数据库与附件默认保存在 `.rove/emulator/`，目录名沿用模拟器入口。不要让两份服务同时使用同一目录。Windows 的 `scripts\Rove.cmd` 默认使用 WSL 的默认发行版，可在 Windows 环境变量中设置 `ROVE_WSL_DISTRO`。在 WSL 内安装 CLI 和工具链。若 Windows 不能访问 WSL 的 localhost，先检查 WSL 的回环转发。

### 服务端在线更新

安装版通过 `rove update --check` 比较本机版本与 `noahlann/rove` 最新稳定版，执行 `rove update` 才安装。`rove auto-update on` 启用 systemd 用户定时器，每天本地午夜起一小时内随机检查一次。默认关闭。用 `rove auto-update status` 查看状态，用 `rove auto-update off` 关闭。通过 `journalctl --user -u rove-update.service -n 50 --no-pager` 查看自动更新日志。

更新器从同一条 GitHub Release 获取 Linux 压缩包和 `SHA256SUMS`。校验依赖 GitHub HTTPS 和仓库发布权限，未提供独立签名。校验失败、任务忙、有待处理请求或受管执行仍在运行时保留原版。重启后通过私有控制接口核对版本和连接状态，失败时恢复旧程序并尝试重启。数据库 schema 变化时请先备份数据，再从新包手动安装。

发布端用 `scripts/package-release.sh` 组合预先构建的 Linux x64、ARM64 服务和 Web 客户端。默认标签为 Cargo 版本 `vX.Y.Z`，仅修订安装包时可指定 `ROVE_RELEASE_TAG=vX.Y.Z+install.N`，其中 N 为递增正整数。包内 `release.json` 记录标签、架构和数据库版本。将两个压缩包与最终的 `SHA256SUMS` 放在匹配标签的 Release 中，再标为最新稳定版。源码安装只跟踪更高的基础版本。

### 电脑名称

电脑服务默认向已认证的客户端提供主机名。在 `.rove/desktop.env` 或启动环境中设置 `ROVE_MACHINE_NAME="书房工作站"`，重启服务后重新连接即可更新。旧配对不需要重新扫码。手机上「我的电脑」每行的菜单可修改本机备注，清空备注会恢复电脑提供的名称。配对时填写的「本机名称」供电脑端识别这部手机。

### 推理与 Fast

手机端在新建会话或「模型与推理」中选择推理强度。可选值使用所连 Codex 的原始名称，包括模型目录返回的 `persistant`。提供 Fast 服务档的模型会显示独立开关。共享会话的更改从下一回合生效，受管会话随下一条新消息提交。关闭 Fast 会清除该会话的服务档覆盖。可用模型和服务档取决于电脑端 CLI 和账号。

## HarmonyOS NEXT

实测组合为 WSL 2、Windows DevEco Studio 26.0.1、HarmonyOS SDK 26 和 CPF-Flutter 3.35.7。先在 DevEco 完成 SDK、ohpm 和签名工具初始化。以下脚本在 WSL 调用 Windows 工具，默认 DevEco 目录是 `C:\Program Files\Huawei\DevEco Studio`。非标准安装需要分别配置 WSL 和 Windows 的 `DEVECO_ROOT`。

```bash
mkdir -p .rove/toolchains
git clone --branch oh-3.35.7-release https://gitcode.com/CPF-Flutter/flutter_flutter.git .rove/toolchains/flutter-ohos-3.35.7
git -C .rove/toolchains/flutter-ohos-3.35.7 switch --detach 299a070f92cd417df51e7b5514aa3bbe94753298
export ROVE_OHOS_FLUTTER="$PWD/.rove/toolchains/flutter-ohos-3.35.7/bin/flutter"
"$ROVE_OHOS_FLUTTER" precache --ohos
(cd apps/mobile && "$ROVE_OHOS_FLUTTER" pub get)
rustup target add aarch64-unknown-linux-ohos
cargo fetch --locked --target aarch64-unknown-linux-ohos
bash scripts/assemble-ohos.sh arm64
node scripts/export-ohos.mjs /mnt/c/Dev/RovePhone arm64
```

最后一条命令会创建并构建一个 Windows 工程。路径必须是**新目录**或脚本此前生成的目录。脚本保留已有工程的签名配置；不要把导出目录放进 Git。想构建 x86_64 模拟器版，使用 `x86_64-unknown-linux-ohos` 目标，将两条打包命令的 `arm64` 换成 `x64`，另选一个输出目录。

1. 在 DevEco 打开导出工程，在「项目结构 → 签名配置」使用自己的开发者账号配置调试签名。示例包名 `com.lan.rove` 不授予任何云服务权限。独立发布时先在 `apps/mobile/ohos/AppScope/app.json5` 设置自己注册的包名，再导出。
2. 重新执行导出命令。在导出工程的 `entry/build/default/outputs/default/` 查找 `entry-default-signed.hap`。首次没有签名配置时，未签名产物不能代替此文件。
3. 用 DevEco 安装到已授权设备，或用 `hdc -t 设备标识 install -r 文件路径`。调试签名与商店发行签名不同。只用相同身份覆盖安装，否则可能需要先备份数据。

脚本使用 Flutter release AOT、Rust release 库和 DevEco debug 宿主。为兼容 OHOS 平台枚举，会在 `.rove/ohos-assemble/` 调整 xterm 的临时副本，不修改系统 Pub 缓存。

### 通知

扫码和聊天不依赖推送。需要 Push Kit 时，在 AppGallery Connect 使用自己的 HarmonyOS 应用开通推送，配置相同包名和签名证书，给服务账号授予推送权限。将服务账号文件放在仓库以外并限制为当前用户可读写。

```bash
chmod 600 "$HOME/.config/rove/huawei.json"
export ROVE_HUAWEI_SERVICE_ACCOUNT="$HOME/.config/rove/huawei.json"
scripts/rove-desktop start
```

桌面脚本默认使用华为测试通道。要正式发送，在 `~/.config/rove/push.env` 设置 `ROVE_PUSH_MODE=production` 并重启桌面服务，确认启动日志显示 `Push Kit: production`。同名环境变量优先；切回测试时用 `test`。模拟器入口（含 `--emulator`）始终使用测试模式。通道按服务生效，不按配对设备区分。

在手机「电脑 → 本机系统推送」允许通知并检查注册状态。注册成功不等于通知已送达。用 `--no-push` 关闭云推送，设 `ROVE_WINDOWS_NOTIFY=0` 关闭桌面通知。启用通知预览时，摘要可能出现在系统通知栏。

**多台电脑**：每台电脑使用独立的服务地址和数据库，不要复制已经配对的数据库，否则电脑身份也会被复制。为每个需要离线提醒的服务配置与手机安装包对应的华为应用，在手机上逐台选择电脑并开启「本机系统推送」。用设备配对登录，管理密钥不能替代设备注册。

新版服务在推送标题中显示电脑短码（例如 `#a1b2c3`），可与切换面板对照。备注保留在本机，点击时按完整电脑身份和通知路由取回详情，不使用短码寻址。未配对或已移除的电脑不能通过通知打开请求。移除离线电脑后还应在电脑端撤销原设备授权。

旧版保存的连接在成功核对电脑身份后升级。超过单个安全存储条目的 8 KiB 容量时，客户端自动分块，写完所有新块后才切换目录。实际可保存的连接数取决于系统可用资源。「全部电脑」下的「全部已读」作用于已接入的电脑。批量清理历史前需要切换到具体电脑。

**多台客户端**同时使用同一台电脑时，每个客户端分别生成并兑换新票据，按需选择只读或控制权限。需要后台通知的每台鸿蒙设备都要单独开启推送。同一台电脑的通知已读、审批结果和历史清理由各客户端共享。管理员可在「工作区与设备」分页查看并撤销指定配对。移除手机本地连接和撤销服务端授权是两项独立操作。

测试消息未到达时，在桌面服务窗口输入 `push`。它只查询本机记录，不发送消息。最多展示 12 条，包含时间、配对代号、业务码和华为 `requestId`。业务码 `80000000` 表示华为受理，不是手机已展示。可在华为开发者中心「推送服务 → [测试消息分析（Beta）](https://developer.huawei.com/consumer/cn/doc/doccenter-capabilities/push-message-analysis)」使用三天内的请求标识和对应设备的 Push Token 查询投递历程。配对代号不是 Token；不要在聊天、日志或工单中泄露 Token。

工作提醒默认请求 `WORK`。桌面入口读取环境变量或 `~/.config/rove/push.env` 的 `ROVE_PUSH_CATEGORY`，环境变量优先。旧模板的 `MARKETING` 会迁移为 `WORK`。请到 AppGallery Connect 的「开发与服务 → 项目 → 增长 → 推送服务 → 配置 → 自分类权益」核对并申请「工作事项提醒」。[华为自分类规则](https://developer.huawei.com/consumer/cn/doc/doccenter-capabilities/push-apply-right)规定，未获相应权益时可能仍按资讯营销处理。服务端只能报告请求类别，无法证明权益已开通。

**通知声音**默认开启，采用系统通知音。桌面脚本启动后，在服务窗口输入 `sound` 查看状态，`sound off` 静音，`sound on` 恢复。管理员也可在「设置与诊断 → 提醒偏好 → 通知声音」修改。设置按电脑保存，对这台电脑发出的新提醒生效，不改变待处理和回合结束提醒开关。请使用同一版服务和客户端；v1.0.0 没有此开关。

- **鸿蒙**：通知栏有消息却没有声音或横幅时，在「电脑 → 系统通知与铃声」查看本机设置，检查通知音量、横幅权限和勿扰模式。启用 Push Kit 后不再重复发布在线本地通知。云端分类和系统策略决定最终提醒方式；API 23 之前的在线本地通知只能通过通知类别控制静音。
- **Windows**：桌面通知使用系统默认提示音。若同时启用浏览器通知，两个渠道可能分别响铃。请检查 Windows 通知设置中的 PowerShell、浏览器和勿扰模式。
- **浏览器**：需允许站点通知。页面保持连接且切到后台时才请求系统提醒。关闭页面后不接收，是否响铃由浏览器和系统决定。
- **Android**：在「电脑」开启「在线系统提醒」并授予通知权限。Android 8 起使用「工作提醒」和「静音提醒」两个通知渠道，可在系统通知设置中查看。仅连接期间有效，未接入离线推送。

## 语音输入

鸿蒙和 Android 新版客户端在可发消息时显示麦克风。打开后按需授予录音权限，单次最长 60 秒。已有的输入法听写仍可直接使用；应用只接收输入法提交的文字，不能取得输入法录音。

- **听写**：鸿蒙使用 Core Speech Kit 中文离线识别；Android 优先选择设备端识别，不支持时由系统识别服务处理，可能需要联网。点「插入草稿」在光标处插入或替换选区，检查文字后再发送。在已取得输入控制权的终端中也可以听写，语音不会自动敲回车。
- **对话朗读**：手动确认发送后，前台朗读当前 Codex 回合的最终答复，最多 400 个字符。可停止朗读或继续说话。切换会话、进入后台会停止，不朗读审批，不自动授权。这里是按回合对话，不是持续开放麦克风的实时通话。
- **附加原音给 Codex（实验）**：在桌面脚本的 `.rove/desktop.env` 设置 `ROVE_CODEX_AUDIO=1`，或在启动服务前设置同名环境变量。只适用于共享 Codex 的新回合。点选后 WAV 作为普通附件上传到电脑并进入草稿，点击发送才交给 Codex。使用 `localAudio`，具体模型可能拒绝音频，失败时不自动重发。此选项不是独立的听写 API，也不会为其他 CLI 启用原生音频。
- **电脑增强（可选）**：在服务环境中将 `ROVE_TRANSCRIBER` 设为可信可执行程序的绝对路径。程序从标准输入读取单声道 16 kHz、16 位小端 PCM WAV，标准输出只写 UTF-8 转写正文（最多 8192 字节），成功退出码为 0。工作进程不继承账号和密钥等环境变量，模型和运行时应由程序自行定位。Rove 不自动安装模型。点「上传电脑增强」才会上传给该程序，请确认其音频处理和留存策略。结果可切回本机，术语校对只合并一致的上下文。

录音上传仅限 HTTPS 或本地回环连接。Android 13 起部分设备可复用系统识别的录音流，不支持时可选「重录原音」。语音功能从 v1.0.1 开始提供，识别效果取决于设备，原音支持取决于模型。

## Android

已构建 ARM64 APK 并校验签名，**未做 Android 真机测试**。现有宿主为 Kotlin，最低 API 24。使用官方 Flutter 3.35.7（不是 OHOS 分支）、JDK 17、Linux Android SDK Command-line Tools 和 NDK。请按本机实际目录设置 `ANDROID_HOME`，在终端确认 SDK 许可。

```bash
export ANDROID_HOME="$HOME/Android/Sdk"
export PATH="$ANDROID_HOME/cmdline-tools/latest/bin:$ANDROID_HOME/platform-tools:$PATH"
sdkmanager "platform-tools" "platforms;android-36" "build-tools;35.0.0" "ndk;27.0.12077973" "cmake;3.22.1"
flutter doctor --android-licenses
flutter doctor -v
bash scripts/build-android.sh
```

脚本准备 Rust 目标 `aarch64-linux-android`，将动态库放到 `jniLibs/arm64-v8a/`，执行 Flutter debug 构建并校验 APK 内的 `librove_ffi.so`。预期文件为 `apps/mobile/build/app/outputs/flutter-apk/app-debug.apk`。此包仅供调试，没有配置发行密钥。Android 暂未接入扫码和云推送提供方；请使用手动连接。

使用 `bash scripts/build-android.sh release` 生成未签名的 `app-release.apk`。使用自己的密钥通过 `apksigner sign` 签名，再执行 `apksigner verify --verbose --print-certs`。官方发行版签名证书的 SHA-256 为 `19bc5dfd86eebac5db58835b9a88eb69d2638711c690f01e10b1be4acc36e02a`。

## iOS

没有 iOS 宿主、签名配置或设备测试，不提供构建步骤。

## Flutter Web

使用官方 Flutter 3.35.7。脚本要求输出路径尚不存在，打包后将静态目录交给电脑端服务。

```bash
rustup target add wasm32-unknown-unknown
cargo fetch --locked --target wasm32-unknown-unknown
ROVE_FLUTTER_BIN="$(command -v flutter)" bash scripts/package-client.sh
ROVE_CLIENT_DIR="$PWD/dist/client" scripts/rove-desktop start --no-push
```

浏览器打开同源的 `/client/`。如需手动登录，可用[本地工作台的启动方式](../apps/web/README.md)设置本次服务的密钥，并同时指定 `ROVE_CLIENT_DIR`。不要把密钥写进 URL。
