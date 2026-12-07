function Resolve-CodexBrowserTarget {
    if (Get-Command Get-AppxPackage -ErrorAction SilentlyContinue) {
        $packages = @(Get-AppxPackage -Name OpenAI.Codex -ErrorAction Stop | Sort-Object { [Version]$_.Version } -Descending)
        foreach ($package in $packages) {
            $packageRoot = [IO.Path]::GetFullPath($package.InstallLocation).TrimEnd('\', '/')
            $manifestPath = Join-Path $packageRoot 'AppxManifest.xml'
            if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { continue }
            $manifest = New-Object System.Xml.XmlDocument
            $manifest.XmlResolver = $null
            $manifest.Load($manifestPath)
            foreach ($application in $manifest.SelectNodes('//*[local-name()="Application"]')) {
                if ($application.SelectNodes('.//*[local-name()="Protocol" and @Name="codex"]').Count -eq 0) { continue }
                $relativeExecutable = $application.GetAttribute('Executable')
                if (-not $relativeExecutable) { continue }
                $candidate = [IO.Path]::GetFullPath((Join-Path $packageRoot $relativeExecutable))
                if (-not $candidate.StartsWith($packageRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
                    throw 'The Codex executable is outside its package.'
                }
                if (Test-Path -LiteralPath $candidate -PathType Leaf) {
                    return [PSCustomObject]@{ method = 'desktop-executable'; executable = $candidate }
                }
            }
        }
    }
    if (Test-Path -LiteralPath 'Registry::HKEY_CLASSES_ROOT\codex') {
        return [PSCustomObject]@{ method = 'system-protocol'; executable = $null }
    }
    throw 'Codex Desktop was not found. Install Desktop or explicitly choose --external-browser.'
}

function Open-CodexBrowserTarget([object]$Target, [string]$LaunchUrl) {
    if ($LaunchUrl -notmatch '\Acodex://browser\?url=[A-Za-z0-9%._~+*-]+\z') { throw 'Invalid Codex browser launch URL.' }
    if ($Target.executable) {
        # Forward the encoded URL through the installed Desktop's single-instance route.
        Start-Process -FilePath $Target.executable -ArgumentList $LaunchUrl -ErrorAction Stop
    } else {
        Start-Process -FilePath $LaunchUrl -ErrorAction Stop
    }
}

function Get-MonitorConfigHash([string]$CodexHome) {
    $file = Join-Path $CodexHome 'config.toml'
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { return '' }
    $algorithm = [Security.Cryptography.SHA256]::Create()
    try { [BitConverter]::ToString($algorithm.ComputeHash([IO.File]::ReadAllBytes($file))).Replace('-', '') }
    finally { $algorithm.Dispose() }
}

function Get-PreparedBrowserTarget([string]$CodexHome) {
    $file = Join-Path $CodexHome 'context-window-monitor\shortcut-target.json'
    if (Test-Path -LiteralPath $file -PathType Leaf) {
        try {
            $target = Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json
            $executable = $target.desktopExecutable
            if ($target.schemaVersion -eq 1 -and $executable -match '^[A-Za-z]:[\\/]' -and (Test-Path -LiteralPath $executable -PathType Leaf)) {
                return [PSCustomObject]@{method = 'desktop-executable'; executable = $executable}
            }
        } catch { }
    }
    Resolve-CodexBrowserTarget
}

function Update-MonitorShortcutTarget([string]$CodexHome, [object]$Plugin, [string]$ConfigHash, [object]$Target) {
    # Only advertise a fast path backed by an enabled CLI result, an intact
    # installed cache, and the exact configuration read before the query.
    if (-not $ConfigHash -or $ConfigHash -ne (Get-MonitorConfigHash $CodexHome) -or -not $Plugin.enabled -or -not $Plugin.installed) { return }
    $selector = [regex]::Match($Plugin.pluginId, '\Acontext-window-monitor@([A-Za-z0-9_-]+)\z')
    if (-not $selector.Success -or $Plugin.version -notmatch '\A\d+\.\d+\.\d+(?:[-+][A-Za-z0-9.+_-]+)?\z') { return }
    $cache = Join-Path $CodexHome ("plugins\cache\" + $selector.Groups[1].Value + '\context-window-monitor')
    $install = Join-Path $cache $Plugin.version
    $manifestPath = Join-Path $install '.codex-plugin\plugin.json'
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf) -or -not (Test-Path -LiteralPath (Join-Path $install 'runtime\open-dashboard.mjs') -PathType Leaf)) { return }
    $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($manifest.name -ne 'context-window-monitor' -or $manifest.version -ne $Plugin.version) { return }

    $directory = Join-Path $CodexHome 'context-window-monitor'
    $null = New-Item -ItemType Directory -Path $directory -Force
    $path = Join-Path $directory 'shortcut-target.json'
    $temporary = $path + '.' + [Guid]::NewGuid().ToString('N') + '.tmp'
    $targetRecord = @{
        schemaVersion = 1
        pluginId = $Plugin.pluginId
        pluginVersion = $Plugin.version
        configHash = $ConfigHash
        cacheStamp = [IO.Directory]::GetLastWriteTimeUtc($cache).ToFileTimeUtc().ToString([Globalization.CultureInfo]::InvariantCulture)
        desktopExecutable = $Target.executable
    }
    try {
        [IO.File]::WriteAllText($temporary, ($targetRecord | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
        if ([IO.File]::Exists($path)) { [IO.File]::Replace($temporary, $path, [NullString]::Value) }
        else { [IO.File]::Move($temporary, $path) }
    } finally {
        if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}
