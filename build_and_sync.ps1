# ============================================================
# 接单管家 · 构建 + 官网实时同步 一键脚本
# 用法：右键“使用 PowerShell 运行”，或在项目目录执行  ./build_and_sync.ps1
# 流程：目录自愈/pub get -> 构建 release(Dart混淆) -> 固定名 latest + 版本归档 + 交付副本
#       -> 更新下载按钮版本号 -> scp 上传官网 -> 公网校验大小
# 版本：2026-11 D 盘迁移后路径版（原 C:\临时文件 已拆分到 D:\接单管家 与 D:\Software\DevEnv）
# ============================================================
$ErrorActionPreference = 'Stop'

# 工程与工具链真实路径位于中文目录，Gradle/ninja 处理中文路径会失败
# （includeBuild 找不到目录、CMake chdir 报 No such file）。统一用 ASCII 盘符视图访问规避：
#   X:  ->  D:\接单管家\01_App源码      （App 源码根 = X:\jiedan_app）
#   Y:  ->  D:\Software\DevEnv            （flutter / jdk / pub-cache）
# 盘符按需临时创建（本机不再做持久化映射），脚本结束或异常中断时自动拆除
$script:CreatedX = $false
$script:CreatedY = $false
if (!(Test-Path 'X:\jiedan_app')) { subst X: 'D:\接单管家\01_App源码'; $script:CreatedX = $true }
if (!(Test-Path 'Y:\flutter'))    { subst Y: 'D:\Software\DevEnv';    $script:CreatedY = $true }
if (!(Test-Path 'X:\jiedan_app')) { throw 'X: 映射失败，请检查 D:\接单管家\01_App源码 是否存在' }
if (!(Test-Path 'Y:\flutter'))    { throw 'Y: 映射失败，请检查 D:\Software\DevEnv 是否存在' }

# 构建中途失败时同样要拆除临时映射，避免盘符残留在系统里
trap {
    Set-Location 'D:\'
    if ($script:CreatedX) { & subst X: /D 2>$null }
    if ($script:CreatedY) { & subst Y: /D 2>$null }
    Write-Host "构建中断：$($_.Exception.Message)" -ForegroundColor Red
    Write-Host "已拆除本次创建的临时映射，可直接重跑" -ForegroundColor Yellow
    exit 1
}

$env:PUB_CACHE    = 'Y:\pub-cache'
$env:ANDROID_HOME = 'C:\asdk'
$env:JAVA_HOME    = 'Y:\jdk\jdk-17.0.20.1+1'
$Flutter          = 'Y:\flutter\flutter\bin\flutter.bat'

# ---- 配置（路径有变动只改这里）----
$AppDir   = 'X:\jiedan_app'
$WebLocal = 'D:\接单管家\04_官网\website_release'    # product.html / version.json 所在
$DlDir    = 'D:\接单管家\05_发版产物\官网历史APK'     # 网站 downloads 取包目录（latest + 版本归档）
$OutDir   = 'D:\接单管家\05_发版产物\App历史APK'      # App 交付副本
$SshKey   = 'C:\Users\蓝筝\Desktop\季秋一.pem'
$Srv      = 'root@121.41.97.109'
$SrvWeb   = '/var/www/yurouyun'
$Latest   = 'jiedanguanja_latest.apk'

# 0) 目标目录缺失自动创建 + 工具链体检
foreach ($d in @($DlDir, $OutDir, $WebLocal)) {
  if (!(Test-Path $d)) {
    New-Item -ItemType Directory -Path $d -Force | Out-Null
    Write-Host "已自动创建目录：$d" -ForegroundColor Yellow
  }
}
foreach ($f in @($Flutter, $SshKey, (Join-Path $env:JAVA_HOME 'bin\java.exe'))) {
  if (!(Test-Path $f)) { throw "缺少必需文件：$f" }
}
if (!(Test-Path $env:ANDROID_HOME)) { throw "ANDROID_HOME 无效：$($env:ANDROID_HOME)" }
if (!(Test-Path $env:PUB_CACHE))    { throw "PUB_CACHE 无效：$($env:PUB_CACHE)" }

Set-Location $AppDir

# 0.5) 新目录 .dart_tool 为空白时先解析依赖，否则 build 直接失败
$pkgConfig = Join-Path $AppDir '.dart_tool\package_config.json'
if (!(Test-Path $pkgConfig)) {
  Write-Host '[0/6] 未发现 .dart_tool\package_config.json，先执行 flutter pub get ...' -ForegroundColor Cyan
  & $Flutter pub get
  if (!(Test-Path $pkgConfig)) { throw 'flutter pub get 执行后仍未生成 .dart_tool\package_config.json' }
} else {
  Write-Host '[0/6] 依赖已就绪（.dart_tool\package_config.json 存在）' -ForegroundColor Cyan
}

