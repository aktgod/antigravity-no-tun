param(
    [ValidateSet('create', 'test', 'status', 'remove', 'patch-shortcuts', 'restore-shortcuts')]
    [string]$Action = 'status',

    [string]$ProxyUrl = '',
    [string]$BypassList = '',
    [string]$ExePath = '',
    [string]$ExtraArgs = '',
    [string]$ShortcutName = 'Antigravity (No-TUN)'
)

$ErrorActionPreference = 'Stop'

$DefaultBypass = 'localhost,127.0.0.1,::1,127.0.0.0/8,10.0.0.0/8,192.168.0.0/16,172.16.0.0/12,<local>'
$StateDir = Join-Path $env:LOCALAPPDATA 'AntigravityNoTun'
$ConfigPath = Join-Path $StateDir 'config.json'
$VbsPath = Join-Path $StateDir 'launch-antigravity-no-tun.vbs'
$DesktopDir = [Environment]::GetFolderPath('Desktop')
$LnkPath = Join-Path $DesktopDir ($ShortcutName + '.lnk')

function Get-WindowsSystemProxy {
    try {
        $reg = Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction Stop
        if ($reg.ProxyEnable -eq 1 -and $reg.ProxyServer) {
            $raw = [string]$reg.ProxyServer
            if ($raw -match 'https=([^;]+)') { return ('http://' + ($Matches[1] -replace '^https?://', '')) }
            if ($raw -match 'http=([^;]+)')  { return ('http://' + ($Matches[1] -replace '^https?://', '')) }
            if ($raw -match 'socks=([^;]+)') { return ('socks5://' + ($Matches[1] -replace '^socks5?h?://', '')) }
            if ($raw -notmatch '=') {
                if ($raw -match '^[a-zA-Z0-9+.-]+://') { return $raw }
                return ('http://' + $raw)
            }
        }
    } catch {}
    return $null
}

function Normalize-ProxyUrl([string]$Raw) {
    $u = $Raw.Trim()
    if (-not $u) { throw 'ProxyUrl cannot be empty.' }
    if ($u -notmatch '^[a-zA-Z0-9+.-]+://') {
        $u = 'http://' + $u
    }
    # Go language_server rejects socks5h://; normalize to socks5://
    $u = $u -replace '^socks5h://', 'socks5://'
    $u = $u.TrimEnd('/')
    $uri = $null
    if (-not [Uri]::TryCreate($u, [UriKind]::Absolute, [ref]$uri)) {
        throw "Invalid proxy URL: $Raw"
    }
    if ($uri.Scheme -notin @('http', 'https', 'socks5')) {
        throw "Unsupported proxy scheme '$($uri.Scheme)'. Use http://, https://, or socks5://."
    }
    if ($uri.Port -le 0 -or $uri.Port -gt 65535) {
        throw "Invalid proxy port in URL: $Raw"
    }
    return $u
}

function Format-BypassLists([string]$Raw) {
    $src = if ($Raw.Trim()) { $Raw } else { $DefaultBypass }
    $tokens = New-Object System.Collections.Generic.List[string]
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)

    foreach ($must in @('localhost', '127.0.0.1', '::1')) {
        if ($seen.Add($must)) { [void]$tokens.Add($must) }
    }
    foreach ($part in ($src -split '[,;\s]+')) {
        $t = $part.Trim()
        if (-not $t) { continue }
        if ($t.ToLowerInvariant() -eq '<-loopback>') { continue }
        if ($seen.Add($t)) { [void]$tokens.Add($t) }
    }
    return [PSCustomObject]@{
        EnvNoProxy      = ($tokens -join ',')
        ChromiumBypass  = ($tokens -join ';')
    }
}

function Resolve-AntigravityExe([string]$Explicit) {
    if ($Explicit -and (Test-Path -LiteralPath $Explicit)) {
        return (Resolve-Path -LiteralPath $Explicit).Path
    }
    $running = Get-Process -Name 'Antigravity' -ErrorAction SilentlyContinue | Where-Object { $_.Path } | Select-Object -First 1
    if ($running -and (Test-Path -LiteralPath $running.Path)) {
        return $running.Path
    }
    $candidates = @(
        (Join-Path $env:LOCALAPPDATA 'Programs\antigravity\Antigravity.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\Antigravity\Antigravity.exe'),
        (Join-Path $env:ProgramFiles 'Antigravity\Antigravity.exe')
    )
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c) { return $c }
    }
    throw 'Could not locate Antigravity.exe. Pass -ExePath explicitly.'
}

