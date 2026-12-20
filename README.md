<img src="Relay.svg" width="88" alt="Relay">

# CodexProxy Portable v1.4.0

Windows 商店版 Codex 的个人代理启动器。使用已有的本机 HTTP 或混合代理，仅为启动的进程设置代理变量。非官方工具，不提供代理服务。

## 桌面状态窗口

双击「Codex 代理版」可以看到检测进度和结果。若 Codex 已运行，状态窗口提供「关闭提示」和「重启并重载代理」。重启会中断当前任务，请先保存工作。确认框默认选「否」。

已有安装可解压新版到固定目录，再用 Create-Shortcut.cmd 更新快捷方式。手动指定过代理端口的用户请保留原 port.txt 设置。

## 在新电脑使用

1. 从 [Releases](https://github.com/littletang404/CodexProxy-Portable/releases/latest) 下载便携 ZIP，解压到固定目录。保留整个文件夹。
2. 打开可信的本机代理，运行 `Check.cmd`，核对监听进程及 HTTPS 检查结果。
3. 双击 Create-Shortcut.cmd 生成桌面「Codex 代理版」，以后使用这个图标启动。

若未开启 Windows 手动代理，请将 port.txt 中的 auto 改成本机 HTTP 或混合端口号。重启前保存工作，已有连接不代表所有请求均走代理。下载的脚本可能受 Windows 安全策略限制，请先核对来源和校验值。

详见[使用说明](使用说明.md)。桌面图标为本项目原创设计，矢量源文件见 [Relay.svg](Relay.svg)。
