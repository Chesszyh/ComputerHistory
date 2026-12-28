# 下载、安装和升级

从 [GitHub Releases](https://github.com/Chesszyh/ComputerHistory/releases/latest) 下载 Apple Silicon（`arm64`）压缩包或 DMG 镜像。系统与工具链要求见 [Package.swift](../Package.swift)，源码构建见 [README](../README.md#构建和验证)。

## 安装与首次启动

解压后运行 `python3 manage-install.py install`，安装器会把应用放到 `~/Applications/ComputerHistory.app`（需要 Python 3）。之后在 Finder 双击打开即可，运行本身不依赖 Python 或 Swift 工具链。

首次启动会弹出独立的授权引导窗口。正文较长时可以滚动，底部按钮始终可见；关掉窗口不会停止后台记录，点“完成”后不再自动弹出。之后随时可在设置窗口（`⌘,`）的「系统授权」页查看或补齐权限：

- **辅助功能**：读取应用界面和交互对象。
- **输入监控**：记录按键、点击、拖拽、滚动与数位板事件。
- **屏幕录制**：只在开启窗口文字识别时需要。

点击“前往授权”会请求系统权限、打开对应设置页并在 Finder 中定位应用；授权完成后点“重新检查”。界面会同时显示后台采集器的真实输入监听状态，因为系统预检通过并不保证后台已经收到事件。辅助功能和输入监控就绪后就能点“开始记录”，采集由独立后台服务托管。权限被撤销或重签应用后，必要时退出并重开应用与采集器。

模型端点和任务模板的配置见[选择模型和任务模板](collector.md#选择模型和任务模板)。如果钥匙串读取异常，点“恢复密钥访问”并在系统弹窗选择“始终允许”；应用会拉起新进程核实读取权限，再重跑失败的生成任务，不需要手工查找路径。

公开包是否经过 Apple Developer ID 签名与公证，以当次 Release 说明为准。本机持久签名不能代替面向其他用户的 Developer ID。未公证包首次打开可能被 Gatekeeper 拦截，确认来源后按 [Apple 的逐程序打开流程](https://support.apple.com/102445)处理；安装器不会关闭 Gatekeeper 或清除隔离属性。

## 升级

解压新版后再次运行 `python3 manage-install.py install`。安装器先校验签名，再停止身份可验证的旧实例，暂存并切换 `.app`，同时更新菜单栏与采集器服务的程序路径；原本已加载的服务会自动恢复，首次安装则不会擅自开始采集。如果中途失败，安装器会回滚旧应用与服务配置并报错。

钥匙串条目由独立的 `computer-history-credentials` 助手访问。普通升级会保留已安装助手：正式证书签名版核对指定签名要求与协议版本；临时签名版之间核对完整签名、助手标识与协议版本，保留旧助手后重封外层签名，避免内容哈希变化触发重复弹窗。如果助手协议发生变化，升级会直接中止，等待显式迁移。手工拖盖 `.app` 会绕过这套保留流程，开发构建也应走安装器更新。

升级保留 `~/.computer-history` 中的历史、配置、请求台账以及钥匙串条目。自定义数据目录请传 `--out /你的数据目录`。其他数据目录中仍在运行或无法验证身份的旧实例需要先停止。

## Homebrew Cask 模板

仓库提供了待发布到 Tap 的 Cask 模板 [packaging/homebrew/computer-history.rb](../packaging/homebrew/computer-history.rb)（限定 `arm64` 与 macOS 13+）。安装时会部署 `ComputerHistory.app` 并链接 `computer-history`、`computer-history-menubar` 到 `PATH`。

需要注意与 `manage-install.py` 的两处差异：

1. **安装位置与登录项**：Homebrew 安装在 `/Applications/ComputerHistory.app`，而 `manage-install.py` 固定在 `~/Applications/ComputerHistory.app`。不要混用两套入口；从 `manage-install.py` 迁到 Homebrew 后，在设置页重切一次「登录时启动菜单栏」即可更新登录项路径。
2. **升级与钥匙串**：执行 `brew upgrade --cask computer-history` 前先运行 `computer-history --stop` 和 `computer-history-menubar --stop`。Homebrew 会直接替换整个 `.app`：Developer ID 正式签名版可延续钥匙串授权，本机临时签名构建仍建议走 `manage-install.py`。`brew uninstall` 默认保留 `~/.computer-history`，只有显式 `--zap` 才会删除本地数据与 LaunchAgent 文件。

## 命令行与卸载

命令行程序位于 `~/Applications/ComputerHistory.app/Contents/MacOS/`（Homebrew 安装则位于 `/Applications/ComputerHistory.app/Contents/MacOS/`）。用 `computer-history --check` 检查权限预检，用 `computer-history --status` 查看后台真实监听与存储状态。外发边界见[隐私说明](privacy.md)。

卸载应用与服务（保留历史、配置与钥匙串）：

```bash
python3 ~/Applications/ComputerHistory.app/Contents/Resources/manage-install.py uninstall
```

若要彻底清除密钥，先在模型设置里移除已保存密钥，再按需手动删除选定的数据目录。

## 构建签名、DMG 与待补外部资源

`scripts/bundle-app.py` 负责将三个可执行文件封装为 `.app`。`scripts/package-release.sh` 提供：

- `--require-signing`：未设置 `CODESIGN_IDENTITY` 时立即失败，避免误产临时签名正式包。
- `--dmg`：生成包含 `ComputerHistory.app` 与 `/Applications` 快捷链接的 UDZO `.dmg`，自动执行 `hdiutil verify` 并输出 SHA-256 校验值。
- `.app` 深度严格验签与临时目录冒烟自检（`--help`、`--version`、`--schema-version`、`diagnose --redact`）。
- 设置 `NOTARY_PROFILE` 时提交公证并装订票据。

以下分发事项依赖仓库外的凭据或实机素材，当前仓库只完成模板和脚本支持，尚未交付对应产物：

- Apple Developer ID 证书签名与公证票据装订；
- Sparkle EdDSA 私钥签发与 appcast 在线更新源托管；
- 面向发布页的真机录屏 GIF / 演示视频。
