# ============================================================
#  DSH Service Manager  (ASCII only)
#  Register / start / stop / status for the DSH stack.
#
#  Services:
#    DSHWeb      : node bin.js web        (dsh core,     :3080)
#    DSHGateway  : node auth-gateway.js   (auth gateway, :3081)
#    DSHCaddy    : caddy run              (TLS entry,    :443)
#
#  Dependency order: DSHWeb -> DSHGateway -> DSHCaddy
#
#  NOTE: this script is the source copy kept under version control.
#  It targets the live runtime directory (default C:\Caddy), which is
#  where the deployed gateway script, Caddyfile and certificates live.
#  Override with the DSH_RUNTIME_DIR environment variable.
# ============================================================

param(
    [ValidateSet('install', 'uninstall', 'start', 'stop', 'restart', 'status', 'debug')]
    [string]$Action = 'status'
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)

# ---- Configuration ----
$RuntimeDir = if ($env:DSH_RUNTIME_DIR) { $env:DSH_RUNTIME_DIR } else { 'C:\Caddy' }

$NssmExe   = 'C:\ProgramData\chocolatey\bin\nssm.exe'
$NodeExe   = 'C:\Program Files\nodejs\node.exe'
$CaddyExe  = 'C:\ProgramData\chocolatey\lib\caddy\tools\caddy.exe'
$DshEntry  = Join-Path $env:APPDATA 'npm\node_modules\@deepseek-ai\dsh\lib\bin.js'
$GwScript  = Join-Path $RuntimeDir 'auth-gateway.js'
$Caddyfile = Join-Path $RuntimeDir 'Caddyfile'
$CaddyData = Join-Path $RuntimeDir 'data'
$CaddyCfg  = Join-Path $RuntimeDir 'config'
$LogDir    = Join-Path $RuntimeDir 'logs'

# LAN address dsh advertises. Override before publishing or in your shell.
$LanIp = if ($env:DSH_LAN_IP) { $env:DSH_LAN_IP } else { '192.168.1.100' }

# Authorities dsh accepts Host headers for. Comma-separated via DSH_TRUSTED_HOSTS.
$TrustedHosts = if ($env:DSH_TRUSTED_HOSTS) {
    $env:DSH_TRUSTED_HOSTS -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }
} else {
    @('192.168.1.100')
}

$SvcDsh     = 'DSHWeb'
$SvcGateway = 'DSHGateway'
$SvcCaddy   = 'DSHCaddy'

# ---- Output helpers ----
function Write-Step($m) { Write-Host "[*] $m" -ForegroundColor Cyan }
function Write-Ok($m)   { Write-Host "[+] $m" -ForegroundColor Green }
function Write-Warn($m) { Write-Host "[!] $m" -ForegroundColor Yellow }
function Write-Err($m)  { Write-Host "[x] $m" -ForegroundColor Red }

# ---- Basic checks ----
function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = [Security.Principal.WindowsPrincipal]::new($id)
    return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-ServiceExists([string]$name) {
    return $null -ne (Get-Service -Name $name -ErrorAction SilentlyContinue)
}

function Test-PortOpen([int]$port) {
    try {
        $c = Test-NetConnection -ComputerName '127.0.0.1' -Port $port -WarningAction SilentlyContinue
        return [bool]$c.TcpTestSucceeded
    } catch { return $false }
}

# Kill whatever listens on a port, including the whole process tree
function Release-Port([int]$port) {
    $conns = Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue
    foreach ($c in $conns) {
        $procId = $c.OwningProcess
        if ($procId -gt 0) {
            & taskkill /F /PID $procId /T 2>&1 | Out-Null
        }
    }
}

# Stop anything that was started manually (not as a service)
function Stop-AllManual {
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue | ForEach-Object {
        if ($_.CommandLine -and $_.CommandLine -match 'guard\.ps1') {
            & taskkill /F /PID $_.ProcessId /T 2>&1 | Out-Null
        }
    }
    # Port-based cleanup is the most reliable method
    foreach ($p in @(443, 3081, 3080)) { Release-Port $p }
    # Fallback: caddy and related node processes
    Get-Process -Name caddy -ErrorAction SilentlyContinue | ForEach-Object {
        & taskkill /F /PID $_.Id /T 2>&1 | Out-Null
    }
    Get-CimInstance Win32_Process -Filter "Name='node.exe'" -ErrorAction SilentlyContinue | ForEach-Object {
        if ($_.CommandLine -and ($_.CommandLine -match 'auth-gateway' -or $_.CommandLine -match 'bin\.js\s+web')) {
            & taskkill /F /PID $_.ProcessId /T 2>&1 | Out-Null
        }
    }
}

