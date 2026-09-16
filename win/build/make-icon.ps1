# Generates win/build/icon.ico for Manta Monitor.
#
# Source is build/icon.png - the same 1024px artwork the macOS build uses, so
# Windows and macOS show the identical mark in Alt+Tab, the taskbar, Explorer
# and the Dock. It replaces the programmatic bar-wall placeholder that stood in
# before there was real artwork.
#
# The tray icon is a separate thing and stays programmatic: it is drawn live
# from sensor data at 16px (see win/src/MantaMonitor/TrayIcon.cs). This icon is
# the application's identity, not its readout.
#
#   pwsh -File win/build/make-icon.ps1

Add-Type -AssemblyName System.Drawing

$out    = Join-Path $PSScriptRoot 'icon.ico'
$repo   = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$source = Join-Path $repo 'build/icon.png'
$sizes  = 16, 20, 24, 32, 48, 64, 128, 256

if (-not (Test-Path $source)) { throw "source artwork not found: $source" }
$src = [System.Drawing.Bitmap]::FromFile($source)
Write-Host ("source: {0} ({1}x{2})" -f $source, $src.Width, $src.Height)

# Downscale by halving until within 2x of the target, then one bicubic step.
# GDI+ bicubic straight from 1024 to 16 undersamples badly - the M's thin
# counters drop out and the rounded corners go ragged. Halving prefilters, so
# each step only ever discards half the detail it is carrying.
function Resize-Step([System.Drawing.Bitmap]$bmp, [int]$w, [int]$h) {
    $dst = New-Object System.Drawing.Bitmap -ArgumentList $w, $h, ([System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g   = [System.Drawing.Graphics]::FromImage($dst)
    $g.InterpolationMode  = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $g.PixelOffsetMode    = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $g.SmoothingMode      = [System.Drawing.Drawing2D.SmoothingMode]::HighQuality
    $g.CompositingQuality = [System.Drawing.Drawing2D.CompositingQuality]::HighQuality
    $g.CompositingMode    = [System.Drawing.Drawing2D.CompositingMode]::SourceCopy
    $g.Clear([System.Drawing.Color]::Transparent)
    $g.DrawImage($bmp, (New-Object System.Drawing.Rectangle -ArgumentList 0, 0, $w, $h))
    $g.Dispose()
    return $dst
}

function New-Frame([int]$px) {
    $cur  = $src
    $mine = $false
    while ([Math]::Floor($cur.Width / 2) -gt $px) {
        $next = Resize-Step $cur ([int][Math]::Floor($cur.Width / 2)) ([int][Math]::Floor($cur.Height / 2))
        if ($mine) { $cur.Dispose() }
        $cur = $next; $mine = $true
    }
    $final = Resize-Step $cur $px $px
    if ($mine) { $cur.Dispose() }
    return $final
}

# A 32bpp BITMAPINFOHEADER entry: bottom-up BGRA, then the 1bpp AND mask.
#
# BMP rather than PNG for everything below 256. Windows has accepted PNG
# entries since Vista, but plenty of things that read icons do not - including
# System.Drawing.Icon itself, which decodes a PNG entry into noise, so a
# PNG-only file cannot even be checked before shipping. The AND mask is all
# zeros: with 32bpp the alpha channel does the work, but the mask still has to
# be present and correctly padded or the shell falls back to the next entry.
function New-DibEntry([System.Drawing.Bitmap]$bmp) {
    $w = $bmp.Width; $h = $bmp.Height
    $ms = New-Object System.IO.MemoryStream
    $bw = New-Object System.IO.BinaryWriter $ms

    $bw.Write([UInt32]40)          # biSize
    $bw.Write([Int32]$w)           # biWidth
    $bw.Write([Int32]($h * 2))     # biHeight: XOR plus AND
    $bw.Write([UInt16]1)           # biPlanes
    $bw.Write([UInt16]32)          # biBitCount
    $bw.Write([UInt32]0)           # biCompression BI_RGB
    $bw.Write([UInt32]($w * $h * 4))
    $bw.Write([Int32]0); $bw.Write([Int32]0)
    $bw.Write([UInt32]0); $bw.Write([UInt32]0)

    $data = $bmp.LockBits(
        (New-Object System.Drawing.Rectangle -ArgumentList 0, 0, $w, $h),
        [System.Drawing.Imaging.ImageLockMode]::ReadOnly,
        [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $row = New-Object byte[] ($w * 4)
    try {
        for ($y = $h - 1; $y -ge 0; $y--) {            # bottom-up
            [System.Runtime.InteropServices.Marshal]::Copy(
                [IntPtr]($data.Scan0.ToInt64() + $y * $data.Stride), $row, 0, $w * 4)
            $bw.Write($row)
        }
    } finally { $bmp.UnlockBits($data) }

    $maskRow = [int][Math]::Ceiling($w / 32.0) * 4     # 1bpp, 4-byte aligned
    $zeros = New-Object byte[] $maskRow
    for ($y = 0; $y -lt $h; $y++) { $bw.Write($zeros) }

    $bw.Flush()
    $bytes = $ms.ToArray()
    $bw.Close(); $ms.Dispose()
    # Comma operator: PowerShell unrolls an array on return, which would emit
    # a thousand loose bytes instead of one buffer.
    return ,$bytes
}

$entries = @()
foreach ($s in $sizes) {
    $bmp = New-Frame $s
    if ($s -ge 256) {
        # 256 stays PNG: a 256px DIB is 256 KB and every consumer that
        # understands a 256px icon at all understands PNG.
        $ms = New-Object System.IO.MemoryStream
        $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
        $entries += ,@($s, $ms.ToArray())
        $ms.Dispose()
    } else {
        $entries += ,@($s, (New-DibEntry $bmp))
    }
    $bmp.Dispose()
}
$src.Dispose()

$fs = [System.IO.File]::Create($out)
$bw = New-Object System.IO.BinaryWriter $fs
$bw.Write([UInt16]0); $bw.Write([UInt16]1); $bw.Write([UInt16]$entries.Count)   # ICONDIR
$offset = 6 + (16 * $entries.Count)
foreach ($e in $entries) {
    $sz = $e[0]; $data = $e[1]
    $bw.Write([Byte]$(if ($sz -ge 256) { 0 } else { $sz }))   # 0 means 256
    $bw.Write([Byte]$(if ($sz -ge 256) { 0 } else { $sz }))
    $bw.Write([Byte]0); $bw.Write([Byte]0)
    $bw.Write([UInt16]1); $bw.Write([UInt16]32)
    $bw.Write([UInt32]$data.Length)
    $bw.Write([UInt32]$offset)
    $offset += $data.Length
}
foreach ($e in $entries) { $bw.Write($e[1]) }
$bw.Flush(); $bw.Close(); $fs.Close()

Write-Host ("icon.ico written: {0} sizes, {1:N0} bytes -> {2}" -f $entries.Count, (Get-Item $out).Length, $out)
