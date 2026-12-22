#!/usr/bin/env pwsh
<#
.SYNOPSIS
  quota-router.ps1 - Cloudflare WARP free-tier quota router + access check + TUI.
  Berjalan di Windows (PowerShell 5.1/7+), Linux, dan macOS (pwsh 7+).

.DESCRIPTION
  - TUI interaktif (default bila terminal interaktif).
  - Headless (-NoTui), cek akses (-AccessCheckOnly), atau status WARP (-StatusOnly).
  - Rotasi registrasi Cloudflare WARP saat kuota free-tier habis.

.EXAMPLE
  pwsh -NoProfile -File ./quota-router.ps1
  pwsh -NoProfile -File ./quota-router.ps1 -NoTui
  pwsh -NoProfile -File ./quota-router.ps1 -AccessCheckOnly
  pwsh -NoProfile -File ./quota-router.ps1 -StatusOnly
  powershell -ExecutionPolicy Bypass -File .\quota-router.ps1
#>

param(
  [int]$Attempts = 0,
  [string]$Proxy = 'http://127.0.0.1:40000',
  [string]$Endpoint = 'https://opencode.ai/inference/openai/v1/chat/completions',
  [string]$TraceUrl = 'https://www.cloudflare.com/cdn-cgi/trace',
  [string]$StateDir = '',
  [int]$ProbeTimeoutSec = 20,
  [int]$EgressTimeoutSec = 8,
  [int]$TransientRetries = 2,
  [switch]$NoTui,
  [switch]$NoWarp,
  [switch]$AccessCheckOnly,
  [switch]$StatusOnly
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# ----------------------------------------------------------------------------
# Platform & konfigurasi
# ----------------------------------------------------------------------------
$script:IsWindowsOS = if (Test-Path variable:IsWindows) { [bool]$IsWindows } else { $true }
$script:IsMacOSOS   = if (Test-Path variable:IsMacOS)   { [bool]$IsMacOS }   else { $false }
$script:IsLinuxOS   = if (Test-Path variable:IsLinux)   { [bool]$IsLinux }   else { $false }
$script:IsPwsh7Plus = $PSVersionTable.PSVersion.Major -ge 6

try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { }
$OutputEncoding = New-Object System.Text.UTF8Encoding($false)

$script:Attempts         = [Math]::Max(0, $Attempts)
$script:Proxy            = $Proxy
$script:Endpoint         = $Endpoint
$script:TraceUrl         = $TraceUrl
$script:NoWarp           = [bool]$NoWarp
$script:StatusOnly       = [bool]$StatusOnly
$script:ProbeTimeoutSec  = [Math]::Max(3, $ProbeTimeoutSec)
$script:EgressTimeoutSec = [Math]::Max(2, $EgressTimeoutSec)
$script:TransientRetries = [Math]::Max(0, $TransientRetries)

$script:FreeModels = @(
  'deepseek-v4.1-flash-free', 'longcat-2.5-free', 'big-pickle', 'beam-free',
  'hy4-flash-free', 'nemotron-3.5-super-vl-free', 'iceman-free',
  'flint-40b-free', 'nemotron-3.5-lightning-free', 'mimo-v2.6-flash-free'
)

function Get-PlatformName {
  if ($script:IsWindowsOS) { return 'Windows' }
  if ($script:IsMacOSOS)   { return 'macOS' }
  if ($script:IsLinuxOS)   { return 'Linux' }
  return 'Unix'
}

function Get-DefaultStateDir {
  if ($script:IsWindowsOS) {
    $base = [Environment]::GetEnvironmentVariable('LOCALAPPDATA')
    if (-not $base) { $base = [Environment]::GetEnvironmentVariable('APPDATA') }
    if (-not $base) {
      $profileDir = [Environment]::GetEnvironmentVariable('USERPROFILE')
      if ($profileDir) { $base = Join-Path $profileDir 'AppData\Local' }
    }
    if (-not $base) { $base = [System.IO.Path]::GetTempPath() }
    return Join-Path $base 'OpenCode\quota-router'
  }
  $base = [Environment]::GetEnvironmentVariable('XDG_STATE_HOME')
  if (-not $base) {
    $homeDir = [Environment]::GetEnvironmentVariable('HOME')
    if (-not $homeDir) { $homeDir = [System.IO.Path]::GetTempPath() }
    $base = Join-Path $homeDir '.local/state'
  }
  return Join-Path $base 'opencode/quota-router'
}

$script:StateDir = if ($StateDir) { $StateDir } else { Get-DefaultStateDir }
if (-not (Test-Path $script:StateDir)) { $null = New-Item -ItemType Directory -Path $script:StateDir -Force }
$script:StatePath   = Join-Path $script:StateDir 'quota-router.json'
$script:PayloadPath = Join-Path $script:StateDir 'quota-router-payload.json'
$script:HeaderPath  = Join-Path $script:StateDir 'quota-router-headers.txt'
$script:BodyPath    = Join-Path $script:StateDir 'quota-router-body.txt'

# ----------------------------------------------------------------------------
# Process & tool helpers
# ----------------------------------------------------------------------------
function Format-Arg([string]$value) {
  if ($value -eq '') { return '""' }
  if ($value -match '[\s"]') { return '"' + ($value -replace '"', '\"') + '"' }
  return $value
}

function Invoke-Process {
  param([string]$FileName, [string[]]$Arguments, [int]$TimeoutSec = 60)
  try {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FileName
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    if ($script:IsPwsh7Plus) {
      foreach ($a in $Arguments) { $null = $psi.ArgumentList.Add([string]$a) }
    } else {
      $psi.Arguments = (($Arguments | ForEach-Object { Format-Arg ([string]$_) }) -join ' ')
    }

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try { $null = $proc.Start() } catch { return [pscustomobject]@{ code = -2; stdout = ''; stderr = $_.Exception.Message } }
    try { $proc.StandardInput.Close() } catch { }
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
      try { $proc.Kill() } catch { }
      return [pscustomobject]@{ code = -1; stdout = ''; stderr = 'timeout' }
    }
    $stdout = ''; $stderr = ''
    try { $stdout = $outTask.Result } catch { }
    try { $stderr = $errTask.Result } catch { }
    return [pscustomobject]@{ code = $proc.ExitCode; stdout = $stdout; stderr = $stderr }
  } catch {
    return [pscustomobject]@{ code = -3; stdout = ''; stderr = $_.Exception.Message }
  }
}

