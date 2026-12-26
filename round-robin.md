# Multi-Provider API Key Round-Robin & Rotation Architecture . No limit for max api keys candidates in rotation.

This document specifies the production-grade API key round-robin rotation, storage, precedence, and TUI management architecture for multi-provider AI agents supporting **Gemini**, **Nvidia**, and **Groq**.

---

## 1. Core Policy & Rotation Rules

1. **Always-Rotate Turn Policy:** The active API key for a provider rotates to the next key index in the pool at the start of every single user turn/request, **regardless of whether the previous turn succeeded or failed**.
2. **Precedence Rule:** 
   - If `%USERPROFILE%\.gemma\round-robin.json` exists and contains configured keys for a given provider, **only those keys are used**, completely overriding and ignoring environment variables (`GEMINI_API_KEY`, `GEMINI_API_KEYS`, `NVIDIA_API_KEY`, `GROQ_API_KEY`, etc.).
   - If `round-robin.json` does not exist or has zero keys for that provider, the agent falls back to standard environment variables.
3. **Error Failover & Blacklisting:** If an active key encounters rate limits (`429`), authentication errors (`401`, `403`), or server faults (`5xx`), it is temporarily blacklisted and the rotation engine immediately fails over to the next healthy key in the provider's pool.

---

## 2. Storage Schema (`%USERPROFILE%\.gemma\round-robin.json`)

The state file is stored at `$HOME\.gemma\round-robin.json`:

```json
{
  "providers": {
    "gemini": [
      "AIzaSyA...",
      "AIzaSyB..."
    ],
    "nvidia": [
      "nvapi-1...",
      "nvapi-2..."
    ],
    "groq": [
      "gsk_abc...",
      "gsk_xyz..."
    ]
  },
  "indices": {
    "gemini": 0,
    "nvidia": 1,
    "groq": 0
  }
}
```

---

## 3. TUI Slash Command & Tab Completion (`/auth round-robin`)

- **Command Syntax:** `/auth round-robin [gemini|nvidia|groq]`
- **Tab Completion:** The agent shell registers tab completion for `/auth round-robin` supporting arguments: `gemini`, `nvidia`, `groq`.
- **Interactive Wizard Flow:**
  1. If provider is omitted (`/auth round-robin`), present an interactive prompt: `Select provider (gemini, nvidia, groq):`.
  2. Prompt the user for the API key string.
  3. Validate, append to `%USERPROFILE%\.gemma\round-robin.json` under the specified provider, and save atomically.
  4. Display success confirmation with masked key hints (`abcd...wxyz`).

---

## 4. Complete PowerShell Implementation Snippet

