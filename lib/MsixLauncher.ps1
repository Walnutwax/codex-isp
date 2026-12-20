Set-StrictMode -Version Latest

function Test-WindowsDeveloperMode {
    try {
        $regPath = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock'
        if (-not (Test-Path -LiteralPath $regPath)) { return $false }
        $prop = Get-ItemProperty -LiteralPath $regPath -Name 'AllowDevelopmentWithoutDevLicense' -ErrorAction SilentlyContinue
        if ($null -eq $prop) { return $false }
        return ([int]$prop.AllowDevelopmentWithoutDevLicense -eq 1)
    } catch {
        return $false
    }
}

function Get-CodexDesktopInfo {
    param([string]$OverrideExePath)

    if (-not [string]::IsNullOrWhiteSpace($OverrideExePath)) {
        $resolved = $OverrideExePath.Trim()
        if (-not (Test-Path -LiteralPath $resolved)) {
            throw "profile.json 中指定的 codex_exe_path 不存在：$resolved"
        }
        return [pscustomobject]@{
            Kind              = 'StandaloneExe'
            PackageFamilyName = $null
            AppId             = $null
            InstallLocation   = (Split-Path -Parent $resolved)
            ExecutablePath    = $resolved
            AliasPath         = $null
        }
    }

    $pkg = Get-AppxPackage -Name 'OpenAI.Codex' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $pkg) {
        $pkg = Get-AppxPackage -Name '*OpenAI.Codex*' -ErrorAction SilentlyContinue | Select-Object -First 1
    }
    if ($null -eq $pkg) {
        return $null
    }

    $installDir = $pkg.InstallLocation
    $appId = 'App'
    $exeRel = $null
    $aliasPath = $null

    $manifestPath = Join-Path $installDir 'AppxManifest.xml'
    if (Test-Path -LiteralPath $manifestPath) {
        try {
            [xml]$xml = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8
            $appNodes = @($xml.SelectNodes('//*[local-name()="Applications"]/*[local-name()="Application"]'))
            $guiAppNode = $null
            foreach ($n in $appNodes) {
                $execAttr = $n.GetAttribute('Executable')
                if ([string]::IsNullOrWhiteSpace($execAttr)) { continue }
                if ($execAttr -match '(?i)(app\\(Codex|ChatGPT)\.exe|ChatGPT\.exe)$') {
                    $guiAppNode = $n
                    break
                }
            }
            if ($null -eq $guiAppNode -and $appNodes.Count -gt 0) {
                $guiAppNode = $appNodes[0]
            }
            if ($null -ne $guiAppNode) {
                $idAttr = $guiAppNode.GetAttribute('Id')
                $execAttr = $guiAppNode.GetAttribute('Executable')
                if (-not [string]::IsNullOrWhiteSpace($idAttr)) { $appId = $idAttr }
                if (-not [string]::IsNullOrWhiteSpace($execAttr)) { $exeRel = $execAttr }

                # Restrict alias lookup strictly to the selected GUI Application element.
                $aliasNodes = @($guiAppNode.SelectNodes('.//*[local-name()="ExecutionAlias"]'))
                $winAppsDir = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps'
                $guiLeaf = if ($exeRel) { Split-Path -Leaf $exeRel } else { '' }
                foreach ($node in $aliasNodes) {
                    $aliasName = $node.GetAttribute('Alias')
                    if ([string]::IsNullOrWhiteSpace($aliasName)) { continue }
                    $candidate = Join-Path $winAppsDir $aliasName
                    if (Test-Path -LiteralPath $candidate) {
                        if ($guiLeaf -and $aliasName.Equals($guiLeaf, [System.StringComparison]::OrdinalIgnoreCase)) {
                            $aliasPath = $candidate
                            break
                        }
                        if ($null -eq $aliasPath -and -not $aliasName.Equals('codex.exe', [System.StringComparison]::OrdinalIgnoreCase)) {
                            $aliasPath = $candidate
                        }
                    }
                }
            }
        } catch {
            # Manifest parsing failure is non-fatal; fall back to well-known executable paths.
        }
    }

    $exePath = $null
    $candidates = New-Object System.Collections.ArrayList
    if (-not [string]::IsNullOrWhiteSpace($exeRel)) {
        [void]$candidates.Add((Join-Path $installDir $exeRel))
    }
    [void]$candidates.Add((Join-Path $installDir 'app\Codex.exe'))
    [void]$candidates.Add((Join-Path $installDir 'app\ChatGPT.exe'))
    [void]$candidates.Add((Join-Path $installDir 'Codex.exe'))
    [void]$candidates.Add((Join-Path $installDir 'ChatGPT.exe'))

    foreach ($cand in $candidates) {
        if (Test-Path -LiteralPath $cand) {
            $exePath = $cand
            break
        }
    }

    return [pscustomobject]@{
        Kind              = 'Msix'
        PackageFamilyName = $pkg.PackageFamilyName
        AppId             = $appId
        InstallLocation   = $installDir
        ExecutablePath    = $exePath
        AliasPath         = $aliasPath
    }
}