function Resolve-WarpCli {
  if ($env:QUOTA_ROUTER_WARP_CLI -and (Test-Path $env:QUOTA_ROUTER_WARP_CLI)) { return $env:QUOTA_ROUTER_WARP_CLI }
  $candidates = @()
  if ($script:IsWindowsOS) {
    $pf = [Environment]::GetEnvironmentVariable('ProgramFiles')
    $pf86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
    $localApp = [Environment]::GetEnvironmentVariable('LOCALAPPDATA')
    if ($pf)     { $candidates += (Join-Path $pf 'Cloudflare\Cloudflare WARP\warp-cli.exe') }
    if ($pf86)   { $candidates += (Join-Path $pf86 'Cloudflare\Cloudflare WARP\warp-cli.exe') }
    if ($localApp) { $candidates += (Join-Path $localApp 'Cloudflare\Cloudflare WARP\warp-cli.exe') }
  } else {
    $candidates += @('/usr/bin/warp-cli', '/usr/local/bin/warp-cli', '/bin/warp-cli')
    $homeDir = [Environment]::GetEnvironmentVariable('HOME')
    if ($homeDir) { $candidates += (Join-Path $homeDir '.local/bin/warp-cli') }
  }
  foreach ($c in $candidates) { if ($c -and (Test-Path $c)) { return $c } }
  foreach ($n in @('warp-cli', 'warp-cli.exe')) {
    $cmd = @(Get-Command $n -CommandType Application -ErrorAction SilentlyContinue) | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
  }
  return $null
}

function Resolve-Curl {
  $names = if ($script:IsWindowsOS) { @('curl.exe', 'curl') } else { @('curl', 'curl.exe') }
  foreach ($n in $names) {
    $cmd = @(Get-Command $n -CommandType Application -ErrorAction SilentlyContinue) | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
  }
  return $null
}

$script:WarpCli = Resolve-WarpCli
$script:Curl    = Resolve-Curl

# ----------------------------------------------------------------------------
# WARP
# ----------------------------------------------------------------------------
function Invoke-Warp {
  param([string[]]$WarpArgs, [int]$TimeoutSec = 60)
  if (-not $script:WarpCli) { throw 'warp-cli not found' }
  $all = @('--accept-tos', '--no-ansi') + $WarpArgs
  $result = Invoke-Process -FileName $script:WarpCli -Arguments $all -TimeoutSec $TimeoutSec
  if ($result.code -ne 0) {
    $msg = ($result.stderr + $result.stdout).Trim()
    throw ("warp-cli {0} failed: {1}" -f ($WarpArgs -join ' '), $msg)
  }
  return $result.stdout
}

$script:WarpStateCache = $null
$script:WarpStateCacheAt = [datetime]::MinValue

function Get-WarpStatus {
  if (-not $script:WarpCli) { return [pscustomobject]@{ ok = $false; state = 'unknown' } }
  try {
    $result = Invoke-Process -FileName $script:WarpCli -Arguments @('--accept-tos', '--no-ansi', 'status') -TimeoutSec 10
  } catch { return [pscustomobject]@{ ok = $false; state = 'unknown' } }
  if ($result.code -ne 0) { return [pscustomobject]@{ ok = $false; state = 'unknown' } }
  $text = "$($result.stdout)$($result.stderr)"
  $state = 'unknown'
  if ($text -match 'Disconnected') { $state = 'disconnected' }
  elseif ($text -match 'Connected') { $state = 'connected' }
  return [pscustomobject]@{ ok = $true; state = $state }
}

function Get-WarpState {
  param([switch]$Force)
  $now = Get-Date
  if (-not $Force -and $script:WarpStateCache -and (($now - $script:WarpStateCacheAt).TotalSeconds -lt 2)) {
    return $script:WarpStateCache
  }
  $st = (Get-WarpStatus).state
  $script:WarpStateCache = $st
  $script:WarpStateCacheAt = $now
  return $st
}

function Wait-WarpConnected {
  param([int]$TimeoutSec = 30)
  $deadline = (Get-Date).AddSeconds($TimeoutSec)
  $delayMs = 300
  while ($true) {
    if ((Get-WarpState -Force) -eq 'connected') { return $true }
    $remaining = [int](($deadline - (Get-Date)).TotalMilliseconds)
    if ($remaining -le 0) { return $false }
    $sleepMs = [Math]::Min($delayMs, $remaining)
    if ($sleepMs -gt 0) { Start-Sleep -Milliseconds $sleepMs }
    $delayMs = [Math]::Min(1500, [int]($delayMs * 1.6))
  }
}

