# 内置 Web 工作台

轻量工作台随 `rove-daemon` 编译，无需 npm 或开发服务器。以下命令从仓库根目录运行，使用本机临时管理员密钥。仅在私人终端中显示密钥，不要分享打印结果。

```bash
cargo build --locked -p rove-daemon
export ROVE_TOKEN="$(openssl rand -hex 32)"
export ROVE_WORKSPACE_ROOT="$PWD"
export ROVE_DATABASE="$PWD/.rove/local-web/rove.db"
mkdir -p -m 700 .rove/local-web
printf '%s\n' "$ROVE_TOKEN"
target/debug/rove-daemon --codex
```

打开 `http://127.0.0.1:4783/` 并输入密钥。此方式与桌面入口使用不同数据库和端口；不要同时连接同一原生执行来做写入测试。停止服务后执行 `unset ROVE_TOKEN`。

[Flutter Web](../../docs/build.md#flutter-web) 可独立部署到同一服务的 `/client/`。第三方依赖说明见 [vendor](vendor/README.md)。
