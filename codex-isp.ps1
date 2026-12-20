<#
.SYNOPSIS
    Codex ISP (Windows) 独立代理与系统托盘启动器。
.DESCRIPTION
    不修改 Windows 全局代理、不启用 TUN 虚拟网卡。
    拉起私有 mihomo 监听 127.0.0.1:17897 -> 强校验静态 ISP 出口 IP -> 仅对 Codex Desktop、
    隔离登录浏览器和专属终端注入代理 -> 退出或代理异常时自动清理临时凭据并还原 ~/.codex/.env。
#>
[CmdletBinding()]
param(
    [switch]$ConsoleMode,
    [switch]$Stop,
    [switch]$CheckOnly,
    [switch]$NoLaunchCodex,
    [switch]$OpenBrowser
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$ScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $ScriptRoot 'lib\ConfigEngine.ps1')
. (Join-Path $ScriptRoot 'lib\EnvManager.ps1')
. (Join-Path $ScriptRoot 'lib\MsixLauncher.ps1')

$DataDir         = Join-Path $env:LOCALAPPDATA 'CodexISP'
$BinDir          = Join-Path $DataDir 'bin'
$RuntimeDir      = Join-Path $DataDir 'runtime'
$BrowserProfile  = Join-Path $DataDir 'browser-profile'
$MihomoExe       = Join-Path $BinDir 'mihomo.exe'
$ConfigFile      = Join-Path $DataDir 'config.json'
$ProfileFile     = Join-Path $DataDir 'profile.json'
$RuntimeConfig   = Join-Path $RuntimeDir 'mihomo.runtime.json'
$RuntimeState    = Join-Path $RuntimeDir 'runtime.json'
$StopSignalFile  = Join-Path $RuntimeDir 'stop.signal'
$ProxyLogFile    = Join-Path $DataDir 'proxy.log'
$ProxyErrLogFile = Join-Path $DataDir 'proxy.err.log'
$LauncherLogFile = Join-Path $DataDir 'launcher.log'
$MutexName       = 'Local\CodexISPLauncherMutex'

if (-not (Test-Path -LiteralPath $RuntimeDir)) {
    New-Item -ItemType Directory -Path $RuntimeDir -Force | Out-Null
}

function Write-LauncherLog {
    param(
        [string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO'
    )
    $ts = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $line = "[$ts] [$Level] $Message"
    try {
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::AppendAllText($LauncherLogFile, $line + "`r`n", $utf8)
    } catch {}
    if ($ConsoleMode -or $CheckOnly -or $Stop) {
        $color = switch ($Level) {
            'WARN'  { 'Yellow' }
            'ERROR' { 'Red' }
            default { 'Gray' }
        }
        Write-Host $line -ForegroundColor $color
    }
}

function Show-UserDialog {
    param(
        [string]$Title,
        [string]$Message,
        [ValidateSet('Info', 'Warning', 'Error', 'Question')][string]$Kind = 'Info'
    )
    Write-LauncherLog -Level $(if ($Kind -eq 'Error') { 'ERROR' } elseif ($Kind -eq 'Warning') { 'WARN' } else { 'INFO' }) -Message "$Title - $Message"
    if ($ConsoleMode -and $Kind -ne 'Question') {
        return 'OK'
    }
    Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
    $buttons = if ($Kind -eq 'Question') { [System.Windows.Forms.MessageBoxButtons]::YesNo } else { [System.Windows.Forms.MessageBoxButtons]::OK }
    $icon = switch ($Kind) {
        'Warning'  { [System.Windows.Forms.MessageBoxIcon]::Warning }
        'Error'    { [System.Windows.Forms.MessageBoxIcon]::Error }
        'Question' { [System.Windows.Forms.MessageBoxIcon]::Question }
        default    { [System.Windows.Forms.MessageBoxIcon]::Information }
    }
    return ([System.Windows.Forms.MessageBox]::Show($Message, $Title, $buttons, $icon)).ToString()
}

function Rotate-LogIfLarge {
    param([string]$LogPath, [int64]$MaxBytes = 5242880)
    if (Test-Path -LiteralPath $LogPath) {
        try {
            $fi = Get-Item -LiteralPath $LogPath
            if ($fi.Length -gt $MaxBytes) {
                $prev = $LogPath + '.previous'
                if (Test-Path -LiteralPath $prev) { Remove-Item -LiteralPath $prev -Force -ErrorAction SilentlyContinue }
                Move-Item -LiteralPath $LogPath -Destination $prev -Force
            }
        } catch {}
    }
}

function Test-TcpPortListening {
    param([string]$HostAddr, [int]$Port, [int]$TimeoutMs = 250)
    $client = $null
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $iar = $client.BeginConnect($HostAddr, $Port, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) {
            return $false
        }
        $client.EndConnect($iar)
        return $true
    } catch {
        return $false
    } finally {
        if ($null -ne $client) { $client.Dispose() }
    }
}

function Test-LauncherMutexActive {
    $existing = $null
    try {
        if ([System.Threading.Mutex]::TryOpenExisting($MutexName, [ref]$existing)) {
            return $true
        }
        return $false
    } catch {
        return $false
    } finally {
        if ($null -ne $existing) { $existing.Dispose() }
    }
}