# ----------------------------------------------------------------------------
# Network & quota probe
# ----------------------------------------------------------------------------
function Get-Egress {
  param([switch]$UseProxy)
  if (-not $script:Curl) { return $null }
  $curlArgs = @('-sS', '--connect-timeout', '4', '--max-time', [string]$script:EgressTimeoutSec)
  if ($UseProxy) {
    if ($script:Proxy) { $curlArgs += @('-x', $script:Proxy) }
  } else {
    $curlArgs += @('--noproxy', '*')
  }
  $curlArgs += $script:TraceUrl
  try { $result = Invoke-Process -FileName $script:Curl -Arguments $curlArgs -TimeoutSec ([Math]::Max(5, $script:EgressTimeoutSec + 5)) } catch { return $null }
  if ($result.code -ne 0 -or -not $result.stdout) { return $null }
  return [pscustomobject]@{
    ip   = ([regex]::Match($result.stdout, '(?m)^ip=(.+)$')).Groups[1].Value.Trim()
    warp = ([regex]::Match($result.stdout, '(?m)^warp=(.+)$')).Groups[1].Value.Trim()
    colo = ([regex]::Match($result.stdout, '(?m)^colo=(.+)$')).Groups[1].Value.Trim()
    loc  = ([regex]::Match($result.stdout, '(?m)^loc=(.+)$')).Groups[1].Value.Trim()
  }
}

function Test-TcpPort {
  param([string]$HostName, [int]$Port, [int]$TimeoutMs = 2000)
  try {
    $client = New-Object System.Net.Sockets.TcpClient
    $iar = $client.BeginConnect($HostName, $Port, $null, $null)
    $ok = $iar.AsyncWaitHandle.WaitOne($TimeoutMs)
    if ($ok) { try { $client.EndConnect($iar) } catch { $ok = $false } }
    $client.Close()
    return [bool]$ok
  } catch { return $false }
}

function Get-ProxyParts {
  $proxyHost = '127.0.0.1'; $proxyPort = 40000; $scheme = 'http'
  if ($script:Proxy) {
    try {
      $u = New-Object System.Uri($script:Proxy)
      if ($u.Host) { $proxyHost = $u.Host }
      if ($u.Port -gt 0) { $proxyPort = $u.Port }
      if ($u.Scheme) { $scheme = $u.Scheme }
    } catch { }
  }
  return [pscustomobject]@{ host = $proxyHost; port = $proxyPort; scheme = $scheme }
}

function Test-ProxyAccess {
  $parts = Get-ProxyParts
  $tcpOk = $false
  if ($script:Proxy) { $tcpOk = Test-TcpPort -HostName $parts.host -Port $parts.port -TimeoutMs 2000 }
  $egress = if ($tcpOk) { Get-Egress -UseProxy } else { $null }
  return [pscustomobject]@{ tcp = $tcpOk; egress = $egress; parts = $parts }
}

function Write-Utf8NoBom {
  param([string]$Path, [string]$Content)
  [System.IO.File]::WriteAllText($Path, $Content, (New-Object System.Text.UTF8Encoding($false)))
}

function Test-Quota {
  param([string]$TargetModel)
  if (-not $script:Curl) { return [pscustomobject]@{ state = 'unreachable'; status = 0; retryAfter = $null } }
  $status = 0; $retrySec = $null; $state = 'unreachable'
  try {
    $payload = @{
      model = $TargetModel
      messages = @(@{ role = 'user'; content = 'hi' })
      max_tokens = 1
      stream = $false
    } | ConvertTo-Json -Depth 5 -Compress
    try { Write-Utf8NoBom -Path $script:PayloadPath -Content $payload } catch { }

    $curlArgs = @('-sS', '--connect-timeout', '4', '--max-time', [string]$script:ProbeTimeoutSec)
    if ($script:Proxy) { $curlArgs += @('-x', $script:Proxy) }
    $curlArgs += @(
      '-o', $script:BodyPath, '-D', $script:HeaderPath, '-w', '%{http_code}',
      '-X', 'POST',
      '-H', 'Authorization: Bearer public',
      '-H', 'Content-Type: application/json',
      '-H', 'User-Agent: opencode/2.3.2',
      '--data-binary', ('@' + $script:PayloadPath),
      $script:Endpoint
    )
    try {
      $result = Invoke-Process -FileName $script:Curl -Arguments $curlArgs -TimeoutSec ([Math]::Max(5, $script:ProbeTimeoutSec + 10))
      if ($result.stdout) { $null = [int]::TryParse($result.stdout.Trim(), [ref]$status) }
    } catch { $status = 0 }

    $body = ''
    try { if (Test-Path $script:BodyPath) { $body = [System.IO.File]::ReadAllText($script:BodyPath) } } catch { }
    try {
      if (Test-Path $script:HeaderPath) {
        $headerText = [System.IO.File]::ReadAllText($script:HeaderPath)
        $m = [regex]::Match($headerText, '(?im)^\s*retry-after:\s*(\d+)')
        if ($m.Success) { $retrySec = [int]$m.Groups[1].Value }
      }
    } catch { }

    if ($status -eq 200) { $state = 'ok' }
    elseif ($status -eq 0) { $state = 'unreachable' }
    elseif ($body -match 'FreeUsageLimitError') { $state = 'exhausted' }
    elseif ($body -match 'RegionError') { $state = 'region' }
    elseif ($body -match 'Model is unavailable') { $state = 'offline' }
    elseif ($status -eq 401) { $state = 'auth' }
    else { $state = 'other' }
  } finally {
    Remove-Item -Path $script:BodyPath, $script:HeaderPath, $script:PayloadPath -Force -ErrorAction SilentlyContinue
  }
  return [pscustomobject]@{ state = $state; status = $status; retryAfter = $retrySec }
}

