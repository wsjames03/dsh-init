# ============================================================
#  Clean DSH restricted-sandbox ACL residue from workspace directories.
#
#  Background
# ----------
#  @deepseek-ai/dsh-sandbox-windows-acl writes three kinds of change into a
#  workspace directory when the confined modes are used. The workspace grants
#  are cached per path and "deliberately never revoked":
#
#    1. <path-derived S-1-4-x-y>:(OI)(CI)(W,D,DC)    sandbox write ACE
#    2. Everyone:(CI)(DENY)(DC)                      ambient-delete deny
#    3. Mandatory Label\Low Mandatory Level:(OI)(CI)(NW)   integrity dropped to Low
#
#  If the confined modes are not in use, these are pure residue. The Low label
#  in particular lets ANY Low-IL process (browser renderers, Office Protected
#  View) rewrite scripts in those directories - scripts that may later run
#  elevated via "Start-Process -Verb RunAs".
#
#  What this script does
# ---------------------
#    - Snapshot the full ACL (recursive) before touching anything, for audit
#    - icacls <root> /reset /T                  removes explicit ACEs
#    - icacls <root> /setintegritylevel (OI)(CI)M /T   Low -> Medium
#    - Recursive verification: no S-1-4-*, no Low label, no DENY entries
#    - Functional probe: create and delete a temp file as the current user
#
#  Note: Medium is written *explicitly*. That is equivalent to "no label"
#  (the default is Medium) for access checks, but leaves one extra entry in the
#  security descriptor. Removing the label outright requires rewriting each
#  object's SDDL, which is not worth the risk.
#
#  Requires elevation unless -VerifyOnly is given, because changing an
#  integrity label needs SeSecurityPrivilege (the label lives in the SACL).
#
#  Usage:
#    powershell -NoProfile -ExecutionPolicy Bypass -File .\clean-dsh-workspace-acl.ps1 `
#        -Targets "C:\path\to\workspace","D:\path\to\other"
#    ... -VerifyOnly      report only, change nothing
# ============================================================

param(
    [string[]]$Targets = @(),
    [string]$SnapshotRoot = (Join-Path $env:TEMP 'dsh-acl-snapshot'),
    [switch]$VerifyOnly
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)

function Write-Step($m) { Write-Host "[*] $m" -ForegroundColor Cyan }
function Write-Ok($m)   { Write-Host "[+] $m" -ForegroundColor Green }
function Write-Bad($m)  { Write-Host "[x] $m" -ForegroundColor Red }

if (-not $Targets -or $Targets.Count -eq 0) {
    Write-Bad 'No targets given. Pass one or more workspace directories via -Targets.'
    exit 1
}

$princ = New-Object Security.Principal.WindowsPrincipal(
    [Security.Principal.WindowsIdentity]::GetCurrent())
$elevated = $princ.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $elevated -and -not $VerifyOnly) {
    Write-Bad 'Administrator privileges required: rewriting an integrity label needs SeSecurityPrivilege.'
    Write-Bad 'Re-run elevated, or pass -VerifyOnly to just report.'
    exit 1
}

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$snapDir = Join-Path $SnapshotRoot $stamp
New-Item -ItemType Directory -Force -Path $snapDir | Out-Null

foreach ($t in $Targets) {
    if (-not (Test-Path $t)) { Write-Bad "Not found, skipping: $t"; continue }
    $leaf = (Split-Path $t -Leaf) -replace '[^\w.-]', '_'

    Write-Step "Snapshotting $t"
    $before = Join-Path $snapDir "$leaf.before.txt"
    & icacls $t /T /C > $before 2>&1
    $cnt = @(Get-Content $before -ErrorAction SilentlyContinue).Count
    Write-Ok "Before-ACL saved to $before ($cnt lines)"

    if (-not $VerifyOnly) {
        Write-Step 'icacls /reset /T  (drop explicit ACEs: sandbox SID + Everyone deny)'
        & icacls $t /reset /T /C 2>&1 | Select-Object -Last 2
        if ($LASTEXITCODE -ne 0) { Write-Bad "/reset exited $LASTEXITCODE" }

        Write-Step 'icacls /setintegritylevel (OI)(CI)M /T  (Low -> Medium)'
        & icacls $t /setintegritylevel '(OI)(CI)M' /T /C 2>&1 | Select-Object -Last 2
        if ($LASTEXITCODE -ne 0) { Write-Bad "/setintegritylevel exited $LASTEXITCODE" }
    }

    Write-Step 'Verifying recursively'
    $after = Join-Path $snapDir "$leaf.after.txt"
    & icacls $t /T /C > $after 2>&1
    $txt = Get-Content $after -Raw

    # NOTE: on an icacls line the trustee and flags are joined by a colon with
    # no space: "S-1-4-1234-5678:(OI)(CI)(W,D,DC)". Match that shape.
    $badSid  = @([regex]::Matches($txt, 'S-1-4-\d+-\d+')).Count
    $badLow  = @([regex]::Matches($txt, 'Low Mandatory|\(SML')).Count
    $badDeny = @([regex]::Matches($txt, '\(DENY\)')).Count

    $beforeTxt = [IO.File]::ReadAllText($before)
    $wasSid = @(($beforeTxt -split "`n") | Select-String 'S-1-4-\d+-\d+').Count
    $wasLow = @(($beforeTxt -split "`n") | Select-String 'Low Mandatory').Count
    Write-Host "    before: sandbox-SID lines=$wasSid  Low-label lines=$wasLow"
    Write-Host "    after : residual S-1-4-*=$badSid  Low=$badLow  DENY=$badDeny"

    if ($badSid -eq 0 -and $badLow -eq 0 -and $badDeny -eq 0) {
        Write-Ok "$leaf is clean"
        if (-not $VerifyOnly) {
            $probe = Join-Path $t ('_acl-check-' + (Get-Date -Format 'HHmmss') + '.tmp')
            try {
                Set-Content -LiteralPath $probe -Value 'x' -Encoding ASCII
                Remove-Item -LiteralPath $probe -Force
                Write-Ok 'Functional probe passed (create + delete as current user)'
            } catch {
                Write-Bad "Functional probe failed: $($_.Exception.Message)"
            }
        }
    } else {
        Write-Bad "$leaf still has residue - see $after"
    }
}

Write-Host ''
Write-Ok "Snapshot directory: $snapDir"