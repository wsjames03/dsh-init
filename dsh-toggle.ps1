# ============================================================
#  DSH Toggle  (ASCII only)
#
#  Double-click behaviour:
#    - services running  -> stop them
#    - services stopped  -> start them
#
#  Shows the launch-token URL after starting.
#  Waits for a keypress at the end so the window stays readable.
#
#  Paths resolve relative to this script so the repo can live anywhere.
#  Override the runtime directory with DSH_RUNTIME_DIR if needed.
# ============================================================

$ErrorActionPreference = 'Continue'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
try { $Host.UI.RawUI.WindowTitle = 'DSH Toggle' } catch { }

$ScriptDir     = Split-Path -Parent $MyInvocation.MyCommand.Path
$ServiceScript = Join-Path $ScriptDir 'dsh-service.ps1'
$RuntimeDir    = if ($env:DSH_RUNTIME_DIR) { $env:DSH_RUNTIME_DIR } else { 'C:\Caddy' }
$LogDir        = Join-Path $RuntimeDir 'logs'
$LanIp         = if ($env:DSH_LAN_IP) { $env:DSH_LAN_IP } else { '192.168.1.100' }

$svcNames = @('DSHWeb', 'DSHGateway', 'DSHCaddy')

# ---- Helpers ----------------------------------------------------------

function Get-RunningCount {
    $n = 0
    foreach ($s in $svcNames) {
        $o = Get-Service -Name $s -ErrorAction SilentlyContinue
        if ($o -and $o.Status -eq 'Running') { $n++ }
    }
    return $n
}

function Get-DshTokenUrl {
    $paths = @(
        (Join-Path $LogDir 'dsh.out.log'),
        (Join-Path $LogDir 'dsh.err.log')
    )
    foreach ($path in $paths) {
        if (-not (Test-Path $path)) { continue }
        try {
            $hits = Select-String -Path $path -Pattern 'token=([A-Za-z0-9_\-]{8,})' -AllMatches -ErrorAction Stop
            if (-not $hits) { continue }
            $last = $hits | Select-Object -Last 1
            $token = $last.Matches[0].Groups[1].Value
            if (-not $token) { continue }
            return 'https://' + $LanIp + '/?token=' + $token
        } catch { continue }
    }
    return $null
}

# Run the service manager elevated. Returns $true on success.
function Invoke-ServiceAction([string]$act) {
    $outFile = Join-Path $env:TEMP ('dsh-toggle-' + $act + '.log')
    $payFile = Join-Path $env:TEMP ('dsh-toggle-' + $act + '.ps1')
    Remove-Item $outFile -Force -ErrorAction SilentlyContinue

    # Wrapper captures output as UTF-8 via Start-Transcript.
    # Lines are built as plain strings so no escaping is involved.
    $lines = @()
    $lines += '$ErrorActionPreference = ''Continue'''
    $lines += '[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)'
    $lines += 'try { Start-Transcript -Path ''' + $outFile + ''' -Encoding UTF8 -Force | Out-Null } catch { }'
    $lines += 'try {'
    $lines += '    & ''' + $ServiceScript + ''' -Action ''' + $act + ''''
    $lines += '} catch {'
    $lines += '    Write-Host (''[x] ERROR: '' + $_.Exception.Message)'
    $lines += '} finally {'
    $lines += '    try { Stop-Transcript | Out-Null } catch { }'
    $lines += '}'
    [IO.File]::WriteAllText($payFile, ($lines -join "`r`n"), [Text.UTF8Encoding]::new($true))

    try {
        Start-Process powershell.exe `
            -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $payFile) `
            -Verb RunAs -Wait -WindowStyle Hidden
    } catch {
        Write-Host '   Cancelled or elevation failed.' -ForegroundColor Red
        Remove-Item $payFile -Force -ErrorAction SilentlyContinue
        return $false
    }

    if (Test-Path $outFile) {
        Get-Content $outFile -Encoding UTF8 | ForEach-Object {
            $l = $_
            if ($l.Trim() -eq '') { return }
            if ($l -match '^\*{5,}') { return }
            if ($l -match '^Windows PowerShell transcript') { return }
            if ($l -match '^Host Application') { return }
            if ($l -match '^Process ID') { return }
            if ($l -match '^PSVersion') { return }
            if ($l -match '^PSEdition') { return }
            if ($l -match '^OS:') { return }
            if ($l -match '^Machine:') { return }
            if ($l -match '^User:') { return }
            if ($l -match '^Configuration Name') { return }
            if ($l -match '^Time Started') { return }
            if ($l -match '^Username:') { return }
            if ($l -match '^Transcript') { return }
            Write-Host ('  ' + $l)
        }
    }

    Remove-Item $payFile -Force -ErrorAction SilentlyContinue
    return $true
}

# ---- Main -------------------------------------------------------------

Write-Host ''
Write-Host '============================================' -ForegroundColor Magenta
Write-Host '   D S H   T O G G L E' -ForegroundColor Magenta
Write-Host '============================================' -ForegroundColor Magenta
Write-Host ''

# Fail fast if services were never installed
$installed = $true
foreach ($s in $svcNames) {
    if (-not (Get-Service -Name $s -ErrorAction SilentlyContinue)) { $installed = $false; break }
}
if (-not $installed) {
    Write-Host '   Services are not installed.' -ForegroundColor Red
    Write-Host '   Open "DSH Console" and choose [9] to install them.' -ForegroundColor Yellow
    Write-Host ''
    Read-Host '   Press Enter to exit'
    exit 1
}

$running = Get-RunningCount
Write-Host ('   Services running: ' + $running + ' / 3')
Write-Host ''

if ($running -gt 0) {
    # ---- Currently running -> stop ----
    Write-Host '   Stopping services...' -ForegroundColor Yellow
    Write-Host ''
    $ok = Invoke-ServiceAction 'stop'
    Write-Host ''
    if ($ok) {
        $after = Get-RunningCount
        if ($after -eq 0) {
            Write-Host '   Stopped. All services are now off.' -ForegroundColor Green
        } else {
            Write-Host ('   Partially stopped (' + $after + '/3 still running).') -ForegroundColor Yellow
        }
    }
} else {
    # ---- Currently stopped -> start ----
    Write-Host '   Starting services...' -ForegroundColor Green
    Write-Host ''
    $ok = Invoke-ServiceAction 'start'
    Write-Host ''
    if ($ok) {
        $after = Get-RunningCount
        if ($after -eq 3) {
            Write-Host '   Started. All services are now running.' -ForegroundColor Green
        } else {
            Write-Host ('   Partial start (' + $after + '/3 running).') -ForegroundColor Yellow
        }

        $url = Get-DshTokenUrl
        Write-Host ''
        if ($url) {
            Write-Host '   ============================================' -ForegroundColor Cyan
            Write-Host '   Open this URL (includes launch token):' -ForegroundColor Cyan
            Write-Host ''
            Write-Host ('   ' + $url) -ForegroundColor Yellow
            Write-Host ''
            try {
                Set-Clipboard -Value $url
                Write-Host '   Copied to clipboard.' -ForegroundColor Green
            } catch { }
            Write-Host '   ============================================' -ForegroundColor Cyan
        } else {
            Write-Host '   Token URL not captured yet; open:' -ForegroundColor DarkGray
            Write-Host ('   https://' + $LanIp + '/') -ForegroundColor DarkGray
        }
    }
}

Write-Host ''
Read-Host '   Press Enter to close'