function Get-LastWorkingModel {
  try {
    if (Test-Path $script:StatePath) {
      $st = Get-Content -Raw -Path $script:StatePath | ConvertFrom-Json
      if ($st) {
        if (($st.PSObject.Properties.Name -contains 'lastModel') -and $st.lastModel) { return [string]$st.lastModel }
        if (($st.PSObject.Properties.Name -contains 'model') -and $st.model) { return [string]$st.model }
      }
    }
  } catch { }
  return $null
}

function Get-PreferredModels {
  $models = @($script:FreeModels)
  $last = Get-LastWorkingModel
  if ($last -and ($models -contains $last)) {
    return @($last) + @($models | Where-Object { $_ -ne $last })
  }
  return $models
}

function Test-AllModels {
  $last = $null
  $states = @{}
  foreach ($model in (Get-PreferredModels)) {
    $probe = Test-Quota -TargetModel $model
    $states[$model] = $probe.state
    if ($probe.state -eq 'ok') {
      return [pscustomobject]@{ model = $model; probe = $probe; states = $states }
    }
    $last = $probe
  }
  $verdictState = 'unknown'
  foreach ($candidate in @('exhausted', 'region', 'offline', 'auth', 'unreachable', 'other')) {
    if ($states.Values -contains $candidate) { $verdictState = $candidate; break }
  }
  $verdict = if ($last) { [pscustomobject]@{ state = $verdictState; status = $last.status; retryAfter = $last.retryAfter } } else { $null }
  return [pscustomobject]@{ model = $null; probe = $verdict; states = $states }
}

# ----------------------------------------------------------------------------
# UI helpers (monochrome)
# ----------------------------------------------------------------------------
function Get-UiWidth {
  $w = 78
  try {
    $cw = [Console]::WindowWidth
    if ($cw -gt 20) { $w = [Math]::Min(96, $cw - 1) }
  } catch { }
  if ($w -lt 20) { $w = 78 }
  return $w
}

function Write-UiRule {
  param([int]$Width = 78, [string]$Char = '-')
  if ($Width -lt 10) { $Width = 10 }
  Write-Host ($Char * $Width) -ForegroundColor DarkGray
}

function Write-UiTitle {
  param([string]$Title, [string]$Right = '')
  $w = Get-UiWidth
  $left = '  ' + $Title
  Write-Host ''
  Write-Host $left -NoNewline
  if ($Right) {
    $pad = $w - $left.Length - $Right.Length
    if ($pad -lt 2) { $pad = 2 }
    Write-Host ((' ' * $pad) + $Right) -ForegroundColor DarkGray
  } else {
    Write-Host ''
  }
  Write-UiRule $w
}

function Write-UiSection {
  param([string]$Title)
  Write-Host ''
  Write-Host ('  ' + $Title.ToUpperInvariant()) -ForegroundColor DarkGray
}

function Write-UiField {
  param([string]$Name, [string]$Value, [string]$Tone = 'normal', [int]$NameWidth = 12)
  Write-Host ('    ' + $Name.PadRight($NameWidth) + ' ') -NoNewline -ForegroundColor DarkGray
  switch ($Tone) {
    'muted'   { Write-Host $Value -ForegroundColor DarkGray }
    'inverse' { Write-Host (' ' + $Value + ' ') -ForegroundColor Black -BackgroundColor White }
    default   { Write-Host $Value }
  }
}

function Write-UiTag {
  param([string]$Tag, [string]$Text, [string]$Kind = 'ok')
  $prefix = '  [' + $Tag + '] '
  if ($Kind -eq 'fail') {
    Write-Host $prefix -NoNewline -ForegroundColor Black -BackgroundColor White
  } else {
    Write-Host $prefix -NoNewline -ForegroundColor DarkGray
  }
  if ($Kind -eq 'muted') { Write-Host $Text -ForegroundColor DarkGray } else { Write-Host $Text }
}

function Write-UiCheckRow {
  param([string]$Tag, [string]$Name, [string]$Detail, [string]$Kind)
  $prefix = '  [' + $Tag + '] '
  if ($Kind -eq 'fail') {
    Write-Host $prefix -NoNewline -ForegroundColor Black -BackgroundColor White
  } else {
    Write-Host $prefix -NoNewline -ForegroundColor DarkGray
  }
  Write-Host ($Name.PadRight(18) + ' ') -NoNewline
  if ($Kind -eq 'info') { Write-Host $Detail -ForegroundColor DarkGray } else { Write-Host $Detail }
}

