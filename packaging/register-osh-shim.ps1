<#
.SYNOPSIS
  Register or unregister a CLI command through the OpenShellOrg canonical shim directory (SH-1..SH-12).

.DESCRIPTION
  - User scope:    %USERPROFILE%\.local\bin and %USERPROFILE%\.local\bin\auto
  - Machine scope: %ProgramData%\osh\bin and %ProgramData%\osh\bin\auto
  Deploys the immutable osh-shim.exe dispatcher as <command>.exe (hardlink, or copy
  across volumes) and writes a UTF-8 (no BOM) <command>.shim.kdl manifest.
  Never appends the application's private install directory to PATH; places both the
  canonical shim directory and its auto subfolder at the HIGHEST priority (positions 0 and 1)
  in Registry PATH (preserving REG_EXPAND_SZ, never setx) so shims never get truncated.

  Spec: openshellorg/docs standard-cli-shims.adoc (SH-1..SH-17)
#>
[CmdletBinding()]
param(
  [ValidateSet('Register', 'Unregister', 'RepairPath')]
  [string]$Action = 'Register',

  [ValidateSet('User', 'Machine')]
  [string]$Scope = 'User',

  [string]$Command = 'dubx',
  [string]$TargetExe,
  [string]$StubExe,
  [string]$Owner = 'powershell',
  [string]$Package = 'dlang-supplemental.dubx',
  [string]$PackageVersion,
  [string]$ShimDir,
  [switch]$Force,
  [switch]$SkipPath
)

$ErrorActionPreference = 'Stop'
$Command = $Command.Trim()
if ($Command -match '(?i)\.(exe|cmd|bat)$') { $Command = $Command.Substring(0, $Command.Length - 4) }
if ([string]::IsNullOrWhiteSpace($Command) -or $Command -match '[/\\: ]' -or $Command -match '(?i)-windows-|-amd64|-x86_64|-arm64') {
  throw "Invalid or version-mangled command name (SH-7): '$Command'."
}

function Get-CanonicalShimDir {
  param([string]$Scope, [string]$Override)
  if ($Override) { return [IO.Path]::GetFullPath($Override) }
  if ($Scope -eq 'Machine') {
    return [IO.Path]::GetFullPath((Join-Path $env:ProgramData 'osh\bin'))
  }
  if (-not $env:USERPROFILE) { throw 'USERPROFILE is not set.' }
  return [IO.Path]::GetFullPath((Join-Path $env:USERPROFILE '.local\bin'))
}