function Stop-OwnedMihomoProcesses {
    $stopped = 0
    try {
        $procs = Get-CimInstance Win32_Process -Filter "Name='mihomo.exe'" -ErrorAction SilentlyContinue
        foreach ($p in $procs) {
            $exe = [string]$p.ExecutablePath
            if ($exe -and $exe.Equals($MihomoExe, [System.StringComparison]::OrdinalIgnoreCase)) {
                try {
                    Stop-Process -Id ([int]$p.ProcessId) -Force -ErrorAction SilentlyContinue
                    $stopped++
                } catch {}
            }
        }
    } catch {}
    return $stopped
}

function Invoke-StopExistingLauncher {
    Write-LauncherLog '正在请求停止运行中的 Codex ISP 实例 ...'
    Write-Utf8NoBom -Path $StopSignalFile -Content ((Get-Date).ToString('o') + "`n")

    $deadline = (Get-Date).AddSeconds(6)
    while ((Get-Date) -lt $deadline) {
        if (-not (Test-LauncherMutexActive) -and -not (Test-Path -LiteralPath $RuntimeState)) { break }
        Start-Sleep -Milliseconds 250
    }

    if (Test-Path -LiteralPath $RuntimeState) {
        try {
            $st = (Read-Utf8Text -Path $RuntimeState) | ConvertFrom-Json
            if ($st.launcher_pid -and ([int]$st.launcher_pid -ne $PID)) {
                $lp = Get-Process -Id ([int]$st.launcher_pid) -ErrorAction SilentlyContinue
                if ($null -ne $lp -and $lp.ProcessName -match 'powershell|pwsh') {
                    Stop-Process -Id $lp.Id -Force -ErrorAction SilentlyContinue
                }
            }
        } catch {}
    }

    $killed = Stop-OwnedMihomoProcesses
    $envResult = Clear-ManagedCodexEnv
    foreach ($f in @($RuntimeState, $RuntimeConfig, $StopSignalFile)) {
        if (Test-Path -LiteralPath $f) {
            Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
        }
    }
    if (-not $envResult.Cleaned) {
        Write-LauncherLog "清理 .codex\.env 失败（请手动检查）：$($envResult.Error)" -Level 'ERROR'
    } else {
        Write-LauncherLog "清理完成（终止私有 mihomo=$killed，.codex\.env 已还原=$($envResult.Changed)）。"
    }
}

