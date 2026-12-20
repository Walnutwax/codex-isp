Set-StrictMode -Version Latest

$script:CodexEnvBeginMarker = '# >>> codex-isp-launcher (managed; do not edit manually) >>>'
$script:CodexEnvEndMarker   = '# <<< codex-isp-launcher <<<'

function Get-CodexHomeDir {
    if (-not [string]::IsNullOrWhiteSpace($env:CODEX_HOME)) {
        return $env:CODEX_HOME.Trim()
    }
    return (Join-Path $env:USERPROFILE '.codex')
}

function Get-CodexEnvPath {
    return (Join-Path (Get-CodexHomeDir) '.env')
}

function Remove-ManagedBlockFromText {
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $normalized = $Text -replace "`r`n", "`n"
    $lines = $normalized -split "`n"
    $out = New-Object System.Collections.ArrayList
    $inside = $false
    foreach ($line in $lines) {
        if ($line.Trim() -eq $script:CodexEnvBeginMarker) {
            $inside = $true
            continue
        }
        if ($inside) {
            if ($line.Trim() -eq $script:CodexEnvEndMarker) {
                $inside = $false
            }
            continue
        }
        [void]$out.Add($line)
    }
    while ($out.Count -gt 0 -and [string]::IsNullOrWhiteSpace($out[$out.Count - 1])) {
        $out.RemoveAt($out.Count - 1)
    }
    if ($out.Count -eq 0) { return '' }
    return ($out.ToArray() -join "`n") + "`n"
}

function Set-ManagedCodexEnv {
    param(
        [Parameter(Mandatory = $true)][string]$ProxyUrl,
        [string]$NoProxy = 'localhost,127.0.0.1,::1'
    )
    $envPath = Get-CodexEnvPath
    $dir = Split-Path -Parent $envPath
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $existing = ''
    if (Test-Path -LiteralPath $envPath) {
        $existing = [System.IO.File]::ReadAllText($envPath, $utf8NoBom)
    }
    $cleaned = Remove-ManagedBlockFromText -Text $existing

    $block = @(
        $script:CodexEnvBeginMarker
        "HTTP_PROXY=$ProxyUrl"
        "HTTPS_PROXY=$ProxyUrl"
        "ALL_PROXY=$ProxyUrl"
        "http_proxy=$ProxyUrl"
        "https_proxy=$ProxyUrl"
        "all_proxy=$ProxyUrl"
        "NO_PROXY=$NoProxy"
        "no_proxy=$NoProxy"
        $script:CodexEnvEndMarker
    ) -join "`n"

    if ([string]::IsNullOrEmpty($cleaned)) {
        $final = $block + "`n"
    } else {
        $final = $cleaned + "`n" + $block + "`n"
    }

    $tempPath = Join-Path $dir ('.env.tmp-' + [guid]::NewGuid().ToString('N'))
    try {
        [System.IO.File]::WriteAllText($tempPath, $final, $utf8NoBom)
        if (Test-Path -LiteralPath $envPath) {
            [System.IO.File]::Replace($tempPath, $envPath, [System.Management.Automation.Language.NullString]::Value)
        } else {
            [System.IO.File]::Move($tempPath, $envPath)
        }
    } finally {
        if (Test-Path -LiteralPath $tempPath) {
            Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
        }
    }
    return $envPath
}

function Clear-ManagedCodexEnv {
    $envPath = Get-CodexEnvPath
    if (-not (Test-Path -LiteralPath $envPath)) {
        return [pscustomobject]@{
            Cleaned = $true
            Changed = $false
            Error   = $null
        }
    }

    try {
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $existing = [System.IO.File]::ReadAllText($envPath, $utf8NoBom)
        if ($existing -notlike "*$($script:CodexEnvBeginMarker)*") {
            return [pscustomobject]@{
                Cleaned = $true
                Changed = $false
                Error   = $null
            }
        }

        $cleaned = Remove-ManagedBlockFromText -Text $existing
        if ([string]::IsNullOrEmpty($cleaned)) {
            Remove-Item -LiteralPath $envPath -Force -ErrorAction Stop
        } else {
            $dir = Split-Path -Parent $envPath
            $tempPath = Join-Path $dir ('.env.tmp-' + [guid]::NewGuid().ToString('N'))
            try {
                [System.IO.File]::WriteAllText($tempPath, $cleaned, $utf8NoBom)
                [System.IO.File]::Replace($tempPath, $envPath, [System.Management.Automation.Language.NullString]::Value)
            } finally {
                if (Test-Path -LiteralPath $tempPath) {
                    Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
                }
            }
        }

        # Confirm marker is actually gone.
        if (Test-Path -LiteralPath $envPath) {
            $after = [System.IO.File]::ReadAllText($envPath, $utf8NoBom)
            if ($after -like "*$($script:CodexEnvBeginMarker)*") {
                return [pscustomobject]@{
                    Cleaned = $false
                    Changed = $false
                    Error   = "清理后 $envPath 中仍检测到托管代理块。"
                }
            }
        }

        return [pscustomobject]@{
            Cleaned = $true
            Changed = $true
            Error   = $null
        }
    } catch {
        return [pscustomobject]@{
            Cleaned = $false
            Changed = $false
            Error   = $_.Exception.Message
        }
    }
}
