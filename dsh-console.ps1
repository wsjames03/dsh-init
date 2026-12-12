# ============================================================
#  DSH Service Console  (ASCII only - no BOM dependency)
#  Menu-driven start/stop for background services.
#
#  Paths resolve relative to this script, so the folder can be
#  moved or version-controlled freely. The live runtime directory
#  (logs, certificates, deployed gateway) defaults to C:\Caddy and
#  can be overridden with DSH_RUNTIME_DIR.
# ============================================================

$ErrorActionPreference = 'Continue'

trap {
    Write-Host ''
    Write-Host '========================================' -ForegroundColor Red
    Write-Host '  STARTUP FAILED' -ForegroundColor Red
    Write-Host '========================================' -ForegroundColor Red
    Write-Host ''
    Write-Host ('  Error: ' + $_.Exception.Message) -ForegroundColor Yellow
    Write-Host ''
    Write-Host ('  At: ' + $_.InvocationInfo.PositionMessage) -ForegroundColor DarkGray
    Write-Host ''
    Read-Host '  Press Enter to exit'
    exit 1
}

[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
try { $Host.UI.RawUI.WindowTitle = 'DSH Service Console' } catch { }

$ScriptDir     = Split-Path -Parent $MyInvocation.MyCommand.Path
$ServiceScript = Join-Path $ScriptDir 'dsh-service.ps1'
$RuntimeDir    = if ($env:DSH_RUNTIME_DIR) { $env:DSH_RUNTIME_DIR } else { 'C:\Caddy' }
$DshLogDir     = Join-Path $RuntimeDir 'logs'
$LanIp         = if ($env:DSH_LAN_IP) { $env:DSH_LAN_IP } else { '192.168.1.100' }

# Extract the launch-token URL that dsh prints on startup.
# dsh writes startup output to stdout, which NSSM redirects into
# dsh.out.log; stderr is checked as a fallback.
function Get-DshTokenUrl {
    $LogPaths = @(
        (Join-Path $DshLogDir 'dsh.out.log'),
        (Join-Path $DshLogDir 'dsh.err.log')
    )

    foreach ($path in $LogPaths) {
        if (-not (Test-Path $path)) { continue }
        try {
            # Tokens are URL-safe base64url; take the newest match in this file.
            $hits = Select-String -Path $path -Pattern 'token=([A-Za-z0-9_\-]{8,})' -AllMatches -ErrorAction Stop
            if (-not $hits) { continue }

            $last = $hits | Select-Object -Last 1
            $tok = $last.Matches[0].Groups[1].Value
            if (-not $tok) { continue }

            return 'https://' + $LanIp + '/?token=' + $tok
        } catch {
            continue
        }
    }
    return $null
}

function Test-PortOpen([int]$port) {
    try {
        $c = Test-NetConnection -ComputerName '127.0.0.1' -Port $port -WarningAction SilentlyContinue
        return [bool]$c.TcpTestSucceeded
    } catch { return $false }
}

# Print the launch-token URL and copy it to the clipboard.
function Show-TokenUrl {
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
        } catch {
            Write-Host '   (Could not copy to clipboard)' -ForegroundColor DarkGray
        }
        Write-Host '   ============================================' -ForegroundColor Cyan
    } else {
        Write-Host '   Token URL not available yet.' -ForegroundColor DarkGray
        Write-Host '   The dsh log may not be written yet; wait a few seconds' -ForegroundColor DarkGray
        Write-Host '   and choose [3] Restart services, or check [4] View logs.' -ForegroundColor DarkGray
    }
    Write-Host ''
}

function Clear-Screen {
    try { Clear-Host } catch { }
}

function Get-OverallState {
    $svcs = @('DSHWeb', 'DSHGateway', 'DSHCaddy')
    $running = 0
    foreach ($s in $svcs) {
        $o = Get-Service -Name $s -ErrorAction SilentlyContinue
        if ($o -and $o.Status -eq 'Running') { $running++ }
    }
    if ($running -eq 0) { return @{ Text = 'STOPPED'; Color = 'DarkGray' } }
    if ($running -eq 3) { return @{ Text = 'RUNNING'; Color = 'Green' } }
    return @{ Text = "PARTIAL ($running/3)"; Color = 'Yellow' }
}