function Probe-ExitIpViaProxy {
    param([Parameter(Mandatory = $true)][string]$ProxyUrl)
    $curlExe = Join-Path $env:SystemRoot 'System32\curl.exe'
    $probes = @(
        @{ Url = 'https://www.cloudflare.com/cdn-cgi/trace'; Mode = 'trace' },
        @{ Url = 'https://api.ipify.org';                    Mode = 'plain' },
        @{ Url = 'https://ifconfig.me/ip';                   Mode = 'plain' },
        @{ Url = 'https://api.myip.com';                     Mode = 'json'  }
    )

    foreach ($probe in $probes) {
        $text = $null
        if (Test-Path -LiteralPath $curlExe) {
            try {
                $psi = New-Object System.Diagnostics.ProcessStartInfo
                $psi.FileName = $curlExe
                $psi.Arguments = "--silent --fail --proxy `"$ProxyUrl`" --noproxy `"`" --connect-timeout 8 --max-time 20 `"$($probe.Url)`""
                $psi.UseShellExecute = $false
                $psi.CreateNoWindow = $true
                $psi.RedirectStandardOutput = $true
                $psi.RedirectStandardError = $true
                foreach ($k in @('HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'NO_PROXY', 'http_proxy', 'https_proxy', 'all_proxy', 'no_proxy')) {
                    if ($psi.EnvironmentVariables.ContainsKey($k)) { $psi.EnvironmentVariables.Remove($k) }
                }
                $proc = [System.Diagnostics.Process]::Start($psi)
                try {
                    $outTask = $proc.StandardOutput.ReadToEndAsync()
                    if ($proc.WaitForExit(22000) -and $proc.ExitCode -eq 0) {
                        $text = $outTask.GetAwaiter().GetResult()
                    } else {
                        try { if (-not $proc.HasExited) { $proc.Kill() } } catch {}
                    }
                } finally {
                    $proc.Dispose()
                }
            } catch {}
        } else {
            try {
                $wc = New-Object System.Net.WebClient
                try {
                    $wc.Proxy = New-Object System.Net.WebProxy($ProxyUrl)
                    $text = $wc.DownloadString($probe.Url)
                } finally {
                    $wc.Dispose()
                }
            } catch {}
        }

        if ([string]::IsNullOrWhiteSpace($text)) { continue }

        $candidate = ''
        switch ($probe.Mode) {
            'trace' {
                foreach ($line in ($text -split "`r?`n")) {
                    if ($line.StartsWith('ip=')) {
                        $candidate = $line.Substring(3).Trim()
                        break
                    }
                }
            }
            'json' {
                try { $candidate = ([string](($text | ConvertFrom-Json).ip)).Trim() } catch {}
            }
            default {
                $candidate = $text.Trim()
            }
        }
        if (Test-ValidIpAddress -Candidate $candidate) {
            return $candidate
        }
    }
    return $null
}

function Find-ChromiumBrowser {
    $candidates = @(
        (Join-Path ${env:ProgramFiles(x86)} 'Microsoft\Edge\Application\msedge.exe'),
        (Join-Path $env:ProgramFiles 'Microsoft\Edge\Application\msedge.exe'),
        (Join-Path $env:ProgramFiles 'Google\Chrome\Application\chrome.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Google\Chrome\Application\chrome.exe'),
        (Join-Path $env:LOCALAPPDATA 'Google\Chrome\Application\chrome.exe')
    )
    foreach ($p in $candidates) {
        if (-not [string]::IsNullOrWhiteSpace($p) -and (Test-Path -LiteralPath $p)) {
            return $p
        }
    }
    return $null
}

function Open-IsolatedLoginBrowser {
    param(
        [Parameter(Mandatory = $true)][string]$ProxyUrl,
        [string]$StartUrl = 'https://chatgpt.com'
    )
    $browserExe = Find-ChromiumBrowser
    if (-not $browserExe) {
        [void](Show-UserDialog -Title 'Codex ISP' -Message '未在本机找到 Microsoft Edge 或 Google Chrome，无法打开隔离登录浏览器。' -Kind 'Warning')
        return
    }
    if (-not (Test-Path -LiteralPath $BrowserProfile)) {
        New-Item -ItemType Directory -Path $BrowserProfile -Force | Out-Null
    }
    $args = "--user-data-dir=`"$BrowserProfile`" --proxy-server=`"$ProxyUrl`" --proxy-bypass-list=`"localhost;127.0.0.1;[::1]`" --disable-quic --no-first-run `"$StartUrl`""
    Start-Process -FilePath $browserExe -ArgumentList $args
    Write-LauncherLog "已启动隔离 ISP 登录浏览器：$browserExe"
}

function Open-CodexIspTerminal {
    param(
        [Parameter(Mandatory = $true)][string]$ProxyUrl,
        [Parameter(Mandatory = $true)][string]$ExitIp
    )
    $noProxy = 'localhost,127.0.0.1,::1'
    $initCmd = @"
`$env:HTTP_PROXY='$ProxyUrl'; `$env:HTTPS_PROXY='$ProxyUrl'; `$env:ALL_PROXY='$ProxyUrl'
`$env:http_proxy='$ProxyUrl'; `$env:https_proxy='$ProxyUrl'; `$env:all_proxy='$ProxyUrl'
`$env:NO_PROXY='$noProxy'; `$env:no_proxy='$noProxy'
function global:prompt { "[Codex-ISP $ExitIp] " + (Get-Location) + "> " }
Write-Host "Codex ISP 专属终端已就绪（出口 IP: $ExitIp，仅当前终端生效，不影响全局）。" -ForegroundColor Green
Write-Host "可用命令：codex  |  curl.exe https://www.cloudflare.com/cdn-cgi/trace" -ForegroundColor Gray
"@
    $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($initCmd))
    Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -ArgumentList "-NoExit -NoProfile -EncodedCommand $encoded"
    Write-LauncherLog '已打开 Codex ISP 专属终端。'
}

function New-StatusTrayIcon {
    param([System.Drawing.Color]$FillColor)
    if (-not ('CodexIspNativeIcon' -as [type])) {
        Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class CodexIspNativeIcon {
    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool DestroyIcon(IntPtr hIcon);
}
"@
    }
    $bmp = New-Object System.Drawing.Bitmap 32, 32
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    try {
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.Clear([System.Drawing.Color]::Transparent)
        $bgBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 24, 28, 36))
        $fgBrush = New-Object System.Drawing.SolidBrush($FillColor)
        $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(220, 255, 255, 255), 2.0)
        try {
            $g.FillEllipse($bgBrush, 1, 1, 30, 30)
            $g.FillEllipse($fgBrush, 6, 6, 20, 20)
            $g.DrawEllipse($pen, 2, 2, 28, 28)
        } finally {
            $bgBrush.Dispose()
            $fgBrush.Dispose()
            $pen.Dispose()
        }
        $hIcon = $bmp.GetHicon()
        $tmpIcon = $null
        try {
            $tmpIcon = [System.Drawing.Icon]::FromHandle($hIcon)
            return [System.Drawing.Icon]$tmpIcon.Clone()
        } finally {
            if ($null -ne $tmpIcon) { $tmpIcon.Dispose() }
            [void][CodexIspNativeIcon]::DestroyIcon($hIcon)
        }
    } finally {
        $g.Dispose()
        $bmp.Dispose()
    }
}

# Handle -Stop immediately
if ($Stop) {
    Invoke-StopExistingLauncher
    exit 0
}

# Handle -CheckOnly with an isolated temp config file so it never disturbs a running instance.
if ($CheckOnly) {
    $checkCfg = Join-Path $RuntimeDir ('mihomo.check.' + [guid]::NewGuid().ToString('N') + '.json')
    try {
        $profile = Load-LauncherProfile -ProfilePath $ProfileFile
        if (-not (Test-Path -LiteralPath $MihomoExe)) {
            throw "未找到专用代理内核 mihomo.exe：$MihomoExe`r`n请先运行 setup.ps1 完成一次性初始化。"
        }
        $buildInfo = Build-RuntimeMihomoConfig `
            -SourceConfigPath $ConfigFile `
            -Profile $profile `
            -DataDir $DataDir `
            -RuntimeConfigPath $checkCfg
        [void](Test-MihomoConfig -MihomoPath $MihomoExe -DataDir $DataDir -ConfigPath $checkCfg)
        Write-Host "配置校验通过！主出口节点：$($buildInfo.PrimaryProxy)，中转节点：$($buildInfo.RelayProxy)，规则数：$($buildInfo.RuleCount)，Geo数据兜底：$($buildInfo.GeoFallbackApplied)" -ForegroundColor Green
        exit 0
    } catch {
        [void](Show-UserDialog -Title 'Codex ISP 配置错误' -Message $_.Exception.Message -Kind 'Error')
        exit 1
    } finally {
        if (Test-Path -LiteralPath $checkCfg) {
            Remove-Item -LiteralPath $checkCfg -Force -ErrorAction SilentlyContinue
        }
    }
}

# Acquire single-instance Mutex FIRST, before touching any shared runtime file or process state.
$createdNew = $false
$mutex = New-Object System.Threading.Mutex($true, $MutexName, [ref]$createdNew)
if (-not $createdNew) {
    $mutex.Dispose()
    [void](Show-UserDialog -Title 'Codex ISP 已在运行' -Message 'Codex ISP 启动器已在右下角系统托盘运行。右键托盘图标即可打开 Codex Desktop、隔离登录浏览器或退出。' -Kind 'Info')
    exit 0
}

$script:mihomoProc = $null
$script:envApplied = $false
$script:trayIcon = $null
$script:iconGreen = $null
$script:iconAmber = $null
$script:iconRed = $null
$script:proxyDiedNotified = $false
$script:codexSeenOnce = $false
$script:codexInfo = $null
$script:observedIp = ''

function Clear-RuntimeFiles {
    foreach ($f in @($RuntimeState, $RuntimeConfig, $StopSignalFile)) {
        if (Test-Path -LiteralPath $f) {
            Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
        }
    }
}

function Try-ClearManagedEnvSafely {
    if (-not $script:envApplied) { return $true }
    $res = Clear-ManagedCodexEnv
    if ($res.Cleaned) {
        $script:envApplied = $false
        return $true
    }
    Write-LauncherLog "清理 .codex\.env 托管块失败（将在退出时重试）：$($res.Error)" -Level 'ERROR'
    return $false
}

function Assert-ProxyReadyForLaunch {
    param(
        [Parameter(Mandatory = $true)][string]$ProxyUrl,
        [string]$ExpectedIp
    )
    if ($null -eq $script:mihomoProc -or $script:mihomoProc.HasExited) {
        throw '私有 mihomo 代理已停止运行，拒绝启动新应用。请退出并重新打开 Codex ISP。'
    }
    $ip = Probe-ExitIpViaProxy -ProxyUrl $ProxyUrl
    if (-not $ip) {
        throw "无法通过私有代理（$ProxyUrl）核对出口连通性，拒绝启动。请检查 proxy.log。"
    }
    if (-not [string]::IsNullOrEmpty($ExpectedIp) -and ($ip -ne $ExpectedIp)) {
        throw "代理实际出口 IP（$ip）与锁定静态 ISP（$ExpectedIp）不一致，已熔断拒绝启动！"
    }
    $script:observedIp = $ip
    return $ip
}

function Confirm-AndClearExistingCodex {
    param([Parameter(Mandatory = $true)]$CodexInfo)
    $existingCodex = @(Get-RunningCodexDesktopProcesses -CodexInfo $CodexInfo)
    if ($existingCodex.Count -eq 0) { return $true }
    $ans = Show-UserDialog `
        -Title 'Codex Desktop 已在运行' `
        -Message "检测到 Codex Desktop 当前已在运行（若非由本启动器拉起，或已有旧实例占窗，新代理参数可能无法生效）。`r`n`r`n点击「是」先完全关闭现有 Codex Desktop 再通过 ISP 代理重新启动；点击「否」取消本次启动。" `
        -Kind 'Question'
    if ($ans -ne 'Yes') {
        return $false
    }
    if (-not (Stop-RunningCodexDesktop -CodexInfo $CodexInfo)) {
        throw '未能完全关闭原有 Codex Desktop 进程，请手动退出后再重试。'
    }
    return $true
}

function Invoke-FullCleanup {
    Write-LauncherLog '正在执行退出清理 ...'
    [void](Try-ClearManagedEnvSafely)
    if ($null -ne $script:mihomoProc) {
        try {
            if (-not $script:mihomoProc.HasExited) {
                $script:mihomoProc.Kill()
                [void]$script:mihomoProc.WaitForExit(3000)
            }
        } catch {}
        try { $script:mihomoProc.Dispose() } catch {}
        $script:mihomoProc = $null
    }
    Clear-RuntimeFiles
    if ($null -ne $script:trayIcon) {
        try { $script:trayIcon.Visible = $false; $script:trayIcon.Dispose() } catch {}
        $script:trayIcon = $null
    }
    foreach ($ic in @($script:iconGreen, $script:iconAmber, $script:iconRed)) {
        if ($null -ne $ic) { try { $ic.Dispose() } catch {} }
    }
}

try {
    # Publish early launcher PID record so -Stop can coordinate even during startup.
    if (Test-Path -LiteralPath $StopSignalFile) {
        Remove-Item -LiteralPath $StopSignalFile -Force -ErrorAction SilentlyContinue
    }
    Write-Utf8NoBom -Path $RuntimeState -Content (([ordered]@{
        started_at   = (Get-Date).ToString('o')
        launcher_pid = $PID
        status       = 'starting'
    } | ConvertTo-Json -Depth 4) + "`n")

    $profile = Load-LauncherProfile -ProfilePath $ProfileFile
    $proxyHost  = [string]$profile['proxy_host']
    $proxyPort  = [int]$profile['proxy_port']
    $proxyUrl   = "http://${proxyHost}:${proxyPort}"
    $expectedIp = [string]$profile['expected_exit_ip']

    if (-not (Test-Path -LiteralPath $MihomoExe)) {
        throw "未找到专用代理内核 mihomo.exe：$MihomoExe`r`n请先运行 setup.ps1 完成一次性初始化。"
    }

    $buildInfo = Build-RuntimeMihomoConfig `
        -SourceConfigPath $ConfigFile `
        -Profile $profile `
        -DataDir $DataDir `
        -RuntimeConfigPath $RuntimeConfig
    [void](Test-MihomoConfig -MihomoPath $MihomoExe -DataDir $DataDir -ConfigPath $RuntimeConfig)

    # Clean stale owned mihomo & stale managed .env left from an unclean crash
    $staleKilled = Stop-OwnedMihomoProcesses
    if ($staleKilled -gt 0) {
        Write-LauncherLog "已清理上次异常退出遗留的私有 mihomo 进程（$staleKilled 个）。" -Level 'WARN'
        Start-Sleep -Milliseconds 300
    }
    $preClean = Clear-ManagedCodexEnv
    if (-not $preClean.Cleaned) {
        throw "无法清理残留的 .codex\.env 托管块：$($preClean.Error)"
    }

    if (Test-TcpPortListening -HostAddr $proxyHost -Port $proxyPort) {
        throw "本机端口 $proxyPort 已被其他程序占用。为防止 Codex 误连到非预期代理，本次未启动。请在 profile.json 中更换 proxy_port 后重试。"
    }

    if (Test-Path -LiteralPath $StopSignalFile) {
        Write-LauncherLog '启动阶段收到停止信号，已中止。'
        exit 0
    }

    $script:codexInfo = $null
    if (-not $NoLaunchCodex) {
        $script:codexInfo = Get-CodexDesktopInfo -OverrideExePath ([string]$profile['codex_exe_path'])
        if ($null -eq $script:codexInfo) {
            Write-LauncherLog '未检测到 OpenAI Codex 桌面版，将以仅托盘模式运行（仍可打开隔离登录浏览器与专属终端）。' -Level 'WARN'
        } else {
            if (-not (Confirm-AndClearExistingCodex -CodexInfo $script:codexInfo)) {
                exit 0
            }
        }
    }

    if (Test-Path -LiteralPath $StopSignalFile) {
        Write-LauncherLog '拉起代理前收到停止信号，已中止。'
        exit 0
    }

    Rotate-LogIfLarge -LogPath $ProxyLogFile
    Rotate-LogIfLarge -LogPath $ProxyErrLogFile
    Rotate-LogIfLarge -LogPath $LauncherLogFile

    Write-LauncherLog "正在启动私有 mihomo（主出口=$($buildInfo.PrimaryProxy)，中转=$($buildInfo.RelayProxy)，端口=$proxyPort）..."
    if ($buildInfo.GeoFallbackApplied) {
        Write-LauncherLog '未在数据目录找到 geoip.dat / geosite.dat，已自动降级为纯私网 IP-CIDR 直连规则（不影响 AI 域名走静态 ISP）。' -Level 'WARN'
    }

    # Pass a single properly quoted argument string so spaces in %LOCALAPPDATA% never split paths.
    $mihomoArgs = "-d `"$DataDir`" -f `"$RuntimeConfig`""
    $script:mihomoProc = Start-Process `
        -FilePath $MihomoExe `
        -ArgumentList $mihomoArgs `
        -WorkingDirectory $DataDir `
        -WindowStyle Hidden `
        -PassThru `
        -RedirectStandardOutput $ProxyLogFile `
        -RedirectStandardError $ProxyErrLogFile

    $listening = $false
    for ($i = 0; $i -lt 100; $i++) {
        if (Test-Path -LiteralPath $StopSignalFile) {
            Write-LauncherLog '等待监听期间收到停止信号，已中止。'
            exit 0
        }
        if ($script:mihomoProc.HasExited) {
            $errHint = ''
            if (Test-Path -LiteralPath $ProxyErrLogFile) {
                $errHint = (Get-Content -LiteralPath $ProxyErrLogFile -Tail 12 -ErrorAction SilentlyContinue) -join "`r`n"
            }
            throw "私有 mihomo 启动后立即退出（退出码 $($script:mihomoProc.ExitCode)）。`r`n$errHint"
        }
        if (Test-TcpPortListening -HostAddr $proxyHost -Port $proxyPort) {
            $listening = $true
            break
        }
        Start-Sleep -Milliseconds 100
    }
    if (-not $listening) {
        throw "私有 mihomo 未能在 10 秒内监听 ${proxyHost}:${proxyPort}，请查看 $ProxyLogFile。"
    }

    # Fail-closed exit IP verification
    Write-LauncherLog '正在通过本地私有代理核对真实出口 IP ...'
    $observedIp = Assert-ProxyReadyForLaunch -ProxyUrl $proxyUrl -ExpectedIp $expectedIp
    Write-LauncherLog "出口 IP 核验通过：$observedIp"

    # Write managed ~/.codex/.env block for codex-app-server & child agent processes
    if ([bool]$profile['manage_codex_env']) {
        $envFile = Set-ManagedCodexEnv -ProxyUrl $proxyUrl
        $script:envApplied = $true
        Write-LauncherLog "已写入托管代理块至 $envFile"
    }

    # Publish full runtime.json
    $stateObj = [ordered]@{
        started_at       = (Get-Date).ToString('o')
        launcher_pid     = $PID
        proxy_pid        = $script:mihomoProc.Id
        mihomo_exe       = $MihomoExe
        proxy_url        = $proxyUrl
        verified_exit_ip = $observedIp
        primary_proxy    = $buildInfo.PrimaryProxy
        relay_proxy      = $buildInfo.RelayProxy
        status           = 'running'
    }
    Write-Utf8NoBom -Path $RuntimeState -Content (($stateObj | ConvertTo-Json -Depth 4) + "`n")

    if (Test-Path -LiteralPath $StopSignalFile) {
        Write-LauncherLog '拉起 Codex 前收到停止信号，已中止。'
        exit 0
    }

    # Launch Codex Desktop with strict MSIX isolation
    $launchStatus = $null
    $isFullIsolated = $false
    if ($null -ne $script:codexInfo -and -not $NoLaunchCodex) {
        Write-LauncherLog '正在以进程级代理隔离模式启动 Codex Desktop ...'
        $launchStatus = Start-CodexDesktopIsolated -CodexInfo $script:codexInfo -ProxyUrl $proxyUrl -EnvManaged $script:envApplied
        if (-not $launchStatus.Launched) {
            if ($script:envApplied) {
                $fallbackAns = Show-UserDialog `
                    -Title 'Codex Desktop 完全隔离启动未就绪' `
                    -Message ($launchStatus.Warning + "`r`n`r`n是否改用降级模式继续启动（仅托管的 .codex\.env 生效，Electron 外壳可能不走代理）？`r`n建议点击「否」，先开启 Windows 开发人员模式后再启动。") `
                    -Kind 'Question'
                if ($fallbackAns -eq 'Yes') {
                    $launchStatus = Start-CodexDesktopIsolated -CodexInfo $script:codexInfo -ProxyUrl $proxyUrl -EnvManaged $true -AllowAppsFolderFallback
                    $isFullIsolated = $false
                } else {
                    Write-LauncherLog '用户取消降级启动，保留私有代理与托盘运行。' -Level 'WARN'
                }
            } else {
                [void](Show-UserDialog -Title 'Codex Desktop 隔离启动未就绪' -Message ($launchStatus.Warning + "`r`n`r`n由于 manage_codex_env 已关闭，无法通过降级模式保护后台流量，本次仅保持私有代理与托盘运行。") -Kind 'Warning')
            }
        } else {
            $isFullIsolated = [bool]$launchStatus.FullUiIsolated
            Write-LauncherLog "Codex Desktop 启动成功（方式=$($launchStatus.Method)，完全UI隔离=$isFullIsolated）。"
        }
    } else {
        # Explicit -NoLaunchCodex or Codex Desktop not installed: proxy-only mode is healthy.
        $isFullIsolated = $true
    }

    if ($OpenBrowser) {
        Open-IsolatedLoginBrowser -ProxyUrl $proxyUrl
    }

    # Start Windows System Tray message loop (zero global proxy, clean exit)
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    [System.Windows.Forms.Application]::EnableVisualStyles()

    $script:iconGreen = New-StatusTrayIcon -FillColor ([System.Drawing.Color]::FromArgb(255, 34, 197, 94))
    $script:iconAmber = New-StatusTrayIcon -FillColor ([System.Drawing.Color]::FromArgb(255, 245, 158, 11))
    $script:iconRed   = New-StatusTrayIcon -FillColor ([System.Drawing.Color]::FromArgb(255, 239, 68, 68))

    $script:trayIcon = New-Object System.Windows.Forms.NotifyIcon
    $script:trayIcon.Icon = if ($isFullIsolated) { $script:iconGreen } else { $script:iconAmber }
    $tipRaw = "Codex ISP | 出口: $observedIp | :$proxyPort"
    $script:trayIcon.Text = $tipRaw.Substring(0, [Math]::Min(63, $tipRaw.Length))
    $script:trayIcon.Visible = $true

    $menu = New-Object System.Windows.Forms.ContextMenuStrip

    $headerItem = New-Object System.Windows.Forms.ToolStripMenuItem("出口 IP: $observedIp  ($($buildInfo.PrimaryProxy))")
    $headerItem.Enabled = $false
    [void]$menu.Items.Add($headerItem)

    $modeLabel = if ($null -ne $launchStatus -and $launchStatus.Launched) {
        "启动通道: $($launchStatus.Method)"
    } else {
        '模式: 仅本地代理就绪'
    }
    $modeItem = New-Object System.Windows.Forms.ToolStripMenuItem($modeLabel)
    $modeItem.Enabled = $false
    [void]$menu.Items.Add($modeItem)

    [void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

    $openCodexItem = New-Object System.Windows.Forms.ToolStripMenuItem('打开 / 重拉 Codex Desktop')
    $openCodexItem.Add_Click({
        try {
            $verifiedIp = Assert-ProxyReadyForLaunch -ProxyUrl $proxyUrl -ExpectedIp $expectedIp
            $headerItem.Text = "出口 IP: $verifiedIp  ($($buildInfo.PrimaryProxy))"
            $info = Get-CodexDesktopInfo -OverrideExePath ([string]$profile['codex_exe_path'])
            if ($null -eq $info) {
                [void](Show-UserDialog -Title 'Codex ISP' -Message '未检测到已安装的 OpenAI Codex 桌面版。' -Kind 'Warning')
                return
            }
            if (-not (Confirm-AndClearExistingCodex -CodexInfo $info)) { return }
            $res = Start-CodexDesktopIsolated -CodexInfo $info -ProxyUrl $proxyUrl -EnvManaged $script:envApplied
            if (-not $res.Launched) {
                $script:trayIcon.Icon = $script:iconAmber
                [void](Show-UserDialog -Title 'Codex ISP' -Message $res.Warning -Kind 'Warning')
            } else {
                $script:codexInfo = $info
                $script:codexSeenOnce = $true
                $modeItem.Text = "启动通道: $($res.Method)"
                $script:trayIcon.Icon = if ($res.FullUiIsolated) { $script:iconGreen } else { $script:iconAmber }
                if ($res.Warning) {
                    $script:trayIcon.ShowBalloonTip(5000, 'Codex ISP 提示', $res.Warning, [System.Windows.Forms.ToolTipIcon]::Warning)
                }
            }
        } catch {
            $script:trayIcon.Icon = $script:iconAmber
            [void](Show-UserDialog -Title 'Codex ISP 拒绝启动' -Message $_.Exception.Message -Kind 'Error')
        }
    })
    [void]$menu.Items.Add($openCodexItem)

    $openBrowserItem = New-Object System.Windows.Forms.ToolStripMenuItem('打开 ISP 隔离登录浏览器 (ChatGPT / OAuth)')
    $openBrowserItem.Add_Click({
        try {
            [void](Assert-ProxyReadyForLaunch -ProxyUrl $proxyUrl -ExpectedIp $expectedIp)
            Open-IsolatedLoginBrowser -ProxyUrl $proxyUrl
        } catch {
            [void](Show-UserDialog -Title 'Codex ISP 拒绝启动' -Message $_.Exception.Message -Kind 'Error')
        }
    })
    [void]$menu.Items.Add($openBrowserItem)

    $openTermItem = New-Object System.Windows.Forms.ToolStripMenuItem('打开 Codex ISP 专属终端 (PowerShell)')
    $openTermItem.Add_Click({
        try {
            $ip = Assert-ProxyReadyForLaunch -ProxyUrl $proxyUrl -ExpectedIp $expectedIp
            Open-CodexIspTerminal -ProxyUrl $proxyUrl -ExitIp $ip
        } catch {
            [void](Show-UserDialog -Title 'Codex ISP 拒绝启动' -Message $_.Exception.Message -Kind 'Error')
        }
    })
    [void]$menu.Items.Add($openTermItem)

    [void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

    $probeItem = New-Object System.Windows.Forms.ToolStripMenuItem('立即复测出口 IP')
    $probeItem.Add_Click({
        $ip = Probe-ExitIpViaProxy -ProxyUrl $proxyUrl
        if ($ip) {
            $script:observedIp = $ip
            $headerItem.Text = "出口 IP: $ip  ($($buildInfo.PrimaryProxy))"
            $mismatch = ($expectedIp -and $ip -ne $expectedIp)
            $matchNote = if ($mismatch) { "（警告：与预期 $expectedIp 不一致！）" } else { '（正常）' }
            if ($mismatch) { $script:trayIcon.Icon = $script:iconAmber }
            $script:trayIcon.ShowBalloonTip(4000, 'Codex ISP 出口复测', "当前代理出口 IP：$ip $matchNote", $(if ($mismatch) { [System.Windows.Forms.ToolTipIcon]::Warning } else { [System.Windows.Forms.ToolTipIcon]::Info }))
        } else {
            $script:trayIcon.Icon = $script:iconAmber
            $script:trayIcon.ShowBalloonTip(5000, 'Codex ISP 出口复测失败', '无法通过本地代理连通外网，请检查 proxy.log。', [System.Windows.Forms.ToolTipIcon]::Error)
        }
    })
    [void]$menu.Items.Add($probeItem)

    $openLogItem = New-Object System.Windows.Forms.ToolStripMenuItem('查看代理日志 (proxy.log)')
    $openLogItem.Add_Click({
        if (Test-Path -LiteralPath $ProxyLogFile) { Start-Process -FilePath 'notepad.exe' -ArgumentList "`"$ProxyLogFile`"" }
    })
    [void]$menu.Items.Add($openLogItem)

    $openDirItem = New-Object System.Windows.Forms.ToolStripMenuItem('打开数据目录 (%LOCALAPPDATA%\CodexISP)')
    $openDirItem.Add_Click({
        Start-Process -FilePath 'explorer.exe' -ArgumentList "`"$DataDir`""
    })
    [void]$menu.Items.Add($openDirItem)

    [void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

    $quitItem = New-Object System.Windows.Forms.ToolStripMenuItem('退出并关闭私有代理')
    $quitItem.Add_Click({
        [System.Windows.Forms.Application]::ExitThread()
    })
    [void]$menu.Items.Add($quitItem)

    $script:trayIcon.ContextMenuStrip = $menu

    $balloonText = "私有代理已锁定出口 $observedIp（仅作用于 Codex，全局网络未改动）。"
    if ($null -ne $launchStatus -and $launchStatus.Warning) {
        $balloonText = $launchStatus.Warning
    } elseif ($null -ne $script:codexInfo -and -not $NoLaunchCodex -and ($null -eq $launchStatus -or -not $launchStatus.Launched)) {
        $balloonText = "私有代理已就绪（出口 $observedIp），但 Codex Desktop 未以完全隔离模式拉起。可在托盘打开隔离登录浏览器或专属终端。"
    }
    $script:trayIcon.ShowBalloonTip(4000, 'Codex ISP 已就绪', $balloonText, $(if ($isFullIsolated) { [System.Windows.Forms.ToolTipIcon]::Info } else { [System.Windows.Forms.ToolTipIcon]::Warning }))

    $script:codexSeenOnce = ($null -ne $launchStatus -and $launchStatus.Launched)
    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 2000
    $timer.Add_Tick({
        if (Test-Path -LiteralPath $StopSignalFile) {
            $timer.Stop()
            [System.Windows.Forms.Application]::ExitThread()
            return
        }
        if ($null -ne $script:mihomoProc -and $script:mihomoProc.HasExited -and -not $script:proxyDiedNotified) {
            $script:proxyDiedNotified = $true
            $envCleared = Try-ClearManagedEnvSafely
            Clear-RuntimeFiles
            $openCodexItem.Enabled = $false
            $openBrowserItem.Enabled = $false
            $openTermItem.Enabled = $false
            $probeItem.Enabled = $false
            $modeItem.Text = '状态: 私有代理已停止'
            $script:trayIcon.Icon = $script:iconRed
            $script:trayIcon.Text = 'Codex ISP | 私有代理已意外停止'
            $envNote = if ($envCleared) { '已自动清理临时运行配置与 .codex\.env 托管块。' } else { '临时运行配置已清理，但 .codex\.env 清理失败，请查看 launcher.log 或运行 Stop-Codex-ISP.cmd。' }
            $script:trayIcon.ShowBalloonTip(8000, 'Codex ISP 警告', "私有 mihomo 代理已意外停止，$envNote 请退出并重新启动 Codex ISP。", [System.Windows.Forms.ToolTipIcon]::Error)
            Write-LauncherLog "私有 mihomo 意外退出（退出码 $($script:mihomoProc.ExitCode)）。" -Level 'ERROR'
        }
        if ([bool]$profile['auto_exit_with_codex'] -and $script:codexSeenOnce -and $null -ne $script:codexInfo) {
            $alive = @(Get-RunningCodexDesktopProcesses -CodexInfo $script:codexInfo -GuiOnly)
            if ($alive.Count -eq 0) {
                Write-LauncherLog '检测到 Codex Desktop GUI 已全部退出，按 auto_exit_with_codex 自动关闭私有代理。'
                $timer.Stop()
                [System.Windows.Forms.Application]::ExitThread()
            }
        }
    })
    $timer.Start()

    $appContext = New-Object System.Windows.Forms.ApplicationContext
    [System.Windows.Forms.Application]::Run($appContext)
    $timer.Stop()
    $timer.Dispose()
} catch {
    [void](Show-UserDialog -Title 'Codex ISP 启动失败' -Message $_.Exception.Message -Kind 'Error')
    exit 1
} finally {
    Invoke-FullCleanup
    try { $mutex.ReleaseMutex() } catch {}
    $mutex.Dispose()
}
