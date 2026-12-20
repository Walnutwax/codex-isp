Set-StrictMode -Version Latest

$script:CoreCodexIspDomains = @(
    'api.ipify.org',
    'www.cloudflare.com',
    'api.myip.com',
    'ifconfig.me'
)

$script:CoreCodexIspSuffixes = @(
    'openai.com',
    'chatgpt.com',
    'oaistatic.com',
    'oaiusercontent.com',
    'oaistatsig.com',
    'statsigapi.net',
    'challenges.cloudflare.com'
)

$script:ProtectedDirectSuffixes = @(
    'openai.com',
    'chatgpt.com',
    'oaistatic.com',
    'oaiusercontent.com',
    'anthropic.com',
    'claude.ai',
    'google.com',
    'googleapis.com',
    'googleusercontent.com',
    'usercontent.goog',
    'gstatic.com'
)

function Write-Utf8NoBom {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Content
    )
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $tempPath = Join-Path $parent ('.tmp-' + [guid]::NewGuid().ToString('N'))
    try {
        [System.IO.File]::WriteAllText($tempPath, $Content, $utf8NoBom)
        if (Test-Path -LiteralPath $Path) {
            [System.IO.File]::Replace($tempPath, $Path, [System.Management.Automation.Language.NullString]::Value)
        } else {
            [System.IO.File]::Move($tempPath, $Path)
        }
    } finally {
        if (Test-Path -LiteralPath $tempPath) {
            Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Read-Utf8Text {
    param([Parameter(Mandatory = $true)][string]$Path)
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    return [System.IO.File]::ReadAllText($Path, $utf8)
}

function Test-ValidIpAddress {
    param([string]$Candidate)
    if ([string]::IsNullOrWhiteSpace($Candidate)) { return $false }
    $parsed = $null
    return [System.Net.IPAddress]::TryParse($Candidate.Trim(), [ref]$parsed)
}

function Normalize-DomainEntry {
    param(
        [Parameter(Mandatory = $true)][string]$Raw,
        [switch]$ForDirect
    )
    $v = $Raw.Trim().ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($v)) { return $null }
    if ($v -match '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$' -eq $false) {
        throw "域名格式无效（仅允许纯域名，不能含协议、端口、路径或通配符）：$Raw"
    }
    if (Test-ValidIpAddress -Candidate $v) {
        throw "域名列表不接受 IP 地址：$Raw"
    }
    if ($ForDirect) {
        foreach ($protected in $script:ProtectedDirectSuffixes) {
            if ($v -eq $protected -or $v.EndsWith('.' + $protected) -or $protected.EndsWith('.' + $v)) {
                throw "核心 AI 服务域名不允许加入直连名单：$v"
            }
        }
    }
    return $v
}

function Get-DefaultProfile {
    return [ordered]@{
        proxy_host            = '127.0.0.1'
        proxy_port            = 17897
        proxy_name            = ''
        relay_name            = ''
        expected_exit_ip      = ''
        manage_codex_env      = $true
        auto_exit_with_codex  = $false
        codex_exe_path        = ''
        extra_isp_suffixes    = @()
        extra_direct_suffixes = @()
    }
}

function Load-LauncherProfile {
    param([Parameter(Mandatory = $true)][string]$ProfilePath)
    $defaults = Get-DefaultProfile
    if (-not (Test-Path -LiteralPath $ProfilePath)) {
        return $defaults
    }
    $raw = Read-Utf8Text -Path $ProfilePath
    try {
        $parsed = $raw | ConvertFrom-Json
    } catch {
        throw 'profile.json 不是合法的 JSON，请检查语法（括号、引号或逗号）。'
    }
    $result = [ordered]@{}
    foreach ($key in $defaults.Keys) {
        $prop = $parsed.PSObject.Properties[$key]
        if ($null -ne $prop -and $null -ne $prop.Value) {
            $result[$key] = $prop.Value
        } else {
            $result[$key] = $defaults[$key]
        }
    }
    if ([string]::IsNullOrWhiteSpace([string]$result.proxy_host)) {
        $result.proxy_host = '127.0.0.1'
    }
    if ($result.proxy_host -ne '127.0.0.1') {
        throw "为避免暴露局域网代理，proxy_host 必须固定为 127.0.0.1（当前值：$($result.proxy_host)）。"
    }
    $port = [int]$result.proxy_port
    if ($port -lt 1024 -or $port -gt 65535) {
        throw "proxy_port 必须在 1024-65535 之间（当前值：$port）。"
    }
    $result.proxy_port = $port

    $expectedIp = ([string]$result.expected_exit_ip).Trim()
    if (-not [string]::IsNullOrEmpty($expectedIp) -and -not (Test-ValidIpAddress -Candidate $expectedIp)) {
        throw "profile.json 中的 expected_exit_ip 格式无效：$expectedIp"
    }
    $result.expected_exit_ip = $expectedIp
    return $result
}

function ConvertTo-HashtableDeep {
    param([Parameter(Mandatory = $true)]$InputObject)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        $ht = [ordered]@{}
        foreach ($k in $InputObject.Keys) {
            $ht[$k] = ConvertTo-HashtableDeep -InputObject $InputObject[$k]
        }
        return $ht
    }
    if ($InputObject -is [System.Management.Automation.PSCustomObject]) {
        $ht = [ordered]@{}
        foreach ($p in $InputObject.PSObject.Properties) {
            $ht[$p.Name] = ConvertTo-HashtableDeep -InputObject $p.Value
        }
        return $ht
    }
    if (($InputObject -is [System.Collections.IEnumerable]) -and -not ($InputObject -is [string])) {
        $list = New-Object System.Collections.ArrayList
        foreach ($item in $InputObject) {
            [void]$list.Add((ConvertTo-HashtableDeep -InputObject $item))
        }
        return ,$list.ToArray()
    }
    return $InputObject
}