function Escape-Kdl([string]$s) {
  if ($null -eq $s) { return '' }
  return $s.Replace('\', '\\').Replace('"', '\"')
}

function Unescape-Kdl([string]$raw) {
  $s = $raw.Trim()
  if ($s.Length -lt 2 -or $s[0] -ne [char]'"') { return $s }
  $out = New-Object System.Text.StringBuilder
  $esc = $false
  for ($i = 1; $i -lt $s.Length; $i++) {
    $c = $s[$i]
    if ($esc) { [void]$out.Append($c); $esc = $false }
    elseif ($c -eq [char]'\') { $esc = $true }
    elseif ($c -eq [char]'"') { break }
    else { [void]$out.Append($c) }
  }
  return $out.ToString()
}

function Read-ShimManifest([string]$path) {
  $rec = @{ command = ''; target = ''; owner = ''; package = ''; packageVersion = ''; workingDir = ''; sha256 = '' }
  if (-not (Test-Path $path)) { return $rec }
  foreach ($raw in [IO.File]::ReadAllLines($path)) {
    $line = $raw.Trim()
    if ($line.Length -eq 0 -or $line.StartsWith('//') -or $line.StartsWith('#')) { continue }
    if ($line.StartsWith('command ')) { $rec.command = Unescape-Kdl $line.Substring(8) }
    elseif ($line.StartsWith('target ')) { $rec.target = Unescape-Kdl $line.Substring(7) }
    elseif ($line.StartsWith('owner ')) { $rec.owner = Unescape-Kdl $line.Substring(6) }
    elseif ($line.StartsWith('package ')) { $rec.package = Unescape-Kdl $line.Substring(8) }
    elseif ($line.StartsWith('package-version ')) { $rec.packageVersion = Unescape-Kdl $line.Substring(16) }
    elseif ($line.StartsWith('working-dir ')) { $rec.workingDir = Unescape-Kdl $line.Substring(12) }
    elseif ($line.StartsWith('sha256 ')) { $rec.sha256 = Unescape-Kdl $line.Substring(7) }
  }
  return $rec
}

function Write-Utf8NoBomAtomic([string]$path, [string]$text) {
  $dir = Split-Path -Parent $path
  if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
  $tmp = "$path.tmp"
  [IO.File]::WriteAllText($tmp, $text, [Text.UTF8Encoding]::new($false))
  Move-Item -Force $tmp $path
}

function Normalize-PathEntry([string]$p) {
  if ([string]::IsNullOrWhiteSpace($p)) { return '' }
  $expanded = [Environment]::ExpandEnvironmentVariables($p.Trim())
  return $expanded.TrimEnd('\').ToLowerInvariant()
}

function Test-PathContainsDir([string]$pathValue, [string]$dir) {
  $want = Normalize-PathEntry $dir
  foreach ($part in $pathValue -split ';') {
    if ((Normalize-PathEntry $part) -eq $want) { return $true }
  }
  return $false
}

function Get-PreferredPathEntries([string]$baseDir, [string]$autoDir, [string]$scope, [Microsoft.Win32.RegistryValueKind]$kind) {
  if ($kind -eq [Microsoft.Win32.RegistryValueKind]::ExpandString) {
    if ($scope -eq 'Machine') { return @('%ProgramData%\osh\bin', '%ProgramData%\osh\bin\auto') }
    return @('%USERPROFILE%\.local\bin', '%USERPROFILE%\.local\bin\auto')
  }
  return @($baseDir, $autoDir)
}

function Broadcast-EnvironmentChange {
  if (-not ('Win32.OshShimEnv' -as [type])) {
    Add-Type -Namespace Win32 -Name OshShimEnv -MemberDefinition @'
      [System.Runtime.InteropServices.DllImport("user32.dll", SetLastError=true, CharSet=System.Runtime.InteropServices.CharSet.Unicode)]
      public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint Msg, UIntPtr wParam, string lParam, uint flags, uint timeout, out UIntPtr result);
'@
  }
  $result = [UIntPtr]::Zero
  [void][Win32.OshShimEnv]::SendMessageTimeout([IntPtr]0xffff, 0x1A, [UIntPtr]::Zero, 'Environment', 2, 5000, [ref]$result)
}

function Repair-UnprioritizedShimPath {
  param(
    [string]$BaseDir,
    [string]$AutoDir,
    [string]$Scope,
    [switch]$OnlyIfPresent,
    [switch]$BestEffort
  )
  $isMachine = ($Scope -eq 'Machine')
  $hive = if ($isMachine) { [Microsoft.Win32.Registry]::LocalMachine } else { [Microsoft.Win32.Registry]::CurrentUser }
  $subKey = if ($isMachine) { 'SYSTEM\CurrentControlSet\Control\Session Manager\Environment' } else { 'Environment' }

  $readKey = $hive.OpenSubKey($subKey, $false)
  if (-not $readKey) {
    if ($BestEffort) { return }
    throw "Cannot open registry key for $Scope PATH."
  }
  $kind = [Microsoft.Win32.RegistryValueKind]::ExpandString
  $current = ''
  try {
    try {
      $kind = $readKey.GetValueKind('Path')
      $current = [string]$readKey.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    } catch {
      $current = ''
    }
  } finally {
    $readKey.Close()
  }

  $wantBase = Normalize-PathEntry $BaseDir
  $wantAuto = Normalize-PathEntry $AutoDir
  $parts = @($current -split ';' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })

  $baseIdx = -1; $autoIdx = -1; $baseCount = 0; $autoCount = 0
  for ($i = 0; $i -lt $parts.Count; $i++) {
    $n = Normalize-PathEntry $parts[$i]
    if ($n -eq $wantBase) { if ($baseIdx -eq -1) { $baseIdx = $i }; $baseCount++ }
    if ($n -eq $wantAuto) { if ($autoIdx -eq -1) { $autoIdx = $i }; $autoCount++ }
  }

  if ($OnlyIfPresent -and $baseCount -eq 0 -and $autoCount -eq 0) {
    return
  }

  $alreadyTop = ($baseIdx -eq 0) -and ($autoIdx -eq 1) -and ($baseCount -eq 1) -and ($autoCount -eq 1)
  if ($alreadyTop) {
    if (-not $OnlyIfPresent) {
      Write-Host "Already at top of $Scope PATH: $BaseDir ; $AutoDir"
    }
    return
  }

  $wasPresentUnprioritized = ($baseCount -gt 0) -or ($autoCount -gt 0)
  $entries = Get-PreferredPathEntries $BaseDir $AutoDir $Scope $kind
  $rest = @($parts | Where-Object {
    $n = Normalize-PathEntry $_
    ($n -ne $wantBase) -and ($n -ne $wantAuto)
  })
  $ordered = @($entries[0], $entries[1]) + $rest
  $newValue = $ordered -join ';'

  try {
    $writeKey = $hive.OpenSubKey($subKey, $true)
    if (-not $writeKey) { throw "Cannot open $Scope PATH registry key for write." }
    try {
      $writeKey.SetValue('Path', $newValue, $kind)
    } finally {
      $writeKey.Close()
    }
    Broadcast-EnvironmentChange
    if ($wasPresentUnprioritized) {
      Write-Host "Detected unprioritized $Scope shim PATH (base idx=$baseIdx count=$baseCount, auto idx=$autoIdx count=$autoCount); corrected to top of $Scope PATH (indices 0 and 1): $($entries[0]);$($entries[1])"
    } else {
      Write-Host "Placed at top of $Scope PATH (in-place, no setx): $($entries[0]);$($entries[1])"
    }
  } catch {
    if ($BestEffort) {
      Write-Warning "Detected unprioritized $Scope shim PATH (base idx=$baseIdx, auto idx=$autoIdx) but could not update without elevation. Run elevated: pathman shim ensure-path --scope=$($Scope.ToLowerInvariant())"
      return
    }
    throw
  }
}

function Ensure-ShimDirsOnPath {
  param([string]$BaseDir, [string]$AutoDir, [string]$Scope)
  New-Item -ItemType Directory -Force -Path $BaseDir | Out-Null
  New-Item -ItemType Directory -Force -Path $AutoDir | Out-Null
  Repair-UnprioritizedShimPath -BaseDir $BaseDir -AutoDir $AutoDir -Scope $Scope

  # Also detect and repair unprioritized canonical shim paths in the sibling scope if already present
  if ($Scope -eq 'User' -and $env:ProgramData) {
    $machBase = [IO.Path]::GetFullPath((Join-Path $env:ProgramData 'osh\bin'))
    Repair-UnprioritizedShimPath -BaseDir $machBase -AutoDir (Join-Path $machBase 'auto') -Scope 'Machine' -OnlyIfPresent -BestEffort
  } elseif ($Scope -eq 'Machine' -and $env:USERPROFILE -and ($env:USERPROFILE -notmatch '(?i)\\systemprofile$')) {
    $userBase = [IO.Path]::GetFullPath((Join-Path $env:USERPROFILE '.local\bin'))
    Repair-UnprioritizedShimPath -BaseDir $userBase -AutoDir (Join-Path $userBase 'auto') -Scope 'User' -OnlyIfPresent -BestEffort
  }
}

function Deploy-Dispatcher([string]$Stub, [string]$Dest) {
  if (Test-Path $Dest) { Remove-Item -Force $Dest }
  try {
    New-Item -ItemType HardLink -Path $Dest -Target $Stub | Out-Null
  } catch {
    Copy-Item -Force $Stub $Dest
  }
}

$dir = Get-CanonicalShimDir -Scope $Scope -Override $ShimDir
$manifestPath = Join-Path $dir ($Command + '.shim.kdl')
$shimBin = Join-Path $dir ($Command + '.exe')

if ($Action -eq 'RepairPath') {
  Ensure-ShimDirsOnPath -BaseDir $dir -AutoDir (Join-Path $dir 'auto') -Scope $Scope
  exit 0
}

if ($Action -eq 'Unregister') {
  if (-not (Test-Path $manifestPath) -and -not (Test-Path $shimBin)) {
    Write-Host "Shim not found: $Command"
    exit 0
  }
  if (Test-Path $manifestPath) {
    $existing = Read-ShimManifest $manifestPath
    if ($existing.owner -and $existing.owner -ne $Owner -and -not $Force) {
      throw "Refusing to remove shim '$Command' (SH-12): owned by '$($existing.owner)', not '$Owner'. Pass -Force to override."
    }
    Remove-Item -Force $manifestPath
  }
  if (Test-Path $shimBin) { Remove-Item -Force $shimBin }
  Write-Host "Removed shim '$Command' from $dir"
  exit 0
}

if ([string]::IsNullOrWhiteSpace($TargetExe)) { throw 'TargetExe is required for -Action Register.' }
if (-not (Test-Path $TargetExe) -or -not (Test-Path $TargetExe -PathType Leaf)) {
  throw "Target executable does not exist: $TargetExe"
}
$absTarget = (Resolve-Path $TargetExe).Path

if ([string]::IsNullOrWhiteSpace($StubExe)) {
  $defaultStub = Join-Path $PSScriptRoot 'osh-shim.exe'
  if (Test-Path $defaultStub) { $StubExe = $defaultStub }
}
if ([string]::IsNullOrWhiteSpace($StubExe) -or -not (Test-Path $StubExe)) {
  throw "Immutable Windows dispatcher stub osh-shim.exe not found (SH-3): '$StubExe'."
}
$absStub = (Resolve-Path $StubExe).Path

if ([string]::IsNullOrWhiteSpace($PackageVersion)) {
  try {
    $PackageVersion = [Diagnostics.FileVersionInfo]::GetVersionInfo($absTarget).ProductVersion
  } catch { $PackageVersion = '' }
  if ([string]::IsNullOrWhiteSpace($PackageVersion)) { $PackageVersion = '0.0.0' }
}

if (Test-Path $manifestPath) {
  $existing = Read-ShimManifest $manifestPath
  $sameOwner = ($existing.owner -eq $Owner) -and (($existing.package -eq $Package) -or [string]::IsNullOrWhiteSpace($Package))
  if (-not $sameOwner -and -not $Force) {
    Write-Error "Shim conflict (SH-11): '$Command' is already owned by owner='$($existing.owner)' package='$($existing.package)' (target: $($existing.target)). Re-run with -Force to override."
    exit 2
  }
} elseif ((Test-Path $shimBin) -and -not $Force) {
  Write-Error "Shim conflict (SH-11): untracked binary already exists at '$shimBin'. Re-run with -Force to override."
  exit 2
}

New-Item -ItemType Directory -Force -Path $dir | Out-Null
$hash = (Get-FileHash -Algorithm SHA256 -Path $absTarget).Hash.ToLowerInvariant()

Deploy-Dispatcher -Stub $absStub -Dest $shimBin

$kdl = @"
shim version=1 {
    command "$(Escape-Kdl $Command)"
    target "$(Escape-Kdl $absTarget)"
    owner "$(Escape-Kdl $Owner)"
    package "$(Escape-Kdl $Package)"
    package-version "$(Escape-Kdl $PackageVersion)"
    working-dir "inherit"
    sha256 "$(Escape-Kdl $hash)"
}
"@
Write-Utf8NoBomAtomic $manifestPath ($kdl.Replace("`r`n", "`n"))

if (-not $SkipPath -and -not $ShimDir) {
  Ensure-ShimDirsOnPath -BaseDir $dir -AutoDir (Join-Path $dir 'auto') -Scope $Scope
}

Write-Host "Registered SH-n shim '$Command' -> $absTarget"
