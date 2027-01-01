# ==============================================================================
# Multi-Provider Round-Robin API Key Rotator & Storage Manager
# Compliant with Windows PowerShell 5.1 & round-robin.md specifications.
# ==============================================================================

function Get-GemmaRoundRobinPath {
    $dir = Join-Path $HOME '.gemma'
    if (-not (Test-Path -LiteralPath $dir)) {
        [void](New-Item -ItemType Directory -Path $dir -Force)
    }
    return (Join-Path $dir 'round-robin.json')
}

function Get-GemmaRoundRobinState {
    $path = Get-GemmaRoundRobinPath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        return @{
            providers = @{
                gemini = @(); nvidia = @(); groq = @(); openai = @()
            }
            indices = @{
                gemini = 0; nvidia = 0; groq = 0; openai = 0
            }
            blacklists = @{
                gemini = @{}
                nvidia = @{}
                groq   = @{}
            }
        }
    }
    try {
        $json = Get-Content -LiteralPath $path -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($json)) { throw "Empty round-robin config" }
        $data = $json | ConvertFrom-Json
        
        $providers = @{
            gemini = if ($null -ne $data.providers -and $null -ne $data.providers.gemini) { @($data.providers.gemini | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) } else { @() }
            nvidia = if ($null -ne $data.providers -and $null -ne $data.providers.nvidia) { @($data.providers.nvidia | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) } else { @() }
            groq   = if ($null -ne $data.providers -and $null -ne $data.providers.groq) { @($data.providers.groq | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) } else { @() }
            openai = if ($null -ne $data.providers -and $null -ne $data.providers.openai) { @($data.providers.openai | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) } else { @() }
        }
        
        $indices = @{
            gemini = if ($null -ne $data.indices -and $null -ne $data.indices.gemini) { [int]$data.indices.gemini } else { 0 }
            nvidia = if ($null -ne $data.indices -and $null -ne $data.indices.nvidia) { [int]$data.indices.nvidia } else { 0 }
            groq   = if ($null -ne $data.indices -and $null -ne $data.indices.groq) { [int]$data.indices.groq } else { 0 }
            openai = if ($null -ne $data.indices -and $null -ne $data.indices.openai) { [int]$data.indices.openai } else { 0 }
        }

        return @{
            providers  = $providers
            indices    = $indices
            blacklists = @{ gemini = @{}; nvidia = @{}; groq = @{} }
        }
    } catch {
        return @{
            providers  = @{ gemini = @(); nvidia = @(); groq = @(); openai = @() }
            indices    = @{ gemini = 0; nvidia = 0; groq = 0; openai = 0 }
            blacklists = @{ gemini = @{}; nvidia = @{}; groq = @{} }
        }
    }
}

function Save-GemmaRoundRobinState {
    param([hashtable]$State)
    $path = Get-GemmaRoundRobinPath
    $temporaryPath = "$path.tmp"
    try {
        $dir = Split-Path -Parent $path
        if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
        $payload = [pscustomobject]@{
            providers = $State.providers
            indices   = $State.indices
        }
        $json = $payload | ConvertTo-Json -Depth 10
        [System.IO.File]::WriteAllText($temporaryPath, $json, (New-Object System.Text.UTF8Encoding($false)))
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            [System.IO.File]::Replace($temporaryPath, $path, $null)
        } else {
            [System.IO.File]::Move($temporaryPath, $path)
        }
    } catch {
        Write-Warning ("Could not save API key round-robin state: {0}" -f $_.Exception.Message)
        if (Test-Path -LiteralPath $temporaryPath -PathType Leaf) {
            Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Get-GemmaActiveApiKeys {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('gemini','nvidia','groq','openai')][string]$Provider,
        [string[]]$FallbackEnvKeys = @()
    )

    $state = Get-GemmaRoundRobinState
    $keys = @($state.providers[$Provider])

    # Precedence Rule: if round-robin.json has keys for this provider, ONLY those keys are used.
    if ($keys.Count -gt 0) {
        Set-GemmaProviderKeyIndexFromState -Provider $Provider -State $state -KeyCount $keys.Count
        return $keys
    }

    # Fallback to standard environment keys if json has none configured
    $validEnv = @($FallbackEnvKeys | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($validEnv.Count -gt 0) {
        Set-GemmaProviderKeyIndexFromState -Provider $Provider -State $state -KeyCount $validEnv.Count
    }
    return $validEnv
}

function Set-GemmaProviderKeyIndexFromState {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('gemini','nvidia','groq','openai')][string]$Provider,
        [Parameter(Mandatory = $true)][hashtable]$State,
        [Parameter(Mandatory = $true)][int]$KeyCount
    )
    if ($KeyCount -le 0) { return }
    $index = 0
    if ($null -ne $State.indices -and $State.indices.ContainsKey($Provider)) {
        $index = [int]$State.indices[$Provider]
    }
    $index = (($index % $KeyCount) + $KeyCount) % $KeyCount
    switch ($Provider) {
        'openai' { $script:MiraOpenAIApiKeyIndex = $index }
        'nvidia' { $script:MiraNvidiaApiKeyIndex = $index }
        'gemini' { $script:MiraGeminiApiKeyIndex = $index }
        'groq' { $script:MiraGroqApiKeyIndex = $index }
    }
}

