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

桌面脚本固定使用华为测试通道。在手机「电脑 → 本机系统推送」允许通知并检查注册状态。注册成功不等于通知已送达。用 `--no-push` 关闭云推送，设 `ROVE_WINDOWS_NOTIFY=0` 关闭桌面通知。启用通知预览时，摘要可能出现在系统通知栏。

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
