---
name: no-tun
description: Manage a zero-intrusion No-TUN proxy launcher for Antigravity on Windows without patching app.asar. Use when the user wants to launch Antigravity without TUN mode, update the local proxy port, test proxy connectivity, or remove the No-TUN launcher and shortcut.
---

# Antigravity No-TUN Launcher

This skill manages a zero-intrusion Windows No-TUN launcher for Antigravity. It **never** patches `app.asar`, **never** adds registry startup entries, and **never** reads user tokens or modifies UI.

## Script Location

The management script lives alongside this skill at `../../scripts/no-tun.ps1` (installed path: `C:\Users\<User>\.gemini\config\plugins\antigravity-no-tun\scripts\no-tun.ps1`).

Resolve it dynamically from `$env:USERPROFILE`:

```powershell
$script = Join-Path $env:USERPROFILE ".gemini\config\plugins\antigravity-no-tun\scripts\no-tun.ps1"
```

## Operations

### 1. Create or Update the No-TUN Launcher
Auto-detects the active Windows system proxy (or uses the saved config / explicit `-ProxyUrl`), generates a silent `.vbs` launcher in `%LOCALAPPDATA%\AntigravityNoTun\launch-antigravity-no-tun.vbs`, and creates `Antigravity (No-TUN).lnk` on the Desktop with Antigravity's native icon.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\.gemini\config\plugins\antigravity-no-tun\scripts\no-tun.ps1" -Action create -ProxyUrl "http://127.0.0.1:7897"
```

Omit `-ProxyUrl` to auto-detect from saved config or Windows System Proxy.

### 2. Test Proxy & Google Connectivity
Runs a 3-stage check: URL validation -> local TCP port reachability -> HTTPS check to `https://www.google.com/generate_204` through the proxy.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\.gemini\config\plugins\antigravity-no-tun\scripts\no-tun.ps1" -Action test
```

### 3. Check Current Status
Shows saved config, launcher/shortcut existence, detected Antigravity executable, current Windows System Proxy, and standard shortcut patch/backup state.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\.gemini\config\plugins\antigravity-no-tun\scripts\no-tun.ps1" -Action status
```

### 4. Optionally Patch / Restore Standard Shortcuts
Makes the regular Desktop and Start Menu `Antigravity.lnk` shortcuts launch via the No-TUN VBS using a transactional **backup -> verify -> modify** flow (atomic binary `.lnk` backup + SHA-256 + v2 JSON manifest, preserving original arguments, working directory, icon, description, window style, and hotkey). Supports idempotent re-runs, ownership checks, manual-edit conflict detection, and legacy v1 backup compatibility:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\.gemini\config\plugins\antigravity-no-tun\scripts\no-tun.ps1" -Action patch-shortcuts
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\.gemini\config\plugins\antigravity-no-tun\scripts\no-tun.ps1" -Action restore-shortcuts
# Add -Force only if you explicitly want to overwrite a manually modified shortcut
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\.gemini\config\plugins\antigravity-no-tun\scripts\no-tun.ps1" -Action restore-shortcuts -Force
```

### 5. Remove Launcher & Shortcut (Auto-Restore + Fail-Safe)
Automatically restores any patched standard shortcuts and verifies the restore **before** deleting the `.vbs` launcher, config, and standalone `Antigravity (No-TUN).lnk` (ownership-checked). If restoration fails, backup is corrupt, or a shortcut still pointing to the VBS has conflicting manual edits, `remove` aborts and preserves the VBS launcher and backups so original shortcuts never break:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\.gemini\config\plugins\antigravity-no-tun\scripts\no-tun.ps1" -Action remove
# Add -Force to override manual-edit conflicts during uninstall
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\.gemini\config\plugins\antigravity-no-tun\scripts\no-tun.ps1" -Action remove -Force
```

## Usage Reminder for the User
- Always **fully quit Antigravity** (including tray icon) before starting via `Antigravity (No-TUN).lnk`, otherwise Electron's single-instance lock reuses the old process and ignores the injected proxy environment.
- Ensure the local proxy client (e.g., Clash Verge) is running with its mixed/HTTP port active (TUN mode can stay OFF).
