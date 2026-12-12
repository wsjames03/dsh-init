# ============================================================
#  Create a Desktop shortcut that opens the DSH website.
#
#  The URL includes the launch token when one can be read from the
#  dsh service log, so a fresh browser profile can get straight in.
#  Falls back to the plain address when no token is found.
#
#  Paths resolve relative to this script (for the icon) and to
#  DSH_RUNTIME_DIR (for the log directory).
# ============================================================

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)

$ScriptDir  = Split-Path -Parent $MyInvocation.MyCommand.Path
$RuntimeDir = if ($env:DSH_RUNTIME_DIR) { $env:DSH_RUNTIME_DIR } else { 'C:\Caddy' }
$LanIp      = if ($env:DSH_LAN_IP) { $env:DSH_LAN_IP } else { '192.168.1.100' }
$LogDir     = Join-Path $RuntimeDir 'logs'
$Desktop    = [Environment]::GetFolderPath('Desktop')
$IcoPath    = Join-Path $ScriptDir 'dsh.ico'

Write-Host ''
Write-Host '=== DSH website shortcut ===' -ForegroundColor Magenta
Write-Host ''

# ---- Find the launch token -------------------------------------------
function Get-DshToken {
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
            $tok = $last.Matches[0].Groups[1].Value
            if ($tok) { return $tok }
        } catch { continue }
    }
    return $null
}

$token = Get-DshToken
if ($token) {
    $url = 'https://' + $LanIp + '/?token=' + $token
    Write-Host '[+] Launch token found in service log' -ForegroundColor Green
} else {
    $url = 'https://' + $LanIp + '/'
    Write-Host '[!] No token in log; using plain address.' -ForegroundColor Yellow
    Write-Host '    Start the services once, then re-run this script' -ForegroundColor DarkGray
    Write-Host '    to bake the token into the shortcut.' -ForegroundColor DarkGray
}

# ---- Create the shortcut ---------------------------------------------
$lnkPath = Join-Path $Desktop 'DSH Web.lnk'
if (Test-Path $lnkPath) { Remove-Item $lnkPath -Force }

$ws = New-Object -ComObject WScript.Shell
$sc = $ws.CreateShortcut($lnkPath)
$sc.TargetPath       = $url
$sc.Description      = 'Open the DSH web interface'
$sc.WindowStyle      = 1
if (Test-Path $IcoPath) {
    $sc.IconLocation = $IcoPath + ',0'
    Write-Host '[+] Using custom icon: ' -NoNewline -ForegroundColor Green
    Write-Host $IcoPath
} else {
    $sc.IconLocation = 'C:\Windows\System32\imageres.dll,71'
    Write-Host '[!] dsh.ico not found; using default browser icon' -ForegroundColor DarkGray
}
$sc.Save()

$v = $ws.CreateShortcut($lnkPath)
Write-Host ''
Write-Host ('Created : ' + $lnkPath) -ForegroundColor Green
Write-Host ('Target  : ' + $v.TargetPath)
Write-Host ('Icon    : ' + $v.IconLocation)
[Runtime.InteropServices.Marshal]::ReleaseComObject($ws) | Out-Null

Write-Host ''
Write-Host ('Opening address: ' + $url) -ForegroundColor Cyan
Write-Host ''
Write-Host 'Note: the launch token changes whenever dsh restarts.' -ForegroundColor Gray
Write-Host 'If the link stops working, re-run this script, or just' -ForegroundColor Gray
Write-Host 'open the plain address (the browser keeps the session).' -ForegroundColor Gray
Write-Host ''
Read-Host 'Press Enter to exit'