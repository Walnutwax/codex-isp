<#
.SYNOPSIS
    Codex ISP (Windows) 一次性初始化与安装脚本。
.DESCRIPTION
    1. 下载并校验官方 MetaCubeX/mihomo v1.19.34（仅保留校验通过的二进制）；
    2. 初始化 %LOCALAPPDATA%\CodexISP 私有目录与配置模板（可自动导入指定 config.json）；
    3. 检查 OpenAI.Codex MSIX 安装状态、Windows 开发人员模式与回环豁免状态；
    4. 在桌面创建「Codex ISP」无黑框快捷方式。
#>
[CmdletBinding()]
param(
    [string]$ImportConfigPath = '',
    [string]$ExpectedExitIp = '',
    [string]$LocalMihomoZip = '',
    [switch]$SkipShortcut,
    [switch]$ForceRedownloadCore
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$ScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $ScriptRoot 'lib\ConfigEngine.ps1')
. (Join-Path $ScriptRoot 'lib\MsixLauncher.ps1')

$MihomoVersion = 'v1.19.34'
$CoreAssets = @{
    'AMD64' = @{
        Asset  = 'mihomo-windows-amd64-compatible-v1.19.34.zip'
        Sha256 = 'cd6738d4648cc1a5f48049a1343b697ab510889d648f045c5c780fc1ab443a79'
        Url    = 'https://github.com/MetaCubeX/mihomo/releases/download/v1.19.34/mihomo-windows-amd64-compatible-v1.19.34.zip'
    }
    'ARM64' = @{
        Asset  = 'mihomo-windows-arm64-v1.19.34.zip'
        Sha256 = '076cb04a21377675bcf009b8d1dd83006ce2464aa537e37bce1faf6d3504f554'
        Url    = 'https://github.com/MetaCubeX/mihomo/releases/download/v1.19.34/mihomo-windows-arm64-v1.19.34.zip'
    }
}

function Get-HostArchKey {
    $arch = $env:PROCESSOR_ARCHITECTURE
    if ($env:PROCESSOR_ARCHITEW6432) { $arch = $env:PROCESSOR_ARCHITEW6432 }
    switch -Regex ($arch) {
        'ARM64' { return 'ARM64' }
        'AMD64|x64' { return 'AMD64' }
        default { throw "暂不支持的 Windows 架构：$arch（仅支持 AMD64 / ARM64）。" }
    }
}

$DataDir      = Join-Path $env:LOCALAPPDATA 'CodexISP'
$BinDir       = Join-Path $DataDir 'bin'
$RuntimeDir   = Join-Path $DataDir 'runtime'
$MihomoExe    = Join-Path $BinDir 'mihomo.exe'
$ReceiptFile  = Join-Path $DataDir 'core-receipt.json'
$ConfigFile   = Join-Path $DataDir 'config.json'
$ProfileFile  = Join-Path $DataDir 'profile.json'

Write-Host '=== Codex ISP (Windows) 初始化向导 ===' -ForegroundColor Cyan
foreach ($dir in @($DataDir, $BinDir, $RuntimeDir)) {
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
}

# 1. Install and SHA-256 verify pinned Mihomo binary
$archKey = Get-HostArchKey
$assetInfo = $CoreAssets[$archKey]
$needCore = $ForceRedownloadCore -or (-not (Test-Path -LiteralPath $MihomoExe))

if (-not $needCore -and (Test-Path -LiteralPath $ReceiptFile)) {
    try {
        $rc = (Read-Utf8Text -Path $ReceiptFile) | ConvertFrom-Json
        if ($rc.version -ne $MihomoVersion -or $rc.asset -ne $assetInfo.Asset) {
            $needCore = $true
        }
    } catch {
        $needCore = $true
    }
}