# 1) 读取版本号，形如 1.49.11+109
$psText = [System.IO.File]::ReadAllText((Join-Path $AppDir 'pubspec.yaml'))
if ($psText -match '(?m)^\s*version:\s*([0-9][0-9A-Za-z+.]+)') {
    $fullVer = $Matches[1].Trim()
} else { throw '未能从 pubspec.yaml 解析 version' }
$verShort   = ($fullVer -split '\+')[0]   # 1.49.11
$verCompact = $verShort                   # 展示号与归档名统一用完整三段，避免 1.49.10/1.49.11 撞名
Write-Host "[1/6] 当前版本 $fullVer （展示号 v$verCompact）" -ForegroundColor Cyan

# 2) 构建 release（Dart 层混淆）
Write-Host "[2/6] 开始构建 release ..." -ForegroundColor Cyan
& $Flutter build apk --release --obfuscate --split-debug-info=./debug-info
$built = Join-Path $AppDir 'build\app\outputs\flutter-apk\app-release.apk'
if (!(Test-Path $built)) { throw "构建失败：找不到 $built" }

# 3) 本地落地：官网固定名 latest + 版本归档 + App 交付副本
[System.IO.File]::Copy($built, (Join-Path $DlDir $Latest), $true)
$arch = "jiedanguanja_v$verCompact.apk"
[System.IO.File]::Copy($built, (Join-Path $DlDir $arch), $true)
[System.IO.File]::Copy($built, (Join-Path $OutDir "接单管家_v$fullVer.apk"), $true)
Write-Host "[3/6] 本地已更新 latest / v$verCompact 归档 / 交付副本" -ForegroundColor Cyan

# 4) 更新 product.html：href 固定 latest，按钮版本文字随当前版本（服务器目录结构仍为 /downloads/）
$prodPath = Join-Path $WebLocal 'product.html'
$html = [System.IO.File]::ReadAllText($prodPath)
$html = [regex]::Replace($html, 'downloads/jiedanguanja[^"]*\.apk', "downloads/$Latest")
$html = [regex]::Replace($html, '下载 APK · v[0-9.]+', "下载 APK · v$verCompact")
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText($prodPath, $html, $utf8NoBom)
Write-Host "[4/6] product.html 已指向 latest、版本号更新为 v$verCompact" -ForegroundColor Cyan

# 5) 上传官网（latest + 版本归档 + product.html + version.json）
Write-Host "[5/6] 上传到服务器官网 ..." -ForegroundColor Cyan
scp -i $SshKey -o StrictHostKeyChecking=no (Join-Path $DlDir $Latest) (Join-Path $DlDir $arch) "${Srv}:$SrvWeb/downloads/"
scp -i $SshKey -o StrictHostKeyChecking=no $prodPath "${Srv}:$SrvWeb/product.html"
$manifestPath = Join-Path $WebLocal 'version.json'
if (Test-Path $manifestPath) {
  scp -i $SshKey -o StrictHostKeyChecking=no $manifestPath "${Srv}:$SrvWeb/version.json"
}

# 6) 公网验证：上传后短暂重试，状态 200 且线上大小=本地大小才算通过
Write-Host "[6/6] 公网验证 ..." -ForegroundColor Cyan
$localLen = (Get-Item $built).Length
$head = $null
$remoteLen = $null
for ($try = 1; $try -le 6; $try++) {
  Start-Sleep -Seconds 2
  $head = curl.exe -sI "https://yurouyun.cn/downloads/$Latest"
  if ($head -match '200 OK') {
    $remoteLen = ($head | Where-Object { $_ -match 'Content-Length:\s*(\d+)' } | ForEach-Object { $Matches[1] } | Select-Object -First 1)
    if ("$remoteLen" -eq "$localLen") { break }
  }
  $remoteLen = $null
}
if ("$remoteLen" -ne "$localLen") { throw "公网验证失败：线上大小 $remoteLen 与本地 $localLen 不一致（已重试）" }
Write-Host ($head -join "`n")
Write-Host ""
Write-Host "全部完成：官网下载已更新为 v$verCompact（大小校验一致）" -ForegroundColor Green
Write-Host "固定下载地址：https://yurouyun.cn/downloads/$Latest" -ForegroundColor Green

# 7) 拆除本次创建的临时盘符映射（只拆脚本自己建的，不动用户手动建的）
Set-Location 'D:\'
foreach ($pair in @(@('X', $script:CreatedX), @('Y', $script:CreatedY))) {
  $dl = $pair[0]
  if ($pair[1]) {
    & subst "${dl}:" /D 2>$null
    if (Test-Path "${dl}:\") {
      Write-Host "提示：$dl 盘符仍被占用（可能有构建守护进程持有句柄），重启后自动消失" -ForegroundColor Yellow
    } else {
      Write-Host "已拆除临时映射 $($dl):" -ForegroundColor DarkGray
    }
  }
}