```powershell
# ==============================================================================
# MULTI-PROVIDER ROUND-ROBIN API KEY ROTATION & STORAGE ENGINE
# Providers: gemini, nvidia, groq
# Storage: %USERPROFILE%\.gemma\round-robin.json
# Policy: Always rotate after each turn (success or fail) + Failover blacklisting
# ==============================================================================

$script:GemmaHome = Join-Path $HOME ".gemma"
$script:RoundRobinConfigPath = Join-Path $script:GemmaHome "round-robin.json"

if (-not (Test-Path -LiteralPath $script:GemmaHome)) {
    [void][System.IO.Directory]::CreateDirectory($script:GemmaHome)
}

function Load-RoundRobinState {
    if (Test-Path -LiteralPath $script:RoundRobinConfigPath) {
        try {
            $json = Get-Content -LiteralPath $script:RoundRobinConfigPath -Raw -Encoding UTF8
            $data = $json | ConvertFrom-Json
            if ($data -and $data.providers) {
                return $data
            }
        }
        catch {
            Write-Host "Warning: Could not parse round-robin.json: $($_.Exception.Message)" -ForegroundColor DarkYellow
        }
    }
    return [PSCustomObject]@{
        providers = [PSCustomObject]@{
            gemini = @()
            nvidia = @()
            groq   = @()
        }
        indices = [PSCustomObject]@{
            gemini = 0
            nvidia = 0
            groq   = 0
        }
    }
}

function Save-RoundRobinState {
    param([Parameter(Mandatory = $true)]$State)
    $json = $State | ConvertTo-Json -Depth 10
    [System.IO.File]::WriteAllText($script:RoundRobinConfigPath, $json, [System.Text.UTF8Encoding]::new($false))
}

function Initialize-ProviderKeyPool {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('gemini', 'nvidia', 'groq')]
        [string]$Provider
    )

    $state = Load-RoundRobinState
    $keys = New-Object System.Collections.Generic.List[string]
    $useJsonOnly = $false

    # Check round-robin.json first (Precedence rule)
    if ($state.providers.$Provider -and $state.providers.$Provider.Count -gt 0) {
        foreach ($k in $state.providers.$Provider) {
            $t = ([string]$k).Trim()
            if (-not [string]::IsNullOrWhiteSpace($t) -and -not $keys.Contains($t)) {
                $keys.Add($t)
            }
        }
        if ($keys.Count -gt 0) {
            $useJsonOnly = $true
        }
    }

    # If round-robin.json has no keys for this provider, fall back to environment variables
    if (-not $useJsonOnly) {
        $envVars = switch ($Provider) {
            'gemini' { @('GEMINI_API_KEYS', 'GEMINI_API_KEY', 'GOOGLE_API_KEY') }
            'nvidia' { @('NVIDIA_API_KEYS', 'NVIDIA_API_KEY') }
            'groq'   { @('GROQ_API_KEYS', 'GROQ_API_KEY') }
        }
        foreach ($envVar in $envVars) {
            $val = [Environment]::GetEnvironmentVariable($envVar)
            if (-not [string]::IsNullOrWhiteSpace($val)) {
                foreach ($part in ($val -split "[,;\r\n]+")) {
                    $t = $part.Trim()
                    if (-not [string]::IsNullOrWhiteSpace($t) -and -not $keys.Contains($t)) {
                        $keys.Add($t)
                    }
                }
            }
        }
    }

    $currentIndex = 0
    if ($state.indices.$Provider -ne $null) {
        $currentIndex = [int]$state.indices.$Provider
    }
    if ($currentIndex -lt 0 -or $currentIndex -ge $keys.Count) {
        $currentIndex = 0
    }

    return [PSCustomObject]@{
        Provider    = $Provider
        Keys        = $keys.ToArray()
        Index       = $currentIndex
        TurnCounter = 0
        LastUsedIndex = -1
        LastUsedKey = $null
        BadKeys     = @{}
        UseJsonOnly = $useJsonOnly
    }
}

function Get-NextTurnApiKey {
    param(
        [Parameter(Mandatory = $true)]
        $Pool
    )

    if ($Pool.Keys.Count -eq 0) {
        throw "No API keys configured for provider '$($Pool.Provider)'. Use /auth round-robin $($Pool.Provider) to add keys."
    }

    $Pool.TurnCounter = [int]$Pool.TurnCounter + 1
    $count = $Pool.Keys.Count
    $idx = [int]$Pool.Index % $count
    $Pool.Index = ($idx + 1) % $count # Always rotate after each turn (success or fail)
    $Pool.LastUsedIndex = $idx
    $Pool.LastUsedKey = $Pool.Keys[$idx]

    # Persist updated index back to round-robin.json if backed by JSON storage
    if ($Pool.UseJsonOnly) {
        $state = Load-RoundRobinState
        $state.indices.$($Pool.Provider) = $Pool.Index
        Save-RoundRobinState -State $state
    }

    return [PSCustomObject]@{
        Key   = $Pool.LastUsedKey
        Index = $idx
        Count = $count
    }
}

function Get-FailoverApiKey {
    param(
        [Parameter(Mandatory = $true)]
        $Pool,
        [string]$CurrentKey = "",
        [int]$StatusCode = 0
    )

    if (-not [string]::IsNullOrWhiteSpace($CurrentKey) -and ($StatusCode -eq 401 -or $StatusCode -eq 403 -or $StatusCode -eq 429 -or $StatusCode -ge 500)) {
        $Pool.BadKeys[$CurrentKey] = [DateTime]::UtcNow
    }

    $count = $Pool.Keys.Count
    $startIdx = ([int]$Pool.LastUsedIndex + 1) % $count
    for ($offset = 0; $offset -lt $count; $offset++) {
        $candidateIdx = ($startIdx + $offset) % $count
        $candidateKey = $Pool.Keys[$candidateIdx]
        if ($count -eq 1 -or -not $Pool.BadKeys.ContainsKey($candidateKey)) {
            $Pool.Index = ($candidateIdx + 1) % $count
            $Pool.LastUsedIndex = $candidateIdx
            $Pool.LastUsedKey = $candidateKey
            return [PSCustomObject]@{
                Key   = $candidateKey
                Index = $candidateIdx
                Count = $count
            }
        }
    }

    $Pool.BadKeys.Clear()
    return Get-NextTurnApiKey -Pool $Pool
}

function Invoke-AuthRoundRobinWizard {
    param([string]$Provider = "")

    if ([string]::IsNullOrWhiteSpace($Provider)) {
        Write-Host "Select provider:" -ForegroundColor Cyan
        Write-Host "  1) gemini"
        Write-Host "  2) nvidia"
        Write-Host "  3) groq"
        $choice = Read-Host "Choice (1-3 or name)"
        $Provider = switch ($choice.Trim().ToLower()) {
            { $_ -eq '1' -or $_ -eq 'gemini' } { 'gemini' }
            { $_ -eq '2' -or $_ -eq 'nvidia' } { 'nvidia' }
            { $_ -eq '3' -or $_ -eq 'groq' } { 'groq' }
            default { 'gemini' }
        }
    }
    elseif ($Provider -notin @('gemini', 'nvidia', 'groq')) {
        Write-Host "Error: Invalid provider '$Provider'. Must be gemini, nvidia, or groq." -ForegroundColor Red
        return
    }

    $apiKey = Read-Host "Enter API key for $Provider"
    if ([string]::IsNullOrWhiteSpace($apiKey)) {
        Write-Host "Cancelled or empty key." -ForegroundColor Yellow
        return
    }
    $trimmedKey = $apiKey.Trim()

    $state = Load-RoundRobinState
    if ($null -eq $state.providers.$Provider) {
        $state.providers | Add-Member -NotePropertyName $Provider -NotePropertyValue @() -Force
    }

    $list = [System.Collections.Generic.List[string]]@()
    foreach ($k in $state.providers.$Provider) {
        if (-not $list.Contains($k)) { $list.Add($k) }
    }
    if (-not $list.Contains($trimmedKey)) {
        $list.Add($trimmedKey)
    }
    $state.providers.$Provider = $list.ToArray()

    Save-RoundRobinState -State $state
    Write-Host "Successfully added API key for '$Provider' to $script:RoundRobinConfigPath" -ForegroundColor Green
}
```