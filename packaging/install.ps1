#Requires -Version 5.1
<#
.SYNOPSIS
  Install dubx to a Programs folder and register it via OpenShellOrg CLI Shims (SH-n).

.DESCRIPTION
  Default install root: %LOCALAPPDATA%\Programs\dlang-supplemental\dubx
  Copies dubx.exe (and LICENSE if present), registers the `dubx` command in the
  canonical shim directory (%USERPROFILE%\.local\bin for User scope,
  %ProgramData%\osh\bin for Machine scope) using the immutable osh-shim.exe
  dispatcher and a dubx.shim.kdl manifest. Never appends the private install folder
  to PATH; also cleans up any legacy per-app PATH entry from earlier installs.
  Backends (redub, dub-publish) are separate installs.

.PARAMETER Prefix
  Install directory (contains dubx.exe).

.PARAMETER SkipPath
  Install files and shim only; do not modify PATH.

.PARAMETER Scope
  Shim scope: User/Local (default) or System/Machine (requires elevation).

.PARAMETER StubExe
  Optional path to the immutable osh-shim.exe dispatcher stub.
#>
[CmdletBinding()]
param(
    [string] $Prefix = $(Join-Path $env:LOCALAPPDATA "Programs\dlang-supplemental\dubx"),
    [switch] $SkipPath,
    [ValidateSet("User", "Local", "System", "Machine")]
    [string] $Scope = "User",
    [string] $StubExe = ""
)

$ErrorActionPreference = "Stop"
$shimScope = if ($Scope -in @("System", "Machine")) { "Machine" } else { "User" }
$shimDir = if ($shimScope -eq "Machine") { Join-Path $env:ProgramData "osh\bin" } else { Join-Path $env:USERPROFILE ".local\bin" }

function Get-SourceExe {
    $here = $PSScriptRoot
    $candidates = @(
        (Join-Path $here "dubx.exe"),
        (Join-Path (Split-Path $here -Parent) "dubx.exe"),
        (Join-Path (Get-Location) "dubx.exe")
    )
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c) { return (Resolve-Path $c).Path }
    }
    throw "dubx.exe not found next to this script, repo root, or cwd."
}

function Find-OshShimStub([string]$Explicit) {
    if ($Explicit -and (Test-Path -LiteralPath $Explicit)) { return (Resolve-Path $Explicit).Path }
    if ($env:OSH_SHIM_STUB -and (Test-Path -LiteralPath $env:OSH_SHIM_STUB)) { return (Resolve-Path $env:OSH_SHIM_STUB).Path }
    $here = $PSScriptRoot
    $repoRoot = Split-Path $here -Parent
    $orgRoot = Split-Path $repoRoot -Parent
    $hiveRoot = Split-Path $orgRoot -Parent
    $candidates = @(
        (Join-Path $here "osh-shim.exe"),
        (Join-Path $repoRoot "osh-shim.exe"),
        (Join-Path $hiveRoot "dev-centr\ibex-install-builder\osh-shim.exe"),
        (Join-Path $hiveRoot "dev-centr\pathman\osh-shim.exe"),
        (Join-Path $env:LOCALAPPDATA "Programs\DevCentr\Pathman\osh-shim.exe"),
        (Join-Path $env:LOCALAPPDATA "Rundock\engine\osh-shim.exe")
    )
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c)) { return (Resolve-Path $c).Path }
    }
    return $null
}

