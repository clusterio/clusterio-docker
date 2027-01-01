<#
.SYNOPSIS
    Fast iterative reload for bind-mounted external Clusterio plugins in Docker.

.DESCRIPTION
    Rebuilds a single local plugin checkout, guards against duplicate local
    node_modules/@clusterio packages, reloads ONLY the minimal affected layer
    (web manifest refresh, controller restart, host restart, or Factorio
    instance restart for Lua), and verifies /api/plugins reports the live build.

    Works with both Windows PowerShell 5.1 and PowerShell 7 (pwsh).

.PARAMETER PluginPath
    Path to the local plugin directory (containing package.json).

.PARAMETER Layer
    Minimal layer to reload:
      web        - Rebuild UI only; skips controller restart if CLUSTERIO_DEV_WEB_RELOAD=true.
      controller - Rebuild and restart only the controller (running Factorio servers stay up).
      host       - Rebuild and restart only the target host container(s).
      lua        - Rebuild and restart only the named Factorio instance (-Instance required).
      all        - Rebuild and restart controller plus host container(s).

.PARAMETER ControllerContainer
    Docker container name for the controller (default: clusterio-controller).

.PARAMETER HostContainers
    Docker container name(s) for host reload (default: @("clusterio-host-1")).

.PARAMETER Instance
    Factorio instance name to restart when -Layer lua is selected.