function Get-RunningCodexDesktopProcesses {
    param(
        [Parameter(Mandatory = $true)]$CodexInfo,
        [switch]$GuiOnly
    )
    $matches = New-Object System.Collections.ArrayList
    $targetExe = if (-not [string]::IsNullOrWhiteSpace($CodexInfo.ExecutablePath)) { $CodexInfo.ExecutablePath } else { '' }
    $installPrefix = if (-not [string]::IsNullOrWhiteSpace($CodexInfo.InstallLocation)) { $CodexInfo.InstallLocation.TrimEnd('\') + '\' } else { '' }

    try {
        $cimProcs = Get-CimInstance Win32_Process -Filter "Name='Codex.exe' OR Name='ChatGPT.exe' OR Name='codex-app-server.exe'" -ErrorAction SilentlyContinue
        foreach ($p in $cimProcs) {
            $pPath = [string]$p.ExecutablePath
            if ([string]::IsNullOrWhiteSpace($pPath)) { continue }
            $isGuiExe = $false
            if ($targetExe -and $pPath.Equals($targetExe, [System.StringComparison]::OrdinalIgnoreCase)) {
                $isGuiExe = $true
            }
            if ($GuiOnly) {
                if (-not $isGuiExe) { continue }
            } else {
                $isAppServer = $installPrefix -and $pPath.StartsWith($installPrefix, [System.StringComparison]::OrdinalIgnoreCase) -and ([string]$p.Name).Equals('codex-app-server.exe', [System.StringComparison]::OrdinalIgnoreCase)
                if (-not $isGuiExe -and -not $isAppServer) { continue }
            }
            [void]$matches.Add([pscustomobject]@{
                ProcessId      = [int]$p.ProcessId
                ParentPid      = [int]$p.ParentProcessId
                Name           = [string]$p.Name
                ExecutablePath = $pPath
                CommandLine    = [string]$p.CommandLine
                IsGuiExe       = $isGuiExe
            })
        }
    } catch {
        # Best-effort probe.
    }
    return $matches.ToArray()
}

function Stop-RunningCodexDesktop {
    param([Parameter(Mandatory = $true)]$CodexInfo)
    $procs = @(Get-RunningCodexDesktopProcesses -CodexInfo $CodexInfo)
    if ($procs.Count -eq 0) { return $true }

    foreach ($p in $procs) {
        if (-not $p.IsGuiExe) { continue }
        try {
            $dotNetProc = Get-Process -Id $p.ProcessId -ErrorAction SilentlyContinue
            if ($null -ne $dotNetProc) {
                [void]$dotNetProc.CloseMainWindow()
            }
        } catch {}
    }

    $deadline = (Get-Date).AddSeconds(6)
    while ((Get-Date) -lt $deadline) {
        $remain = @(Get-RunningCodexDesktopProcesses -CodexInfo $CodexInfo)
        if ($remain.Count -eq 0) { return $true }
        Start-Sleep -Milliseconds 250
    }

    $remain = @(Get-RunningCodexDesktopProcesses -CodexInfo $CodexInfo)
    foreach ($p in $remain) {
        try { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue } catch {}
    }
    Start-Sleep -Milliseconds 500
    return (@(Get-RunningCodexDesktopProcesses -CodexInfo $CodexInfo).Count -eq 0)
}

function Test-LoopbackExemptStatus {
    param([Parameter(Mandatory = $true)][string]$PackageFamilyName)
    try {
        $output = & CheckNetIsolation.exe LoopbackExempt -s 2>&1 | Out-String
        return ($output -match [regex]::Escape($PackageFamilyName))
    } catch {
        return $false
    }
}

function Wait-ForNewIsolatedGuiProcess {
    param(
        [Parameter(Mandatory = $true)]$CodexInfo,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][System.Collections.Generic.HashSet[int]]$BaselinePids,
        [Parameter(Mandatory = $true)][string]$ProxyUrl,
        [int]$TimeoutSeconds = 8
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $anyNewGui = $null
    while ((Get-Date) -lt $deadline) {
        $guiProcs = @(Get-RunningCodexDesktopProcesses -CodexInfo $CodexInfo -GuiOnly)
        $newGui = @($guiProcs | Where-Object { -not $BaselinePids.Contains([int]$_.ProcessId) })
        if ($newGui.Count -gt 0) {
            $anyNewGui = $newGui[0]
            $withProxyArg = $newGui | Where-Object {
                $_.CommandLine -and $_.CommandLine.IndexOf("--proxy-server=$ProxyUrl", [System.StringComparison]::OrdinalIgnoreCase) -ge 0
            } | Select-Object -First 1
            if ($null -ne $withProxyArg) {
                return [pscustomobject]@{
                    Found          = $true
                    ProxyArgSeen   = $true
                    ProcessId      = [int]$withProxyArg.ProcessId
                }
            }
            # Give Electron a brief moment if main browser process and renderer spawn asynchronously.
            $anyCmdReadable = $newGui | Where-Object { -not [string]::IsNullOrWhiteSpace($_.CommandLine) } | Select-Object -First 1
            if ($null -eq $anyCmdReadable) {
                return [pscustomobject]@{
                    Found          = $true
                    ProxyArgSeen   = $false
                    ProcessId      = [int]$anyNewGui.ProcessId
                }
            }
        }
        Start-Sleep -Milliseconds 300
    }
    if ($null -ne $anyNewGui) {
        return [pscustomobject]@{
            Found        = $true
            ProxyArgSeen = $false
            ProcessId    = [int]$anyNewGui.ProcessId
        }
    }
    return [pscustomobject]@{
        Found        = $false
        ProxyArgSeen = $false
        ProcessId    = $null
    }
}

function Start-CodexDesktopIsolated {
    param(
        [Parameter(Mandatory = $true)]$CodexInfo,
        [Parameter(Mandatory = $true)][string]$ProxyUrl,
        [string]$NoProxy = 'localhost,127.0.0.1,::1',
        [bool]$EnvManaged = $false,
        [switch]$AllowAppsFolderFallback
    )

    $chromiumArgs = "--proxy-server=$ProxyUrl --proxy-bypass-list=localhost;127.0.0.1;[::1] --disable-quic"
    $baselinePids = New-Object 'System.Collections.Generic.HashSet[int]'
    foreach ($p in @(Get-RunningCodexDesktopProcesses -CodexInfo $CodexInfo -GuiOnly)) {
        [void]$baselinePids.Add([int]$p.ProcessId)
    }

    # Case 1: Standalone Win32 executable (non-MSIX)
    if ($CodexInfo.Kind -eq 'StandaloneExe') {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $CodexInfo.ExecutablePath
        $psi.Arguments = $chromiumArgs
        $psi.UseShellExecute = $false
        $psi.WorkingDirectory = $env:USERPROFILE
        foreach ($k in @('HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy', 'all_proxy')) {
            $psi.EnvironmentVariables[$k] = $ProxyUrl
        }
        $psi.EnvironmentVariables['NO_PROXY'] = $NoProxy
        $psi.EnvironmentVariables['no_proxy'] = $NoProxy
        $proc = [System.Diagnostics.Process]::Start($psi)
        return [pscustomobject]@{
            Launched       = $true
            Method         = 'StandaloneExe'
            FullUiIsolated = $true
            ProcessId      = $proc.Id
            Warning        = $null
        }
    }

    # Case 2: MSIX Mode 1 — Invoke-CommandInDesktopPackage with Base64-encoded inner launcher.
    $mode1Error = $null
    $psFullExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not [string]::IsNullOrWhiteSpace($CodexInfo.ExecutablePath) -and (Get-Command Invoke-CommandInDesktopPackage -ErrorAction SilentlyContinue)) {
        try {
            $exeEsc = $CodexInfo.ExecutablePath.Replace("'", "''")
            $proxyEsc = $ProxyUrl.Replace("'", "''")
            $noProxyEsc = $NoProxy.Replace("'", "''")
            $argEsc = $chromiumArgs.Replace("'", "''")

            $innerScript = @"
`$ErrorActionPreference = 'Stop'
`$psi = New-Object System.Diagnostics.ProcessStartInfo
`$psi.FileName = '$exeEsc'
`$psi.Arguments = '$argEsc'
`$psi.UseShellExecute = `$false
`$psi.WorkingDirectory = `$env:USERPROFILE
foreach (`$k in @('HTTP_PROXY','HTTPS_PROXY','ALL_PROXY','http_proxy','https_proxy','all_proxy')) {
    `$psi.EnvironmentVariables[`$k] = '$proxyEsc'
}
`$psi.EnvironmentVariables['NO_PROXY'] = '$noProxyEsc'
`$psi.EnvironmentVariables['no_proxy'] = '$noProxyEsc'
[void][System.Diagnostics.Process]::Start(`$psi)
"@
            $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($innerScript))

            Invoke-CommandInDesktopPackage `
                -PackageFamilyName $CodexInfo.PackageFamilyName `
                -AppId $CodexInfo.AppId `
                -Command $psFullExe `
                -Args "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -EncodedCommand $encoded" `
                -PreventBreakaway `
                -ErrorAction Stop

            $probe = Wait-ForNewIsolatedGuiProcess -CodexInfo $CodexInfo -BaselinePids $baselinePids -ProxyUrl $ProxyUrl -TimeoutSeconds 8
            if ($probe.Found) {
                $warn = if ($probe.ProxyArgSeen) { $null } else { '新 GUI 进程已通过包内通道启动，但未能从命令行核对 --proxy-server 参数（建议在 proxy.log 确认域名命中静态 ISP）。' }
                return [pscustomobject]@{
                    Launched       = $true
                    Method         = 'Invoke-CommandInDesktopPackage'
                    FullUiIsolated = [bool]$probe.ProxyArgSeen
                    ProcessId      = $probe.ProcessId
                    Warning        = $warn
                }
            }
            $mode1Error = 'Invoke-CommandInDesktopPackage 返回成功，但 8 秒内未检测到新的 Codex Desktop GUI 主进程启动。'
        } catch {
            $mode1Error = $_.Exception.Message
        }
    } else {
        $mode1Error = '未找到 Invoke-CommandInDesktopPackage 或 Codex GUI 主程序路径。'
    }

    # Case 3: MSIX Mode 2 — GUI AppExecutionAlias via CreateProcess (only when bound to GUI Application).
    $mode2Error = $null
    if (-not [string]::IsNullOrWhiteSpace($CodexInfo.AliasPath) -and (Test-Path -LiteralPath $CodexInfo.AliasPath)) {
        try {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $CodexInfo.AliasPath
            $psi.Arguments = $chromiumArgs
            $psi.UseShellExecute = $false
            $psi.WorkingDirectory = $env:USERPROFILE
            foreach ($k in @('HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy', 'all_proxy')) {
                $psi.EnvironmentVariables[$k] = $ProxyUrl
            }
            $psi.EnvironmentVariables['NO_PROXY'] = $NoProxy
            $psi.EnvironmentVariables['no_proxy'] = $NoProxy
            [void][System.Diagnostics.Process]::Start($psi)

            $probe = Wait-ForNewIsolatedGuiProcess -CodexInfo $CodexInfo -BaselinePids $baselinePids -ProxyUrl $ProxyUrl -TimeoutSeconds 6
            if ($probe.Found) {
                $warn = if ($probe.ProxyArgSeen) {
                    "已通过 AppExecutionAlias 启动并检测到代理参数（模式 1 未成功：$mode1Error）。"
                } else {
                    "已通过 AppExecutionAlias 启动，但未能确认 Electron 收到 --proxy-server 参数；建议开启 Windows 开发者模式并查看 proxy.log。"
                }
                return [pscustomobject]@{
                    Launched       = $true
                    Method         = 'AppExecutionAlias'
                    FullUiIsolated = [bool]$probe.ProxyArgSeen
                    ProcessId      = $probe.ProcessId
                    Warning        = $warn
                }
            }
            $mode2Error = 'AppExecutionAlias 启动后未检测到新的 GUI 主进程。'
        } catch {
            $mode2Error = $_.Exception.Message
        }
    }

    # Case 4: Last-resort AppsFolder activation (ONLY when explicitly approved AND .codex\.env is actively managed).
    if ($AllowAppsFolderFallback -and $EnvManaged) {
        $target = "shell:AppsFolder\$($CodexInfo.PackageFamilyName)!$($CodexInfo.AppId)"
        Start-Process -FilePath 'explorer.exe' -ArgumentList $target
        return [pscustomobject]@{
            Launched       = $true
            Method         = 'AppsFolderFallback'
            FullUiIsolated = $false
            ProcessId      = $null
            Warning        = '当前通过 shell:AppsFolder 降级启动：仅托管的 .codex\.env（后台 codex-app-server）已注入代理，Electron 外壳可能直连。强烈建议开启 Windows「设置 → 系统 → 开发者选项 → 开发人员模式」后重启启动器。'
        }
    }

    $devMode = Test-WindowsDeveloperMode
    $hint = if (-not $devMode) {
        '检测到 Windows「开发人员模式」未开启。请打开：设置 → 系统 → 开发者选项 → 开启「开发人员模式」，无需重启电脑即可生效。'
    } else {
        '请确认已安装官方 Microsoft Store 版 OpenAI Codex，或查看 launcher.log 中的详细错误。'
    }

    return [pscustomobject]@{
        Launched       = $false
        Method         = 'None'
        FullUiIsolated = $false
        ProcessId      = $null
        Warning        = "无法以完全进程隔离模式拉起 Codex Desktop。`r`n模式 1 错误：$mode1Error" + $(if ($mode2Error) { "`r`n模式 2 错误：$mode2Error" } else { '' }) + "`r`n`r`n$hint"
    }
}
