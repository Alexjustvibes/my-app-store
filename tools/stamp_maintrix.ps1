# PowerShell port of tools/stamp_maintrix.py for machines without Python.
#   powershell -ExecutionPolicy Bypass -File tools/stamp_maintrix.ps1            # repair
#   powershell -ExecutionPolicy Bypass -File tools/stamp_maintrix.ps1 -Check     # verify only (exit 1 if stale)
#   ... -Version <id>   also retag app.js/app.css ?v=<id> in index.html and sw.js (cache-busts hand edits)
# Same rules as the Python stamper: hashes the working-tree bytes, refuses CRLF bundles,
# edits only index.html and sw.js, and bumps CACHE only when integrity changed.
param([switch]$Check, [string]$Version = "")
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$index = Join-Path $root 'index.html'
$sw = Join-Path $root 'sw.js'
$utf8 = New-Object System.Text.UTF8Encoding($false)

function Get-Bytes($rel) { $p = Join-Path $root ($rel -split '\?')[0]; if (-not (Test-Path $p)) { throw "missing asset: $p" }; [IO.File]::ReadAllBytes($p) }
function Test-Crlf($name, $bytes) { if ($utf8.GetString($bytes).Contains("`r`n")) { throw "$name contains CRLF line endings - its hash will NOT match what GitHub Pages serves" } }
function Sha384B64($b) { $h = [Security.Cryptography.SHA384]::Create(); 'sha384-' + [Convert]::ToBase64String($h.ComputeHash($b)) }
function Sha256Hex($b) { $h = [Security.Cryptography.SHA256]::Create(); -join ($h.ComputeHash($b) | ForEach-Object { $_.ToString('x2') }) }

$indexText = $utf8.GetString([IO.File]::ReadAllBytes($index))
$swText = $utf8.GetString([IO.File]::ReadAllBytes($sw))
$oldIndex = $indexText; $oldSw = $swText

if ($Version) {
  if ($Version -notmatch '^[0-9A-Za-z]+$') { throw "version must be alphanumeric" }
  foreach ($a in 'app.js', 'app.css') {
    $indexText = [regex]::Replace($indexText, [regex]::Escape($a) + '\?v=[0-9A-Za-z]+', "${a}?v=$Version")
    $swText = [regex]::Replace($swText, '"' + [regex]::Escape($a) + '\?v=[0-9A-Za-z]+"', "`"${a}?v=$Version`"")
  }
}

$stale = @()
foreach ($a in 'app.css', 'app.js') {
  $b = Get-Bytes $a; Test-Crlf $a $b
  $want = Sha384B64 $b
  $re = [regex]('((?:href|src)="' + [regex]::Escape($a) + '\?v=[0-9A-Za-z]+"[^>]*?integrity=")(sha384-[^"]+)(")')
  $m = $re.Match($indexText)
  if (-not $m.Success) { throw "could not find SRI integrity attribute for $a in index.html" }
  if ($m.Groups[2].Value -ne $want) { $stale += "index.html:$a" }
  $indexText = $re.Replace($indexText, { param($mm) $mm.Groups[1].Value + $want + $mm.Groups[3].Value }, 1)
}
$newIndexBytes = $utf8.GetBytes($indexText)

$mInt = [regex]::Match($swText, 'const INTEGRITY = (\{.*?\});', 'Singleline')
if (-not $mInt.Success) { throw "could not find INTEGRITY in sw.js" }
$mCache = [regex]::Match($swText, "const CACHE = '([^']*)';")
$cacheCur = $mCache.Groups[1].Value
$keys = [regex]::Matches($mInt.Groups[1].Value, '"([^"]+)":"([0-9a-f]*)"')
$pairs = @()
foreach ($k in $keys) {
  $key = $k.Groups[1].Value; $old = $k.Groups[2].Value
  if ($key -eq 'index.html') { $d = Sha256Hex $newIndexBytes }
  else { $b = Get-Bytes $key; if (($key -split '\?')[0] -in 'app.js','app.css','pow-worker.js','manifest.json') { Test-Crlf $key $b }; $d = Sha256Hex $b }
  if ($d -ne $old) { $stale += "sw.js:$key" }
  $pairs += ,@($key, $d)
}

if ($Check) {
  if ($stale.Count) { "STALE - these hashes do not match the bundle bytes:"; $stale | ForEach-Object { "  [x] $_" }; exit 1 }
  "OK - all SRI/INTEGRITY hashes match the bundles (CACHE $cacheCur)."; exit 0
}

$mapJson = '{' + (($pairs | ForEach-Object { '"' + $_[0] + '":"' + $_[1] + '"' }) -join ',') + '}'
$cacheNew = $cacheCur
if ($stale.Count -or $Version) {
  $sorted = ($pairs | Sort-Object { $_[0] } -CaseSensitive | ForEach-Object { $_[0] + ':' + $_[1] }) -join "`n"
  $content6 = (Sha256Hex $utf8.GetBytes($sorted)).Substring(0, 6)
  $base = [regex]::Replace($cacheCur, '-[0-9a-f]{6}$', '')
  $cacheNew = "$base-$content6"
}
$swText = [regex]::Replace($swText, "const CACHE = '[^']*';", "const CACHE = '$cacheNew';", 1)
$swText = [regex]::Replace($swText, 'const INTEGRITY = \{.*?\};', { param($x) "const INTEGRITY = $mapJson;" }, 'Singleline')

if ($indexText -ne $oldIndex) { [IO.File]::WriteAllBytes($index, $newIndexBytes); "updated index.html" }
if ($swText -ne $oldSw) { [IO.File]::WriteAllBytes($sw, $utf8.GetBytes($swText)); "updated sw.js" }
$stale | ForEach-Object { "  [fixed] $_" }
if ($cacheNew -ne $cacheCur) { "CACHE $cacheCur -> $cacheNew" }
