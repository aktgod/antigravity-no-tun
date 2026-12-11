param(
    [ValidateSet('create', 'test', 'status', 'remove', 'patch-shortcuts', 'restore-shortcuts')]
    [string]$Action = 'status',

    [string]$ProxyUrl = '',
    [string]$BypassList = '',
    [string]$ExePath = '',
    [string]$ExtraArgs = '',
    [string]$ShortcutName = 'Antigravity (No-TUN)',

    [string]$StateDir = '',
    [string]$DesktopDir = '',
    [string]$StartMenuDir = '',
    [switch]$Force
)

$ErrorActionPreference = 'Stop'

$DefaultBypass = 'localhost,127.0.0.1,::1,127.0.0.0/8,10.0.0.0/8,192.168.0.0/16,172.16.0.0/12,<local>'
$StateDir = if ($StateDir.Trim()) { $StateDir.Trim() } else { Join-Path $env:LOCALAPPDATA 'AntigravityNoTun' }
$DesktopDir = if ($DesktopDir.Trim()) { $DesktopDir.Trim() } else { [Environment]::GetFolderPath('Desktop') }
$StartMenuDir = if ($StartMenuDir.Trim()) { $StartMenuDir.Trim() } else { Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs' }

$ConfigPath = Join-Path $StateDir 'config.json'
$VbsPath = Join-Path $StateDir 'launch-antigravity-no-tun.vbs'
$BackupPath = Join-Path $StateDir 'shortcuts-backup.json'
$BackupFilesDir = Join-Path $StateDir 'shortcut-backups'
$LnkPath = Join-Path $DesktopDir ($ShortcutName + '.lnk')
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Normalize-FilePath([string]$Path) {
    if (-not $Path) { return '' }
    $trimmed = $Path.Trim().Trim('"')
    if (-not $trimmed) { return '' }
    try {
        return [System.IO.Path]::GetFullPath($trimmed)
    } catch {
        return $trimmed
    }
}

function Compare-FilePath([string]$A, [string]$B) {
    $na = Normalize-FilePath $A
    $nb = Normalize-FilePath $B
    if (-not $na -or -not $nb) { return $false }
    return [string]::Equals($na, $nb, [StringComparison]::OrdinalIgnoreCase)
}

function Get-FileSha256([string]$Path) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $fs = $null
    try {
        $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $hashBytes = $sha.ComputeHash($fs)
        return ([BitConverter]::ToString($hashBytes) -replace '-', '').ToLowerInvariant()
    } finally {
        if ($fs) { $fs.Dispose() }
        $sha.Dispose()
    }
}

function Get-StringSha256Short([string]$Text) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text.ToLowerInvariant())
        $hashBytes = $sha.ComputeHash($bytes)
        return (([BitConverter]::ToString($hashBytes) -replace '-', '').ToLowerInvariant()).Substring(0, 16)
    } finally {
        $sha.Dispose()
    }
}

