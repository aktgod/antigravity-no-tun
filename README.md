# Antigravity No-TUN (Zero-Intrusion Plugin)

一个**零改盘、零后台驻留、零 UI 冲突**的 Antigravity Windows 免 TUN 启动插件与脚本工具。

## 为什么需要它？

Antigravity 2.x（Desktop / Hub）采用 **Electron 前端 + Go 语言服务后端（`language_server.exe`）** 双进程架构：
- Electron 前端支持读取 Windows 系统代理或 PAC 脚本；
- 但 Go 后端 `language_server.exe` 在 Windows 原生环境下**不读取 Windows 系统代理和 PAC**，仅识别 `HTTP_PROXY` / `HTTPS_PROXY` / `ALL_PROXY` 进程级环境变量。

在不希望开启全局 TUN 虚拟网卡、也不希望配置系统级全局代理环境变量污染其他软件的场景下，本工具通过**进程级无黑窗 `.vbs` 启动器**，仅对 Antigravity 进程树精准注入代理与启动参数。

## 设计红线（对比重型改盘 / DLL 劫持插件）

- **绝不修改 `app.asar`**：官方任意版本自动更新均不会失效或白屏。
- **零 DLL 劫持 / 零跨进程注入**：纯标准环境变量与 Chromium 启动参数，避免杀软/EDR 误报。
- **零开机自启 / 零后台驻留**：不写入注册表 `Run`，不运行任何常驻守护进程。
- **零凭证读取 / 零自动外发请求**：不碰 OAuth Token、不读客户端 SQLite，仅在手动执行 `-Action test` 时测试连通性。
- **零 UI 侵入**：不修改 Antigravity 任何原生侧栏、输入框或按钮，与 `usage-monitor` 等插件完全兼容。

## 工作原理

1. 生成进程级无黑窗 `.vbs` 启动器（`%LOCALAPPDATA%\AntigravityNoTun\launch-antigravity-no-tun.vbs`）与配置文件（`%LOCALAPPDATA%\AntigravityNoTun\config.json`），仅对本次启动的 `Antigravity.exe` 及其子进程（`language_server.exe` 等）注入：
   - `HTTP_PROXY` / `HTTPS_PROXY` / `ALL_PROXY`（大小写完整，自动将 `socks5h://` 规范化为 `socks5://` 以兼容 Go 后端）
   - `NO_PROXY`（逗号分隔，强制保留 `localhost,127.0.0.1,::1` 及局域网段，保护前后端本地 RPC）
   - `NODE_USE_ENV_PROXY=1`（开启 Node.js 22+ 原生环境变量代理支持）
   - 清除 `ELECTRON_RUN_AS_NODE`
   - Chromium 启动参数 `--proxy-server="..."` 与 `--proxy-bypass-list="..."`（分号分隔）
   - 自动继承常规快捷方式中的 `--remote-debugging-port=0`（保住 `usage-monitor` 等依赖 CDP 的悬浮组件）
2. 启动前通过 WMI 检查是否已有 `Antigravity.exe` 主进程在运行，防止 Electron 单实例机制吞掉代理参数。
3. 在桌面生成带原版图标的 **`Antigravity (No-TUN).lnk`** 快捷方式（可固定到任务栏替代原图标）。

## 快速使用（PowerShell）

```powershell
# 1. 生成或更新免 TUN 启动器（支持自动探测系统代理，或手动指定 -ProxyUrl，例如 Clash Verge 默认 7897）
powershell -NoProfile -ExecutionPolicy Bypass -File ".\scripts\no-tun.ps1" -Action create -ProxyUrl "http://127.0.0.1:7897"

# 2. 分层测试本地代理端口与 Google 连通性
powershell -NoProfile -ExecutionPolicy Bypass -File ".\scripts\no-tun.ps1" -Action test

# 3. 查看当前配置与状态
powershell -NoProfile -ExecutionPolicy Bypass -File ".\scripts\no-tun.ps1" -Action status

# 4. （可选）接管常规桌面/开始菜单快捷方式，并支持随时无损还原
powershell -NoProfile -ExecutionPolicy Bypass -File ".\scripts\no-tun.ps1" -Action patch-shortcuts
powershell -NoProfile -ExecutionPolicy Bypass -File ".\scripts\no-tun.ps1" -Action restore-shortcuts

# 5. 一键卸载/清理启动器和桌面快捷方式
powershell -NoProfile -ExecutionPolicy Bypass -File ".\scripts\no-tun.ps1" -Action remove
```

## 作为 Antigravity 插件安装

将本仓库复制到 Antigravity 全局插件目录即可启用配套 Skill（`/no-tun` 自然语言管理）：

```text
%USERPROFILE%\.gemini\config\plugins\antigravity-no-tun\
```

## 与多账号管理器联动（可选）

如果你需要多账号切换（缓解 5h 限流）并希望切号自动重启 Antigravity 时也自动走本工具的免 TUN 配置，可配合定制分支使用：
- [aktgod/Antigravity-Manager (`notun` 分支)](https://github.com/aktgod/Antigravity-Manager/tree/notun)：切号重启时自动读取本工具生成的 `%LOCALAPPDATA%\AntigravityNoTun\config.json`，无缝注入全套免 TUN 代理变量、Chromium 参数与 `--remote-debugging-port=0`。