function Resolve-ProxyRoles {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Proxies,
        [string]$RequestedPrimary,
        [string]$RequestedRelay
    )
    if ($Proxies.Count -eq 0) {
        throw 'config.json 的 proxies 列表为空，请先填入你的 VPS / 静态 ISP 节点配置。'
    }
    $byName = @{}
    foreach ($p in $Proxies) {
        if (-not ($p -is [System.Collections.IDictionary])) { continue }
        $n = if ($p.Contains('name')) { [string]$p['name'] } else { '' }
        if (-not [string]::IsNullOrWhiteSpace($n)) {
            $byName[$n] = $p
        }
    }

    $primaryName = $RequestedPrimary
    if ([string]::IsNullOrWhiteSpace($primaryName)) {
        $chained = $Proxies | Where-Object {
            ($_ -is [System.Collections.IDictionary]) -and $_.Contains('dialer-proxy') -and -not [string]::IsNullOrWhiteSpace([string]$_['dialer-proxy'])
        } | Select-Object -First 1
        if ($null -ne $chained) {
            $primaryName = [string]$chained['name']
        } elseif ($byName.ContainsKey('StaticISP')) {
            $primaryName = 'StaticISP'
        } else {
            $primaryName = [string]$Proxies[0]['name']
        }
    }
    if (-not $byName.ContainsKey($primaryName)) {
        throw "config.json 中找不到主出口节点：$primaryName"
    }

    $relayName = $RequestedRelay
    if ([string]::IsNullOrWhiteSpace($relayName)) {
        $primaryObj = $byName[$primaryName]
        if ($primaryObj.Contains('dialer-proxy') -and -not [string]::IsNullOrWhiteSpace([string]$primaryObj['dialer-proxy'])) {
            $relayName = [string]$primaryObj['dialer-proxy']
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($relayName) -and -not $byName.ContainsKey($relayName)) {
        throw "config.json 中找不到中转节点：$relayName"
    }

    return [pscustomobject]@{
        PrimaryProxy = $primaryName
        RelayProxy   = $relayName
    }
}

function Assert-NoPlaceholderSecrets {
    param([Parameter(Mandatory = $true)][object[]]$Proxies)
    foreach ($p in $Proxies) {
        if (-not ($p -is [System.Collections.IDictionary])) { continue }
        $pName = if ($p.Contains('name')) { [string]$p['name'] } else { '<unnamed>' }
        foreach ($field in @('server', 'uuid', 'username', 'password', 'servername')) {
            if ($p.Contains($field)) {
                $val = [string]$p[$field]
                if ($val -match '<YOUR_[A-Z0-9_]+>') {
                    throw "config.json 仍包含未替换的占位符（节点 '$pName' 字段 '$field'），请先填入真实代理信息或导入有效 config.json。"
                }
            }
        }
        if ($p.Contains('reality-opts') -and ($p['reality-opts'] -is [System.Collections.IDictionary])) {
            foreach ($rf in @('public-key', 'short-id')) {
                if ($p['reality-opts'].Contains($rf)) {
                    $rval = [string]$p['reality-opts'][$rf]
                    if ($rval -match '<YOUR_[A-Z0-9_]+>') {
                        throw "config.json 仍包含未替换的 Reality 占位符（节点 '$pName' 字段 '$rf'）。"
                    }
                }
            }
        }
    }
}

