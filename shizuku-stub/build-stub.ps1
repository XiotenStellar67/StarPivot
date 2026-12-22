<#
.SYNOPSIS
  无 Gradle 构建 Shizuku 存根 APK（aapt2 + aidl + javac(生成物) + kotlinc + d8/R8 + apksigner）。

.DESCRIPTION
  所有外部工具链都由参数或环境变量提供，并有存在性校验；不再依赖写死的 D:\Android\Sdk 或 D:\work\tools。
  手写源码只允许 Kotlin：脚本会检查 <Root>\java 下是否残留 Java 源并直接失败。

.PARAMETER Sdk
  Android SDK 根目录（默认取 ANDROID_SDK_ROOT，其次 ANDROID_HOME）。

.PARAMETER Jbr
  JDK 根目录（默认取 JAVA_HOME）。

.PARAMETER Kotlinc
  kotlinc 可执行文件（默认取 KOTLINC，其次 KOTLIN_HOME\bin\kotlinc.bat，最后 PATH）。

.PARAMETER KotlinStdlib
  kotlin-stdlib.jar；不给则按 Kotlinc 所在 kotlin 目录推导。

.EXAMPLE
  pwsh -File .\build-stub.ps1 -Sdk D:\Android\Sdk -Jbr D:\DevEco\studio\jbr -Kotlinc D:\work\tools\kotlin25\kotlinc\bin\kotlinc.bat
#>
[CmdletBinding()]
param(
    [string]$Sdk = $env:ANDROID_SDK_ROOT,
    [string]$Jbr = $env:JAVA_HOME,
    [string]$Kotlinc = $env:KOTLINC,
    [string]$KotlinStdlib = '',
    [string]$BuildToolsVersion = '34.0.0',
    [string]$Platform = 'android-34',
    [string]$Root = '',
    [string]$OutDir = '',
    [switch]$Shrink
)

$ErrorActionPreference = 'Stop'

# 必须先加载程序集，后面才能使用 [System.IO.Compression.ZipFile]（PowerShell 5.1 不会自动加载）。
Add-Type -AssemblyName System.IO.Compression.FileSystem

function Assert-File([string]$Path, [string]$What) {
    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw ("{0} 未指定。请通过参数或环境变量提供。" -f $What)
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw ("{0} 不存在：{1}" -f $What, $Path)
    }
    return (Resolve-Path -LiteralPath $Path).Path
}

function Assert-Dir([string]$Path, [string]$What) {
    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw ("{0} 未指定。请通过参数或环境变量提供。" -f $What)
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        throw ("{0} 不存在：{1}" -f $What, $Path)
    }
    return (Resolve-Path -LiteralPath $Path).Path
}

function New-JarFromDir([string]$SrcDir, [string]$DstJar) {
    if (Test-Path -LiteralPath $DstJar) {
        Remove-Item -LiteralPath $DstJar -Force
    }
    [System.IO.Compression.ZipFile]::CreateFromDirectory($SrcDir, $DstJar)
}

if ([string]::IsNullOrWhiteSpace($Sdk)) {
    $Sdk = $env:ANDROID_HOME
}
if ([string]::IsNullOrWhiteSpace($Root)) {
    $Root = $PSScriptRoot
}
if ([string]::IsNullOrWhiteSpace($Root)) {
    $Root = (Get-Location).Path
}
if ([string]::IsNullOrWhiteSpace($Kotlinc)) {
    if (-not [string]::IsNullOrWhiteSpace($env:KOTLIN_HOME)) {
        $Kotlinc = Join-Path $env:KOTLIN_HOME 'bin\kotlinc.bat'
    } else {
        $cmd = Get-Command kotlinc.bat -ErrorAction SilentlyContinue
        if ($null -ne $cmd) {
            $Kotlinc = $cmd.Source
        }
    }
}

$Root = Assert-Dir $Root 'Root（stub 目录）'
$Sdk = Assert-Dir $Sdk 'Android SDK（-Sdk 或 ANDROID_SDK_ROOT/ANDROID_HOME）'
$Jbr = Assert-Dir $Jbr 'JDK/JBR（-Jbr 或 JAVA_HOME）'
$Kotlinc = Assert-File $Kotlinc 'kotlinc（-Kotlinc / KOTLINC / KOTLIN_HOME）'
if ([string]::IsNullOrWhiteSpace($KotlinStdlib)) {
    $kotlinHome = Split-Path -Parent (Split-Path -Parent $Kotlinc)
    $KotlinStdlib = Join-Path $kotlinHome 'lib\kotlin-stdlib.jar'
}
$KotlinStdlib = Assert-File $KotlinStdlib 'kotlin-stdlib.jar（-KotlinStdlib 或随 kotlinc 推导）'

if ([string]::IsNullOrWhiteSpace($OutDir)) {
    $OutDir = Join-Path $Root 'build'
} elseif (-not [System.IO.Path]::IsPathRooted($OutDir)) {
    $OutDir = Join-Path $Root $OutDir
}

