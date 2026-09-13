# Generates build/icon.ico for Manta Monitor.
#
# PLACEHOLDER, and deliberately a coherent one rather than a squashed wordmark.
# ui/assets/manta-logo.png is a 78x12 horizontal lockup: at 16px it turns to
# mud. The bar wall is already the app's identity in the tray, so the icon is a
# larger version of the same glyph - recognisable at every size and honest
# about being programmatic. Replace with real artwork from design before
# launch; keep the sizes below.
#
#   pwsh -File win/build/make-icon.ps1

Add-Type -AssemblyName System.Drawing

$out    = Join-Path $PSScriptRoot 'icon.ico'
$sizes  = 16, 20, 24, 32, 48, 64, 128, 256
$bg     = [System.Drawing.Color]::FromArgb(255, 4, 36, 79)     # --panel  #04244F
$accent = [System.Drawing.Color]::FromArgb(255, 200, 241, 53)  # --acc    #C8F135
$dim    = [System.Drawing.Color]::FromArgb(255, 110, 144, 189) # --faint  #6E90BD

# Relative bar heights, tallest in accent. Fewer bars at small sizes so the
# gaps survive: 3px bars with 1px gaps are mush below 24px.
$tall = 0.35, 0.55, 0.42, 0.78, 0.62, 0.95, 0.70, 0.48

function New-Frame([int]$px) {
    $bmp = New-Object System.Drawing.Bitmap $px, $px, ([System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g   = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.Clear([System.Drawing.Color]::Transparent)

    # rounded background
    $r    = [Math]::Max(2, [int]($px * 0.18))
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d    = $r * 2
    $path.AddArc(0, 0, $d, $d, 180, 90)
    $path.AddArc($px - $d, 0, $d, $d, 270, 90)
    $path.AddArc($px - $d, $px - $d, $d, $d, 0, 90)
    $path.AddArc(0, $px - $d, $d, $d, 90, 90)
    $path.CloseFigure()
    $g.FillPath((New-Object System.Drawing.SolidBrush $bg), $path)

    $n      = if ($px -le 20) { 4 } elseif ($px -le 32) { 5 } else { 8 }
    $inset  = [Math]::Max(2, [int]($px * 0.17))
    $usable = $px - ($inset * 2)
    $slot   = $usable / $n
    $w      = [Math]::Max(1, [Math]::Floor($slot * 0.62))
    $base   = $px - $inset

    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::None
    for ($i = 0; $i -lt $n; $i++) {
        $h  = [Math]::Max(1, [int]($tall[$i % $tall.Length] * ($usable * 0.92)))
        $x  = $inset + [int]($i * $slot)
        $br = New-Object System.Drawing.SolidBrush ($(if ($tall[$i % $tall.Length] -ge 0.7) { $accent } else { $dim }))
        $g.FillRectangle($br, $x, $base - $h, $w, $h)
        $br.Dispose()
    }
    $g.Dispose()
    return $bmp
}

# Build the ICO by hand: PNG-compressed entries at every size, which Windows
# has accepted since Vista and keeps the file small.
$pngs = @()
foreach ($s in $sizes) {
    $bmp = New-Frame $s
    $ms  = New-Object System.IO.MemoryStream
    $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
    $pngs += ,@($s, $ms.ToArray())
    $bmp.Dispose(); $ms.Dispose()
}

$fs = [System.IO.File]::Create($out)
$bw = New-Object System.IO.BinaryWriter $fs
$bw.Write([UInt16]0); $bw.Write([UInt16]1); $bw.Write([UInt16]$pngs.Count)   # ICONDIR
$offset = 6 + (16 * $pngs.Count)
foreach ($p in $pngs) {
    $sz = $p[0]; $data = $p[1]
    $bw.Write([Byte]$(if ($sz -ge 256) { 0 } else { $sz }))   # 0 means 256
    $bw.Write([Byte]$(if ($sz -ge 256) { 0 } else { $sz }))
    $bw.Write([Byte]0); $bw.Write([Byte]0)
    $bw.Write([UInt16]1); $bw.Write([UInt16]32)
    $bw.Write([UInt32]$data.Length)
    $bw.Write([UInt32]$offset)
    $offset += $data.Length
}
foreach ($p in $pngs) { $bw.Write($p[1]) }
$bw.Flush(); $bw.Close(); $fs.Close()

Write-Host ("icon.ico written: {0} sizes, {1:N0} bytes -> {2}" -f $pngs.Count, (Get-Item $out).Length, $out)