function Wait-PortFree([int]$port, [int]$timeoutSec = 15) {
    $deadline = (Get-Date).AddSeconds($timeoutSec)
    while ((Get-Date) -lt $deadline) {
        if (-not (Test-PortOpen $port)) { return $true }
        Start-Sleep -Milliseconds 500
    }
    return -not (Test-PortOpen $port)
}

function Wait-PortListen([int]$port, [int]$timeoutSec = 40) {
    $deadline = (Get-Date).AddSeconds($timeoutSec)
    while ((Get-Date) -lt $deadline) {
        if (Test-PortOpen $port) { return $true }
        Start-Sleep -Milliseconds 500
    }
    return $false
}

# ---- Install ----
function Install-Services {
    if (-not (Test-Admin)) { Write-Err 'Administrator privileges required'; exit 1 }
    if (-not (Test-Path $NssmExe))  { Write-Err "NSSM not found: $NssmExe"; exit 1 }
    if (-not (Test-Path $NodeExe))  { Write-Err "Node not found: $NodeExe"; exit 1 }
    if (-not (Test-Path $CaddyExe)) { Write-Err "Caddy not found: $CaddyExe"; exit 1 }
    if (-not (Test-Path $DshEntry)) { Write-Err "dsh entry not found: $DshEntry"; exit 1 }
    if (-not (Test-Path $GwScript)) { Write-Err "Gateway script not found: $GwScript"; exit 1 }
    if (-not (Test-Path $Caddyfile)) { Write-Err "Caddyfile not found: $Caddyfile"; exit 1 }

    # The gateway reads its password from the environment. Store it so the
    # service can start without an interactive session.
    $gwPass = $env:DSH_AUTH_PASS
    if (-not $gwPass) {
        $gwPass = [Environment]::GetEnvironmentVariable('DSH_AUTH_PASS', 'User')
    }
    if (-not $gwPass) {
        Write-Warn 'DSH_AUTH_PASS is not set; the gateway will reject every login.'
        Write-Warn 'Set it first, e.g.:  [Environment]::SetEnvironmentVariable("DSH_AUTH_PASS","yourpass","User")'
    }
    $gwUser = if ($env:DSH_AUTH_USER) { $env:DSH_AUTH_USER } else { 'alice' }

    New-Item -ItemType Directory -Force -Path $LogDir | Out-Null

    Write-Step 'Stopping manually started instances...'
    Stop-AllManual
    Start-Sleep -Seconds 2

    # --- 1. DSHWeb ---
    Write-Step "Registering $SvcDsh ..."
    if (Test-ServiceExists $SvcDsh) { & $NssmExe remove $SvcDsh confirm 2>&1 | Out-Null; Start-Sleep -Seconds 1 }
    $dshArgs = "`"$DshEntry`" web"
    foreach ($h in $TrustedHosts) { $dshArgs += " --trusted-host $h" }
    $dshArgs += " --public-url https://$LanIp/"
    & $NssmExe install $SvcDsh $NodeExe 2>&1 | Out-Null
    & $NssmExe set $SvcDsh AppParameters $dshArgs 2>&1 | Out-Null
    & $NssmExe set $SvcDsh AppDirectory $env:USERPROFILE 2>&1 | Out-Null
    & $NssmExe set $SvcDsh AppStdout "$LogDir\dsh.out.log" 2>&1 | Out-Null
    & $NssmExe set $SvcDsh AppStderr "$LogDir\dsh.err.log" 2>&1 | Out-Null
    & $NssmExe set $SvcDsh AppRotateFiles 1 2>&1 | Out-Null
    & $NssmExe set $SvcDsh AppRotateOnline 1 2>&1 | Out-Null
    & $NssmExe set $SvcDsh AppRotateBytes 10485760 2>&1 | Out-Null
    & $NssmExe set $SvcDsh Start SERVICE_DEMAND_START 2>&1 | Out-Null
    & $NssmExe set $SvcDsh AppExit Default Restart 2>&1 | Out-Null
    & $NssmExe set $SvcDsh AppRestartDelay 5000 2>&1 | Out-Null
    & $NssmExe set $SvcDsh AppEnvironmentExtra "DSH_HOME=$env:USERPROFILE\.dsh" "APPDATA=$env:APPDATA" "USERPROFILE=$env:USERPROFILE" "PATH=$env:PATH" 2>&1 | Out-Null
    & $NssmExe set $SvcDsh DisplayName "DSH Web (DeepSeek Harness)" 2>&1 | Out-Null
    & $NssmExe set $SvcDsh Description "DSH Web UI core, listening on 127.0.0.1:3080" 2>&1 | Out-Null
    Write-Ok "$SvcDsh registered"

    # --- 2. DSHGateway ---
    Write-Step "Registering $SvcGateway ..."
    if (Test-ServiceExists $SvcGateway) { & $NssmExe remove $SvcGateway confirm 2>&1 | Out-Null; Start-Sleep -Seconds 1 }
    & $NssmExe install $SvcGateway $NodeExe 2>&1 | Out-Null
    & $NssmExe set $SvcGateway AppParameters "`"$GwScript`"" 2>&1 | Out-Null
    & $NssmExe set $SvcGateway AppDirectory $RuntimeDir 2>&1 | Out-Null
    & $NssmExe set $SvcGateway AppStdout "$LogDir\gateway.out.log" 2>&1 | Out-Null
    & $NssmExe set $SvcGateway AppStderr "$LogDir\gateway.err.log" 2>&1 | Out-Null
    & $NssmExe set $SvcGateway AppRotateFiles 1 2>&1 | Out-Null
    & $NssmExe set $SvcGateway AppRotateOnline 1 2>&1 | Out-Null
    & $NssmExe set $SvcGateway AppRotateBytes 10485760 2>&1 | Out-Null
    & $NssmExe set $SvcGateway Start SERVICE_DEMAND_START 2>&1 | Out-Null
    & $NssmExe set $SvcGateway AppExit Default Restart 2>&1 | Out-Null
    & $NssmExe set $SvcGateway AppRestartDelay 5000 2>&1 | Out-Null
    & $NssmExe set $SvcGateway DependOnService $SvcDsh 2>&1 | Out-Null
    & $NssmExe set $SvcGateway DisplayName "DSH Auth Gateway" 2>&1 | Out-Null
    & $NssmExe set $SvcGateway Description "Auth gateway with login page and cookie session, listening on 127.0.0.1:3081" 2>&1 | Out-Null
    # Credentials passed as process environment, never stored in this repo
    $gwEnv = @("DSH_AUTH_USER=$gwUser")
    if ($gwPass) { $gwEnv += "DSH_AUTH_PASS=$gwPass" }
    & $NssmExe set $SvcGateway AppEnvironmentExtra $gwEnv 2>&1 | Out-Null
    Write-Ok "$SvcGateway registered"

    # --- 3. DSHCaddy ---
    Write-Step "Registering $SvcCaddy ..."
    if (Test-ServiceExists $SvcCaddy) { & $NssmExe remove $SvcCaddy confirm 2>&1 | Out-Null; Start-Sleep -Seconds 1 }
    & $NssmExe install $SvcCaddy $CaddyExe 2>&1 | Out-Null
    & $NssmExe set $SvcCaddy AppParameters "run --config `"$Caddyfile`"" 2>&1 | Out-Null
    & $NssmExe set $SvcCaddy AppDirectory $RuntimeDir 2>&1 | Out-Null
    & $NssmExe set $SvcCaddy AppStdout "$LogDir\caddy.out.log" 2>&1 | Out-Null
    & $NssmExe set $SvcCaddy AppStderr "$LogDir\caddy.err.log" 2>&1 | Out-Null
    & $NssmExe set $SvcCaddy AppRotateFiles 1 2>&1 | Out-Null
    & $NssmExe set $SvcCaddy AppRotateOnline 1 2>&1 | Out-Null
    & $NssmExe set $SvcCaddy AppRotateBytes 10485760 2>&1 | Out-Null
    & $NssmExe set $SvcCaddy Start SERVICE_DEMAND_START 2>&1 | Out-Null
    & $NssmExe set $SvcCaddy AppExit Default Restart 2>&1 | Out-Null
    & $NssmExe set $SvcCaddy AppRestartDelay 5000 2>&1 | Out-Null
    & $NssmExe set $SvcCaddy AppEnvironmentExtra "XDG_DATA_HOME=$CaddyData" "XDG_CONFIG_HOME=$CaddyCfg" 2>&1 | Out-Null
    & $NssmExe set $SvcCaddy DependOnService $SvcGateway 2>&1 | Out-Null
    & $NssmExe set $SvcCaddy DisplayName "DSH Caddy (HTTPS)" 2>&1 | Out-Null
    & $NssmExe set $SvcCaddy Description "Caddy reverse proxy, HTTPS entry on port 443" 2>&1 | Out-Null
    Write-Ok "$SvcCaddy registered"

    Write-Host ''
    Write-Ok 'All three services registered (no auto-start on boot)'
    Write-Host '  Start: open the DSH Console shortcut -> [1] Start'
    Write-Host '  Stop : open the DSH Console shortcut -> [2] Stop'
}

# ---- Uninstall ----
function Uninstall-Services {
    if (-not (Test-Admin)) { Write-Err 'Administrator privileges required'; exit 1 }
    foreach ($svc in @($SvcCaddy, $SvcGateway, $SvcDsh)) {
        if (Test-ServiceExists $svc) {
            Write-Step "Stopping and removing $svc ..."
            & $NssmExe stop $svc 2>&1 | Out-Null
            Start-Sleep -Seconds 2
            & $NssmExe remove $svc confirm 2>&1 | Out-Null
            Write-Ok "$svc removed"
        } else { Write-Warn "$svc does not exist" }
    }
    Stop-AllManual
}

# ---- Start ----
function Start-Services {
    if (-not (Test-Admin)) { Write-Err 'Administrator privileges required'; exit 1 }
    foreach ($svc in @($SvcDsh, $SvcGateway, $SvcCaddy)) {
        if (-not (Test-ServiceExists $svc)) { Write-Err "$svc is not registered; run install first"; exit 1 }
    }

    Write-Step 'Cleaning up leftovers and freeing ports...'
    Stop-AllManual
    foreach ($p in @(3080, 3081, 443)) {
        if (-not (Wait-PortFree $p 10)) {
            Write-Warn "Port $p still busy, forcing release..."
            Release-Port $p
            Start-Sleep -Seconds 2
        }
    }
    Write-Ok 'Ports are free'

    $failed = @()

    Write-Step "Starting $SvcDsh (dsh core) ..."
    & $NssmExe start $SvcDsh 2>&1 | Out-Null
    if (Wait-PortListen 3080 45) { Write-Ok '3080 is listening' }
    else {
        Write-Err '3080 failed to start'
        $failed += 'dsh:3080'
        Get-Content "$LogDir\dsh.err.log" -Tail 10 -ErrorAction SilentlyContinue |
            ForEach-Object { Write-Host "    $_" -ForegroundColor DarkRed }
    }

    if ($failed.Count -eq 0) {
        Write-Step "Starting $SvcGateway (auth gateway) ..."
        & $NssmExe start $SvcGateway 2>&1 | Out-Null
        if (Wait-PortListen 3081 30) { Write-Ok '3081 is listening' }
        else {
            Write-Err '3081 failed to start'
            $failed += 'gateway:3081'
            Get-Content "$LogDir\gateway.err.log" -Tail 10 -ErrorAction SilentlyContinue |
                ForEach-Object { Write-Host "    $_" -ForegroundColor DarkRed }
        }
    }

    if ($failed.Count -eq 0) {
        Write-Step "Starting $SvcCaddy (HTTPS) ..."
        & $NssmExe start $SvcCaddy 2>&1 | Out-Null
        if (Wait-PortListen 443 40) { Write-Ok '443 is listening' }
        else {
            Write-Err '443 failed to start'
            $failed += 'caddy:443'
            Get-Content "$LogDir\caddy.err.log" -Tail 10 -ErrorAction SilentlyContinue |
                ForEach-Object { Write-Host "    $_" -ForegroundColor DarkRed }
        }
    }

    Write-Host ''
    if ($failed.Count -eq 0) {
        Write-Ok "All services ready -> https://$LanIp/"
        Write-Host "  Logs: $LogDir" -ForegroundColor Gray
    } else {
        Write-Warn "Not ready: $($failed -join ', ')"
        Write-Host "  Logs: $LogDir" -ForegroundColor Gray
    }
}

# ---- Stop ----
function Stop-Services {
    if (-not (Test-Admin)) { Write-Err 'Administrator privileges required'; exit 1 }
    foreach ($svc in @($SvcCaddy, $SvcGateway, $SvcDsh)) {
        if (Test-ServiceExists $svc) {
            Write-Step "Stopping $svc ..."
            & $NssmExe stop $svc 2>&1 | Out-Null
        }
    }
    Start-Sleep -Seconds 2
    foreach ($svc in @($SvcCaddy, $SvcGateway, $SvcDsh)) {
        $o = Get-CimInstance Win32_Service -Filter "Name='$svc'" -ErrorAction SilentlyContinue
        if ($o -and $o.ProcessId -gt 0) {
            & taskkill /F /PID $o.ProcessId /T 2>&1 | Out-Null
        }
    }
    Start-Sleep -Seconds 1
    foreach ($p in @(443, 3081, 3080)) { Release-Port $p }
    Start-Sleep -Seconds 1

    Write-Host ''
    $still = @()
    foreach ($p in @(443, 3081, 3080)) { if (Test-PortOpen $p) { $still += $p } }
    if ($still.Count -eq 0) { Write-Ok 'All stopped, ports released' }
    else { Write-Warn "Ports still in use: $($still -join ', ')" }
}

# ---- Status ----
function Show-Status {
    Write-Host '==========================================' -ForegroundColor Magenta
    Write-Host '  DSH Service Status' -ForegroundColor Magenta
    Write-Host '==========================================' -ForegroundColor Magenta
    Write-Host ''
    foreach ($svc in @($SvcDsh, $SvcGateway, $SvcCaddy)) {
        $s = Get-Service -Name $svc -ErrorAction SilentlyContinue
        if ($s) {
            $color = if ($s.Status -eq 'Running') { 'Green' } else { 'Yellow' }
            Write-Host ('  {0,-14} {1}' -f $svc, $s.Status) -ForegroundColor $color
        } else {
            Write-Host ('  {0,-14} not registered' -f $svc) -ForegroundColor DarkGray
        }
    }
    Write-Host ''
    Write-Host '  Ports:' -ForegroundColor Gray
    $ports = @(@(3080, 'dsh core'), @(3081, 'gateway'), @(443, 'https'))
    foreach ($p in $ports) {
        if (Test-PortOpen $p[0]) {
            Write-Host ('    {0,-6} {1,-12} listening' -f $p[0], $p[1]) -ForegroundColor Green
        } else {
            Write-Host ('    {0,-6} {1,-12} not listening' -f $p[0], $p[1]) -ForegroundColor DarkGray
        }
    }
    Write-Host ''
    Write-Host "  URL: https://$LanIp/" -ForegroundColor Cyan
    Write-Host ''
}

# ---- Debug ----
function Show-Debug {
    foreach ($f in @('dsh.err.log', 'gateway.err.log', 'caddy.err.log')) {
        $path = Join-Path $LogDir $f
        Write-Host "===== $f =====" -ForegroundColor Cyan
        if (Test-Path $path) {
            Get-Content $path -Tail 20 -ErrorAction SilentlyContinue | ForEach-Object { Write-Host "  $_" }
        } else { Write-Host '  (no log)' -ForegroundColor DarkGray }
        Write-Host ''
    }
}

# ---- Entry point ----
switch ($Action) {
    'install'   { Install-Services }
    'uninstall' { Uninstall-Services }
    'start'     { Start-Services }
    'stop'      { Stop-Services }
    'restart'   { Stop-Services; Start-Sleep -Seconds 2; Start-Services }
    'status'    { Show-Status }
    'debug'     { Show-Debug }
}