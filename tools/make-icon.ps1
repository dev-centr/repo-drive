# Builds repodrive.ico (16, 24, 32, 48, 64, 128, 256) and repodrive.res from the SVG mark family.
param(
  [string]$Root = (Split-Path -Parent $PSScriptRoot)
)
$ErrorActionPreference = 'Stop'
$iconsDir = Join-Path $Root 'assets\icons'
$glyphSvg = Join-Path $iconsDir 'repodrive-glyph.svg'
$markSvg  = Join-Path $iconsDir 'repodrive-mark.svg'
$outIco   = Join-Path $iconsDir 'repodrive.ico'
$outRc    = Join-Path $iconsDir 'repodrive.rc'
$outRes   = Join-Path $iconsDir 'repodrive.res'

$tmp = Join-Path $env:LOCALAPPDATA 'AgentWorkspace\temp\scratch\repodrive-ico'
New-Item -ItemType Directory -Force -Path $tmp | Out-Null

$sizes = @(16, 24, 32, 48, 64, 128, 256)
$pngs = @()
foreach ($sz in $sizes) {
  $src = if ($sz -le 24) { $glyphSvg } else { $markSvg }
  $png = Join-Path $tmp "rd-$sz.png"
  & inkscape $src "--export-filename=$png" "--export-width=$sz" "--export-height=$sz" | Out-Null
  $pngs += $png
}
& magick @pngs $outIco

$rcExe = Get-ChildItem "C:\Program Files (x86)\Windows Kits\10\bin\*\x64\rc.exe" -ErrorAction SilentlyContinue | Sort-Object FullName -Descending | Select-Object -First 1 -ExpandProperty FullName
if ($rcExe) {
  & $rcExe /nologo /fo $outRes $outRc
} else {
  Write-Warning "Windows SDK rc.exe not found; skipped .res compilation."
}
Write-Host "Built $outIco and $outRes"
