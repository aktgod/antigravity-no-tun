# Antigravity No-TUN (Zero-Intrusion Plugin)

一个**零改盘、零后台驻留、零 UI 冲突**的 Antigravity Windows 免 TUN 启动插件与脚本工具。

## 为什么需要它？（以及 Antigravity 2.40+ 适用说明）

> **版本提示**：**Antigravity `2.40.0+`** 已在 Windows 上原生支持读取**标准 Windows 系统代理**（`ProxyEnable=1`，非 PAC）。如果你已升级到 `2.40.0+` 且代理软件开启了标准系统代理，直接双击官方原版图标即可免 TUN 使用，无需额外启动器。

本工具仍适用于以下场景（或作为零侵入备用方案）：
- **不想开启 Windows 全局系统代理 / TUN**，只希望 Antigravity 单个进程树走本地代理，避免污染其他软件；
- 代理客户端仅开启 **PAC 模式**（未设置 `ProxyEnable=1`）；
- 运行 **Antigravity `2.3x` 或更早版本**（其 Go 语言服务后端 `language_server.exe` 在 Windows 原生环境下不读取系统代理，仅识别进程级 `HTTP_PROXY` / `HTTPS_PROXY` / `ALL_PROXY`）；
- 需要显式指定独立代理端口，或在启动时稳定透传 `--remote-debugging-port=0` 等自定义参数。

本工具通过**进程级无黑窗 `.vbs` 启动器**，仅对 Antigravity 进程树精准注入代理与启动参数。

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

# 4. （可选）接管常规桌面/开始菜单快捷方式（先备份原始 .lnk 二进制与元数据并校验，再修改），支持随时无损还原
powershell -NoProfile -ExecutionPolicy Bypass -File ".\scripts\no-tun.ps1" -Action patch-shortcuts
powershell -NoProfile -ExecutionPolicy Bypass -File ".\scripts\no-tun.ps1" -Action restore-shortcuts

# 5. 一键卸载/清理（自动先恢复被接管的原版快捷方式并校验，全部通过后再删除启动器与独立快捷方式）
powershell -NoProfile -ExecutionPolicy Bypass -File ".\scripts\no-tun.ps1" -Action remove
# 如存在手动修改冲突且确认强制还原/清理，可追加 -Force
powershell -NoProfile -ExecutionPolicy Bypass -File ".\scripts\no-tun.ps1" -Action remove -Force
```

## 快捷方式生命周期与安全保护

- **事务式接管（先备份、验证、再修改）**：`patch-shortcuts` 在修改任何原版快捷方式前，先对原始 `.lnk` 文件执行原子二进制备份（`%LOCALAPPDATA%\AntigravityNoTun\shortcut-backups\<hash>.lnk`）并计算 SHA-256，同时原子写入 v2 备份清单 `shortcuts-backup.json`（含完整原始属性与接管指纹）并回读校验；接管时完整保留原快捷方式的非重复启动参数、工作目录、图标、描述、窗口样式与快捷键。
- **归属校验与幂等性**：仅接管指向 `Antigravity.exe` 或本工具 VBS 的快捷方式，跳过其他程序/脚本；重复执行 `patch-shortcuts` / `restore-shortcuts` / `remove` 均幂等，绝不覆盖最初的原始备份。
- **卸载自动恢复与失败保护**：执行 `-Action remove` 时会自动先恢复所有被接管的原版快捷方式并逐项校验（优先按 SHA-256 校验通过的原始 `.lnk` 二进制无损还原，缺失或校验异常时自动降级到 JSON 元数据还原，兼容旧版 v1 备份）。若恢复失败、备份损坏、或检测到指向 VBS 的手动修改冲突且未传 `-Force`，将**拒绝删除 VBS 启动器与备份文件**，防止原版快捷方式失效。
- **用户修改冲突保护**：若接管后原版快捷方式被用户或官方安装器改成了其他目标，`restore-shortcuts` / `remove` 默认不会覆盖外部修改（如需强制按备份覆盖可加 `-Force`）；删除独立桌面快捷方式 `Antigravity (No-TUN).lnk` 前也会校验其仍指向本工具 VBS。

## 作为 Antigravity 插件安装

将本仓库复制到 Antigravity 全局插件目录即可启用配套 Skill（`/no-tun` 自然语言管理）：

```text
%USERPROFILE%\.gemini\config\plugins\antigravity-no-tun\
```

## 与多账号管理器配合（可选）

如果需要多账号切换（缓解 5h 限流），在 Antigravity `2.40.0+` + Windows 标准系统代理环境下，可直接使用官方上游 [lbjlaq/Antigravity-Manager](https://github.com/lbjlaq/Antigravity-Manager)（`am-v0.0.15+`），无需维护第三方定制分支。