# Lines emitted by Start-Transcript that should not be echoed back.
$TranscriptNoise = @(
    '^\*{5,}',
    '^Windows PowerShell transcript',
    '^Host Application',
    '^Process ID',
    '^PSVersion',
    '^PSEdition',
    '^OS:',
    '^Machine:',
    '^User:',
    '^Configuration Name',
    '^Time Started',
    '^Username:',
    '^Transcript'
)

function Invoke-ServiceAction([string]$act) {
    Write-Host ''
    Write-Host '  Executing... (approve UAC if prompted)' -ForegroundColor Yellow

    $outFile = Join-Path $env:TEMP ('dsh-svc-' + $act + '.log')
    $payFile = Join-Path $env:TEMP ('dsh-svc-' + $act + '.ps1')
    Remove-Item $outFile -Force -ErrorAction SilentlyContinue

    # Build a wrapper that captures output as UTF-8 via Start-Transcript.
    # Lines are plain strings, so no escaping is involved.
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
    $payload = $lines -join "`r`n"

    # UTF-8 with BOM so PowerShell 5.1 parses it correctly
    [IO.File]::WriteAllText($payFile, $payload, [Text.UTF8Encoding]::new($true))

    try {
        $p = Start-Process powershell.exe `
            -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $payFile) `
            -Verb RunAs -Wait -PassThru -WindowStyle Hidden
    } catch {
        Write-Host '  Cancelled or elevation failed' -ForegroundColor Red
        Remove-Item $payFile -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 2
        return
    }

    Write-Host ''
    if (Test-Path $outFile) {
        Get-Content $outFile -Encoding UTF8 | ForEach-Object {
            $line = $_
            if (-not $line.Trim()) { return }
            foreach ($pattern in $TranscriptNoise) {
                if ($line -match $pattern) { return }
            }
            Write-Host ('  ' + $line)
        }
    }
    Remove-Item $payFile -Force -ErrorAction SilentlyContinue
    Write-Host ''
}

function Show-Menu {
    Clear-Screen
    $installed = $null -ne (Get-Service -Name 'DSHWeb' -ErrorAction SilentlyContinue)
    $st = Get-OverallState

    Write-Host ''
    Write-Host '  ============================================' -ForegroundColor Magenta
    Write-Host '            D S H   S E R V I C E' -ForegroundColor Magenta
    Write-Host '  ============================================' -ForegroundColor Magenta
    Write-Host ''

    if (-not $installed) {
        Write-Host '   Status: ' -NoNewline
        Write-Host 'NOT INSTALLED' -ForegroundColor Red
        Write-Host ''
        Write-Host '   Run [9] to install services first.' -ForegroundColor Yellow
    } else {
        Write-Host '   Status: ' -NoNewline
        Write-Host $st.Text -ForegroundColor $st.Color
        Write-Host ''
        Write-Host '   Ports : ' -NoNewline -ForegroundColor Gray
        $ports = @(@(3080, 'dsh'), @(3081, 'gateway'), @(443, 'https'))
        foreach ($p in $ports) {
            if (Test-PortOpen $p[0]) {
                Write-Host ('{0}({1}) ' -f $p[0], $p[1]) -NoNewline -ForegroundColor Green
            } else {
                Write-Host ('{0}({1}) ' -f $p[0], $p[1]) -NoNewline -ForegroundColor DarkGray
            }
        }
    }
    Write-Host ''
    Write-Host ''
    Write-Host '   --------------------------------------------' -ForegroundColor DarkGray

    if ($installed) {
        Write-Host '   [1] Start services' -ForegroundColor Green
        Write-Host '   [2] Stop services' -ForegroundColor Yellow
        Write-Host '   [3] Restart services' -ForegroundColor Cyan
        Write-Host '   [4] View logs' -ForegroundColor White
        Write-Host '   [5] Restart + open browser' -ForegroundColor White
        Write-Host '   --------------------------------------------' -ForegroundColor DarkGray
        Write-Host '   [8] Uninstall services' -ForegroundColor DarkRed
        Write-Host '   [9] Reinstall services' -ForegroundColor DarkYellow
    } else {
        Write-Host '   [9] Install services (first time)' -ForegroundColor Yellow
    }

    Write-Host '   [0] Exit (services keep running)' -ForegroundColor DarkGray
    Write-Host '   --------------------------------------------' -ForegroundColor DarkGray
    Write-Host ''

    if ($installed -and $st.Text -ne 'STOPPED') {
        Write-Host ('   LAN : https://' + $LanIp + '/') -ForegroundColor Cyan
        Write-Host '   Local (no password): https://localhost/' -ForegroundColor DarkCyan
        Write-Host ''

        $tokenUrl = Get-DshTokenUrl
        if ($tokenUrl) {
            Write-Host '   With token (first visit / new browser):' -ForegroundColor Gray
            Write-Host ('   ' + $tokenUrl) -ForegroundColor Yellow
        } else {
            Write-Host '   Token URL: not found yet (start services, then reopen)' -ForegroundColor DarkGray
        }
        Write-Host ''
    }
}

