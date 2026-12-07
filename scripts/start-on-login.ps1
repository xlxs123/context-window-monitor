[CmdletBinding()]
param(
    [string]$PluginId,
    [string]$CodexHome,
    [string]$NodePath,
    [string]$CodexExecutable,
    [switch]$Open,
    [switch]$ShowErrors,
    [switch]$CheckOnly
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
# A damaged settings file must still leave a diagnostic for the hidden process.
$directory = $PSScriptRoot
$statusName = if ($Open) { 'launcher-last-run.json' } else { 'startup-last-run.json' }
$statusPath = Join-Path $directory $statusName
$elapsed = [Diagnostics.Stopwatch]::StartNew()
try {
    if (-not $PluginId -and -not $CodexHome) {
        $settingsName = if ($Open) { 'launcher-registration.json' } else { 'startup-registration.json' }
        $settings = Get-Content -LiteralPath (Join-Path $PSScriptRoot $settingsName) -Raw -Encoding UTF8 | ConvertFrom-Json
        $PluginId = $settings.pluginId
        $CodexHome = $settings.codexHome
        $NodePath = $settings.nodePath
    }
    if (-not $CodexHome) { throw 'Codex home was not supplied.' }
    $directory = Join-Path $CodexHome 'context-window-monitor'
    $statusPath = Join-Path $directory $statusName
    $selector = [regex]::Match($PluginId, '\Acontext-window-monitor@([A-Za-z0-9_-]+)\z')
    if (-not $selector.Success) { throw 'Invalid plugin selector.' }
    if (-not $CodexExecutable) {
        $command = Get-Command codex -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($command) { $CodexExecutable = $command.Source }
        else {
            $bin = Join-Path $env:LOCALAPPDATA 'OpenAI\Codex\bin'
            if (Test-Path -LiteralPath $bin) {
                $CodexExecutable = Get-ChildItem -LiteralPath $bin -Directory | ForEach-Object {
                    $candidate = Join-Path $_.FullName 'codex.exe'
                    if (Test-Path -LiteralPath $candidate -PathType Leaf) { Get-Item -LiteralPath $candidate }
                } | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1 -ExpandProperty FullName
            }
        }
    }
    if (-not $CodexExecutable -or -not (Test-Path -LiteralPath $CodexExecutable -PathType Leaf)) { throw 'Codex CLI was not found.' }
    $env:CODEX_HOME = $CodexHome
    $configHash = ''
    $configPath = Join-Path $CodexHome 'config.toml'
    if ($Open -and -not $CheckOnly -and [IO.File]::Exists($configPath)) {
        $algorithm = [Security.Cryptography.SHA256]::Create()
        try { $configHash = [BitConverter]::ToString($algorithm.ComputeHash([IO.File]::ReadAllBytes($configPath))).Replace('-', '') }
        finally { $algorithm.Dispose() }
    }
    $listing = & $CodexExecutable plugin list --marketplace $selector.Groups[1].Value --json
    if ($LASTEXITCODE -ne 0) { throw 'Could not read installed plugin status.' }
    $plugins = @((($listing -join "`n") | ConvertFrom-Json).installed | Where-Object { $_.pluginId -eq $PluginId })
    $status = 'not-installed'
    if ($plugins.Count -eq 1 -and $plugins[0].installed) {
        $status = 'disabled'
        if ($plugins[0].enabled) { $status = 'enabled' }
    }
    if (-not $Open -and $status -eq 'enabled' -and ($env:CONTEXT_MONITOR_DISABLE_DESKTOP_ENTRY -eq '1' -or $env:CONTEXT_MONITOR_DISABLE_LOGIN_STARTUP -eq '1')) { $status = 'disabled' }
    if ($status -eq 'enabled') {
        $plugin = $plugins[0]
        $roots = @()
        if ($plugin.source.source -eq 'local') { $roots += $plugin.source.path }
        foreach ($component in @($plugin.marketplaceName, $plugin.name, $plugin.version)) {
            if ($component -notmatch '^[A-Za-z0-9_.+@-]+$' -or $component -eq '.' -or $component -eq '..') { throw 'Invalid installed plugin path component.' }
        }
        $roots += Join-Path (Join-Path (Join-Path (Join-Path $CodexHome 'plugins\cache') $plugin.marketplaceName) $plugin.name) $plugin.version
        $launcher = $null
        foreach ($root in $roots) {
            $manifestPath = Join-Path $root '.codex-plugin\plugin.json'
            $candidate = Join-Path $root 'runtime\open-dashboard.mjs'
            if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf) -or -not (Test-Path -LiteralPath $candidate -PathType Leaf)) { continue }
            $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($manifest.name -eq 'context-window-monitor' -and $manifest.version -eq $plugin.version) { $launcher = $candidate; break }
        }
        if (-not $launcher) { throw 'The currently installed plugin runtime was not found.' }
        if (-not $NodePath -or -not (Test-Path -LiteralPath $NodePath -PathType Leaf)) {
            $nodeCommand = Get-Command node -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($nodeCommand) { $NodePath = $nodeCommand.Source }
        }
        if (-not $NodePath -or -not (Test-Path -LiteralPath $NodePath -PathType Leaf)) { throw 'Node.js was not found.' }
        if (-not $CheckOnly) {
            $launchArguments = @('--ensure')
            if ($Open) { $launchArguments = @('--recent') }
            $browserHelper = Join-Path (Split-Path -Parent (Split-Path -Parent $launcher)) 'scripts\codex-browser-target.ps1'
            $openDirectly = $Open -and (Test-Path -LiteralPath $browserHelper -PathType Leaf)
            if ($openDirectly) { $launchArguments += @('--defer-session', '--no-open') }
            $text = & $NodePath $launcher @launchArguments
            if ($LASTEXITCODE -ne 0) { throw 'The monitor could not start.' }
            $entry = ($text -join "`n") | ConvertFrom-Json
            if ($openDirectly) {
                . $browserHelper
                $target = Get-PreparedBrowserTarget $CodexHome
                try { Open-CodexBrowserTarget $target $entry.launchUrl }
                catch {
                    # The cached Store executable can disappear during an update.
                    $current = Resolve-CodexBrowserTarget
                    if ($current.executable -eq $target.executable) { throw }
                    $target = $current
                    Open-CodexBrowserTarget $target $entry.launchUrl
                }
                try { Update-MonitorShortcutTarget $CodexHome $plugin $configHash $target }
                catch { [Console]::Error.WriteLine('Could not prepare the fast shortcut: ' + $_.Exception.Message) }
            }
            if (-not $Open) {
                $trayReady = $entry.PSObject.Properties['desktopEntry'] -and $entry.desktopEntry -and $entry.desktopEntry.visible
                $shortcutReady = $entry.PSObject.Properties['persistentEntry'] -and $entry.persistentEntry -and $entry.persistentEntry.registered
                $hotkeyReady = $entry.PSObject.Properties['persistentEntry'] -and $entry.persistentEntry -and
                    $entry.persistentEntry.PSObject.Properties['hotkeyListener'] -and $entry.persistentEntry.hotkeyListener -and
                    $entry.persistentEntry.hotkeyListener.registered
                if (-not $trayReady -and -not $shortcutReady -and -not $hotkeyReady) { throw 'The monitor entry could not start.' }
            }
            $status = if ($Open) { 'opened' } else { 'started' }
        }
    }
    if ($Open -and $ShowErrors -and -not $CheckOnly -and $status -ne 'opened') { throw 'The context monitor plugin is disabled or uninstalled. Enable it in Codex Plugins before opening the monitor.' }
    $result = [PSCustomObject]@{ pluginId = $PluginId; status = $status; checkedAt = [DateTime]::UtcNow.ToString('o'); error = $null }
    if ($Open -and $status -eq 'opened') {
        $result | Add-Member -NotePropertyName dashboard -NotePropertyValue $entry
        $result | Add-Member -NotePropertyName mode -NotePropertyValue 'recovery'
        $result | Add-Member -NotePropertyName trigger -NotePropertyValue $env:CONTEXT_MONITOR_OPEN_TRIGGER
        $result | Add-Member -NotePropertyName handoffMs -NotePropertyValue $elapsed.ElapsedMilliseconds
    }
    if (-not $CheckOnly) {
        $null = New-Item -ItemType Directory -Path $directory -Force
        [IO.File]::WriteAllText($statusPath, ($result | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
    }
    $result | ConvertTo-Json -Depth 8 -Compress
} catch {
    if (-not $CheckOnly -and $statusPath) {
        $null = New-Item -ItemType Directory -Path $directory -Force
        [IO.File]::WriteAllText($statusPath, (@{ pluginId = $PluginId; status = 'failed'; checkedAt = [DateTime]::UtcNow.ToString('o'); error = $_.Exception.Message } | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
    }
    Write-Error $_ -ErrorAction Continue
    if ($Open -and $ShowErrors -and -not $CheckOnly) {
        Add-Type -AssemblyName System.Windows.Forms
        $null = [Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Codex Context Monitor', 'OK', 'Error')
    }
    exit 1
}
