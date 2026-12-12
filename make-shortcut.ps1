# Pure ASCII shortcut creator for the DSH Service Console.
# Creates "DSH Console.lnk" on the Desktop.
# Paths resolve relative to this script, so the repo can live anywhere.

$ErrorActionPreference = 'Stop'
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$Launcher  = Join-Path $ScriptDir 'dsh-launcher.ps1'
$IcoPath   = Join-Path $ScriptDir 'dsh.ico'

if (-not (Test-Path $Launcher)) {
    Write-Host "ERROR: launcher not found: $Launcher" -ForegroundColor Red
    exit 1
}

$desktop = [Environment]::GetFolderPath('Desktop')
$lnkPath = Join-Path $desktop 'DSH Console.lnk'
if (Test-Path $lnkPath) { Remove-Item $lnkPath -Force }

$ws = New-Object -ComObject WScript.Shell
$sc = $ws.CreateShortcut($lnkPath)
$sc.TargetPath       = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
$sc.Arguments        = '-NoProfile -ExecutionPolicy Bypass -File "' + $Launcher + '"'
$sc.WorkingDirectory = $ScriptDir
$sc.Description      = 'DSH Service Console'
$sc.WindowStyle      = 1
if (Test-Path $IcoPath) {
    $sc.IconLocation = $IcoPath + ',0'
} else {
    $sc.IconLocation = 'C:\Windows\System32\shell32.dll,21'
}
$sc.Save()

$v = $ws.CreateShortcut($lnkPath)
Write-Host "Created: $lnkPath"
Write-Host "Target : $($v.TargetPath)"
Write-Host "Args   : $($v.Arguments)"
Write-Host "Icon   : $($v.IconLocation)"
Write-Host "Exists : $(Test-Path $lnkPath)"
[Runtime.InteropServices.Marshal]::ReleaseComObject($ws) | Out-Null

Write-Host ''
Write-Host 'Done. Double-click "DSH Console" on the Desktop.'