.PARAMETER ControllerUrl
    Controller HTTP base URL used to verify /api/plugins (default: http://localhost:8080).

.PARAMETER BuildCommand
    Optional explicit build command (e.g. "pnpm --filter my-plugin build").
    When omitted, auto-detects pnpm vs npm and runs the package's "build" script if present.

.PARAMETER NoBuild
    Skip building the plugin; only run the duplicate-@clusterio guard, reload, and verify.

.PARAMETER CleanDuplicateClusterio
    Remove plugin/node_modules/@clusterio on the host before reloading (useful for read-only
    bind mounts; omitted by default so host devDependencies used by local tsc/vitest stay intact).

.PARAMETER DryRun
    Print planned steps without building or touching Docker.

.EXAMPLE
    .\tools\dev-reload.ps1 -PluginPath ..\chat_relay -Layer controller

.EXAMPLE
    .\tools\dev-reload.ps1 -PluginPath ..\clusterio-asset-library\packages\plugin -Layer web

.EXAMPLE
    .\tools\dev-reload.ps1 -PluginPath ..\clusterio-atlas\docker\seed-data\external_plugins\clusterio_atlas -Layer lua -Instance main
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$PluginPath,

    [ValidateSet("web", "controller", "host", "lua", "all")]
    [string]$Layer = "controller",

    [string]$ControllerContainer = "clusterio-controller",

    [string[]]$HostContainers = @("clusterio-host-1"),

    [string]$Instance = "",

    [string]$ControllerUrl = "http://localhost:8080",

    [string]$BuildCommand = "",

    [switch]$NoBuild,

    [switch]$CleanDuplicateClusterio,

    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Write-Step([string]$Message) {
    Write-Host "[dev-reload] $Message" -ForegroundColor Cyan
}

function Invoke-Checked([string]$File, [string[]]$Arguments, [string]$WorkingDirectory = "") {
    if ($DryRun) {
        $dirPrefix = if ($WorkingDirectory) { "($WorkingDirectory) " } else { "" }
        Write-Host "[dry-run] $dirPrefix$File $($Arguments -join ' ')" -ForegroundColor Yellow
        return ""
    }
    if ($WorkingDirectory) {
        Push-Location $WorkingDirectory
    }
    try {
        $output = & $File @Arguments
        if ($LASTEXITCODE -ne 0) {
            throw "Command failed with exit code ${LASTEXITCODE}: $File $($Arguments -join ' ')"
        }
        return ($output -join "`n")
    } finally {
        if ($WorkingDirectory) {
            Pop-Location
        }
    }
}

function Find-WorkspacePackageManager([string]$Dir) {
    $current = (Resolve-Path $Dir).Path
    while ($current) {
        if (Test-Path (Join-Path $current "pnpm-lock.yaml")) { return "pnpm" }
        if (Test-Path (Join-Path $current "package-lock.json")) { return "npm" }
        $parent = Split-Path -Parent $current
        if (-not $parent -or $parent -eq $current) { break }
        $current = $parent
    }
    return "npm"
}

function Test-ContainerDevWebReload([string]$Container) {
    $envLines = & docker inspect --format "{{range .Config.Env}}{{println .}}{{end}}" $Container 2>$null
    if ($LASTEXITCODE -ne 0) { return $false }
    return ($envLines -contains "CLUSTERIO_DEV_WEB_RELOAD=true")
}

function Wait-ControllerPlugins([string]$Url, [int]$TimeoutSeconds = 45) {
    $endpoint = ($Url.TrimEnd("/")) + "/api/plugins"
    if ($DryRun) {
        Write-Host "[dry-run] GET $endpoint (timeout ${TimeoutSeconds}s)" -ForegroundColor Yellow
        return @()
    }
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $lastError = $null
    while ((Get-Date) -lt $deadline) {
        try {
            $resp = Invoke-RestMethod -Uri $endpoint -Method Get -TimeoutSec 5
            return @($resp)
        } catch {
            $lastError = $_.Exception.Message
            Start-Sleep -Seconds 1
        }
    }
    throw "Controller did not answer at $endpoint within ${TimeoutSeconds}s. Last error: $lastError"
}

# 1. Resolve and validate plugin directory
$resolvedPlugin = (Resolve-Path -LiteralPath $PluginPath).Path
$pkgJsonPath = Join-Path $resolvedPlugin "package.json"
if (-not (Test-Path $pkgJsonPath)) {
    throw "No package.json found at $pkgJsonPath"
}
$pkg = Get-Content -Raw $pkgJsonPath | ConvertFrom-Json
$pkgName = [string]$pkg.name
$pkgVersion = [string]$pkg.version
$hasBuildScript = $pkg.PSObject.Properties["scripts"] -and $pkg.scripts -and $pkg.scripts.PSObject.Properties["build"]

if ($Layer -eq "lua" -and -not $Instance) {
    throw "-Layer lua requires -Instance <name> so only the target Factorio server is restarted."
}

Write-Step "Plugin: $pkgName@$pkgVersion ($resolvedPlugin) | Layer: $Layer"

# 2. Build plugin locally
if (-not $NoBuild) {
    if ($BuildCommand) {
        Write-Step "Running custom build command: $BuildCommand"
        if ($DryRun) {
            Write-Host "[dry-run] ($resolvedPlugin) $BuildCommand" -ForegroundColor Yellow
        } else {
            Push-Location $resolvedPlugin
            try {
                Invoke-Expression $BuildCommand
                if ($LASTEXITCODE -ne 0) {
                    throw "Build command failed with exit code $LASTEXITCODE"
                }
            } finally {
                Pop-Location
            }
        }
    } elseif ($hasBuildScript) {
        $pm = Find-WorkspacePackageManager $resolvedPlugin
        $pmBin = if ($pm -eq "pnpm" -and (Get-Command "pnpm.cmd" -ErrorAction SilentlyContinue)) { "pnpm.cmd" }
                 elseif ($pm -eq "npm" -and (Get-Command "npm.cmd" -ErrorAction SilentlyContinue)) { "npm.cmd" }
                 else { $pm }
        Write-Step "Building with $pmBin run build..."
        Invoke-Checked $pmBin @("run", "build") $resolvedPlugin | Out-Null
    } else {
        Write-Step "No 'build' script in package.json — skipping build step"
    }
}

# 3. Warn (or clean when requested) about local node_modules/@clusterio
$dupClusterio = Join-Path $resolvedPlugin "node_modules\@clusterio"
if (Test-Path $dupClusterio) {
    if ($CleanDuplicateClusterio) {
        Write-Step "Removing local $dupClusterio (-CleanDuplicateClusterio)"
        if (-not $DryRun) {
            Remove-Item -LiteralPath $dupClusterio -Recurse -Force
        }
    } else {
        Write-Warning "Local $dupClusterio exists (normal for host devDependencies; note that writable Docker mounts strip it at startup, while :ro mounts require -CleanDuplicateClusterio or staging without node_modules/@clusterio)."
    }
}

# 4. Verify target container(s) exist
if (-not $DryRun) {
    & docker inspect $ControllerContainer >$null 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "Controller container '$ControllerContainer' not found. Pass -ControllerContainer <name>."
    }
}