function Write-AccessCheckResult {
  param($Result)
  Write-UiTitle 'CEK AKSES / ACCESS CHECK'
  foreach ($c in $Result.checks) {
    if ($c.ok) { $tag = ' OK '; $kind = 'pass' }
    elseif ($c.required) { $tag = 'FAIL'; $kind = 'fail' }
    else { $tag = 'INFO'; $kind = 'info' }
    Write-UiCheckRow -Tag $tag -Name $c.name -Detail $c.detail -Kind $kind
  }
  Write-UiRule (Get-UiWidth)
  if ($Result.accessOk) {
    Write-Host '  [' -NoNewline -ForegroundColor DarkGray
    Write-Host ' TERSEDIA ' -NoNewline -ForegroundColor Black -BackgroundColor White
    Write-Host '] akses tersedia (access available)'
  } else {
    Write-Host '  [' -NoNewline -ForegroundColor DarkGray
    Write-Host ' TIDAK TERSEDIA ' -NoNewline -ForegroundColor Black -BackgroundColor White
    Write-Host ("] {0} check wajib gagal (no access)" -f $Result.failedCount)
  }
  Write-Host ('  state dir: ' + $Result.stateDir) -ForegroundColor DarkGray
  Write-Host ''
}

# ----------------------------------------------------------------------------
# Access check
# ----------------------------------------------------------------------------
function Invoke-AccessCheck {
  $checks = @()
  $psVer = $PSVersionTable.PSVersion.ToString()
  $checks += [pscustomobject]@{ name = 'Platform'; ok = $true; required = $false; detail = "$(Get-PlatformName) | PowerShell $psVer" }

  $curlOk = [bool]$script:Curl
  $checks += [pscustomobject]@{ name = 'curl'; ok = $curlOk; required = $true; detail = if ($curlOk) { $script:Curl } else { 'curl / curl.exe tidak ditemukan di PATH' } }

  $warpCliOk = [bool]$script:WarpCli
  $warpRequired = -not $script:NoWarp
  $checks += [pscustomobject]@{ name = 'warp-cli'; ok = $warpCliOk; required = $warpRequired; detail = if ($warpCliOk) { $script:WarpCli } else { 'warp-cli tidak ditemukan (pasang Cloudflare WARP)' } }

  $warpState = 'unknown'; $daemonOk = $false
  if ($warpCliOk) {
    $warpStatus = Get-WarpStatus
    $daemonOk = $warpStatus.ok
    $warpState = $warpStatus.state
  }
  $checks += [pscustomobject]@{ name = 'WARP daemon'; ok = $daemonOk; required = $warpRequired; detail = if ($warpCliOk) { "status query ok; state=$warpState" } else { 'warp-cli tidak ada' } }
  $connected = ($warpState -eq 'connected')
  $checks += [pscustomobject]@{ name = 'WARP connected'; ok = $connected; required = $warpRequired; detail = "state=$warpState" }

  $proxyRequired = (-not $script:NoWarp) -and [bool]$script:Proxy
  $proxy = Test-ProxyAccess
  $proxyOk = (-not $proxyRequired) -or $proxy.tcp
  $proxyDetail = if (-not $script:Proxy) { 'proxy tidak dipakai' } else { "$($proxy.parts.host):$($proxy.parts.port) tcp=$($proxy.tcp)" }
  $checks += [pscustomobject]@{ name = 'WARP proxy'; ok = $proxyOk; required = $proxyRequired; detail = $proxyDetail }

  $egressDirect = Get-Egress
  $checks += [pscustomobject]@{ name = 'Egress direct'; ok = [bool]$egressDirect; required = $false; detail = if ($egressDirect) { "$($egressDirect.ip) warp=$($egressDirect.warp)" } else { 'egress direct tidak terdeteksi' } }

  $egressProxy = $proxy.egress
  $warpOn = ($egressProxy -and $egressProxy.warp -eq 'on')
  $checks += [pscustomobject]@{ name = 'Egress via proxy'; ok = [bool]$egressProxy; required = $proxyRequired; detail = if ($egressProxy) { "$($egressProxy.ip) warp=$($egressProxy.warp) colo=$($egressProxy.colo)" } else { 'egress via proxy tidak terdeteksi' } }
  $checks += [pscustomobject]@{ name = 'WARP warp=on'; ok = [bool]$warpOn; required = $false; detail = if ($warpOn) { 'traffic lewat WARP' } else { 'warp flag bukan on' } }

  $probeModel = $null; $probe = $null; $endpointReachable = $false; $modelAccessOk = $false
  if ($curlOk) {
    $tam = Test-AllModels
    $probeModel = $tam.model
    $probe = $tam.probe
    if ($probe) {
      $endpointReachable = ($probe.status -ne 0)
      $modelAccessOk = ($probe.state -eq 'ok')
    }
    if ($probeModel) { $modelAccessOk = $true }
  }
  $endpointBase = if ($script:Endpoint) { $script:Endpoint } else { 'endpoint kosong' }
  $endpointHttp = if ($probe) { " (http=$($probe.status))" } else { '' }
  $checks += [pscustomobject]@{ name = 'Endpoint reachable'; ok = $endpointReachable; required = $true; detail = ($endpointBase + $endpointHttp) }
  $probeState = if ($probe) { $probe.state } else { 'unknown' }
  $checks += [pscustomobject]@{ name = 'Model access'; ok = $modelAccessOk; required = $true; detail = if ($probeModel) { "OK model=$probeModel" } else { "tidak ada model 'ok'; state=$probeState" } }

  $failedRequired = @($checks | Where-Object { $_.required -and (-not $_.ok) })
  return [pscustomobject]@{
    accessOk     = ($failedRequired.Count -eq 0)
    checks       = $checks
    failedCount  = $failedRequired.Count
    model        = $probeModel
    warpState    = $warpState
    egressDirect = $egressDirect
    egressProxy  = $egressProxy
    probeState   = $probeState
    stateDir     = $script:StateDir
  }
}

