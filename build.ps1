# StarPivot build script
#
# Why this exists: the java on PATH may be JDK8, and hvigor's packaging stage
# (app_packing_tool.jar) crashes with 0xC0000409 on it. We prepend DevEco's
# bundled JDK (jbr) to PATH so hvigor uses it.
#
# [SP-FIX-BUILD-WORKER] This script used to run `assembleHap --mode module
# -p module=entry@default` only. That builds the entry module alone, so the
# entry_worker HAP was never produced -- and a release built from it would
# ship an .app with no worker inside, breaking background hosting entirely.
# It now builds every module and assembles the .app, then verifies that both
# HAPs are actually present inside the archive.
#
# Usage:
#   $env:DEVECO_HOME = "D:\Program Files\Huawei\DevEco Studio"   # optional
#   .\build.ps1                # debug
#   .\build.ps1 -Release       # release
#   .\build.ps1 -Hap           # HAPs only, skip .app assembly

param(
  [switch]$Release,
  [switch]$Hap
)

$ErrorActionPreference = "Stop"

# DevEco location: env var first, then common install paths
$ide = $env:DEVECO_HOME
if ([string]::IsNullOrWhiteSpace($ide)) {
  $candidates = @(
    "D:\Program Files\Huawei\DevEco Studio",
    "C:\Program Files\Huawei\DevEco Studio",
    "$env:LOCALAPPDATA\Huawei\DevEco Studio"
  )
  foreach ($c in $candidates) {
    if (Test-Path -LiteralPath (Join-Path $c "tools\hvigor\bin\hvigorw.js")) { $ide = $c; break }
  }
}
if ([string]::IsNullOrWhiteSpace($ide) -or -not (Test-Path -LiteralPath (Join-Path $ide "tools\hvigor\bin\hvigorw.js"))) {
  throw "DevEco Studio not found. Set DEVECO_HOME to the install directory."
}

$node   = Join-Path $ide "tools\node\node.exe"
$hvigor = Join-Path $ide "tools\hvigor\bin\hvigorw.js"
$proj   = Split-Path -Parent $MyInvocation.MyCommand.Path

$env:PATH = (Join-Path $ide "jbr\bin") + ";" + $env:PATH
$env:DEVECO_SDK_HOME = Join-Path $ide "sdk"
Set-Location -LiteralPath $proj

# Always pass buildMode explicitly: the packer validates the debug/release flag
# inside each HAP and fails loudly when it does not match the requested mode.
$modeArgs = @()
if ($Release) { $modeArgs = @("-p", "buildMode=release") } else { $modeArgs = @("-p", "buildMode=debug") }

# Modules that must be built. entry_worker is the background worker; leaving it
# out is exactly the bug this script used to have.
#
# [SP-FIX-BUILD-OHOSTEST] entry@ohosTest was missing from this list even though
# the pipeline below (pack.py -> embed-worker.py) needs its HAP: that HAP is the
# legacy worker embedded into rawfile/starpivot-worker.hap. It only ever existed
# because someone had built it by hand once; after "rm -rf entry/build" a clean
# run produced everything EXCEPT it, and pack.py died with "missing HAP".
# Building it costs ~35s but removes a silent "works on my machine" trap.
$modules = @("entry@default", "entry@ohosTest", "entry_worker@default")

foreach ($m in $modules) {
  Write-Host ("`n=== Building " + $m + " ===") -ForegroundColor Cyan
  & $node $hvigor assembleHap --mode module -p product=default -p module=$m @modeArgs --no-daemon
  if ($LASTEXITCODE -ne 0) {
    Write-Host ("Build failed for module " + $m) -ForegroundColor Red
    exit $LASTEXITCODE
  }
}

$entryHap = Join-Path $proj "entry\build\default\outputs\default\entry-default-unsigned.hap"
$workerHap = Join-Path $proj "entry_worker\build\default\outputs\default\entry_worker-default-unsigned.hap"

$missing = @()
foreach ($h in @($entryHap, $workerHap)) {
  if (-not (Test-Path -LiteralPath $h)) { $missing += $h }
}
if ($missing.Count -gt 0) {
  Write-Host ("`nMissing HAP after build:") -ForegroundColor Red
  foreach ($h in $missing) { Write-Host ("  " + $h) -ForegroundColor Red }
  exit 1
}