if ($needCore) {
    $tempWork = Join-Path $DataDir ('.core-install-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tempWork -Force | Out-Null
    try {
        $zipPath = Join-Path $tempWork $assetInfo.Asset
        if (-not [string]::IsNullOrWhiteSpace($LocalMihomoZip)) {
            if (-not (Test-Path -LiteralPath $LocalMihomoZip)) {
                throw "指定的本地内核包不存在：$LocalMihomoZip"
            }
            Write-Host "[1/4] 正在读取本地内核包：$LocalMihomoZip" -ForegroundColor Yellow
            Copy-Item -LiteralPath $LocalMihomoZip -Destination $zipPath -Force
        } else {
            Write-Host "[1/4] 正在从官方 GitHub Release 下载 $($assetInfo.Asset) ..." -ForegroundColor Yellow
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            $curlExe = Join-Path $env:SystemRoot 'System32\curl.exe'
            if (Test-Path -LiteralPath $curlExe) {
                & $curlExe --fail --location --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 180 --retry 2 --output $zipPath $assetInfo.Url
                if ($LASTEXITCODE -ne 0) {
                    throw "curl 下载失败（退出码 $LASTEXITCODE）。如当前网络无法直连 GitHub，请手动下载 $($assetInfo.Url) 后使用 -LocalMihomoZip 参数安装。"
                }
            } else {
                Invoke-WebRequest -Uri $assetInfo.Url -OutFile $zipPath -UseBasicParsing
            }
        }

        Write-Host '[1/4] 正在校验 SHA-256 ...' -ForegroundColor Yellow
        $actualHash = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actualHash -ne $assetInfo.Sha256) {
            throw "SHA-256 校验失败！期望：$($assetInfo.Sha256)，实际：$actualHash。已中止安装。"
        }

        $extractDir = Join-Path $tempWork 'extract'
        Expand-Archive -LiteralPath $zipPath -DestinationPath $extractDir -Force
        $foundExe = Get-ChildItem -LiteralPath $extractDir -Filter '*.exe' -Recurse | Select-Object -First 1
        if ($null -eq $foundExe) {
            throw '压缩包内未找到 mihomo 可执行文件。'
        }

        # Verify binary runs before moving into place
        $verOut = & $foundExe.FullName -v 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) {
            throw "mihomo 二进制自检失败：$verOut"
        }

        Copy-Item -LiteralPath $foundExe.FullName -Destination $MihomoExe -Force
        $receiptObj = [ordered]@{
            version = $MihomoVersion
            asset   = $assetInfo.Asset
            sha256  = $assetInfo.Sha256
            source  = "https://github.com/MetaCubeX/mihomo/releases/tag/$MihomoVersion"
            license = 'GPL-3.0'
        }
        Write-Utf8NoBom -Path $ReceiptFile -Content (($receiptObj | ConvertTo-Json -Depth 4) + "`n")
        Write-Host "[1/4] Mihomo $MihomoVersion 安装并校验通过。" -ForegroundColor Green
    } finally {
        if (Test-Path -LiteralPath $tempWork) {
            Remove-Item -LiteralPath $tempWork -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
} else {
    Write-Host "[1/4] 已检测到校验通过的 Mihomo $MihomoVersion（跳过下载）。" -ForegroundColor Green
}

# 2. Initialize profile.json & config.json
Write-Host '[2/4] 正在检查私有配置目录 ...' -ForegroundColor Yellow
if (-not (Test-Path -LiteralPath $ProfileFile)) {
    Copy-Item -LiteralPath (Join-Path $ScriptRoot 'config\profile.example.json') -Destination $ProfileFile -Force
    Write-Host "  已创建默认 profile.json：$ProfileFile" -ForegroundColor Gray
}

if (-not [string]::IsNullOrWhiteSpace($ExpectedExitIp)) {
    if (-not (Test-ValidIpAddress -Candidate $ExpectedExitIp)) {
        throw "ExpectedExitIp 格式无效：$ExpectedExitIp"
    }
    $prof = Load-LauncherProfile -ProfilePath $ProfileFile
    $prof.expected_exit_ip = $ExpectedExitIp.Trim()
    Write-Utf8NoBom -Path $ProfileFile -Content (($prof | ConvertTo-Json -Depth 6) + "`n")
    Write-Host "  已写入预期静态 ISP 出口 IP：$($prof.expected_exit_ip)" -ForegroundColor Green
}

if (-not [string]::IsNullOrWhiteSpace($ImportConfigPath)) {
    if (-not (Test-Path -LiteralPath $ImportConfigPath)) {
        throw "指定的 ImportConfigPath 不存在：$ImportConfigPath"
    }
    Copy-Item -LiteralPath $ImportConfigPath -Destination $ConfigFile -Force
    Write-Host "  已导入 config.json -> $ConfigFile" -ForegroundColor Green
} elseif (-not (Test-Path -LiteralPath $ConfigFile)) {
    Copy-Item -LiteralPath (Join-Path $ScriptRoot 'config\config.example.json') -Destination $ConfigFile -Force
    Write-Host "  已生成空白模板 config.json：$ConfigFile" -ForegroundColor Yellow
    Write-Host '  >>> 请将 Mac 的 config.json 覆盖到该路径，或编辑填入你的 VPS + ISP 凭据。' -ForegroundColor Yellow
} else {
    Write-Host "  保留已有 config.json：$ConfigFile" -ForegroundColor Green
}

# 3. Inspect Codex Desktop MSIX, Developer Mode, and Loopback Exemption
Write-Host '[3/4] 正在检测 Codex Desktop 与 Windows 隔离环境 ...' -ForegroundColor Yellow
$codexInfo = Get-CodexDesktopInfo
if ($null -eq $codexInfo) {
    Write-Host '  [提示] 尚未检测到 Microsoft Store 版 OpenAI Codex（OpenAI.Codex）。' -ForegroundColor Yellow
    Write-Host '         可用命令安装：winget install --id 9PLM9XGG6VKS -s msstore' -ForegroundColor Gray
} else {
    Write-Host "  已检测到 Codex Desktop：$($codexInfo.PackageFamilyName)" -ForegroundColor Green
    Write-Host "  主程序路径：$($codexInfo.ExecutablePath)" -ForegroundColor Gray
    if ($codexInfo.AliasPath) {
        Write-Host "  AppExecutionAlias：$($codexInfo.AliasPath)" -ForegroundColor Gray
    }
    $loopbackOk = Test-LoopbackExemptStatus -PackageFamilyName $codexInfo.PackageFamilyName
    if ($loopbackOk) {
        Write-Host '  回环访问白名单（LoopbackExempt）：已放行' -ForegroundColor Green
    } else {
        Write-Host '  [提示] 若启动后 Codex 无法访问 127.0.0.1:17897，请用管理员 PowerShell 运行一次：' -ForegroundColor Yellow
        Write-Host "         CheckNetIsolation LoopbackExempt -a -n=`"$($codexInfo.PackageFamilyName)`"" -ForegroundColor White
    }
}

$devMode = Test-WindowsDeveloperMode
if ($devMode) {
    Write-Host '  Windows 开发人员模式：已开启（支持完整 MSIX 包内进程级代理注入）' -ForegroundColor Green
} else {
    Write-Host '  [重要提示] Windows「开发人员模式」当前未开启！' -ForegroundColor Yellow
    Write-Host '             为了在不改系统全局代理的前提下让 Codex Desktop 的 Electron 外壳和后台双层吃代理，' -ForegroundColor Yellow
    Write-Host '             请打开：设置 -> 系统 -> 开发者选项 -> 开启「开发人员模式」（无需重启电脑）。' -ForegroundColor White
}

# 4. Create Desktop shortcut
if (-not $SkipShortcut) {
    Write-Host '[4/4] 正在创建桌面快捷方式 ...' -ForegroundColor Yellow
    try {
        $desktopDir = [Environment]::GetFolderPath('Desktop')
        $lnkPath = Join-Path $desktopDir 'Codex ISP.lnk'
        $wsh = New-Object -ComObject WScript.Shell
        $sc = $wsh.CreateShortcut($lnkPath)
        $sc.TargetPath = Join-Path $env:SystemRoot 'System32\wscript.exe'
        $sc.Arguments = "`"$(Join-Path $ScriptRoot 'Start-Codex-ISP.vbs')`""
        $sc.WorkingDirectory = $ScriptRoot
        $sc.Description = 'Codex ISP 独立代理启动器（零全局代理修改）'
        $sc.IconLocation = (Join-Path $env:SystemRoot 'System32\shell32.dll') + ',13'
        $sc.Save()
        Write-Host "  已创建桌面快捷方式：$lnkPath" -ForegroundColor Green
    } catch {
        Write-Host "  [跳过] 创建快捷方式失败：$($_.Exception.Message)" -ForegroundColor Yellow
    }
} else {
    Write-Host '[4/4] 已跳过创建桌面快捷方式。' -ForegroundColor Gray
}

Write-Host ''
Write-Host '=== 初始化完成 ===' -ForegroundColor Cyan
Write-Host "数据目录：$DataDir" -ForegroundColor Gray
Write-Host '下一步：' -ForegroundColor White
Write-Host "  1. 确认 $ConfigFile 已填入你的 VPS + ISP 凭据（可直接复制 Mac 端的 config.json）；" -ForegroundColor White
Write-Host "  2. 建议在 $ProfileFile 中把 expected_exit_ip 设为你的静态 ISP IP，实现启动前出口强锁；" -ForegroundColor White
Write-Host '  3. 双击桌面「Codex ISP」图标（或运行 Start-Codex-ISP.vbs / Start-Codex-ISP.cmd）启动。' -ForegroundColor White