# ----------------------------------------------------------------------------
# Quota router
# ----------------------------------------------------------------------------
function Invoke-QuotaRouter {
  $working = $null; $verdict = $null; $egress = $null; $direct = $null
  $attempt = 0; $transientFails = 0
  $previousModel = Get-LastWorkingModel

  if ($script:NoWarp) {
    $direct = Get-Egress
    $directStr = if ($direct) { "$($direct.ip) warp=$($direct.warp)" } else { 'unknown' }
    Write-Host '  egress direct  ' -NoNewline -ForegroundColor DarkGray
    Write-Host $directStr
    $result = Test-AllModels
    $verdict = $result.probe
    $egress = Get-Egress -UseProxy
    if ($egress) {
      Write-Host '  egress proxy   ' -NoNewline -ForegroundColor DarkGray
      Write-Host "$($egress.ip) warp=$($egress.warp)"
    }
    if ($result.model) {
      $working = $result.model
      Write-UiTag ' OK ' ("quota available on {0}" -f $working)
    } else {
      $st = if ($verdict) { $verdict.state } else { 'unknown' }
      Write-Host ("  tidak ada kuota pada koneksi saat ini ({0})" -f $st) -ForegroundColor DarkGray
    }
  } else {
    if (-not $script:WarpCli) { throw 'warp-cli not found' }
    $maxAttempts = if ($script:Attempts -gt 0) { $script:Attempts } else { [int]::MaxValue }
    $attemptTotal = if ($maxAttempts -eq [int]::MaxValue) { 'unlimited' } else { [string]$maxAttempts }

    while ($attempt -lt $maxAttempts) {
      $attempt++
      Write-Host ("  WARP attempt {0}/{1}" -f $attempt, $attemptTotal)
      try {
        $null = Invoke-Warp @('connect') 60
        if (-not (Wait-WarpConnected 30)) { throw 'warp did not reach connected state' }
      } catch {
        Write-Host ("    connect failed: {0}" -f $_.Exception.Message) -ForegroundColor DarkGray
        $transientFails++
        if ($transientFails -gt $script:TransientRetries) { break }
        continue
      }

      $result = Test-AllModels
      $verdict = $result.probe
      if ($result.model) {
        $working = $result.model
        Write-UiTag ' OK ' ("quota available on {0}" -f $working)
        break
      }

      $st = if ($verdict) { $verdict.state } else { 'unknown' }
      if ($st -eq 'exhausted' -or $st -eq 'region') {
        Write-Host ("    exhausted/unavailable ({0}) - rotating registration" -f $st) -ForegroundColor DarkGray
        try {
          $null = Invoke-Warp @('disconnect') 40
          try { $null = Invoke-Warp @('registration', 'delete') 60 } catch {
            Write-Host '    no stored registration to delete' -ForegroundColor DarkGray
          }
          $null = Invoke-Warp @('registration', 'new') 90
        } catch {
          Write-Host ("    rotation failed: {0}" -f $_.Exception.Message) -ForegroundColor DarkGray
          $transientFails++
          if ($transientFails -gt $script:TransientRetries) { break }
          continue
        }
        $transientFails = 0
        continue
      }

      if ($st -eq 'unreachable') {
        $transientFails++
        Write-Host ("    endpoint unreachable ({0}) - retry {1}/{2}" -f $st, $transientFails, $script:TransientRetries) -ForegroundColor DarkGray
        if ($transientFails -gt $script:TransientRetries) { break }
        try { $null = Invoke-Warp @('disconnect') 40 } catch { }
        continue
      }

      Write-Host ("    stopping: state={0} - rotating registration would not help" -f $st) -ForegroundColor DarkGray
      break
    }

    $egress = Get-Egress -UseProxy
    $egressStr = if ($egress) { "$($egress.ip) warp=$($egress.warp)" } else { 'unknown' }
    Write-Host '  egress proxy   ' -NoNewline -ForegroundColor DarkGray
    Write-Host $egressStr
  }

  $resetAt = (Get-Date).ToUniversalTime().Date.AddDays(1)
  $nowUtc = (Get-Date).ToUniversalTime()
  $remaining = $resetAt - $nowUtc
  $stateName = if ($verdict) { $verdict.state } else { 'unknown' }
  $retryAfter = if ($verdict) { $verdict.retryAfter } else { $null }

  $record = [ordered]@{
    updatedAt  = (Get-Date).ToString('o')
    egress     = if ($egress) { $egress.ip } else { $null }
    warp       = if ($egress) { $egress.warp } else { $null }
    directIp   = if ($direct) { $direct.ip } else { $null }
    model      = $working
    lastModel  = if ($working) { $working } else { $previousModel }
    state      = $stateName
    retryAfter = $retryAfter
    attempts   = $attempt
    resetsAt   = $resetAt.ToString('o')
  }
  try { Write-Utf8NoBom -Path $script:StatePath -Content ($record | ConvertTo-Json -Depth 5) } catch { }

  return [pscustomobject]@{
    ok         = [bool]$working
    model      = $working
    state      = $stateName
    egress     = if ($egress) { $egress.ip } else { $null }
    warp       = if ($egress) { $egress.warp } else { $null }
    directIp   = if ($direct) { $direct.ip } else { $null }
    retryAfter = $retryAfter
    attempts   = $attempt
    resetsAt   = $resetAt.ToString('o')
    remaining  = ('{0:hh\:mm}' -f $remaining)
    statePath  = $script:StatePath
    message    = if ($working) { "free tier available on $working" } else { "no WARP registration had quota after $attempt attempts" }
  }
}