function Set-GemmaRoundRobinIndex {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('gemini','nvidia','groq','openai')][string]$Provider,
        [Parameter(Mandatory = $true)][int]$NextIndex,
        [Parameter(Mandatory = $true)][int]$KeyCount
    )
    if ($KeyCount -le 0) { return }
    $index = (($NextIndex % $KeyCount) + $KeyCount) % $KeyCount
    $state = Get-GemmaRoundRobinState
    $state.indices[$Provider] = $index
    switch ($Provider) {
        'openai' { $script:MiraOpenAIApiKeyIndex = $index }
        'nvidia' { $script:MiraNvidiaApiKeyIndex = $index }
        'gemini' { $script:MiraGeminiApiKeyIndex = $index }
        'groq' { $script:MiraGroqApiKeyIndex = $index }
    }
    Save-GemmaRoundRobinState -State $state
}

function Invoke-GemmaRotateKey {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('gemini','nvidia','groq','openai')][string]$Provider
    )

    $state = Get-GemmaRoundRobinState
    $keys = @($state.providers[$Provider])
    if ($keys.Count -le 1) { return }

    $currentIndex = [int]$state.indices[$Provider]
    $nextIndex = ($currentIndex + 1) % $keys.Count
    $state.indices[$Provider] = $nextIndex
    Save-GemmaRoundRobinState -State $state
}

function Get-GemmaNextApiKey {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('gemini','nvidia','groq','openai')][string]$Provider,
        [string[]]$FallbackEnvKeys = @()
    )

    $state = Get-GemmaRoundRobinState
    $keys = @($state.providers[$Provider])
    if ($keys.Count -eq 0) {
        $validEnv = @($FallbackEnvKeys | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        if ($validEnv.Count -eq 0) { return $null }
        return $validEnv[0]
    }

    $currentIndex = [int]$state.indices[$Provider]
    if ($currentIndex -ge $keys.Count) { $currentIndex = 0 }

    # Find first non-blacklisted key starting from currentIndex
    $blacklists = $state.blacklists[$Provider]
    $now = (Get-Date).Ticks

    for ($i = 0; $i -lt $keys.Count; $i++) {
        $idx = ($currentIndex + $i) % $keys.Count
        $key = $keys[$idx]
        
        # Check blacklist expiry (e.g. 60 seconds timeout)
        $blacklistedUntil = $blacklists[$key]
        if ($null -ne $blacklistedUntil -and $now -lt $blacklistedUntil) {
            continue
        }

        # Update index pointer
        $state.indices[$Provider] = $idx
        Save-GemmaRoundRobinState -State $state
        return $key
    }

    # If all blacklisted, return current anyway
    return $keys[$currentIndex]
}

function Add-GemmaKeyBlacklist {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('gemini','nvidia','groq','openai')][string]$Provider,
        [Parameter(Mandatory = $true)][string]$Key,
        [int]$DurationSeconds = 60
    )
    if ([string]::IsNullOrWhiteSpace($Key)) { return }
    $state = Get-GemmaRoundRobinState
    $until = (Get-Date).AddSeconds($DurationSeconds).Ticks
    $state.blacklists[$Provider][$Key] = $until
}

function Show-GemmaRoundRobinStatus {
    $state = Get-GemmaRoundRobinState
    Write-Host "`n[Multi-Provider Round-Robin API Key Rotator Status]" -ForegroundColor Cyan
    foreach ($prov in @('gemini','nvidia','groq')) {
        $keys = @($state.providers[$prov])
        $idx = [int]$state.indices[$prov]
        Write-Host "  Provider: $prov" -ForegroundColor Yellow
        Write-Host "    Configured Keys Count: $($keys.Count)"
        Write-Host "    Current Index: $idx"
        if ($keys.Count -gt 0) {
            for ($i = 0; $i -lt $keys.Count; $i++) {
                $k = $keys[$i]
                $masked = if ($k.Length -gt 8) { $k.Substring(0, 4) + '...' + $k.Substring($k.Length - 4) } else { '****' }
                $marker = if ($i -eq $idx) { ' --> ACTIVE' } else { '' }
                Write-Host "      [$i] $masked$marker"
            }
        } else {
            Write-Host "      (No keys in round-robin.json; falling back to environment variables)" -ForegroundColor DarkGray
        }
    }
    Write-Host ""
}

