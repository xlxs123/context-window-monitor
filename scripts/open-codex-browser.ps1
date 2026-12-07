[CmdletBinding()]
param([string]$LaunchUrl, [switch]$ResolveOnly)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

try {
    . (Join-Path $PSScriptRoot 'codex-browser-target.ps1')
    $target = Resolve-CodexBrowserTarget
    if ($ResolveOnly) { $target | ConvertTo-Json -Compress; exit 0 }
    Open-CodexBrowserTarget $target $LaunchUrl
} catch { Write-Error $_ -ErrorAction Continue; exit 1 }