# ----------------------------------------------------------------------------
# Status & TUI
# ----------------------------------------------------------------------------
function Write-Status {
  $warpCliValue = if ($script:WarpCli) { $script:WarpCli } else { 'missing' }
  $warpCliTone = if ($script:WarpCli) { 'normal' } else { 'inverse' }
  Write-UiField -Name 'warp-cli' -Value $warpCliValue -Tone $warpCliTone -NameWidth 14
  Write-UiField -Name 'state' -Value (Get-WarpState -Force) -NameWidth 14
  $d = Get-Egress
  $directText = if ($d) { "$($d.ip)  warp=$($d.warp)" } else { 'unknown' }
  Write-UiField -Name 'egress direct' -Value $directText -NameWidth 14
  $proxy = Test-ProxyAccess
  $p = $proxy.egress
  $proxyText = if ($p) { "$($p.ip)  warp=$($p.warp)" } else { 'unknown' }
  Write-UiField -Name 'egress proxy' -Value $proxyText -NameWidth 14
  $tcpText = if ($proxy.tcp) { 'open' } else { 'closed' }
  Write-UiField -Name 'proxy tcp' -Value ("{0}:{1}  {2}" -f $proxy.parts.host, $proxy.parts.port, $tcpText) -NameWidth 14
}

function Test-Interactive {
  try {
    if (-not [Environment]::UserInteractive) { return $false }
    if ([Console]::IsInputRedirected) { return $false }
    if ([Console]::IsOutputRedirected) { return $false }
  } catch { return $false }
  return $true
}

function Clear-Screen { try { [Console]::Clear() } catch { } }
function Read-Key { try { return [Console]::ReadKey($true) } catch { return $null } }

function Render-Menu {
  param($menu, [int]$selected)
  Clear-Screen
  $w = Get-UiWidth
  $titleRight = "{0} / PowerShell {1}" -f (Get-PlatformName), $PSVersionTable.PSVersion.ToString()
  Write-UiTitle 'QUOTA ROUTER' $titleRight

  Write-UiSection 'SYSTEM'
  if ($script:WarpCli) { Write-UiField -Name 'warp-cli' -Value $script:WarpCli -NameWidth 10 }
  else { Write-UiField -Name 'warp-cli' -Value 'missing' -Tone 'inverse' -NameWidth 10 }
  if ($script:Curl) { Write-UiField -Name 'curl' -Value $script:Curl -NameWidth 10 }
  else { Write-UiField -Name 'curl' -Value 'missing' -Tone 'inverse' -NameWidth 10 }
  Write-UiField -Name 'WARP' -Value (Get-WarpState) -NameWidth 10
  Write-UiField -Name 'proxy' -Value $script:Proxy -NameWidth 10
  Write-UiField -Name 'state' -Value $script:StateDir -Tone 'muted' -NameWidth 10

  Write-UiSection 'MENU'
  for ($i = 0; $i -lt $menu.Count; $i++) {
    $item = $menu[$i]
    $labelText = "{0}  {1}" -f $item.key, $item.label
    $desc = if ($item.PSObject.Properties.Name -contains 'desc') { [string]$item.desc } else { '' }
    $col = 32
    if ($i -eq $selected) {
      $row = '  > ' + $labelText
      if ($desc) {
        if ($row.Length -lt $col) { $row = $row.PadRight($col) + $desc } else { $row = $row + '  ' + $desc }
      }
      Write-Host ($row.PadRight($w)) -ForegroundColor Black -BackgroundColor White
    } else {
      Write-Host '    ' -NoNewline
      Write-Host $labelText -NoNewline
      if ($desc) {
        $spaces = $col - ('    '.Length + $labelText.Length)
        if ($spaces -lt 2) { $spaces = 2 }
        Write-Host ((' ' * $spaces) + $desc) -ForegroundColor DarkGray
      } else {
        Write-Host ''
      }
    }
  }

  Write-Host ''
  Write-UiRule $w
  Write-Host '  j/k atau panah  pindah    Enter  pilih    1-4  langsung    q/Esc  keluar' -ForegroundColor DarkGray
}

function Invoke-TuiStatus {
  Clear-Screen
  Write-UiTitle 'STATUS WARP'
  Write-Status
  Write-Host ''
  Write-Host '  Tekan sembarang tombol untuk kembali...' -ForegroundColor DarkGray
  $null = Read-Key
}

function Invoke-TuiAccess {
  Clear-Screen
  Write-Host ''
  Write-Host '  Memeriksa akses... (live probe)' -ForegroundColor DarkGray
  $r = Invoke-AccessCheck
  Write-AccessCheckResult -Result $r
  Write-Host '  Tekan sembarang tombol untuk kembali...' -ForegroundColor DarkGray
  $null = Read-Key
}