# 5. Reload only the minimal layer
switch ($Layer) {
    "web" {
        if ($DryRun) {
            Write-Step "Dry run — CLUSTERIO_DEV_WEB_RELOAD on $ControllerContainer is unverified (Docker not inspected)."
            Write-Host "[dry-run] If CLUSTERIO_DEV_WEB_RELOAD=true: skip controller restart (hard-refresh browser to load new bundle; requires mounted or staged dist/web)." -ForegroundColor Yellow
            Write-Host "[dry-run] Otherwise: docker restart $ControllerContainer (hosts stay up)." -ForegroundColor Yellow
        } elseif (Test-ContainerDevWebReload $ControllerContainer) {
            Write-Step "CLUSTERIO_DEV_WEB_RELOAD=true detected on $ControllerContainer — skipping controller restart (hard-refresh browser to load new bundle)"
        } else {
            Write-Step "CLUSTERIO_DEV_WEB_RELOAD is not enabled on $ControllerContainer — restarting controller to reload dist/web/manifest.json"
            Invoke-Checked "docker" @("restart", $ControllerContainer) | Out-Null
        }
    }
    "controller" {
        Write-Step "Restarting controller only ($ControllerContainer) — running Factorio servers on hosts stay up..."
        Invoke-Checked "docker" @("restart", $ControllerContainer) | Out-Null
    }
    "host" {
        foreach ($hostName in $HostContainers) {
            Write-Step "Restarting host ($hostName)..."
            Invoke-Checked "docker" @("restart", $hostName) | Out-Null
        }
    }
    "lua" {
        Write-Step "Restarting Factorio instance '$Instance' via $ControllerContainer (re-patches Lua module into save)..."
        $ctlCmd = "/clusterio/node_modules/.bin/clusterioctl"
        $ctlCfg = "/clusterio/tokens/config-control.json"
        Invoke-Checked "docker" @("exec", "-u", "clusterio", $ControllerContainer, $ctlCmd, "instance", "stop", $Instance, "--config", $ctlCfg) | Out-Null
        Invoke-Checked "docker" @("exec", "-u", "clusterio", $ControllerContainer, $ctlCmd, "instance", "start", $Instance, "--config", $ctlCfg) | Out-Null
    }
    "all" {
        Write-Step "Restarting controller ($ControllerContainer)..."
        Invoke-Checked "docker" @("restart", $ControllerContainer) | Out-Null
        foreach ($hostName in $HostContainers) {
            Write-Step "Restarting host ($hostName)..."
            Invoke-Checked "docker" @("restart", $hostName) | Out-Null
        }
    }
}

# 6. Verify live plugin status from /api/plugins
Write-Step "Verifying loaded plugins at $ControllerUrl/api/plugins..."
$plugins = @(Wait-ControllerPlugins -Url $ControllerUrl)
if (-not $DryRun) {
    $match = $plugins | Where-Object {
        ($_.PSObject.Properties["npmPackage"] -and $_.npmPackage -eq $pkgName) -or
        $_.name -eq (Split-Path -Leaf $resolvedPlugin)
    } | Select-Object -First 1
    if ($match) {
        $webInfo = if ($match.web -and $match.web.PSObject.Properties["main"] -and $match.web.main) { "web.main=$($match.web.main)" }
                   elseif ($match.web -and $match.web.PSObject.Properties["error"] -and $match.web.error) { "web.error=$($match.web.error)" }
                   else { "no web bundle" }
        Write-Host "[dev-reload] LIVE: $($match.name)@$($match.version) loaded=$($match.loaded) enabled=$($match.enabled) ($webInfo)" -ForegroundColor Green
        if (-not $match.loaded) {
            throw "Plugin '$($match.name)' is listed by the controller but loaded=false. Check: docker logs $ControllerContainer"
        }
    } else {
        Write-Warning "Controller answered ($($plugins.Count) plugins), but '$pkgName' was not found in /api/plugins. Check your external_plugins bind mount."
    }
}