function Read-Utf8Text([string]$Path) {
    return [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
}

function Write-TextFileAtomic([string]$Path, [string]$Content, [System.Text.Encoding]$Encoding) {
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $tmpPath = "$Path.tmp.$([Guid]::NewGuid().ToString('N'))"
    try {
        [System.IO.File]::WriteAllText($tmpPath, $Content, $Encoding)
        if (Test-Path -LiteralPath $Path) {
            [System.IO.File]::Replace($tmpPath, $Path, [NullString]::Value, $true)
        } else {
            [System.IO.File]::Move($tmpPath, $Path)
        }
    } finally {
        if (Test-Path -LiteralPath $tmpPath) {
            Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Copy-FileAtomic([string]$SourcePath, [string]$DestPath) {
    $dir = Split-Path -Parent $DestPath
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $tmpPath = "$DestPath.tmp.$([Guid]::NewGuid().ToString('N'))"
    try {
        [System.IO.File]::Copy($SourcePath, $tmpPath, $true)
        if (Test-Path -LiteralPath $DestPath) {
            [System.IO.File]::Replace($tmpPath, $DestPath, [NullString]::Value, $true)
        } else {
            [System.IO.File]::Move($tmpPath, $DestPath)
        }
    } finally {
        if (Test-Path -LiteralPath $tmpPath) {
            Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
        }
    }
}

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
        try {
            return (Read-Utf8Text $ConfigPath | ConvertFrom-Json)
        } catch {}
    }
    return $null
}

function Get-StandardShortcutCandidates {
    $list = New-Object System.Collections.Generic.List[string]
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($p in @(
        (Join-Path $DesktopDir 'Antigravity.lnk'),
        (Join-Path $StartMenuDir 'Antigravity.lnk')
    )) {
        $norm = Normalize-FilePath $p
        if ($norm -and $seen.Add($norm)) {
            [void]$list.Add($norm)
        }
    }
    return @($list.ToArray())
}

function Get-StandardShortcuts {
    return @(Get-StandardShortcutCandidates | Where-Object { Test-Path -LiteralPath $_ })
}

function Split-CommandLineTokens([string]$Text) {
    $tokens = New-Object System.Collections.Generic.List[string]
    if (-not $Text) { return @() }
    $sb = New-Object System.Text.StringBuilder
    $inQuotes = $false
    foreach ($ch in $Text.ToCharArray()) {
        if ($ch -eq '"') {
            $inQuotes = -not $inQuotes
            [void]$sb.Append($ch)
        } elseif ([char]::IsWhiteSpace($ch) -and -not $inQuotes) {
            if ($sb.Length -gt 0) {
                [void]$tokens.Add($sb.ToString())
                [void]$sb.Clear()
            }
        } else {
            [void]$sb.Append($ch)
        }
    }
    if ($sb.Length -gt 0) {
        [void]$tokens.Add($sb.ToString())
    }
    return @($tokens.ToArray())
}

function Read-ShortcutMetadata([object]$Wsh, [string]$Path) {
    $sc = $Wsh.CreateShortcut($Path)
    return [ordered]@{
        targetPath       = [string]$sc.TargetPath
        arguments        = [string]$sc.Arguments
        workingDirectory = [string]$sc.WorkingDirectory
        iconLocation     = [string]$sc.IconLocation
        description      = [string]$sc.Description
        windowStyle      = [int]$sc.WindowStyle
        hotkey           = [string]$sc.Hotkey
    }
}

function Test-ShortcutPointsToVbs([hashtable]$Meta, [string]$TargetVbsPath) {
    if (-not $Meta -or -not $Meta.targetPath) { return $false }
    $leaf = [System.IO.Path]::GetFileName($Meta.targetPath.Trim())
    if (-not [string]::Equals($leaf, 'wscript.exe', [StringComparison]::OrdinalIgnoreCase)) {
        return $false
    }
    $tokens = @(Split-CommandLineTokens ([string]$Meta.arguments))
    if ($tokens.Count -eq 0) { return $false }
    $firstArg = ([string]$tokens[0]).Trim('"')
    return (Compare-FilePath $firstArg $TargetVbsPath)
}

function Test-ShortcutPointsToAntigravity([hashtable]$Meta, [string]$EffExe) {
    if (-not $Meta -or -not $Meta.targetPath) { return $false }
    if ($EffExe -and (Compare-FilePath $Meta.targetPath $EffExe)) {
        return $true
    }
    $leaf = [System.IO.Path]::GetFileName($Meta.targetPath.Trim())
    return [string]::Equals($leaf, 'Antigravity.exe', [StringComparison]::OrdinalIgnoreCase)
}

function Get-EffectiveIconLocation([string]$OriginalIcon, [string]$EffExe) {
    if ($OriginalIcon -and $OriginalIcon.Trim()) {
        $trimmed = $OriginalIcon.Trim()
        # WScript.Shell returns ",0" when no explicit icon location is stored.
        if ($trimmed -notmatch '^,\s*-?\d+$') {
            return $trimmed
        }
    }
    return ($EffExe + ',0')
}

function Build-PatchedArguments([string]$TargetVbsPath, [string]$OriginalArgs, [string]$BaseExtraArgs) {
    $quotedVbs = '"' + $TargetVbsPath + '"'
    if (-not $OriginalArgs -or -not $OriginalArgs.Trim()) {
        return $quotedVbs
    }
    $baseSet = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($bt in @(Split-CommandLineTokens $BaseExtraArgs)) {
        $unquoted = ([string]$bt).Trim('"')
        if ($unquoted) { [void]$baseSet.Add($unquoted) }
    }
    $forwarded = New-Object System.Collections.Generic.List[string]
    foreach ($ot in @(Split-CommandLineTokens $OriginalArgs)) {
        $unquoted = ([string]$ot).Trim('"')
        if ($unquoted -and $baseSet.Contains($unquoted)) {
            continue
        }
        [void]$forwarded.Add([string]$ot)
    }
    if ($forwarded.Count -eq 0) {
        return $quotedVbs
    }
    return ($quotedVbs + ' ' + ($forwarded -join ' '))
}

function Test-ShortcutMetadataMatches([hashtable]$Actual, [hashtable]$Expected) {
    if (-not (Compare-FilePath ([string]$Actual.targetPath) ([string]$Expected.targetPath))) {
        return $false
    }
    if (([string]$Actual.arguments).Trim() -ne ([string]$Expected.arguments).Trim()) {
        return $false
    }
    if (([string]$Actual.workingDirectory).Trim() -and ([string]$Expected.workingDirectory).Trim()) {
        if (-not (Compare-FilePath ([string]$Actual.workingDirectory) ([string]$Expected.workingDirectory))) {
            return $false
        }
    } elseif (([string]$Actual.workingDirectory).Trim() -ne ([string]$Expected.workingDirectory).Trim()) {
        return $false
    }
    if (([string]$Expected.description) -ne ([string]$Actual.description)) {
        return $false
    }
    if ($Expected.Contains('windowStyle') -and $null -ne $Expected.windowStyle -and [int]$Expected.windowStyle -gt 0) {
        if ([int]$Actual.windowStyle -ne [int]$Expected.windowStyle) {
            return $false
        }
    }
    return $true
}

function ConvertTo-HashtableMeta($Obj) {
    if ($null -eq $Obj) { return $null }
    $ws = 1
    if ($Obj.PSObject.Properties['windowStyle'] -and $null -ne $Obj.windowStyle) {
        try { $ws = [int]$Obj.windowStyle } catch { $ws = 1 }
    }
    return [ordered]@{
        targetPath       = if ($Obj.PSObject.Properties['targetPath'] -and $null -ne $Obj.targetPath) { [string]$Obj.targetPath } else { '' }
        arguments        = if ($Obj.PSObject.Properties['arguments'] -and $null -ne $Obj.arguments) { [string]$Obj.arguments } else { '' }
        workingDirectory = if ($Obj.PSObject.Properties['workingDirectory'] -and $null -ne $Obj.workingDirectory) { [string]$Obj.workingDirectory } else { '' }
        iconLocation     = if ($Obj.PSObject.Properties['iconLocation'] -and $null -ne $Obj.iconLocation) { [string]$Obj.iconLocation } else { '' }
        description      = if ($Obj.PSObject.Properties['description'] -and $null -ne $Obj.description) { [string]$Obj.description } else { '' }
        windowStyle      = $ws
        hotkey           = if ($Obj.PSObject.Properties['hotkey'] -and $null -ne $Obj.hotkey) { [string]$Obj.hotkey } else { '' }
    }
}

function Read-ShortcutBackupStore {
    if (-not (Test-Path -LiteralPath $BackupPath)) {
        return [PSCustomObject]@{
            State         = 'Missing'
            SchemaVersion = 0
            Entries       = @()
            Error         = ''
        }
    }
    $raw = ''
    try {
        $raw = Read-Utf8Text $BackupPath
    } catch {
        return [PSCustomObject]@{
            State         = 'Corrupt'
            SchemaVersion = 0
            Entries       = @()
            Error         = "Unable to read backup file: $($_.Exception.Message)"
        }
    }
    if (-not $raw -or -not $raw.Trim()) {
        return [PSCustomObject]@{
            State         = 'Corrupt'
            SchemaVersion = 0
            Entries       = @()
            Error         = 'Backup file is empty.'
        }
    }

    $parsed = $null
    try {
        $parsed = $raw | ConvertFrom-Json
    } catch {
        return [PSCustomObject]@{
            State         = 'Corrupt'
            SchemaVersion = 0
            Entries       = @()
            Error         = "Invalid JSON in backup file: $($_.Exception.Message)"
        }
    }

    if ($null -eq $parsed) {
        return [PSCustomObject]@{
            State         = 'Corrupt'
            SchemaVersion = 0
            Entries       = @()
            Error         = 'Backup JSON parsed to null.'
        }
    }

    $entries = New-Object System.Collections.Generic.List[object]

    # Schema v2: object with schemaVersion and entries
    if (($parsed -isnot [System.Array]) -and $parsed.PSObject.Properties['schemaVersion']) {
        $ver = 0
        try { $ver = [int]$parsed.schemaVersion } catch { $ver = 0 }
        if ($ver -ne 2 -or -not $parsed.PSObject.Properties['entries']) {
            return [PSCustomObject]@{
                State         = 'Corrupt'
                SchemaVersion = $ver
                Entries       = @()
                Error         = "Unsupported or malformed backup schema version: $ver"
            }
        }
        $rawEntries = @()
        if ($null -ne $parsed.entries) {
            $rawEntries = @($parsed.entries)
        }
        foreach ($item in $rawEntries) {
            if ($null -eq $item -or -not $item.PSObject.Properties['path'] -or -not [string]$item.path) {
                return [PSCustomObject]@{
                    State         = 'Corrupt'
                    SchemaVersion = 2
                    Entries       = @()
                    Error         = 'Backup entry is missing required path field.'
                }
            }
            if (-not $item.PSObject.Properties['original'] -or $null -eq $item.original) {
                return [PSCustomObject]@{
                    State         = 'Corrupt'
                    SchemaVersion = 2
                    Entries       = @()
                    Error         = "Backup entry '$($item.path)' is missing original metadata."
                }
            }
            $origMeta = ConvertTo-HashtableMeta $item.original
            if (-not $origMeta.targetPath) {
                return [PSCustomObject]@{
                    State         = 'Corrupt'
                    SchemaVersion = 2
                    Entries       = @()
                    Error         = "Backup entry '$($item.path)' is missing original.targetPath."
                }
            }
            $patchedObj = $null
            if ($item.PSObject.Properties['patched'] -and $null -ne $item.patched) {
                $patchedObj = [ordered]@{
                    sha256           = if ($item.patched.PSObject.Properties['sha256'] -and $null -ne $item.patched.sha256) { [string]$item.patched.sha256 } else { '' }
                    targetPath       = if ($item.patched.PSObject.Properties['targetPath'] -and $null -ne $item.patched.targetPath) { [string]$item.patched.targetPath } else { '' }
                    arguments        = if ($item.patched.PSObject.Properties['arguments'] -and $null -ne $item.patched.arguments) { [string]$item.patched.arguments } else { '' }
                    workingDirectory = if ($item.patched.PSObject.Properties['workingDirectory'] -and $null -ne $item.patched.workingDirectory) { [string]$item.patched.workingDirectory } else { '' }
                    iconLocation     = if ($item.patched.PSObject.Properties['iconLocation'] -and $null -ne $item.patched.iconLocation) { [string]$item.patched.iconLocation } else { '' }
                    description      = if ($item.patched.PSObject.Properties['description'] -and $null -ne $item.patched.description) { [string]$item.patched.description } else { '' }
                }
            }
            [void]$entries.Add([ordered]@{
                path           = Normalize-FilePath ([string]$item.path)
                backupFile     = if ($item.PSObject.Properties['backupFile'] -and $null -ne $item.backupFile) { [string]$item.backupFile } else { '' }
                originalSha256 = if ($item.PSObject.Properties['originalSha256'] -and $null -ne $item.originalSha256) { [string]$item.originalSha256 } else { '' }
                original       = $origMeta
                patched        = $patchedObj
                status         = if ($item.PSObject.Properties['status'] -and $null -ne $item.status) { [string]$item.status } else { 'patched' }
                createdAt      = if ($item.PSObject.Properties['createdAt'] -and $null -ne $item.createdAt) { [string]$item.createdAt } else { '' }
                updatedAt      = if ($item.PSObject.Properties['updatedAt'] -and $null -ne $item.updatedAt) { [string]$item.updatedAt } else { '' }
                sourceSchema   = 2
            })
        }
        return [PSCustomObject]@{
            State         = 'Valid'
            SchemaVersion = 2
            Entries       = @($entries.ToArray())
            Error         = ''
        }
    }

    # Legacy schema v1: array or single object with flat path/targetPath/arguments/...
    $legacyList = @($parsed)
    foreach ($item in $legacyList) {
        if ($null -eq $item -or -not $item.PSObject.Properties['path'] -or -not [string]$item.path -or -not $item.PSObject.Properties['targetPath'] -or -not [string]$item.targetPath) {
            return [PSCustomObject]@{
                State         = 'Corrupt'
                SchemaVersion = 1
                Entries       = @()
                Error         = 'Legacy v1 backup entry is missing required path or targetPath.'
            }
        }
        $origMeta = ConvertTo-HashtableMeta $item
        [void]$entries.Add([ordered]@{
            path           = Normalize-FilePath ([string]$item.path)
            backupFile     = ''
            originalSha256 = ''
            original       = $origMeta
            patched        = $null
            status         = 'patched'
            createdAt      = ''
            updatedAt      = ''
            sourceSchema   = 1
        })
    }
    return [PSCustomObject]@{
        State         = 'Valid'
        SchemaVersion = 1
        Entries       = @($entries.ToArray())
        Error         = ''
    }
}

function Write-ShortcutBackupStoreAtomic([array]$Entries) {
    $serializableEntries = New-Object System.Collections.Generic.List[object]
    foreach ($e in $Entries) {
        [void]$serializableEntries.Add([ordered]@{
            path           = $e.path
            backupFile     = $e.backupFile
            originalSha256 = $e.originalSha256
            original       = $e.original
            patched        = $e.patched
            status         = $e.status
            createdAt      = $e.createdAt
            updatedAt      = $e.updatedAt
        })
    }
    $doc = [ordered]@{
        schemaVersion = 2
        updatedAt     = (Get-Date).ToString('o')
        entries       = @($serializableEntries.ToArray())
    }
    $json = $doc | ConvertTo-Json -Depth 6
    Write-TextFileAtomic -Path $BackupPath -Content ($json + "`r`n") -Encoding $Utf8NoBom

    # Verify round-trip read and structural integrity immediately after atomic write
    $verify = Read-ShortcutBackupStore
    if ($verify.State -ne 'Valid' -or $verify.Entries.Count -ne $serializableEntries.Count) {
        throw "Backup manifest verification failed after write: $($verify.Error)"
    }
}

function Backup-ShortcutBinaryAtomic([object]$Wsh, [string]$SourcePath, [string]$ExpectedSha256) {
    if (-not (Test-Path -LiteralPath $BackupFilesDir)) {
        New-Item -ItemType Directory -Force -Path $BackupFilesDir | Out-Null
    }
    $fileName = (Get-StringSha256Short (Normalize-FilePath $SourcePath)) + '.lnk'
    $destPath = Join-Path $BackupFilesDir $fileName
    Copy-FileAtomic -SourcePath $SourcePath -DestPath $destPath

    # Verify binary backup exists, matches SHA-256, and is readable via WScript.Shell
    if (-not (Test-Path -LiteralPath $destPath)) {
        throw "Binary backup file missing after copy: $destPath"
    }
    $backupSha = Get-FileSha256 $destPath
    if ($backupSha -ne $ExpectedSha256) {
        throw "Binary backup checksum mismatch for $SourcePath (expected $ExpectedSha256, got $backupSha)"
    }
    $checkMeta = Read-ShortcutMetadata -Wsh $Wsh -Path $destPath
    if (-not $checkMeta.targetPath) {
        throw "Binary backup shortcut unreadable or missing TargetPath: $destPath"
    }
    return $fileName
}

function Apply-ShortcutMetadata([object]$Wsh, [string]$Path, [hashtable]$Meta) {
    $sc = $Wsh.CreateShortcut($Path)
    $sc.TargetPath = [string]$Meta.targetPath
    $sc.Arguments = [string]$Meta.arguments
    $sc.WorkingDirectory = [string]$Meta.workingDirectory
    if ($Meta.iconLocation) {
        $sc.IconLocation = [string]$Meta.iconLocation
    }
    $sc.Description = [string]$Meta.description
    if ($Meta.Contains('windowStyle') -and $null -ne $Meta.windowStyle -and [int]$Meta.windowStyle -gt 0) {
        $sc.WindowStyle = [int]$Meta.windowStyle
    }
    if ($Meta.Contains('hotkey') -and $null -ne $Meta.hotkey) {
        $sc.Hotkey = [string]$Meta.hotkey
    }
    $sc.Save()
}

function Get-OrphanPatchedShortcuts([object]$Wsh) {
    $orphans = New-Object System.Collections.Generic.List[string]
    foreach ($p in (Get-StandardShortcuts)) {
        try {
            $meta = Read-ShortcutMetadata -Wsh $Wsh -Path $p
            if (Test-ShortcutPointsToVbs -Meta $meta -TargetVbsPath $VbsPath) {
                [void]$orphans.Add($p)
            }
        } catch {}
    }
    return @($orphans.ToArray())
}

function Invoke-RestoreShortcuts([switch]$AllowForce, [switch]$ForRemove) {
    $wsh = New-Object -ComObject WScript.Shell
    $store = Read-ShortcutBackupStore
    $messages = New-Object System.Collections.Generic.List[string]

    if ($store.State -eq 'Corrupt') {
        [void]$messages.Add("[ERROR] Shortcut backup file is corrupted ($BackupPath): $($store.Error)")
        [void]$messages.Add('[ERROR] Refusing to overwrite shortcuts or remove backup/launcher to prevent data loss.')
        return [PSCustomObject]@{
            Success        = $false
            HadBackup      = $true
            RestoredCount  = 0
            FailedCount    = 1
            BlockingCount  = 1
            RemainingCount = 1
            Messages       = @($messages.ToArray())
        }
    }

    if ($store.State -eq 'Missing') {
        $orphans = @(Get-OrphanPatchedShortcuts -Wsh $wsh)
        if ($orphans.Count -gt 0) {
            foreach ($o in $orphans) {
                [void]$messages.Add("[WARN] Found shortcut still pointing to No-TUN VBS without a backup record: $o")
            }
            if ($ForRemove -and -not $AllowForce) {
                [void]$messages.Add('[ERROR] Refusing to remove VBS launcher while standard shortcuts still point to it. Restore them manually or re-run with -Force.')
                return [PSCustomObject]@{
                    Success        = $false
                    HadBackup      = $false
                    RestoredCount  = 0
                    FailedCount    = 0
                    BlockingCount  = $orphans.Count
                    RemainingCount = 0
                    Messages       = @($messages.ToArray())
                }
            }
            if (-not $ForRemove) {
                [void]$messages.Add('[ERROR] No backup manifest found, cannot automatically restore orphan patched shortcuts.')
                return [PSCustomObject]@{
                    Success        = $false
                    HadBackup      = $false
                    RestoredCount  = 0
                    FailedCount    = 0
                    BlockingCount  = $orphans.Count
                    RemainingCount = 0
                    Messages       = @($messages.ToArray())
                }
            }
        } else {
            [void]$messages.Add('[INFO] No shortcut backup found; nothing to restore.')
        }
        return [PSCustomObject]@{
            Success        = $true
            HadBackup      = $false
            RestoredCount  = 0
            FailedCount    = 0
            BlockingCount  = 0
            RemainingCount = 0
            Messages       = @($messages.ToArray())
        }
    }

    $restoredCount = 0
    $failedCount = 0
    $blockingCount = 0
    $remainingEntries = New-Object System.Collections.Generic.List[object]
    $filesToDelete = New-Object System.Collections.Generic.List[string]

    foreach ($entry in @($store.Entries)) {
        $p = $entry.path
        $backupBinPath = if ($entry.backupFile) { Join-Path $BackupFilesDir $entry.backupFile } else { '' }

        if (-not (Test-Path -LiteralPath $p)) {
            if ($AllowForce) {
                [void]$messages.Add("[INFO] Target shortcut missing; recreating from backup due to -Force: $p")
            } else {
                [void]$messages.Add("[INFO] Original shortcut path no longer exists; skipping: $p")
                if ($backupBinPath -and (Test-Path -LiteralPath $backupBinPath)) {
                    [void]$filesToDelete.Add($backupBinPath)
                }
                continue
            }
        } else {
            $curMeta = $null
            $curSha = ''
            try {
                $curMeta = Read-ShortcutMetadata -Wsh $wsh -Path $p
                $curSha = Get-FileSha256 $p
            } catch {
                [void]$messages.Add("[ERROR] Failed to inspect current shortcut ($p): $($_.Exception.Message)")
                $failedCount++
                $blockingCount++
                [void]$remainingEntries.Add($entry)
                continue
            }

            $pointsToVbs = Test-ShortcutPointsToVbs -Meta $curMeta -TargetVbsPath $VbsPath

            if (-not $pointsToVbs) {
                $alreadyOriginal = $false
                if ($entry.originalSha256 -and ($curSha -eq $entry.originalSha256)) {
                    $alreadyOriginal = $true
                } elseif (Test-ShortcutMetadataMatches -Actual $curMeta -Expected $entry.original) {
                    $alreadyOriginal = $true
                }

                if ($alreadyOriginal) {
                    [void]$messages.Add("[INFO] Shortcut already matches original state: $p")
                    if ($backupBinPath -and (Test-Path -LiteralPath $backupBinPath)) {
                        [void]$filesToDelete.Add($backupBinPath)
                    }
                    continue
                }

                if (-not $AllowForce) {
                    [void]$messages.Add("[WARN] Conflict detected: shortcut was modified externally and no longer points to No-TUN VBS (Target: $($curMeta.targetPath)): $p")
                    [void]$messages.Add('[WARN] Skipping overwrite to preserve user/external changes. Use -Force to restore from backup anyway.')
                    if ($ForRemove) {
                        # Safe to leave untouched during remove because it no longer depends on the VBS launcher.
                        if ($backupBinPath -and (Test-Path -LiteralPath $backupBinPath)) {
                            [void]$filesToDelete.Add($backupBinPath)
                        }
                    } else {
                        [void]$remainingEntries.Add($entry)
                    }
                    continue
                }
            } else {
                # Still points to VBS: check if user manually edited the patched shortcut
                if (-not $AllowForce -and $entry.patched -and $entry.patched.sha256 -and ($curSha -ne $entry.patched.sha256)) {
                    [void]$messages.Add("[WARN] Conflict detected: patched shortcut was manually modified after patch-shortcuts: $p")
                    [void]$messages.Add('[WARN] Re-run with -Force to overwrite and restore the original shortcut.')
                    $blockingCount++
                    [void]$remainingEntries.Add($entry)
                    continue
                }
            }
        }

        # Perform restore (prefer verified binary .lnk backup; fallback to JSON metadata)
        $usedBinary = $false
        try {
            if ($backupBinPath -and (Test-Path -LiteralPath $backupBinPath) -and $entry.originalSha256) {
                $binSha = Get-FileSha256 $backupBinPath
                if ($binSha -eq $entry.originalSha256) {
                    Copy-FileAtomic -SourcePath $backupBinPath -DestPath $p
                    $usedBinary = $true
                } else {
                    [void]$messages.Add("[WARN] Binary backup checksum mismatch for $p; falling back to JSON metadata restore.")
                }
            } elseif ($backupBinPath -and -not (Test-Path -LiteralPath $backupBinPath)) {
                [void]$messages.Add("[WARN] Binary backup file missing ($backupBinPath); falling back to JSON metadata restore.")
            }

            if (-not $usedBinary) {
                if (-not $entry.original -or -not $entry.original.targetPath) {
                    throw 'Original metadata is incomplete; cannot reconstruct shortcut.'
                }
                Apply-ShortcutMetadata -Wsh $wsh -Path $p -Meta $entry.original
            }

            # Verify restore result
            if (-not (Test-Path -LiteralPath $p)) {
                throw 'Restored shortcut file does not exist after write.'
            }
            $postMeta = Read-ShortcutMetadata -Wsh $wsh -Path $p
            if (Test-ShortcutPointsToVbs -Meta $postMeta -TargetVbsPath $VbsPath) {
                throw 'Post-restore verification failed: shortcut still points to No-TUN VBS.'
            }
            if ($usedBinary) {
                $postSha = Get-FileSha256 $p
                if ($postSha -ne $entry.originalSha256) {
                    throw "Post-restore checksum mismatch (expected $($entry.originalSha256), got $postSha)."
                }
            } else {
                if (-not (Test-ShortcutMetadataMatches -Actual $postMeta -Expected $entry.original)) {
                    throw 'Post-restore metadata verification failed.'
                }
            }

            $modeLabel = if ($usedBinary) { 'binary .lnk' } else { 'metadata' }
            [void]$messages.Add("[OK] Restored standard shortcut ($modeLabel): $p")
            $restoredCount++
            if ($backupBinPath -and (Test-Path -LiteralPath $backupBinPath)) {
                [void]$filesToDelete.Add($backupBinPath)
            }
        } catch {
            [void]$messages.Add("[ERROR] Failed to restore shortcut ($p): $($_.Exception.Message)")
            $failedCount++
            $blockingCount++
            [void]$remainingEntries.Add($entry)
        }
    }

    # Cleanup or update backup store safely
    if ($remainingEntries.Count -eq 0) {
        foreach ($f in $filesToDelete) {
            if (Test-Path -LiteralPath $f) {
                Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
            }
        }
        if (Test-Path -LiteralPath $BackupPath) {
            Remove-Item -LiteralPath $BackupPath -Force -ErrorAction SilentlyContinue
        }
        if (Test-Path -LiteralPath $BackupFilesDir) {
            if (-not (Get-ChildItem -LiteralPath $BackupFilesDir -Force -ErrorAction SilentlyContinue)) {
                Remove-Item -LiteralPath $BackupFilesDir -Force -ErrorAction SilentlyContinue
            }
        }
    } else {
        # Keep remaining entries and their binary backups intact; remove only already-resolved binaries
        $keptFiles = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        foreach ($re in $remainingEntries) {
            if ($re.backupFile) { [void]$keptFiles.Add((Join-Path $BackupFilesDir $re.backupFile)) }
        }
        foreach ($f in $filesToDelete) {
            if (-not $keptFiles.Contains($f) -and (Test-Path -LiteralPath $f)) {
                Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
            }
        }
        Write-ShortcutBackupStoreAtomic -Entries @($remainingEntries.ToArray())
    }

    $ok = ($failedCount -eq 0 -and $blockingCount -eq 0)
    return [PSCustomObject]@{
        Success        = $ok
        HadBackup      = $true
        RestoredCount  = $restoredCount
        FailedCount    = $failedCount
        BlockingCount  = $blockingCount
        RemainingCount = $remainingEntries.Count
        Messages       = @($messages.ToArray())
    }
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
        $cfgJson = ($cfgObj | ConvertTo-Json -Depth 4) + "`r`n"
        Write-TextFileAtomic -Path $ConfigPath -Content $cfgJson -Encoding $Utf8NoBom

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
        Write-TextFileAtomic -Path $VbsPath -Content (($vbsLines -join "`r`n") + "`r`n") -Encoding ([System.Text.Encoding]::ASCII)

        if (-not (Test-Path -LiteralPath $DesktopDir)) {
            New-Item -ItemType Directory -Force -Path $DesktopDir | Out-Null
        }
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
        $savedCfg = Read-SavedConfig
        $baseExtraArgs = if ($savedCfg -and $savedCfg.extraArgs) { [string]$savedCfg.extraArgs } else { '' }
        $wsh = New-Object -ComObject WScript.Shell

        # Phase 0: Load existing backup store (never silently discard corrupt backup)
        $store = Read-ShortcutBackupStore
        if ($store.State -eq 'Corrupt') {
            Write-Output "[ERROR] Existing shortcut backup is corrupted ($BackupPath): $($store.Error)"
            Write-Output '[ERROR] Refusing to patch shortcuts or overwrite corrupted backup. Resolve or restore first.'
            exit 1
        }

        $entryMap = @{}
        $entryOrder = New-Object System.Collections.Generic.List[string]
        foreach ($e in $store.Entries) {
            $k = (Normalize-FilePath $e.path).ToLowerInvariant()
            $entryMap[$k] = $e
            [void]$entryOrder.Add($k)
        }

        $candidates = Get-StandardShortcuts
        if ($candidates.Count -eq 0) {
            Write-Output '[INFO] No standard Desktop or Start Menu Antigravity.lnk found.'
            exit 0
        }

        # Phase 1: Inspect and classify every candidate (read-only, no target shortcut modified yet)
        $plan = New-Object System.Collections.Generic.List[object]
        $nowIso = (Get-Date).ToString('o')
        $needBackupWrite = ($store.SchemaVersion -eq 1)

        foreach ($p in $candidates) {
            $normPath = Normalize-FilePath $p
            $key = $normPath.ToLowerInvariant()
            $meta = Read-ShortcutMetadata -Wsh $wsh -Path $normPath
            $sha = Get-FileSha256 $normPath
            $pointsToVbs = Test-ShortcutPointsToVbs -Meta $meta -TargetVbsPath $VbsPath
            $pointsToAg = Test-ShortcutPointsToAntigravity -Meta $meta -EffExe $effExe
            $hasBackup = $entryMap.ContainsKey($key)

            if ($pointsToVbs) {
                if ($hasBackup) {
                    [void]$plan.Add([PSCustomObject]@{
                        Path      = $normPath
                        Key       = $key
                        Mode      = 'already-patched'
                        CurMeta   = $meta
                        CurSha    = $sha
                    })
                } else {
                    Write-Output "[WARN] Shortcut already points to No-TUN VBS but has no backup record; skipping to avoid losing original state: $normPath"
                }
            } elseif ($pointsToAg) {
                $mode = if ($hasBackup) { 'refresh-backup' } else { 'new-patch' }
                [void]$plan.Add([PSCustomObject]@{
                    Path      = $normPath
                    Key       = $key
                    Mode      = $mode
                    CurMeta   = $meta
                    CurSha    = $sha
                })
                $needBackupWrite = $true
            } else {
                Write-Output "[WARN] Skipping shortcut not owned by Antigravity (Target: $($meta.targetPath)): $normPath"
            }
        }

        if ($plan.Count -eq 0) {
            Write-Output '[INFO] No eligible Antigravity shortcuts to patch.'
            exit 0
        }

        # Phase 2: Backup FIRST and verify BEFORE modifying any original shortcut
        foreach ($item in $plan) {
            if ($item.Mode -eq 'new-patch' -or $item.Mode -eq 'refresh-backup') {
                $binName = Backup-ShortcutBinaryAtomic -Wsh $wsh -SourcePath $item.Path -ExpectedSha256 $item.CurSha
                $createdAt = if ($entryMap.ContainsKey($item.Key) -and $entryMap[$item.Key].createdAt) {
                    $entryMap[$item.Key].createdAt
                } else {
                    $nowIso
                }
                $newEntry = [ordered]@{
                    path           = $item.Path
                    backupFile     = $binName
                    originalSha256 = $item.CurSha
                    original       = $item.CurMeta
                    patched        = $null
                    status         = 'backup-ready'
                    createdAt      = $createdAt
                    updatedAt      = $nowIso
                    sourceSchema   = 2
                }
                if (-not $entryMap.ContainsKey($item.Key)) {
                    [void]$entryOrder.Add($item.Key)
                }
                $entryMap[$item.Key] = $newEntry
            }
        }

        if ($needBackupWrite) {
            $orderedEntries = @($entryOrder | ForEach-Object { $entryMap[$_] })
            Write-ShortcutBackupStoreAtomic -Entries $orderedEntries
        }

        # Phase 3: Modify each shortcut, verify result, and atomically record patched fingerprint
        $wscriptExe = Join-Path $env:WINDIR 'System32\wscript.exe'
        $patchFailures = 0

        foreach ($item in $plan) {
            $entry = $entryMap[$item.Key]
            $origMeta = $entry.original
            $desiredArgs = Build-PatchedArguments -TargetVbsPath $VbsPath -OriginalArgs ([string]$origMeta.arguments) -BaseExtraArgs $baseExtraArgs
            $desiredWorkDir = if ($origMeta.workingDirectory -and $origMeta.workingDirectory.Trim()) {
                [string]$origMeta.workingDirectory
            } else {
                Split-Path -Parent $effExe
            }
            $desiredIcon = Get-EffectiveIconLocation -OriginalIcon ([string]$origMeta.iconLocation) -EffExe $effExe
            $desiredDesc = [string]$origMeta.description
            $desiredWindowStyle = if ($origMeta.Contains('windowStyle') -and [int]$origMeta.windowStyle -gt 0) { [int]$origMeta.windowStyle } else { 1 }
            $desiredHotkey = if ($origMeta.Contains('hotkey')) { [string]$origMeta.hotkey } else { '' }

            # Idempotency check: skip rewriting if already patched identically
            if ($item.Mode -eq 'already-patched') {
                $sameTarget = Compare-FilePath $item.CurMeta.targetPath $wscriptExe
                $sameArgs = ([string]$item.CurMeta.arguments).Trim() -eq $desiredArgs.Trim()
                $sameWd = Compare-FilePath $item.CurMeta.workingDirectory $desiredWorkDir
                if ($sameTarget -and $sameArgs -and $sameWd -and $entry.patched -and $entry.patched.sha256 -eq $item.CurSha) {
                    Write-Output "[INFO] Standard shortcut already patched (idempotent): $($item.Path)"
                    continue
                }
            }

            try {
                $patchedMeta = [ordered]@{
                    targetPath       = $wscriptExe
                    arguments        = $desiredArgs
                    workingDirectory = $desiredWorkDir
                    iconLocation     = $desiredIcon
                    description      = $desiredDesc
                    windowStyle      = $desiredWindowStyle
                    hotkey           = $desiredHotkey
                }
                Apply-ShortcutMetadata -Wsh $wsh -Path $item.Path -Meta $patchedMeta

                # Verify patched shortcut immediately
                $postMeta = Read-ShortcutMetadata -Wsh $wsh -Path $item.Path
                if (-not (Test-ShortcutPointsToVbs -Meta $postMeta -TargetVbsPath $VbsPath)) {
                    throw 'Post-patch verification failed: shortcut does not point to No-TUN VBS.'
                }
                $postSha = Get-FileSha256 $item.Path
                $entry.patched = [ordered]@{
                    sha256           = $postSha
                    targetPath       = $postMeta.targetPath
                    arguments        = $postMeta.arguments
                    workingDirectory = $postMeta.workingDirectory
                    iconLocation     = $postMeta.iconLocation
                    description      = $postMeta.description
                }
                $entry.status = 'patched'
                $entry.updatedAt = (Get-Date).ToString('o')

                $orderedEntries = @($entryOrder | ForEach-Object { $entryMap[$_] })
                Write-ShortcutBackupStoreAtomic -Entries $orderedEntries

                Write-Output "[OK] Patched standard shortcut -> No-TUN VBS: $($item.Path)"
            } catch {
                $patchFailures++
                Write-Output "[ERROR] Failed to patch shortcut ($($item.Path)): $($_.Exception.Message)"
                Write-Output "[INFO] Original backup remains safely persisted at: $BackupPath"
            }
        }

        if ($patchFailures -gt 0) {
            Write-Output "[ERROR] patch-shortcuts finished with $patchFailures error(s). You can safely run -Action restore-shortcuts to revert."
            exit 1
        }
    }

    'restore-shortcuts' {
        $res = Invoke-RestoreShortcuts -AllowForce:$Force
        foreach ($m in @($res.Messages)) { Write-Output $m }
        if (-not $res.Success) {
            exit 1
        }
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

        $store = Read-ShortcutBackupStore
        $wsh = New-Object -ComObject WScript.Shell
        $patchedNow = Get-OrphanPatchedShortcuts -Wsh $wsh
        $backupText = switch ($store.State) {
            'Missing' {
                if ($patchedNow.Count -gt 0) {
                    "MISSING (WARNING: $($patchedNow.Count) standard shortcut(s) still point to VBS)"
                } else {
                    '(none)'
                }
            }
            'Corrupt' { "CORRUPT ($($store.Error))" }
            'Valid'   { "v$($store.SchemaVersion) ($($store.Entries.Count) entry/entries, $($patchedNow.Count) active patched)" }
        }

        Write-Output '=== Antigravity No-TUN Status ==='
        Write-Output "Saved Config  : $cfgText"
        Write-Output "Proxy URL     : $proxyText"
        Write-Output "System Proxy  : $sysText"
        Write-Output "VBS Launcher  : $vbsText"
        Write-Output "Desktop LNK   : $lnkText"
        Write-Output "Std Shortcuts : $backupText"
    }

    'remove' {
        $wsh = New-Object -ComObject WScript.Shell

        # Step 1: Automatically restore patched standard shortcuts before deleting VBS
        $restoreRes = Invoke-RestoreShortcuts -AllowForce:$Force -ForRemove
        foreach ($m in @($restoreRes.Messages)) { Write-Output $m }
        if (-not $restoreRes.Success) {
            Write-Output '[ERROR] Aborting remove: standard shortcuts could not be safely restored. VBS launcher and backups were preserved.'
            exit 1
        }

        # Step 2: Final safety gate - ensure no standard shortcut still points to VBS before deleting it
        $stillPatched = Get-OrphanPatchedShortcuts -Wsh $wsh
        if ($stillPatched.Count -gt 0 -and -not $Force) {
            foreach ($sp in $stillPatched) {
                Write-Output "[ERROR] Safety check failed: standard shortcut still points to No-TUN VBS: $sp"
            }
            Write-Output '[ERROR] Aborting remove to prevent broken shortcuts. Fix the shortcut or re-run with -Force.'
            exit 1
        }

        # Step 3: Remove standalone No-TUN shortcut only after ownership check (or -Force)
        if (Test-Path -LiteralPath $LnkPath) {
            $canRemoveLnk = $false
            if ($Force) {
                $canRemoveLnk = $true
            } else {
                try {
                    $lnkMeta = Read-ShortcutMetadata -Wsh $wsh -Path $LnkPath
                    if (Test-ShortcutPointsToVbs -Meta $lnkMeta -TargetVbsPath $VbsPath) {
                        $canRemoveLnk = $true
                    } else {
                        Write-Output "[WARN] Skipping removal of desktop shortcut not pointing to No-TUN VBS (Target: $($lnkMeta.targetPath)): $LnkPath"
                    }
                } catch {
                    Write-Output "[WARN] Unable to verify ownership of $LnkPath; skipping removal (use -Force to override)."
                }
            }
            if ($canRemoveLnk) {
                Remove-Item -LiteralPath $LnkPath -Force
                Write-Output "[OK] Removed shortcut: $LnkPath"
            }
        }

        # Step 4: Remove VBS launcher, config, and empty state directory
        if (Test-Path -LiteralPath $VbsPath) {
            Remove-Item -LiteralPath $VbsPath -Force
            Write-Output "[OK] Removed launcher: $VbsPath"
        }
        if (Test-Path -LiteralPath $ConfigPath) {
            Remove-Item -LiteralPath $ConfigPath -Force
            Write-Output "[OK] Removed config  : $ConfigPath"
        }
        if (Test-Path -LiteralPath $BackupFilesDir) {
            if (-not (Get-ChildItem -LiteralPath $BackupFilesDir -Force -ErrorAction SilentlyContinue)) {
                Remove-Item -LiteralPath $BackupFilesDir -Force
            }
        }
        if (Test-Path -LiteralPath $StateDir) {
            if (-not (Get-ChildItem -LiteralPath $StateDir -Force -ErrorAction SilentlyContinue)) {
                Remove-Item -LiteralPath $StateDir -Force
            }
        }
        Write-Output '[OK] Cleanup complete.'
    }
}
