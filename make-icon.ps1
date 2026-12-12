# ============================================================
#  Generate DSH icon (.ico) from the installed dsh web frontend
#  and apply it to the Desktop shortcuts.
#
#  The source PNG ships with the installed dsh package, which is
#  why it is resolved from the npm global directory rather than
#  this repo. Output goes next to this script.
# ============================================================

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$Desktop   = [Environment]::GetFolderPath('Desktop')
$IconOut   = Join-Path $ScriptDir 'dsh.ico'
$PreviewOut = Join-Path $ScriptDir 'dsh-icon-preview.png'

# Prefer the icon shipped with the installed dsh package
$SrcPng = Join-Path $env:APPDATA 'npm\node_modules\@deepseek-ai\dsh\node_modules\@deepseek-ai\dsh-web-frontend\dist\icon-512.png'

Write-Host ''
Write-Host '=== DSH icon generator ===' -ForegroundColor Magenta
Write-Host ''

if (-not (Test-Path $SrcPng)) {
    Write-Host "[x] Source PNG not found: $SrcPng" -ForegroundColor Red
    Write-Host '    Is dsh installed via npm into the global prefix?' -ForegroundColor DarkGray
    Read-Host 'Press Enter to exit'
    exit 1
}
Write-Host "[+] Source: $SrcPng" -ForegroundColor Green

# ---- Build a multi-size .ico -------------------------------------------
# Windows ICO can embed PNG frames directly (Vista+), which keeps the
# file small and sharp at every size without external tooling.
Add-Type -AssemblyName System.Drawing

$sizes = @(16, 24, 32, 48, 64, 128, 256)
$source = [System.Drawing.Image]::FromFile($SrcPng)
Write-Host ("[+] Source image: {0}x{1}" -f $source.Width, $source.Height)

$frames = @()
foreach ($s in $sizes) {
    $bmp = New-Object System.Drawing.Bitmap($s, $s, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $g.SmoothingMode     = [System.Drawing.Drawing2D.SmoothingMode]::HighQuality
    $g.PixelOffsetMode   = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $g.CompositingQuality = [System.Drawing.Drawing2D.CompositingQuality]::HighQuality
    $g.Clear([System.Drawing.Color]::Transparent)
    $g.DrawImage($source, 0, 0, $s, $s)
    $g.Dispose()

    $ms = New-Object System.IO.MemoryStream
    $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
    $frames += [PSCustomObject]@{ Size = $s; Bytes = $ms.ToArray() }
    $ms.Dispose()
}
$source.Dispose()
Write-Host ("[+] Rendered {0} sizes" -f $frames.Count)

# ICO container: 6-byte header + 16-byte directory entry per frame
$out = New-Object System.IO.MemoryStream
$bw  = New-Object System.IO.BinaryWriter($out)

$bw.Write([UInt16]0)                # reserved
$bw.Write([UInt16]1)                # type = icon
$bw.Write([UInt16]$frames.Count)    # image count

$offset = 6 + (16 * $frames.Count)
foreach ($f in $frames) {
    $dim = if ($f.Size -ge 256) { 0 } else { $f.Size }   # 0 means 256
    $bw.Write([Byte]$dim)           # width
    $bw.Write([Byte]$dim)           # height
    $bw.Write([Byte]0)              # palette
    $bw.Write([Byte]0)              # reserved
    $bw.Write([UInt16]1)            # color planes
    $bw.Write([UInt16]32)           # bits per pixel
    $bw.Write([UInt32]$f.Bytes.Length)
    $bw.Write([UInt32]$offset)
    $offset += $f.Bytes.Length
}
foreach ($f in $frames) { $bw.Write($f.Bytes) }

$bw.Flush()
[IO.File]::WriteAllBytes($IconOut, $out.ToArray())
$bw.Dispose(); $out.Dispose()

$icoSize = (Get-Item $IconOut).Length
Write-Host ("[+] Wrote {0} ({1:n0} bytes)" -f $IconOut, $icoSize) -ForegroundColor Green

# ---- Apply to shortcuts ----------------------------------------------
$ws = New-Object -ComObject WScript.Shell
$targets = @('DSH Console.lnk', 'DSH Toggle.lnk', 'DSH Web.lnk')

foreach ($name in $targets) {
    $lnk = Join-Path $Desktop $name
    if (-not (Test-Path $lnk)) {
        Write-Host "[!] Shortcut not found, skipping: $name" -ForegroundColor Yellow
        continue
    }
    $sc = $ws.CreateShortcut($lnk)
    $sc.IconLocation = $IconOut + ',0'
    $sc.Save()
    Write-Host "[+] Icon applied: $name" -ForegroundColor Green
}
[Runtime.InteropServices.Marshal]::ReleaseComObject($ws) | Out-Null

# ---- Preview ---------------------------------------------------------
try {
    $prev = New-Object System.Drawing.Icon($IconOut, 128, 128)
    $bmp = $prev.ToBitmap()
    $bmp.Save($PreviewOut, [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose(); $prev.Dispose()
    Write-Host ('[+] Preview written: ' + $PreviewOut) -ForegroundColor Green
} catch {
    Write-Host '[!] Preview could not be generated' -ForegroundColor DarkGray
}

Write-Host ''
Write-Host 'Done. If the icon does not refresh, press F5 on the Desktop.' -ForegroundColor Cyan
Write-Host ''
Read-Host 'Press Enter to exit'