# StarPivot release signing script (signs embedded worker + main HAP)
#
# Usage:
#   1) Set required materials and passwords via parameters or environment variables:
#      $env:DEVECO_HOME     = "C:\Path\To\DevEco Studio"   # or put java/hap-sign-tool.jar/python on PATH
#      $env:SP_CER          = "C:\Path\To\release.cer"
#      $env:SP_PROFILE      = "C:\Path\To\profile.p7b"
#      $env:SP_KEYSTORE     = "C:\Path\To\keystore.p12"
#      $env:SP_ALIAS        = "debugKey"                   # optional, default: debugKey
#      $env:SP_KEYSTORE_PWD = "<keystore password>"
#      $env:SP_KEY_PWD      = "<key password>"             # optional, defaults to SP_KEYSTORE_PWD
#
#   2) Run:
#      powershell -ExecutionPolicy Bypass -File release\sign-release.ps1
#      # or pass parameters explicitly:
#      powershell -ExecutionPolicy Bypass -File release\sign-release.ps1 `
#        -Main "release\StarPivot-1.2.7.26-unsigned.hap" `
#        -Cer  "C:\path\release.cer" `
#        -Profile "C:\path\profile.p7b" `
#        -Keystore "C:\path\keystore.p12" `
#        -Alias "debugKey" `
#        -Out "release\StarPivot-1.2.7.26-signed.hap"
#
#   Optional DevEco encrypted-password mode (only if SP_KEYSTORE_PWD is unset):
#      Set SP_MATERIAL_DIR, SP_ENC_STORE, SP_ENC_KEY (and DEVECO_HOME / SP_NODE for node).
#
# Requires: cert + p12 must share one key pair; profile bundle-name must be com.starpivot.hdctool.xs.
# Default output: release\StarPivot-1.2.7.26-signed.hap

param(
    [string]$Main        = $env:SP_MAIN_HAP,
    [string]$Cer         = $env:SP_CER,
    [string]$Profile     = $env:SP_PROFILE,
    [string]$Keystore    = $env:SP_KEYSTORE,
    [string]$Alias       = $env:SP_ALIAS,
    [string]$Out         = $env:SP_OUT,
    [string]$DevEcoHome  = $(if ($env:DEVECO_HOME) { $env:DEVECO_HOME } else { $env:SP_DEVECO_HOME }),
    [string]$Java        = $env:SP_JAVA,
    [string]$SignJar     = $(if ($env:SP_SIGN_TOOL) { $env:SP_SIGN_TOOL } else { $env:HAP_SIGN_TOOL }),
    [string]$Python      = $env:SP_PYTHON,
    [string]$Node        = $env:SP_NODE,
    [string]$KeystorePwd = $env:SP_KEYSTORE_PWD,
    [string]$KeyPwd      = $env:SP_KEY_PWD
)

$ErrorActionPreference = "Stop"
$Project = Split-Path -Parent $PSScriptRoot
$Resign  = Join-Path $Project "tools\resign-hap.py"
$Decrypt = Join-Path $Project "tools\decrypt-pwd.js"
$P7BInfo = Join-Path $Project "tools\p7b-bundle.py"

if (-not $Main)  { $Main  = Join-Path $PSScriptRoot "StarPivot-1.2.7.26-unsigned.hap" }
if (-not $Out)   { $Out   = Join-Path $PSScriptRoot "StarPivot-1.2.7.26-signed.hap" }
if (-not $Alias) { $Alias = "debugKey" }

# Locate python
if (-not $Python) {
    foreach ($cmdName in @("python", "python3")) {
        $cmd = Get-Command $cmdName -ErrorAction SilentlyContinue
        if ($cmd) { $Python = $cmd.Source; break }
    }
}
if (-not $Python -or -not (Test-Path $Python)) {
    Write-Host "NO_PYTHON: install Python 3 or set SP_PYTHON / PATH."
    exit 2
}

# Locate java
if (-not $Java) {
    $javaCandidates = @()
    if ($DevEcoHome) { $javaCandidates += (Join-Path $DevEcoHome "jbr\bin\java.exe") }
    if ($env:JAVA_HOME) { $javaCandidates += (Join-Path $env:JAVA_HOME "bin\java.exe") }
    foreach ($c in $javaCandidates) {
        if ($c -and (Test-Path $c)) { $Java = $c; break }
    }
    if (-not $Java) {
        $cmd = Get-Command java -ErrorAction SilentlyContinue
        if ($cmd) { $Java = $cmd.Source }
    }
}
if (-not $Java -or -not (Test-Path $Java)) {
    Write-Host "NO_JAVA: set DEVECO_HOME, JAVA_HOME, SP_JAVA, or put java on PATH."
    exit 2
}

# Locate hap-sign-tool.jar
if (-not $SignJar) {
    $jarCandidates = @()
    if ($env:DEVECO_SDK_HOME) {
        $jarCandidates += (Join-Path $env:DEVECO_SDK_HOME "default\openharmony\toolchains\lib\hap-sign-tool.jar")
    }
    if ($DevEcoHome) {
        $jarCandidates += (Join-Path $DevEcoHome "sdk\default\openharmony\toolchains\lib\hap-sign-tool.jar")
    }
    $jarCandidates += (Join-Path $env:LOCALAPPDATA "Huawei\Sdk\openharmony\toolchains\lib\hap-sign-tool.jar")
    $jarCandidates += (Join-Path $env:LOCALAPPDATA "OpenHarmony\Sdk\openharmony\toolchains\lib\hap-sign-tool.jar")
    foreach ($c in $jarCandidates) {
        if ($c -and (Test-Path $c)) { $SignJar = $c; break }
    }
}
if (-not $SignJar -or -not (Test-Path $SignJar)) {
    Write-Host "NO_SIGN_TOOL: set DEVECO_HOME, DEVECO_SDK_HOME, or SP_SIGN_TOOL (hap-sign-tool.jar)."
    exit 2
}

