# Pure ASCII launcher for the DSH Service Console.
# Kept ASCII-only on purpose: PowerShell 5.1 misparses non-ASCII
# files that lack a UTF-8 BOM.

$ErrorActionPreference = 'Continue'
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$Target    = Join-Path $ScriptDir 'dsh-console.ps1'
$LogFile   = Join-Path $ScriptDir 'console-error.log'

try {
    if (-not (Test-Path $Target)) {
        throw "Console script not found: $Target"
    }
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $Target
} catch {
    Write-Host ''
    Write-Host '========================================' -ForegroundColor Red
    Write-Host '  DSH Console failed to start' -ForegroundColor Red
    Write-Host '========================================' -ForegroundColor Red
    Write-Host ''
    Write-Host ('  Error: ' + $_.Exception.Message) -ForegroundColor Yellow
    Write-Host ''
    try {
        $msg = '=== ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' ===' + "`r`n" +
               $_.Exception.Message + "`r`n" + $_.ScriptStackTrace
        Set-Content -Path $LogFile -Value $msg -Encoding UTF8
        Write-Host ('  Log: ' + $LogFile) -ForegroundColor Gray
    } catch { }
    Write-Host ''
    Read-Host '  Press Enter to exit'
}