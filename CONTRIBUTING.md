# 参与 Rove

一个能复现的例子比一大段日志更有用。欢迎提交小范围修复、设备兼容记录和使用文档。

## 报告问题

写明电脑系统、手机系统、CLI 版本和连接方式。举例：「共享 Codex，打开已有会话，往上滑两屏，在电脑发送一条消息，手机被拉回底部」。说明预期和实际结果。截图前请隐藏工作目录、命令内容、账号、二维码和通知。

不要在公开 Issue 中报告包含敏感细节的安全问题。请使用 [GitHub 私密报告](https://github.com/noahlann/rove/security/advisories/new)。

## 提交改动

从 main 开分支，一次解决一个问题。PR 中写清复现方法、改动理由、验证环境和未覆盖的平台。界面改动请用示例数据附前后截图。不要提交本地服务配置、日志、数据库、签名或打包产物。

- Rust 负责会话顺序、持久化与权限边界，Flutter 负责交互和临时界面状态。不要用历史恢复冒充连接现有进程。
- 修改请求处理时，覆盖重复提交、断线和请求失效。数据库升级追加迁移，不改已执行的 SQL。
- 推送、上传和真实模型调用请使用自己的测试环境。单元测试不应依赖私有账号。

## 本地验证

根据改动选择相关测试。以下例子在安装官方 Flutter 3.35.7 的 Linux 电脑上运行：

```bash
cargo test --locked -p rove-core
cargo build --locked --release -p rove-ffi
cd apps/mobile
flutter pub get --enforce-lockfile
flutter analyze lib test
flutter test test/chat_widgets_test.dart test/image_viewer_test.dart test/live_client_test.dart \
  --dart-define=ROVE_NATIVE_LIBRARY="$(realpath ../../target/release/librove_ffi.so)"
```

PR 中请区分模拟器、控件测试和真实设备。提交代码即表示同意按本仓库的 [MIT 许可证](LICENSE) 分发该贡献。第三方资源需附来源与再分发许可。