$bt = Assert-Dir (Join-Path $Sdk ("build-tools\" + $BuildToolsVersion)) ("build-tools " + $BuildToolsVersion)
$platformDir = Assert-Dir (Join-Path $Sdk ("platforms\" + $Platform)) ("platforms " + $Platform)
$jar = Assert-File (Join-Path $platformDir 'android.jar') 'android.jar'
$framework = Assert-File (Join-Path $platformDir 'framework.aidl') 'framework.aidl'

$aapt2 = Assert-File (Join-Path $bt 'aapt2.exe') 'aapt2.exe'
$aidl = Assert-File (Join-Path $bt 'aidl.exe') 'aidl.exe'
$d8 = Assert-File (Join-Path $bt 'd8.bat') 'd8.bat'
$zipalign = Assert-File (Join-Path $bt 'zipalign.exe') 'zipalign.exe'
$apksigner = Assert-File (Join-Path $bt 'apksigner.bat') 'apksigner.bat'
$javac = Assert-File (Join-Path $Jbr 'bin\javac.exe') 'javac.exe'
$keytool = Assert-File (Join-Path $Jbr 'bin\keytool.exe') 'keytool.exe'
$java = Assert-File (Join-Path $Jbr 'bin\java.exe') 'java.exe'

$manifest = Assert-File (Join-Path $Root 'AndroidManifest.xml') 'AndroidManifest.xml'
$resDir = Assert-Dir (Join-Path $Root 'res') 'res 目录'
$aidlRoot = Assert-Dir (Join-Path $Root 'aidl') 'aidl 目录'
$kotlinDir = Assert-Dir (Join-Path $Root 'kotlin') 'kotlin 目录'
$proguard = Assert-File (Join-Path $Root 'proguard-rules.pro') 'proguard-rules.pro'

# 硬约束：手写源码只能 Kotlin。build/gen 下的 Java 是生成物，不在此检查范围。
$legacyJavaDir = Join-Path $Root 'java'
if (Test-Path -LiteralPath $legacyJavaDir) {
    $legacyJava = @(Get-ChildItem -LiteralPath $legacyJavaDir -Recurse -Filter *.java)
    if ($legacyJava.Count -gt 0) {
        throw ("检测到手写 Java 源，违反 安卓侧只能 Kotlin 约束：" + (($legacyJava | ForEach-Object { $_.FullName }) -join ', '))
    }
}

$ktSrcs = @(Get-ChildItem -LiteralPath $kotlinDir -Recurse -Filter *.kt | Sort-Object FullName | ForEach-Object { $_.FullName })
if ($ktSrcs.Count -eq 0) {
    throw ("kotlin 目录下没有 .kt 源：" + $kotlinDir)
}

$oldJavaHome = $env:JAVA_HOME
$env:JAVA_HOME = $Jbr
try {
    if (Test-Path -LiteralPath $OutDir) {
        Remove-Item -LiteralPath $OutDir -Recurse -Force
    }
    if (Test-Path -LiteralPath $OutDir) {
        throw ("无法清理输出目录（可能被占用）：" + $OutDir)
    }
    $genDir = Join-Path $OutDir 'gen'
    $aidlOut = Join-Path $OutDir 'gen-aidl'
    $classesGen = Join-Path $OutDir 'classes-gen'
    $classesKt = Join-Path $OutDir 'classes-kt'
    $dexDir = Join-Path $OutDir 'dex'
    New-Item -ItemType Directory -Force -Path $genDir, $aidlOut, $classesGen, $classesKt, $dexDir | Out-Null

    Write-Output '=== aapt2 compile ==='
    & $aapt2 compile --dir $resDir -o (Join-Path $OutDir 'res.zip')
    if ($LASTEXITCODE -ne 0) { throw 'aapt2 compile failed' }

    Write-Output '=== aapt2 link ==='
    $baseApk = Join-Path $OutDir 'base.apk'
    & $aapt2 link -o $baseApk -I $jar --manifest $manifest -R (Join-Path $OutDir 'res.zip') --java $genDir --min-sdk-version 26 --target-sdk-version 34 --auto-add-overlay
    if ($LASTEXITCODE -ne 0) { throw 'aapt2 link failed' }

    Write-Output '=== aidl ==='
    $aidlFiles = @(Get-ChildItem -LiteralPath $aidlRoot -Recurse -Filter *.aidl | Sort-Object FullName)
    if ($aidlFiles.Count -eq 0) { throw ("aidl 目录下没有 .aidl：" + $aidlRoot) }
    foreach ($a in $aidlFiles) {
        & $aidl "-p$framework" "-I$aidlRoot" "-o$aidlOut" $a.FullName
        if ($LASTEXITCODE -ne 0) { throw ('aidl failed: ' + $a.FullName) }
    }

    Write-Output '=== javac（仅 aapt2/aidl 生成的 Java） ==='
    $genSrcs = @()
    $genSrcs += @(Get-ChildItem -LiteralPath $genDir -Recurse -Filter *.java | Sort-Object FullName | ForEach-Object { $_.FullName })
    $genSrcs += @(Get-ChildItem -LiteralPath $aidlOut -Recurse -Filter *.java | Sort-Object FullName | ForEach-Object { $_.FullName })
    if ($genSrcs.Count -eq 0) { throw '没有生成任何 Java 源（R.java / AIDL），检查 aapt2 link 与 aidl' }
    & $javac -source 8 -target 8 -encoding UTF-8 -classpath $jar -d $classesGen $genSrcs
    if ($LASTEXITCODE -ne 0) { throw 'javac failed' }

    Write-Output '=== kotlinc（全部手写源码） ==='
    $ktArgFile = Join-Path $OutDir 'kotlinc-args.txt'
    $ktLines = @('-classpath', ($jar + ';' + $classesGen), '-jvm-target', '1.8', '-d', $classesKt)
    $ktLines += $ktSrcs
    $utf8NoBom = New-Object -TypeName System.Text.UTF8Encoding -ArgumentList $false
    [System.IO.File]::WriteAllLines($ktArgFile, [string[]]$ktLines, $utf8NoBom)
    & $Kotlinc "@$ktArgFile"
    if ($LASTEXITCODE -ne 0) { throw 'kotlinc failed' }

    Write-Output '=== jar ==='
    $genJar = Join-Path $OutDir 'classes-gen.jar'
    $ktJar = Join-Path $OutDir 'classes-kt.jar'
    New-JarFromDir $classesGen $genJar
    New-JarFromDir $classesKt $ktJar

    if ($Shrink) {
        Write-Output '=== R8 shrink ==='
        $r8Jar = Assert-File (Join-Path $Sdk 'cmdline-tools\latest\lib\r8.jar') 'r8.jar（-Shrink 需要 cmdline-tools/latest）'
        & $java -cp $r8Jar com.android.tools.r8.R8 --release --lib $jar --min-api 26 --output $dexDir --pg-conf $proguard $genJar $ktJar $KotlinStdlib
        if ($LASTEXITCODE -ne 0) { throw 'r8 failed' }
    } else {
        Write-Output '=== d8 ==='
        & $d8 --lib $jar --min-api 26 --output $dexDir $genJar $ktJar $KotlinStdlib
        if ($LASTEXITCODE -ne 0) { throw 'd8 failed' }
    }
    $dexFile = Assert-File (Join-Path $dexDir 'classes.dex') 'classes.dex'

    Write-Output '=== add dex ==='
    $zip = [System.IO.Compression.ZipFile]::Open($baseApk, 'Update')
    try {
        [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $dexFile, 'classes.dex') | Out-Null
    } finally {
        $zip.Dispose()
    }

    Write-Output '=== zipalign ==='
    $alignedApk = Join-Path $OutDir 'aligned.apk'
    & $zipalign -f 4 $baseApk $alignedApk
    if ($LASTEXITCODE -ne 0) { throw 'zipalign failed' }

    Write-Output '=== keystore + sign ==='
    # keystore 放在 build 目录外，避免每次构建换签名；覆盖安装必须保持同一签名。
    $ks = Join-Path $Root 'stub-debug.keystore'
    if (-not (Test-Path -LiteralPath $ks)) {
        # PowerShell 5.1 会把原生命令写到 stderr 的正常提示当成 NativeCommandError；
        # 这里局部放宽 ErrorActionPreference，只按退出码判断。
        $oldEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        & $keytool -genkeypair -keystore $ks -storepass android -keypass android -alias androiddebugkey -keyalg RSA -keysize 2048 -validity 10000 -dname "CN=Android Debug,O=Android,C=US" 2>&1 | Out-Null
        $keytoolExit = $LASTEXITCODE
        $ErrorActionPreference = $oldEap
        if ($keytoolExit -ne 0) { throw 'keytool genkeypair failed' }
    }
    $signedApk = Join-Path $OutDir 'stub-signed.apk'
    $oldEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    & $apksigner sign --ks $ks --ks-pass pass:android --key-pass pass:android --out $signedApk $alignedApk 2>&1 | Out-Null
    $signExit = $LASTEXITCODE
    $ErrorActionPreference = $oldEap
    if ($signExit -ne 0) { throw 'apksigner sign failed' }

    $oldEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $verifyOut = & $apksigner verify --print-certs $signedApk 2>&1
    $verifyExit = $LASTEXITCODE
    $ErrorActionPreference = $oldEap
    $verifyOut | Write-Output
    if ($verifyExit -ne 0) { throw 'apksigner verify failed' }

    Write-Output '=== 产物断言 ==='
    $pkg = (& $aapt2 dump packagename $signedApk 2>$null | Out-String).Trim()
    if ($pkg -ne 'moe.shizuku.privileged.api') {
        throw ("包名不符合预期：'{0}'" -f $pkg)
    }
    Write-Output ("package OK: " + $pkg)

    Get-Item -LiteralPath $signedApk | Select-Object Name, Length, LastWriteTime | Format-Table -AutoSize | Out-String | Write-Output
} finally {
    if ([string]::IsNullOrEmpty($oldJavaHome)) {
        Remove-Item Env:\JAVA_HOME -ErrorAction SilentlyContinue
    } else {
        $env:JAVA_HOME = $oldJavaHome
    }
}