function ConvertTo-VbsString([string]$Text) {
    $parts = New-Object System.Collections.Generic.List[string]
    $asciiBuf = New-Object System.Text.StringBuilder
    foreach ($ch in $Text.ToCharArray()) {
        $code = [int]$ch
        if ($code -ge 32 -and $code -le 126) {
            if ($ch -eq '"') { [void]$asciiBuf.Append('""') } else { [void]$asciiBuf.Append($ch) }
        } else {
            if ($asciiBuf.Length -gt 0) {
                [void]$parts.Add('"' + $asciiBuf.ToString() + '"')
                [void]$asciiBuf.Clear()
            }
            [void]$parts.Add(('ChrW(&H' + $code.ToString('X4') + ')'))
        }
    }
    if ($asciiBuf.Length -gt 0) {
        [void]$parts.Add('"' + $asciiBuf.ToString() + '"')
    }
    if ($parts.Count -eq 0) { return '""' }
    return ($parts -join ' & ')
}

function Read-SavedConfig {
    if (Test-Path -LiteralPath $ConfigPath) {
        try { return (Get-Content -Raw -LiteralPath $ConfigPath | ConvertFrom-Json) } catch {}
    }
    return $null
}

function Get-StandardShortcuts {
    return @(
        (Join-Path ([Environment]::GetFolderPath('Desktop')) 'Antigravity.lnk'),
        (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Antigravity.lnk')
    ) | Where-Object { Test-Path -LiteralPath $_ }
}

function Detect-InheritedExtraArgs {
    $wsh = New-Object -ComObject WScript.Shell
    foreach ($p in (Get-StandardShortcuts)) {
        try {
            $sc = $wsh.CreateShortcut($p)
            if ($sc.TargetPath -match 'Antigravity\.exe$' -and $sc.Arguments -match '--remote-debugging-port=\d+') {
                return $Matches[0]
            }
        } catch {}
    }
    return ''
}

function Resolve-EffectiveProxy([string]$Explicit) {
    if ($Explicit.Trim()) { return (Normalize-ProxyUrl $Explicit) }
    $saved = Read-SavedConfig
    if ($saved -and $saved.proxyUrl) { return (Normalize-ProxyUrl $saved.proxyUrl) }
    $sys = Get-WindowsSystemProxy
    if ($sys) { return (Normalize-ProxyUrl $sys) }
    return 'http://127.0.0.1:7890'
}

switch ($Action) {
    'create' {
        $effProxy = Resolve-EffectiveProxy $ProxyUrl
        $effExe = Resolve-AntigravityExe $ExePath
        $saved = Read-SavedConfig
        $rawBypass = if ($BypassList.Trim()) { $BypassList } elseif ($saved -and $saved.bypassList) { [string]$saved.bypassList } else { $DefaultBypass }
        $bypass = Format-BypassLists $rawBypass
        $inheritedArgs = Detect-InheritedExtraArgs
        $effExtraArgs = if ($ExtraArgs.Trim()) {
            $ExtraArgs.Trim()
        } elseif ($saved -and $saved.extraArgs) {
            [string]$saved.extraArgs
        } else {
            $inheritedArgs
        }

        New-Item -ItemType Directory -Force -Path $StateDir | Out-Null

        $cfgObj = [ordered]@{
            proxyUrl       = $effProxy
            bypassList     = $bypass.EnvNoProxy
            chromiumBypass = $bypass.ChromiumBypass
            extraArgs      = $effExtraArgs
            exePath        = $effExe
            vbsPath        = $VbsPath
            shortcutPath   = $LnkPath
            updatedAt      = (Get-Date).ToString('o')
        }
        $cfgObj | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $ConfigPath -Encoding UTF8

        $vbsLines = @(
            'Option Explicit',
            'Dim proxyUrl, noProxy, chromiumBypass, baseExtraArgs, exePath, fso, shell, env, cmd, wmi, appProcess, i, arg, extraArgs',
            ('proxyUrl = ' + (ConvertTo-VbsString $effProxy)),
            ('noProxy = ' + (ConvertTo-VbsString $bypass.EnvNoProxy)),
            ('chromiumBypass = ' + (ConvertTo-VbsString $bypass.ChromiumBypass)),
            ('baseExtraArgs = ' + (ConvertTo-VbsString $effExtraArgs)),
            ('exePath = ' + (ConvertTo-VbsString $effExe)),
            'Set fso = CreateObject("Scripting.FileSystemObject")',
            'Set shell = CreateObject("WScript.Shell")',
            'extraArgs = ""',
            'If Len(baseExtraArgs) > 0 Then extraArgs = " " & baseExtraArgs',
            'For i = 0 To WScript.Arguments.Count - 1',
            '  arg = WScript.Arguments(i)',
            '  extraArgs = extraArgs & " """ & Replace(arg, """", """""") & """"',
            'Next',
            'If Not fso.FileExists(exePath) Then',
            '  MsgBox "Antigravity.exe not found:" & vbCrLf & exePath, vbExclamation, "Antigravity No-TUN"',
            '  WScript.Quit 1',
            'End If',
            'On Error Resume Next',
            'Set wmi = GetObject("winmgmts:root\cimv2")',
            'For Each appProcess In wmi.ExecQuery("SELECT ExecutablePath, CommandLine FROM Win32_Process WHERE Name = ""Antigravity.exe""")',
            '  If LCase(appProcess.ExecutablePath) = LCase(exePath) And InStr(1, appProcess.CommandLine, "--type=", 1) = 0 Then',
            '    MsgBox "Antigravity is already running. Please quit it completely (including system tray), then launch via Antigravity (No-TUN).", vbExclamation, "Antigravity No-TUN"',
            '    WScript.Quit 2',
            '  End If',
            'Next',
            'On Error GoTo 0',
            'Set env = shell.Environment("PROCESS")',
            'env("HTTP_PROXY") = proxyUrl',
            'env("http_proxy") = proxyUrl',
            'env("HTTPS_PROXY") = proxyUrl',
            'env("https_proxy") = proxyUrl',
            'env("ALL_PROXY") = proxyUrl',
            'env("all_proxy") = proxyUrl',
            'env("NO_PROXY") = noProxy',
            'env("no_proxy") = noProxy',
            'env("NODE_USE_ENV_PROXY") = "1"',
            'env("AG_NO_TUN_LAUNCH") = "1"',
            'env.Remove("ELECTRON_RUN_AS_NODE")',
            'cmd = """" & exePath & """ --proxy-server=""" & proxyUrl & """ --proxy-bypass-list=""" & chromiumBypass & """" & extraArgs',
            'shell.Run cmd, 1, False'
        )
        [System.IO.File]::WriteAllText($VbsPath, ($vbsLines -join "`r`n") + "`r`n", [System.Text.Encoding]::ASCII)

        $wsh = New-Object -ComObject WScript.Shell
        $sc = $wsh.CreateShortcut($LnkPath)
        $sc.TargetPath = Join-Path $env:WINDIR 'System32\wscript.exe'
        $sc.Arguments = '"' + $VbsPath + '"'
        $sc.WorkingDirectory = Split-Path -Parent $effExe
        $sc.IconLocation = $effExe + ',0'
        $sc.Description = "Launch Antigravity via $effProxy (No-TUN, zero app.asar patch)"
        $sc.Save()

        Write-Output "[OK] Created No-TUN launcher:"
        Write-Output "  Proxy     : $effProxy"
        Write-Output "  ExtraArgs : $(if ($effExtraArgs) { $effExtraArgs } else { '(none)' })"
        Write-Output "  Exe       : $effExe"
        Write-Output "  Launcher  : $VbsPath"
        Write-Output "  Shortcut  : $LnkPath"
    }

    'patch-shortcuts' {
        if (-not (Test-Path -LiteralPath $VbsPath)) {
            throw 'Launcher VBS not found. Run -Action create first.'
        }
        $effExe = Resolve-AntigravityExe $ExePath
        $backupPath = Join-Path $StateDir 'shortcuts-backup.json'
        $wsh = New-Object -ComObject WScript.Shell
        $backups = @()
        $existingBackup = @{}
        if (Test-Path -LiteralPath $backupPath) {
            try {
                foreach ($b in (Get-Content -Raw -LiteralPath $backupPath | ConvertFrom-Json)) {
                    $existingBackup[$b.path] = $b
                }
            } catch {}
        }
        foreach ($p in (Get-StandardShortcuts)) {
            $sc = $wsh.CreateShortcut($p)
            if (-not $existingBackup.ContainsKey($p) -and ($sc.TargetPath -notmatch 'wscript\.exe$')) {
                $existingBackup[$p] = [ordered]@{
                    path             = $p
                    targetPath       = $sc.TargetPath
                    arguments        = $sc.Arguments
                    workingDirectory = $sc.WorkingDirectory
                    iconLocation     = $sc.IconLocation
                    description      = $sc.Description
                }
            }
            $sc.TargetPath = Join-Path $env:WINDIR 'System32\wscript.exe'
            $sc.Arguments = '"' + $VbsPath + '"'
            $sc.WorkingDirectory = Split-Path -Parent $effExe
            $sc.IconLocation = $effExe + ',0'
            $sc.Save()
            Write-Output "[OK] Patched standard shortcut -> No-TUN VBS: $p"
        }
        $backups = @($existingBackup.Values)
        $backups | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $backupPath -Encoding UTF8
    }

    'restore-shortcuts' {
        $backupPath = Join-Path $StateDir 'shortcuts-backup.json'
        if (-not (Test-Path -LiteralPath $backupPath)) {
            Write-Output '[INFO] No shortcut backup found; nothing to restore.'
            exit 0
        }
        $wsh = New-Object -ComObject WScript.Shell
        $items = Get-Content -Raw -LiteralPath $backupPath | ConvertFrom-Json
        foreach ($b in $items) {
            if (Test-Path -LiteralPath $b.path) {
                $sc = $wsh.CreateShortcut($b.path)
                $sc.TargetPath = $b.targetPath
                $sc.Arguments = $b.arguments
                $sc.WorkingDirectory = $b.workingDirectory
                if ($b.iconLocation) { $sc.IconLocation = $b.iconLocation }
                if ($b.description) { $sc.Description = $b.description }
                $sc.Save()
                Write-Output "[OK] Restored standard shortcut: $($b.path)"
            }
        }
        Remove-Item -LiteralPath $backupPath -Force
    }

    'test' {
        $effProxy = Resolve-EffectiveProxy $ProxyUrl
        $uri = [Uri]$effProxy
        Write-Output "[1/3] Config valid : $effProxy"

        $tcpOk = $false
        $client = New-Object System.Net.Sockets.TcpClient
        try {
            $iar = $client.BeginConnect($uri.Host, $uri.Port, $null, $null)
            if ($iar.AsyncWaitHandle.WaitOne(3000, $false) -and $client.Connected) {
                $client.EndConnect($iar)
                $tcpOk = $true
            }
        } catch {} finally {
            $client.Close()
        }

        if (-not $tcpOk) {
            Write-Output "[2/3] Local proxy TCP : FAIL ($($uri.Host):$($uri.Port) unreachable)"
            exit 1
        }
        Write-Output "[2/3] Local proxy TCP : OK ($($uri.Host):$($uri.Port))"

        $curl = (Get-Command curl.exe -ErrorAction SilentlyContinue)
        if (-not $curl) {
            Write-Output "[3/3] Google check    : SKIPPED (curl.exe not found)"
            exit 0
        }
        $code = & curl.exe -s -o NUL -w "%{http_code}" --proxy $effProxy --connect-timeout 5 --max-time 10 "https://www.google.com/generate_204"
        if ($code -eq '204' -or $code -eq '200') {
            Write-Output "[3/3] Google via proxy: OK (HTTP $code)"
        } else {
            Write-Output "[3/3] Google via proxy: FAIL (HTTP $code)"
            exit 2
        }
    }

    'status' {
        $saved = Read-SavedConfig
        $sysProxy = Get-WindowsSystemProxy
        $cfgText = if ($saved) { $ConfigPath } else { '(none)' }
        $proxyText = if ($saved -and $saved.proxyUrl) { [string]$saved.proxyUrl } else { '(not configured)' }
        $sysText = if ($sysProxy) { $sysProxy } else { '(disabled / none)' }
        $vbsText = if (Test-Path -LiteralPath $VbsPath) { "EXISTS ($VbsPath)" } else { 'MISSING' }
        $lnkText = if (Test-Path -LiteralPath $LnkPath) { "EXISTS ($LnkPath)" } else { 'MISSING' }
        Write-Output '=== Antigravity No-TUN Status ==='
        Write-Output "Saved Config  : $cfgText"
        Write-Output "Proxy URL     : $proxyText"
        Write-Output "System Proxy  : $sysText"
        Write-Output "VBS Launcher  : $vbsText"
        Write-Output "Desktop LNK   : $lnkText"
    }

    'remove' {
        if (Test-Path -LiteralPath $LnkPath) { Remove-Item -LiteralPath $LnkPath -Force; Write-Output "[OK] Removed shortcut: $LnkPath" }
        if (Test-Path -LiteralPath $VbsPath) { Remove-Item -LiteralPath $VbsPath -Force; Write-Output "[OK] Removed launcher: $VbsPath" }
        if (Test-Path -LiteralPath $ConfigPath) { Remove-Item -LiteralPath $ConfigPath -Force; Write-Output "[OK] Removed config  : $ConfigPath" }
        if (Test-Path -LiteralPath $StateDir) {
            if (-not (Get-ChildItem -LiteralPath $StateDir -Force)) {
                Remove-Item -LiteralPath $StateDir -Force
            }
        }
        Write-Output "[OK] Cleanup complete."
    }
}