foreach ($h in @($entryHap, $workerHap)) {
  $kb = [math]::Round((Get-Item -LiteralPath $h).Length / 1KB, 1)
  Write-Host ("  OK  " + (Split-Path -Leaf $h) + "  (" + $kb + " KB)") -ForegroundColor Green
}

if ($Hap) {
  Write-Host "`nHAPs built (skipping .app assembly)." -ForegroundColor Green
  exit 0
}

# Assemble the .app so that both HAPs land in one installable archive.
Write-Host "`n=== Assembling .app ===" -ForegroundColor Cyan
& $node $hvigor assembleApp --mode project -p product=default @modeArgs --no-daemon
if ($LASTEXITCODE -ne 0) {
  Write-Host "assembleApp failed" -ForegroundColor Red
  exit $LASTEXITCODE
}

$app = Get-ChildItem -LiteralPath (Join-Path $proj "build\outputs\default") -Filter "*.app" -ErrorAction SilentlyContinue |
       Sort-Object LastWriteTime -Descending | Select-Object -First 1
if ($null -eq $app) {
  Write-Host "`nNo .app produced" -ForegroundColor Red
  exit 1
}

# Verify both HAPs really are inside the archive. A silently worker-less .app
# is the failure mode this whole check exists to catch.
Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [System.IO.Compression.ZipFile]::OpenRead($app.FullName)
try {
  $names = @($zip.Entries | ForEach-Object { $_.FullName })
} finally {
  $zip.Dispose()
}
$hasEntry = ($names | Where-Object { $_ -like "*entry-default.hap" } | Measure-Object).Count -gt 0
$hasWorker = ($names | Where-Object { $_ -like "*entry_worker-default.hap" } | Measure-Object).Count -gt 0
if (-not $hasEntry -or -not $hasWorker) {
  Write-Host ("`nThe .app is incomplete: entry=" + $hasEntry + " worker=" + $hasWorker) -ForegroundColor Red
  exit 1
}

$appKb = [math]::Round($app.Length / 1KB, 1)
Write-Host ("`nDone -> " + $app.FullName + "  (" + $appKb + " KB, entry+worker both present)") -ForegroundColor Green

# Honest about what this .app is NOT.
#
# The main HAP built above has no resources/rawfile/starpivot-worker.hap, because
# that file is a generated artifact (tools/embed-worker.py injects it from the
# entry@ohosTest HAP). pack.py stage 4 validates that rawfile and will reject an
# .app made without it. So this .app is a COMPILE/ASSEMBLY VALIDATION only.
# The release flow is:
#   assembleHap entry@default
#   assembleHap entry@ohosTest
#   tools/slim-worker-hap.py  (optional shrink)
#   tools/embed-worker.py     -- injects rawfile into the main HAP
#   assembleApp
#   pack.py release|debug     -- sign + final .app
$mainHap = Join-Path $proj "entry\build\default\outputs\default\entry-default-unsigned.hap"
$hasRaw = $false
if (Test-Path -LiteralPath $mainHap) {
  $z2 = [System.IO.Compression.ZipFile]::OpenRead($mainHap)
  try {
    $hasRaw = (@($z2.Entries | Where-Object { $_.FullName -like "*rawfile/starpivot-worker.hap" }).Count -gt 0)
  } finally {
    $z2.Dispose()
  }
}
if ($hasRaw) {
  Write-Host "  main HAP already carries the embedded legacy worker (rawfile)." -ForegroundColor Gray
} else {
  Write-Host "  NOTE: main HAP has NO embedded legacy worker (rawfile)." -ForegroundColor Yellow
  Write-Host "        This .app is compile-validation only. Run tools/embed-worker.py" -ForegroundColor Yellow
  Write-Host "        before assembleApp if you intend to package with pack.py." -ForegroundColor Yellow
}

# Explicit exit: relying on the implicit "last expression returns 0" is fragile
# once anyone appends a statement that produces a non-zero value.
exit 0