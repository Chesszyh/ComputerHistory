cask "computer-history" do
  version "0.8.0"
  # 正式发布到 Homebrew Tap 时，请替换为对应 GitHub Release DMG 的实际 SHA-256。
  sha256 :no_check

  url "https://github.com/Chesszyh/ComputerHistory/releases/download/v#{version}/ComputerHistory-v#{version}-macos-arm64.dmg"
  name "ComputerHistory"
  desc "Local-first macOS activity recorder with timeline, insights, and optional summaries"
  homepage "https://github.com/Chesszyh/ComputerHistory"

  depends_on arch: :arm64
  depends_on macos: ">= :ventura"

  app "ComputerHistory.app"
  binary "#{appdir}/ComputerHistory.app/Contents/MacOS/computer-history"
  binary "#{appdir}/ComputerHistory.app/Contents/MacOS/computer-history-menubar"

  uninstall launchctl: [
    "xyz.chesszyh.computerhistory.menubar",
    "xyz.chesszyh.computerhistory.collector",
  ]

  zap trash: [
    "~/.computer-history",
    "~/Library/LaunchAgents/xyz.chesszyh.computerhistory.menubar.plist",
    "~/Library/LaunchAgents/xyz.chesszyh.computerhistory.collector.plist",
  ]

  caveats <<~EOS
    升级说明：
    - 使用 Homebrew 安装时应用位于 #{appdir}/ComputerHistory.app；仓库内置安装器 manage-install.py 默认安装到 ~/Applications/ComputerHistory.app。两者不要混用。
    - 执行 `brew upgrade --cask computer-history` 前，请先运行 `computer-history --stop` 和 `computer-history-menubar --stop`，以免运行中进程仍持有旧程序。
    - Homebrew 会卸载并替换整个 .app，不会执行 manage-install.py 的密钥助手保留逻辑。Developer ID 正式签名版升级后可延续钥匙串授权；本机临时签名或自签名构建请继续使用 `python3 manage-install.py install` 保留已授权的 `computer-history-credentials`。
    - 若此前通过登录项固定指向 ~/Applications/ComputerHistory.app，切换为 Homebrew 后请在设置页重新切换一次「登录时启动菜单栏」以更新登录项路径。
    - `brew uninstall --cask computer-history` 仅卸载应用与登录服务，会保留 ~/.computer-history；只有显式执行 `--zap` 才会删除本地历史与 LaunchAgent plist。
  EOS
end