function Invoke-TuiRun {
  Clear-Screen
  Write-UiTitle 'JALANKAN QUOTA ROUTER'
  Write-Host ''
  try {
    $r = Invoke-QuotaRouter
    Write-Host ''
    Write-UiRule (Get-UiWidth)
    Write-UiSection 'HASIL'
    if ($r.ok) { Write-UiField -Name 'status' -Value 'OK' -NameWidth 11 }
    else { Write-UiField -Name 'status' -Value 'GAGAL' -Tone 'inverse' -NameWidth 11 }
    Write-UiField -Name 'message' -Value $r.message -NameWidth 11
    Write-UiField -Name 'model' -Value $(if ($r.model) { $r.model } else { '-' }) -NameWidth 11
    Write-UiField -Name 'egress' -Value $(if ($r.egress) { $r.egress } else { 'unknown' }) -NameWidth 11
    Write-UiField -Name 'warp' -Value $(if ($r.warp) { $r.warp } else { 'unknown' }) -NameWidth 11
    Write-UiField -Name 'attempts' -Value ([string]$r.attempts) -NameWidth 11
    Write-UiField -Name 'resets' -Value ("{0}  ({1} from now)" -f $r.resetsAt, $r.remaining) -NameWidth 11
    Write-UiField -Name 'state file' -Value $r.statePath -Tone 'muted' -NameWidth 11
  } catch {
    Write-Host ''
    Write-UiTag 'FAIL' ("ERROR: {0}" -f $_.Exception.Message) 'fail'
  }
  Write-Host ''
  Write-Host '  Tekan sembarang tombol untuk kembali...' -ForegroundColor DarkGray
  $null = Read-Key
}

function Start-Tui {
  $menu = @(
    [pscustomobject]@{ key = '1'; label = 'Cek akses'; desc = 'Verifikasi akses live'; action = 'access' },
    [pscustomobject]@{ key = '2'; label = 'Jalankan quota router'; desc = 'Connect, tes, rotasi WARP'; action = 'run' },
    [pscustomobject]@{ key = '3'; label = 'Status WARP'; desc = 'Koneksi & egress'; action = 'status' },
    [pscustomobject]@{ key = '4'; label = 'Keluar'; desc = 'Tutup TUI'; action = 'exit' }
  )
  $selected = 0
  $cursorWas = $true
  try { $cursorWas = [Console]::CursorVisible; [Console]::CursorVisible = $false } catch { }

  try {
    while ($true) {
      Render-Menu -menu $menu -selected $selected
      $key = Read-Key
      if ($null -eq $key) { continue }
      $k = $key.Key
      $ch = $key.KeyChar

      if ($k -eq [System.ConsoleKey]::Escape -or $k -eq [System.ConsoleKey]::Q -or $ch -eq 'q' -or $ch -eq 'Q') { break }
      if ($k -eq [System.ConsoleKey]::UpArrow -or $k -eq [System.ConsoleKey]::K -or $ch -eq 'k') {
        $selected = ($selected - 1 + $menu.Count) % $menu.Count; continue
      }
      if ($k -eq [System.ConsoleKey]::DownArrow -or $k -eq [System.ConsoleKey]::J -or $ch -eq 'j') {
        $selected = ($selected + 1) % $menu.Count; continue
      }

      $activate = $null
      if ($k -eq [System.ConsoleKey]::Enter) { $activate = $menu[$selected].action }
      elseif ($ch -match '[1-9]') {
        $n = [int]$ch.ToString()
        if ($n -ge 1 -and $n -le $menu.Count) { $activate = $menu[$n - 1].action }
      }

      if ($activate -eq 'access') { Invoke-TuiAccess }
      elseif ($activate -eq 'run') { Invoke-TuiRun }
      elseif ($activate -eq 'status') { Invoke-TuiStatus }
      elseif ($activate -eq 'exit') { break }
    }
  } finally {
    try { [Console]::CursorVisible = $cursorWas } catch { }
    Clear-Screen
  }
}

# ----------------------------------------------------------------------------
# Main dispatch
# ----------------------------------------------------------------------------
if ($script:StatusOnly) {
  Write-Status
  Write-Host ''
  exit 0
}

if ($AccessCheckOnly) {
  if (-not $script:Curl) {
    Write-UiTag 'FAIL' 'curl tidak ditemukan; akses tidak bisa diverifikasi.' 'fail'
  }
  $result = Invoke-AccessCheck
  Write-AccessCheckResult -Result $result
  if ($result.accessOk) { exit 0 } else { exit 1 }
}

if (-not $NoTui -and (Test-Interactive)) {
  Start-Tui
  exit 0
}

try {
  $result = Invoke-QuotaRouter
  Write-Host ''
  if ($result.ok) {
    Write-UiTag ' OK ' ("free tier available on {0} via {1}" -f $result.model, $result.egress)
    Write-Host ('  state file: ' + $result.statePath) -ForegroundColor DarkGray
    exit 0
  }
  Write-UiTag 'FAIL' ("no WARP registration had quota after {0} attempts" -f $result.attempts) 'fail'
  Write-Host ("  quota resets {0} - {1} from now" -f $result.resetsAt, $result.remaining)
  Write-Host ("  state={0}  state file: {1}" -f $result.state, $result.statePath) -ForegroundColor DarkGray
  exit 1
} catch {
  Write-UiTag 'FAIL' ("ERROR: {0}" -f $_.Exception.Message) 'fail'
  if ($_.Exception.Message -match 'warp-cli not found') { exit 3 }
  exit 1
}