function Build-RuntimeMihomoConfig {
    param(
        [Parameter(Mandatory = $true)][string]$SourceConfigPath,
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Profile,
        [Parameter(Mandatory = $true)][string]$DataDir,
        [Parameter(Mandatory = $true)][string]$RuntimeConfigPath
    )
    if (-not (Test-Path -LiteralPath $SourceConfigPath)) {
        throw "未找到代理配置文件：$SourceConfigPath`r`n请参考 README 拷入你的 config.json，或根据 config\config.example.json 填写。"
    }

    $rawJson = Read-Utf8Text -Path $SourceConfigPath
    try {
        $parsed = $rawJson | ConvertFrom-Json
    } catch {
        # Never echo ConvertFrom-Json / JavaScriptSerializer raw message, as it embeds source JSON (with proxy secrets).
        throw 'config.json 解析失败：不是合法的 JSON 格式，请检查括号、逗号或引号语法（为防凭据泄露，未在日志或弹窗中输出原始解析内容）。'
    }
    $cfg = ConvertTo-HashtableDeep -InputObject $parsed

    if (-not $cfg.Contains('proxies') -or $null -eq $cfg['proxies']) {
        throw 'config.json 缺少 proxies 字段。'
    }
    $proxies = @($cfg['proxies'])
    Assert-NoPlaceholderSecrets -Proxies $proxies
    $cfg['proxies'] = @($proxies)

    $roles = Resolve-ProxyRoles -Proxies $proxies -RequestedPrimary ([string]$Profile['proxy_name']) -RequestedRelay ([string]$Profile['relay_name'])
    $primaryProxy = $roles.PrimaryProxy
    $relayProxy = $roles.RelayProxy

    # Enforce strict loopback-only, non-TUN, non-controller, single-inbound isolation invariants.
    $cfg['allow-lan'] = $false
    $cfg['bind-address'] = [string]$Profile['proxy_host']
    $cfg['mixed-port'] = [int]$Profile['proxy_port']
    $cfg['mode'] = 'rule'
    $cfg['disable-keep-alive'] = $false
    if (-not $cfg.Contains('keep-alive-idle')) { $cfg['keep-alive-idle'] = 15 }
    if (-not $cfg.Contains('keep-alive-interval')) { $cfg['keep-alive-interval'] = 15 }
    if (-not $cfg.Contains('log-level') -or ([string]$cfg['log-level']).Trim().ToLowerInvariant() -eq 'silent') {
        $cfg['log-level'] = 'info'
    }
    $cfg['tun'] = [ordered]@{ enable = $false }
    $cfg['dns'] = [ordered]@{ enable = $false }
    foreach ($stripKey in @(
        'external-controller', 'external-controller-tls', 'external-controller-unix', 'external-controller-pipe',
        'secret', 'port', 'socks-port', 'redir-port', 'tproxy-port', 'listeners', 'tunnels'
    )) {
        if ($cfg.Contains($stripKey)) {
            $cfg.Remove($stripKey)
        }
    }

    $hasGeoFiles = (Test-Path -LiteralPath (Join-Path $DataDir 'geoip.dat')) -and (Test-Path -LiteralPath (Join-Path $DataDir 'geosite.dat'))
    $geoFallbackApplied = $false
    if ($hasGeoFiles) {
        $cfg['geodata-mode'] = $true
        $cfg['geo-auto-update'] = $false
    } else {
        $cfg['geodata-mode'] = $false
        $cfg['geo-auto-update'] = $false
    }

    $existingRules = @()
    if ($cfg.Contains('rules') -and $null -ne $cfg['rules']) {
        $existingRules = @($cfg['rules'] | ForEach-Object { [string]$_ })
    }

    $seenRules = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $finalRules = New-Object System.Collections.ArrayList
    $ruleState = @{ PrivateCidrsAdded = $false }

    $addRule = {
        param([string]$Rule)
        $trimmed = $Rule.Trim()
        if ([string]::IsNullOrWhiteSpace($trimmed)) { return }
        if ($seenRules.Add($trimmed)) {
            [void]$finalRules.Add($trimmed)
        }
    }

    $addPrivateCidrs = {
        if (-not $ruleState.PrivateCidrsAdded) {
            foreach ($cidr in @(
                'DOMAIN-SUFFIX,local,DIRECT',
                'DOMAIN-SUFFIX,lan,DIRECT',
                'IP-CIDR,10.0.0.0/8,DIRECT,no-resolve',
                'IP-CIDR,172.16.0.0/12,DIRECT,no-resolve',
                'IP-CIDR,192.168.0.0/16,DIRECT,no-resolve',
                'IP-CIDR,127.0.0.0/8,DIRECT,no-resolve',
                'IP-CIDR,100.64.0.0/10,DIRECT,no-resolve',
                'IP-CIDR,169.254.0.0/16,DIRECT,no-resolve'
            )) {
                & $addRule $cidr
            }
            $ruleState.PrivateCidrsAdded = $true
        }
    }

    # 1. Always reject UDP/QUIC to avoid bypassing TCP proxy rules.
    & $addRule 'NETWORK,udp,REJECT'

    # 2. Always guarantee exit-IP probe domains & Codex/OpenAI core domains hit StaticISP first.
    foreach ($d in $script:CoreCodexIspDomains) {
        & $addRule "DOMAIN,$d,$primaryProxy"
    }
    foreach ($s in $script:CoreCodexIspSuffixes) {
        & $addRule "DOMAIN-SUFFIX,$s,$primaryProxy"
    }
    foreach ($extraIsp in @($Profile['extra_isp_suffixes'])) {
        $norm = Normalize-DomainEntry -Raw ([string]$extraIsp)
        if ($norm) { & $addRule "DOMAIN-SUFFIX,$norm,$primaryProxy" }
    }
    foreach ($extraDirect in @($Profile['extra_direct_suffixes'])) {
        $norm = Normalize-DomainEntry -Raw ([string]$extraDirect) -ForDirect
        if ($norm) { & $addRule "DOMAIN-SUFFIX,$norm,DIRECT" }
    }

    # 3. Preserve user's remaining rules from config.json, gracefully replacing GEOSITE/GEOIP if .dat files are absent.
    $matchRule = $null
    foreach ($r in $existingRules) {
        $trim = $r.Trim()
        if ([string]::IsNullOrWhiteSpace($trim)) { continue }
        if ($trim -match '^MATCH,') {
            $matchRule = $trim
            continue
        }
        if ($trim -match '^(GEOSITE|GEOIP),' -and -not $hasGeoFiles) {
            $geoFallbackApplied = $true
            & $addPrivateCidrs
            continue
        }
        $parts = $trim.Split(',')
        if ($parts.Length -ge 2) {
            $rtype = $parts[0].Trim().ToUpperInvariant()
            $rval = $parts[1].Trim().ToLowerInvariant()
            if ($rtype -eq 'DOMAIN' -and ($script:CoreCodexIspDomains -contains $rval)) { continue }
            if ($rtype -eq 'DOMAIN-SUFFIX' -and ($script:CoreCodexIspSuffixes -contains $rval)) { continue }
        }
        & $addRule $trim
    }

    & $addPrivateCidrs

    if ($matchRule) {
        & $addRule $matchRule
    } elseif (-not [string]::IsNullOrWhiteSpace($relayProxy)) {
        & $addRule "MATCH,$relayProxy"
    } else {
        & $addRule "MATCH,$primaryProxy"
    }

    $cfg['rules'] = @($finalRules.ToArray())

    $jsonText = ($cfg | ConvertTo-Json -Depth 12) + "`n"
    Write-Utf8NoBom -Path $RuntimeConfigPath -Content $jsonText

    return [pscustomobject]@{
        RuntimeConfigPath  = $RuntimeConfigPath
        PrimaryProxy       = $primaryProxy
        RelayProxy         = $relayProxy
        HasGeoFiles        = $hasGeoFiles
        GeoFallbackApplied = $geoFallbackApplied
        RuleCount          = $finalRules.Count
    }
}

function Test-MihomoConfig {
    param(
        [Parameter(Mandatory = $true)][string]$MihomoPath,
        [Parameter(Mandatory = $true)][string]$DataDir,
        [Parameter(Mandatory = $true)][string]$ConfigPath
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $MihomoPath
    $psi.Arguments = "-t -d `"$DataDir`" -f `"$ConfigPath`""
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true

    $proc = [System.Diagnostics.Process]::Start($psi)
    try {
        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
        $stderrTask = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit(15000)) {
            try { $proc.Kill() } catch {}
            throw 'mihomo 配置校验超时（15s）。'
        }
        $outText = ($stdoutTask.GetAwaiter().GetResult() + "`n" + $stderrTask.GetAwaiter().GetResult()).Trim()
        if ($proc.ExitCode -ne 0) {
            # Redact common credential fields in error output before logging/displaying.
            $safeOut = $outText -replace '(?i)(password|uuid|public-key|short-id|secret)\s*[:=]\s*[^\s,"}\]]+', '$1=<REDACTED>'
            throw "mihomo 配置校验未通过（退出码 $($proc.ExitCode)）：`r`n$safeOut"
        }
        return $outText
    } finally {
        $proc.Dispose()
    }
}
