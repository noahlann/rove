# Rove 客户端

[平台与构建](../../docs/build.md) · [开发验证](../../CONTRIBUTING.md)

- `lib/main.dart` 启动实际连接页面。`lib/features/live/` 实现会话、请求、文件、通知与终端。`lib/data/demo_repository.dart` 仅供演示和测试，连接失败时不会自动切换数据源。
- `lib/core/` 负责网络与视图控制。原生客户端先加载 `librove_ffi.so`，浏览器从同源目录加载 `rove_core.wasm`。两者都使用 Rust 处理事件顺序和状态投影。
- `lib/native/` 定义 Flutter 与原生平台的通道，HarmonyOS 和 Android 宿主分别位于 `ohos/` 和 `android/`。不要提交本机的签名配置。

构建前请选对 Flutter 工具链。鸿蒙使用 CPF-Flutter 分支，Android 和 Web 使用上游 SDK。切换工具链后重新执行 `flutter pub get`。