while ($true) {
    Show-Menu
    $choice = Read-Host '   Select'

    switch ($choice) {
        '1' {
            Invoke-ServiceAction 'start'
            Show-TokenUrl
            Read-Host '   Press Enter to return'
        }
        '2' {
            Write-Host ''
            $confirm = Read-Host '   Stop all services? (y/N)'
            if ($confirm -match '^[Yy]') {
                Invoke-ServiceAction 'stop'
            } else {
                Write-Host '   Cancelled' -ForegroundColor DarkGray
            }
            Start-Sleep -Seconds 1
        }
        '3' {
            Invoke-ServiceAction 'restart'
            Show-TokenUrl
            Read-Host '   Press Enter to return'
        }
        '4' {
            Clear-Screen
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $ServiceScript -Action debug
            Write-Host ''
            Read-Host '   Press Enter to return'
        }
        '5' {
            Invoke-ServiceAction 'restart'
            Show-TokenUrl
            Start-Sleep -Seconds 1
            if (Test-PortOpen 443) {
                $url = Get-DshTokenUrl
                if (-not $url) { $url = 'https://' + $LanIp + '/' }
                Start-Process $url
                Write-Host '   Browser opened' -ForegroundColor Green
            } else {
                Write-Host '   Service not ready, browser not opened' -ForegroundColor Yellow
            }
            Start-Sleep -Seconds 2
        }
        '8' {
            Write-Host ''
            Write-Host '   Uninstall will stop and remove the three services' -ForegroundColor Yellow
            Write-Host '   (certificates and configuration are not touched).' -ForegroundColor Yellow
            $confirm = Read-Host '   Uninstall? (y/N)'
            if ($confirm -match '^[Yy]') {
                Invoke-ServiceAction 'uninstall'
            } else {
                Write-Host '   Cancelled' -ForegroundColor DarkGray
            }
            Start-Sleep -Seconds 1
        }
        '9' {
            Write-Host ''
            Write-Host '   Will register: DSHWeb / DSHGateway / DSHCaddy' -ForegroundColor Cyan
            Write-Host '   Services will NOT auto-start on boot.' -ForegroundColor Gray
            Write-Host '   DSH_AUTH_PASS must be set in your environment.' -ForegroundColor Gray
            $confirm = Read-Host '   Continue? (Y/n)'
            if ($confirm -notmatch '^[Nn]') {
                Invoke-ServiceAction 'install'
            } else {
                Write-Host '   Cancelled' -ForegroundColor DarkGray
            }
            Start-Sleep -Seconds 1
        }
        '0' {
            Write-Host ''
            Write-Host '   Services keep running in background.' -ForegroundColor Green
            Write-Host ('   Open: https://' + $LanIp + '/') -ForegroundColor Cyan
            Write-Host ''
            Start-Sleep -Seconds 2
            exit
        }
        default {
            Write-Host '   Invalid choice' -ForegroundColor Red
            Start-Sleep -Milliseconds 800
        }
    }
}