function Remove-LegacyPathEntry([string]$Dir, [string]$TargetScope) {
    $isMachine = ($TargetScope -eq "Machine")
    $hive = if ($isMachine) { [Microsoft.Win32.Registry]::LocalMachine } else { [Microsoft.Win32.Registry]::CurrentUser }
    $subKey = if ($isMachine) { "SYSTEM\CurrentControlSet\Control\Session Manager\Environment" } else { "Environment" }
    try {
        $key = $hive.OpenSubKey($subKey, $true)
        if (-not $key) { return }
        try {
            $kind = $key.GetValueKind("Path")
            $cur = [string]$key.GetValue("Path", "", [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            $want = [Environment]::ExpandEnvironmentVariables($Dir.Trim()).TrimEnd('\').ToLowerInvariant()
            $parts = @($cur -split ";" | Where-Object { $_.Trim() -ne "" })
            $kept = @($parts | Where-Object {
                [Environment]::ExpandEnvironmentVariables($_.Trim()).TrimEnd('\').ToLowerInvariant() -ne $want
            })
            if ($kept.Count -ne $parts.Count) {
                $key.SetValue("Path", ($kept -join ";"), $kind)
                Write-Host "Removed legacy per-app $TargetScope PATH entry: $Dir"
            }
        } finally { $key.Close() }
    } catch { }
}

$exeSrc = Get-SourceExe
New-Item -ItemType Directory -Force -Path $Prefix | Out-Null
$installed = Join-Path $Prefix "dubx.exe"
if ($exeSrc.ToLowerInvariant() -ne [IO.Path]::GetFullPath($installed).ToLowerInvariant()) {
    Copy-Item -LiteralPath $exeSrc -Destination $installed -Force
}

$licenseSrc = Join-Path (Split-Path $exeSrc -Parent) "LICENSE"
if (Test-Path -LiteralPath $licenseSrc) {
    Copy-Item -LiteralPath $licenseSrc -Destination (Join-Path $Prefix "LICENSE") -Force
}

$regSrc = Join-Path $PSScriptRoot "register-osh-shim.ps1"
$regDest = Join-Path $Prefix "register-osh-shim.ps1"
if (Test-Path -LiteralPath $regSrc) {
    Copy-Item -LiteralPath $regSrc -Destination $regDest -Force
}

$stubSrc = Find-OshShimStub $StubExe
$stubDest = Join-Path $Prefix "osh-shim.exe"
if ($stubSrc) {
    Copy-Item -LiteralPath $stubSrc -Destination $stubDest -Force
}

$uninstall = Join-Path $Prefix "uninstall.ps1"
$uninstallBody = @(
    "#Requires -Version 5.1",
    '$ErrorActionPreference = "Stop"',
    '$Prefix = Split-Path -Parent $MyInvocation.MyCommand.Path',
    "`$shimScope = '$shimScope'",
    '$reg = Join-Path $Prefix "register-osh-shim.ps1"',
    'if (Test-Path -LiteralPath $reg) {',
    '    & $reg -Action Unregister -Command "dubx" -Owner "dubx" -Scope $shimScope',
    '}',
    'Remove-Item -LiteralPath $Prefix -Recurse -Force',
    'Write-Host "Removed $Prefix and unregistered dubx CLI shim."',
    'Write-Host "Open a new shell if the command is still cached."'
) -join "`n"
[IO.File]::WriteAllText($uninstall, $uninstallBody + "`n", [Text.UTF8Encoding]::new($false))

Remove-LegacyPathEntry -Dir $Prefix -TargetScope $shimScope

if ((Test-Path -LiteralPath $regDest) -and (Test-Path -LiteralPath $stubDest)) {
    $regParams = @{
        Action    = "Register"
        Command   = "dubx"
        TargetExe = $installed
        StubExe   = $stubDest
        Owner     = "dubx"
        Package   = "dlang-supplemental.dubx"
        Scope     = $shimScope
    }
    if ($SkipPath) { $regParams.SkipPath = $true }
    & $regDest @regParams
} elseif (Get-Command ibex -ErrorAction SilentlyContinue) {
    $ibexArgs = @("shim", "add", "dubx", $installed, "--owner=dubx", "--package=dlang-supplemental.dubx", "--scope=$($shimScope.ToLowerInvariant())")
    if ($SkipPath) { $ibexArgs += "--no-path" }
    & ibex @ibexArgs
} else {
    throw "osh-shim.exe dispatcher not found (SH-3). Bundle osh-shim.exe next to install.ps1, set OSH_SHIM_STUB, or install DevCentr Ibex."
}

if (-not $SkipPath) {
    $env:Path = [Environment]::GetEnvironmentVariable("Path", "Machine") + ";" +
        [Environment]::GetEnvironmentVariable("Path", "User")
}

Write-Host "Installed: $installed"
try {
    & $installed version
} catch {
    Write-Host "(version check skipped: $_)"
}

Write-Host ""
Write-Host "dubx routes to backends on PATH:"
Write-Host "  - redub (or dub) for builds"
Write-Host "  - dub-publish for registry ops - install from"
Write-Host "    https://github.com/dlang-supplemental/dub-publish/releases"
Write-Host "Check: dubx which"
Write-Host ""
$autoShimDir = Join-Path $shimDir "auto"
Write-Host "Refresh PATH in other open shells (canonical shim dirs: $shimDir ; $autoShimDir):"
Write-Host "  PowerShell:  `$env:Path = [Environment]::GetEnvironmentVariable('Path','Machine') + ';' + [Environment]::GetEnvironmentVariable('Path','User')"
Write-Host ('  nushell:     $env.PATH = ($env.PATH | where { |p| $p != ''' + $shimDir + ''' and $p != ''' + $autoShimDir + ''' } | prepend [''' + $shimDir + ''' ''' + $autoShimDir + '''])')
Write-Host ('  bash/zsh:    export PATH="' + $shimDir + ':' + $autoShimDir + ':$PATH"')
Write-Host ""
Write-Host "Uninstall: powershell -File `"$uninstall`""
Write-Host ('Or from nushell:  nu -c "powershell -File ''' + $uninstall + '''"')
