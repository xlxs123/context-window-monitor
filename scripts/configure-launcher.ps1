[CmdletBinding()]
param(
    [ValidateSet('Install', 'Check', 'Remove')][string]$Mode = 'Install',
    [string]$PluginId,
    [string]$CodexHome = $(if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $env:USERPROFILE '.codex' }),
    [string]$NodePath,
    [switch]$PrepareTarget,
    [string]$EntryDirectory = (Join-Path $env:LOCALAPPDATA 'OpenAI\CodexContextMonitor'),
    [string]$DesktopDirectory = [Environment]::GetFolderPath('DesktopDirectory'),
    [string]$StartMenuDirectory = [Environment]::GetFolderPath('Programs'),
    [switch]$DisableHotkey,
    [switch]$Repair
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
function Get-EntryHash([string]$file) {
    $algorithm = [Security.Cryptography.SHA256]::Create()
    try { [BitConverter]::ToString($algorithm.ComputeHash([IO.File]::ReadAllBytes($file))).Replace('-', '') }
    finally { $algorithm.Dispose() }
}
function Get-HotkeyListener {
    $file = Join-Path $EntryDirectory 'hotkey-listener.json'
    if (-not [IO.File]::Exists($file)) { return }
    try {
        $state = Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($state.application -ne 'context-window-monitor' -or $state.pid -le 0 -or $state.instanceId -notmatch '\A[a-f0-9]{32}\z') { return }
        $process = Get-Process -Id $state.pid -ErrorAction Stop
        if ($process.Path -eq $launcher) { return [PSCustomObject]@{state = $state; process = $process} }
    } catch { }
}
function Stop-HotkeyListener {
    $active = Get-HotkeyListener
    if (-not $active) { return }
    $signal = Join-Path $EntryDirectory ('hotkey-stop-' + $active.state.instanceId)
    [IO.File]::WriteAllText($signal, 'stop')
    if (-not $active.process.WaitForExit(3000)) { throw 'The hotkey listener did not stop. The existing launcher was preserved.' }
}
$ownerPath = Join-Path $EntryDirectory 'launcher-registration.json'
$bootstrap = Join-Path $EntryDirectory 'open-monitor.ps1'
$icon = Join-Path $EntryDirectory 'monitor.ico'
$launcher = Join-Path $EntryDirectory 'monitor-launcher.exe'
$launcherSource = Join-Path $PSScriptRoot 'monitor-launcher.cs'
# Unicode literals are escaped for Windows PowerShell 5.1's BOM-less script reader.
$label = 'Codex ' + [char]0x4E0A + [char]0x4E0B + [char]0x6587 + [char]0x76D1 + [char]0x63A7
$links = @(
    @{ kind = 'desktop'; path = (Join-Path $DesktopDirectory ($label + '.lnk')) },
    @{ kind = 'start-menu'; path = (Join-Path $StartMenuDirectory ($label + '.lnk')) }
)
$mutex = $null
$locked = $false
try {
    if ($Mode -ne 'Check') {
        $algorithm = [Security.Cryptography.SHA256]::Create()
        try { $mutexId = [BitConverter]::ToString($algorithm.ComputeHash([Text.Encoding]::UTF8.GetBytes([IO.Path]::GetFullPath($EntryDirectory).ToLowerInvariant()))).Replace('-', '') }
        finally { $algorithm.Dispose() }
        $mutex = New-Object Threading.Mutex $false, ('Local\CodexContextMonitor.Launcher.' + $mutexId)
        try { $locked = $mutex.WaitOne(10000) } catch [Threading.AbandonedMutexException] { $locked = $true }
        if (-not $locked) { throw 'Another launcher registration is still in progress.' }
    }
    $owner = $null
    if (Test-Path -LiteralPath $ownerPath -PathType Leaf) {
        $owner = Get-Content -LiteralPath $ownerPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($owner.application -ne 'context-window-monitor' -or $owner.schemaVersion -ne 1) { throw 'The launcher settings belong to another owner; they were preserved.' }
    }
    $hotkeyMode = if ($owner -and $owner.PSObject.Properties['hotkeyMode']) { $owner.hotkeyMode } elseif ($owner -and $owner.hotkey) { 'shell' } else { 'none' }
    $listener = $null
    $preserved = $false
    $entries = @()
    foreach ($link in $links) {
        $saved = @(if ($owner) { $owner.entries | Where-Object { $_.path -eq $link.path } })
        $present = Test-Path -LiteralPath $link.path -PathType Leaf
        $owned = $present -and $saved.Count -eq 1 -and $saved[0].hash -and (Get-EntryHash $link.path) -eq $saved[0].hash
        if ($present -and -not $owned) { $preserved = $true }
        $entries += @{ kind = $link.kind; path = $link.path; present = [bool]$present; owned = [bool]$owned }
    }
    if ($Mode -eq 'Remove') {
        if ($owner) { Stop-HotkeyListener }
        foreach ($entry in $entries) { if ($entry.owned) { Remove-Item -LiteralPath $entry.path; $entry.present = $false; $entry.owned = $false } }
        if ($owner -and -not $preserved) {
            if ((Test-Path -LiteralPath $bootstrap -PathType Leaf) -and (Get-EntryHash $bootstrap) -eq $owner.bootstrapHash) { Remove-Item -LiteralPath $bootstrap }
            if ((Test-Path -LiteralPath $icon -PathType Leaf) -and (Get-EntryHash $icon) -eq $owner.iconHash) { Remove-Item -LiteralPath $icon }
            if ((Test-Path -LiteralPath $launcher -PathType Leaf) -and $owner.PSObject.Properties['launcherHash'] -and (Get-EntryHash $launcher) -eq $owner.launcherHash) { Remove-Item -LiteralPath $launcher }
            Remove-Item -LiteralPath $ownerPath
        }
    } elseif ($Mode -eq 'Install') {
        if ($env:CONTEXT_MONITOR_DISABLE_DESKTOP_ENTRY -eq '1') { @{ registered = $false; disabled = $true } | ConvertTo-Json -Compress; exit 0 }
        $plugin = $null
        if (-not $PluginId -or $PrepareTarget) {
            . (Join-Path $PSScriptRoot 'codex-browser-target.ps1')
            $configHash = Get-MonitorConfigHash $CodexHome
            $env:CODEX_HOME = $CodexHome
            $command = Get-Command codex -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
            $cli = if ($command) { $command.Source } else { $null }
            if (-not $cli) {
                $bin = Join-Path $env:LOCALAPPDATA 'OpenAI\Codex\bin'
                if (Test-Path -LiteralPath $bin) {
                    $cli = Get-ChildItem -LiteralPath $bin -Directory | ForEach-Object {
                        $candidate = Join-Path $_.FullName 'codex.exe'
                        if (Test-Path -LiteralPath $candidate -PathType Leaf) { Get-Item -LiteralPath $candidate }
                    } | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1 -ExpandProperty FullName
                }
            }
            if (-not $cli) { throw 'Codex CLI was not found.' }
            $listArguments = @('plugin', 'list', '--json')
            if ($PluginId -match '\Acontext-window-monitor@([A-Za-z0-9_-]+)\z') { $listArguments += @('--marketplace', $Matches[1]) }
            $text = & $cli @listArguments
            if ($LASTEXITCODE -ne 0) { throw 'Could not read installed plugin status.' }
            $plugins = @((($text -join "`n") | ConvertFrom-Json).installed | Where-Object { $_.name -eq 'context-window-monitor' -and $_.installed -and $_.enabled -and (-not $PluginId -or $_.pluginId -eq $PluginId) })
            if ($plugins.Count -ne 1) { throw 'A unique enabled context monitor plugin was not found.' }
            $plugin = $plugins[0]
            $PluginId = $plugin.pluginId
        }
        if ($PluginId -notmatch '^context-window-monitor@[A-Za-z0-9_-]+$') { throw 'Invalid plugin selector.' }
        if (-not $NodePath -or -not (Test-Path -LiteralPath $NodePath -PathType Leaf)) { throw 'Node.js was not found.' }
        if ((Test-Path -LiteralPath $bootstrap -PathType Leaf) -and (-not $owner -or (Get-EntryHash $bootstrap) -ne $owner.bootstrapHash)) { throw 'The launcher bootstrap was edited; it was preserved.' }
        if ((Test-Path -LiteralPath $icon -PathType Leaf) -and (-not $owner -or (Get-EntryHash $icon) -ne $owner.iconHash)) { throw 'The launcher icon was edited; it was preserved.' }
        if ((Test-Path -LiteralPath $launcher -PathType Leaf) -and (-not $owner -or -not $owner.PSObject.Properties['launcherHash'] -or (Get-EntryHash $launcher) -ne $owner.launcherHash)) { throw 'The launcher executable was edited; it was preserved.' }
        $keepDisabled = $owner -and -not $owner.hotkey -and -not $Repair
        $hotkeyMode = if ($DisableHotkey -or $keepDisabled) { 'none' } elseif ($PrepareTarget -or $hotkeyMode -eq 'native') { 'native' } else { 'shell' }
        if ($hotkeyMode -ne 'native') { Stop-HotkeyListener }
        $null = New-Item -ItemType Directory -Path $EntryDirectory -Force
        $source = Join-Path $PSScriptRoot 'start-on-login.ps1'
        if (-not (Test-Path -LiteralPath $bootstrap) -or (Get-EntryHash $bootstrap) -ne (Get-EntryHash $source)) { [IO.File]::WriteAllBytes($bootstrap, [IO.File]::ReadAllBytes($source)) }
        if (-not (Test-Path -LiteralPath $icon -PathType Leaf)) {
            Add-Type -AssemblyName System.Drawing
            $bitmap = New-Object Drawing.Bitmap 64, 64
            $graphics = [Drawing.Graphics]::FromImage($bitmap)
            $graphics.SmoothingMode = 'AntiAlias'
            $graphics.Clear([Drawing.Color]::FromArgb(255, 18, 18, 18))
            $pen = New-Object Drawing.Pen ([Drawing.Color]::FromArgb(255, 52, 211, 153)), 5
            $graphics.DrawEllipse($pen, 6, 6, 52, 52)
            foreach ($bar in @(@(20, 34, 5, 13), @(29, 25, 5, 22), @(38, 17, 5, 30))) { $graphics.FillRectangle([Drawing.Brushes]::White, $bar[0], $bar[1], $bar[2], $bar[3]) }
            $handle = $bitmap.GetHicon()
            $drawingIcon = [Drawing.Icon]::FromHandle($handle)
            $stream = [IO.File]::OpenWrite($icon)
            try { $drawingIcon.Save($stream) } finally { $stream.Dispose(); $drawingIcon.Dispose(); $pen.Dispose(); $graphics.Dispose(); $bitmap.Dispose() }
        }
        # A normal GUI program is the shortcut target. No hidden shell command is
        # embedded in the link; the source is shipped and compiled by built-in .NET.
        $sourceHash = Get-EntryHash $launcherSource
        if (-not (Test-Path -LiteralPath $launcher -PathType Leaf) -or -not $owner.PSObject.Properties['launcherSourceHash'] -or $owner.launcherSourceHash -ne $sourceHash) {
            $temporaryLauncher = Join-Path $EntryDirectory ('monitor-launcher-' + [Guid]::NewGuid().ToString('N') + '.exe')
            Add-Type -Path $launcherSource -OutputAssembly $temporaryLauncher -OutputType WindowsApplication -ReferencedAssemblies 'System.dll','System.Windows.Forms.dll','System.Web.Extensions.dll'
            if (Test-Path -LiteralPath $launcher -PathType Leaf) {
                Stop-HotkeyListener
                [IO.File]::Replace($temporaryLauncher, $launcher, [NullString]::Value)
            }
            else { [IO.File]::Move($temporaryLauncher, $launcher) }
        }
        $shell = New-Object -ComObject WScript.Shell
        $recordEntries = @()
        foreach ($entry in $entries) {
            $saved = @(if ($owner) { $owner.entries | Where-Object { $_.path -eq $entry.path } })
            $previouslyRemoved = -not $entry.present -and $saved.Count -eq 1
            if (($entry.present -and -not $entry.owned) -or ($previouslyRemoved -and -not $Repair)) {
                if ($saved.Count -eq 1) { $recordEntries += $saved[0] }
                continue
            }
            $null = New-Item -ItemType Directory -Path (Split-Path -Parent $entry.path) -Force
            $shortcut = $shell.CreateShortcut($entry.path)
            $shortcut.TargetPath = $launcher
            $shortcut.Arguments = ''
            $shortcut.WorkingDirectory = $EntryDirectory
            $shortcut.WindowStyle = 7
            $shortcut.IconLocation = $icon + ',0'
            $shortcut.Description = 'Open the context dashboard in Codex. No tray or chat command required.'
            # In native mode only the message-only listener owns the key.
            $shortcut.Hotkey = if ($entry.kind -eq 'start-menu' -and $hotkeyMode -eq 'shell') { 'CTRL+ALT+SHIFT+M' } else { '' }
            $shortcut.Save()
            $entry.present = $true; $entry.owned = $true
            $recordEntries += @{ kind = $entry.kind; path = $entry.path; hash = (Get-EntryHash $entry.path) }
        }
        $owner = @{ application = 'context-window-monitor'; schemaVersion = 1; pluginId = $PluginId; codexHome = $CodexHome; nodePath = $NodePath; bootstrapHash = (Get-EntryHash $bootstrap); iconHash = (Get-EntryHash $icon); launcherHash = (Get-EntryHash $launcher); launcherSourceHash = $sourceHash; entries = $recordEntries; hotkeyMode = $hotkeyMode; hotkey = $(if ($hotkeyMode -eq 'none') { '' } else { 'Ctrl+Alt+Shift+M' }) }
        $temporary = $ownerPath + '.' + [Guid]::NewGuid().ToString('N') + '.tmp'
        [IO.File]::WriteAllText($temporary, ($owner | ConvertTo-Json -Depth 8 -Compress), (New-Object System.Text.UTF8Encoding($false)))
        if (Test-Path -LiteralPath $ownerPath) { [IO.File]::Replace($temporary, $ownerPath, [NullString]::Value) }
        else { [IO.File]::Move($temporary, $ownerPath) }
        if ($plugin -and $configHash -and $recordEntries.Count -gt 0) {
            try {
                $target = Get-PreparedBrowserTarget $CodexHome
                Update-MonitorShortcutTarget $CodexHome $plugin $configHash $target
            } catch { [Console]::Error.WriteLine('Could not prepare the fast shortcut: ' + $_.Exception.Message) }
        }
        if ($hotkeyMode -eq 'native') {
            $listener = Get-HotkeyListener
            if (-not $listener) { Start-Process -FilePath $launcher -ArgumentList '--listen' -WindowStyle Hidden -ErrorAction Stop }
            for ($attempt = 0; $attempt -lt 16 -and (-not $listener -or -not $listener.state.registered); $attempt++) {
                Start-Sleep -Milliseconds 125
                $listener = Get-HotkeyListener
            }
        }
    }
    foreach($entry in $entries) {
        $entry.present = [IO.File]::Exists($entry.path)
        $saved = @(if ($owner) { $owner.entries | Where-Object { $_.path -eq $entry.path } })
        $entry.owned = [bool]($entry.present -and $saved.Count -eq 1 -and (Get-EntryHash $entry.path) -eq $saved[0].hash)
    }
    $bootstrapReady = $owner -and (Test-Path -LiteralPath $bootstrap -PathType Leaf) -and (Get-EntryHash $bootstrap) -eq $owner.bootstrapHash
    if ($owner -and $owner.PSObject.Properties['launcherHash']) { $bootstrapReady = $bootstrapReady -and (Test-Path -LiteralPath $launcher -PathType Leaf) -and (Get-EntryHash $launcher) -eq $owner.launcherHash }
    $registered = $bootstrapReady -and @($entries | Where-Object { $_.present -and $_.owned }).Count -gt 0
    if ($Mode -eq 'Check' -and $hotkeyMode -eq 'native') { $listener = Get-HotkeyListener }
    $hotkey = if ($listener -and $listener.state.registered) { $listener.state.hotkey } elseif ($hotkeyMode -eq 'shell' -and @($entries | Where-Object { $_.kind -eq 'start-menu' -and $_.present -and $_.owned }).Count -gt 0) { $owner.hotkey } else { '' }
    @{ registered = [bool]$registered; owned = [bool]($registered -and -not $preserved); bootstrapPath = $bootstrap; desktopPath = $links[0].path; startMenuPath = $links[1].path; hotkey = $hotkey; hotkeyMode = $hotkeyMode; hotkeyListener = $(if ($listener) { $listener.state } else { $null }); entries = $entries; preservedUserEdit = $preserved } | ConvertTo-Json -Depth 8 -Compress
} catch { Write-Error $_ -ErrorAction Continue; exit 1 }
finally { if ($locked) { $mutex.ReleaseMutex() }; if ($mutex) { $mutex.Dispose() } }