if (-not (Test-Path $Main)) { Write-Host "MISSING_MAIN: $Main (pass -Main or set SP_MAIN_HAP)"; exit 2 }
if (-not $Cer)              { Write-Host "MISSING_CER: pass -Cer or set SP_CER"; exit 2 }
if (-not (Test-Path $Cer))  { Write-Host "MISSING_CER: $Cer"; exit 2 }
if (-not $Keystore)         { Write-Host "MISSING_P12: pass -Keystore or set SP_KEYSTORE"; exit 2 }
if (-not (Test-Path $Keystore)) { Write-Host "MISSING_P12: $Keystore"; exit 2 }

if (-not $Profile) {
    $dlDir = Join-Path $env:USERPROFILE "Downloads"
    $cand = Get-ChildItem $dlDir -Filter *.p7b -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($cand) { $Profile = $cand.FullName }
}
if (-not $Profile)              { Write-Host "MISSING_P7B: pass -Profile or set SP_PROFILE"; exit 2 }
if (-not (Test-Path $Profile))  { Write-Host "MISSING_P7B: $Profile"; exit 2 }

# 1) Verify profile bundle-name matches com.starpivot.hdctool.xs
$env:PYTHONIOENCODING = "utf-8"
$info = (& $Python $P7BInfo $Profile) -split '\|'
$bn = $info[0].Trim()
$ty = $info[1].Trim()
Write-Host "profile bundle-name = $bn ; type = $ty"
if ($bn -ne "com.starpivot.hdctool.xs") {
    Write-Host "PROFILE_BUNDLE_MISMATCH: need a profile for com.starpivot.hdctool.xs, got $bn"
    exit 3
}

# buildMode must match the profile type
if ($ty -ne "release") {
    Write-Host "WARN: profile type is '$ty'. This unsigned bundle was built with buildMode=release."
    Write-Host "      For a debug profile rebuild both modules with -p buildMode=debug and"
    Write-Host "      strip the worker with --keep-build-mode before embedding."
}

# 2) Obtain keystore / key passwords from parameters/env vars (or optional DevEco material decrypt)
if (-not $KeystorePwd) {
    $mat = $env:SP_MATERIAL_DIR
    $es  = $env:SP_ENC_STORE
    $ek  = $env:SP_ENC_KEY
    if ($mat -and $es -and $ek) {
        if (-not $Node) {
            if ($DevEcoHome) {
                $n = Join-Path $DevEcoHome "tools\node\node.exe"
                if (Test-Path $n) { $Node = $n }
            }
            if (-not $Node) {
                $cmd = Get-Command node -ErrorAction SilentlyContinue
                if ($cmd) { $Node = $cmd.Source }
            }
        }
        if (-not $Node -or -not (Test-Path $Node)) {
            Write-Host "NO_NODE: set SP_NODE or DEVECO_HOME to decrypt SP_ENC_STORE/SP_ENC_KEY."
            exit 4
        }
        $plain = & $Node $Decrypt $mat $es $ek
        if (-not $plain -or $plain[0] -match '^ERR') {
            Write-Host "PASSWORD_DECRYPT_FAILED: $plain"
            exit 4
        }
        $KeystorePwd = $plain[0].Trim()
        if (-not $KeyPwd) {
            $KeyPwd = if ($plain.Count -gt 1 -and $plain[1]) { $plain[1].Trim() } else { $KeystorePwd }
        }
    }
}
if (-not $KeystorePwd) {
    Write-Host "MISSING_PWD: set SP_KEYSTORE_PWD (and optionally SP_KEY_PWD) or pass -KeystorePwd."
    exit 4
}
if (-not $KeyPwd) { $KeyPwd = $KeystorePwd }

$env:SP_KEYSTORE_PWD = $KeystorePwd
$env:SP_KEY_PWD      = $KeyPwd

# 3) Extract worker -> re-sign worker -> refresh manifest -> re-sign main
& $Python $Resign --hap $Main --cer $Cer --p7b $Profile --keystore $Keystore `
    --alias $Alias --out $Out --java $Java --sign-tool $SignJar
if ($LASTEXITCODE -ne 0) { Write-Host "RESIGN_FAILED"; exit 5 }

# 4) Verify
& $Java -jar $SignJar verify-app -inFile $Out -outCertChain "$env:TEMP\sp-c.cer" -outProfile "$env:TEMP\sp-p.p7b"
if ($LASTEXITCODE -ne 0) { Write-Host "VERIFY_FAILED"; exit 6 }

Write-Host ""
Write-Host "DONE: $Out"
Write-Host ("  {0:N0} B  sha256 {1}" -f (Get-Item $Out).Length, (Get-FileHash $Out -Algorithm SHA256).Hash)
Write-Host "  install: uninstall old build -> hdc install -r $Out -> open app -> Interface page (open gateway) -> Background page -> Activate"
