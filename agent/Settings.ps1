function Invoke-GemmaOneShotCommand {
    param([string]$Argument = '',[System.Collections.ArrayList]$Contents)

    $value = $Argument.Trim().ToLowerInvariant()
    if (-not $value) {
        Write-Host ("[One-shot session mode: {0}]" -f $(if ($script:NoSession) { 'ON' } else { 'OFF' })) -ForegroundColor Cyan
        Write-Host 'Usage: .oneshot on | .oneshot off' -ForegroundColor DarkGray
        return
    }
    if ($value -notin @('on','off')) {
        Write-Host 'Usage: .oneshot on | .oneshot off' -ForegroundColor Yellow
        return
    }

    $script:NoSession = ($value -eq 'on')
    if ($script:NoSession -and $null -ne $Contents) { $Contents.Clear() }
    Write-Host ("[One-shot session mode: {0}]" -f $(if ($script:NoSession) { 'ON' } else { 'OFF' })) -ForegroundColor $(if ($script:NoSession) { 'Green' } else { 'Yellow' })
}

function Invoke-GemmaStreamingCommand {
    param([string]$Argument = '')

    $value = $Argument.Trim().ToLowerInvariant()
    if (-not $value) {
        Write-Host "[Response streaming: $($script:StreamingMode.ToUpperInvariant())]" -ForegroundColor Cyan
        Write-Host 'Usage: .streaming line | .streaming delta | .streaming off' -ForegroundColor DarkGray
        return
    }
    if ($value -notin @('line','delta','off')) {
        Write-Host 'Usage: .streaming line | .streaming delta | .streaming off' -ForegroundColor Yellow
        return
    }

    $script:StreamingMode = $value
    $color = if ($value -eq 'off') { 'Yellow' } else { 'Green' }
    Write-Host "[Response streaming set to: $($value.ToUpperInvariant())]" -ForegroundColor $color
}

function Invoke-GemmaEffortCommand {
    param([string]$Argument = '')
    $value = $Argument.Trim().ToLowerInvariant()
    if (-not $value) {
        $activeEffort = Get-GemmaEffortStatusText -Provider $script:Provider -Model $script:MODEL
        Write-Host "[Shared effort: $script:Effort]" -ForegroundColor Cyan
        Write-Host "[Active request: $activeEffort]" -ForegroundColor DarkGray
        Write-Host 'Usage: .effort low | .effort medium | .effort high' -ForegroundColor DarkGray
        return
    }
    if ($value -notin @('low','medium','high')) {
        Write-Host 'Usage: .effort low | .effort medium | .effort high' -ForegroundColor Yellow
        return
    }
    $script:Effort = $value
    $activeEffort = Get-GemmaEffortStatusText -Provider $script:Provider -Model $script:MODEL
    Write-Host "[Shared effort set to: $script:Effort | active request: $activeEffort]" -ForegroundColor Green
}

function Get-GemmaSystemPromptNames {
    $names = New-Object 'System.Collections.Generic.List[string]'
    [void]$names.Add('default')
    if (Test-Path -LiteralPath $script:GemmaPromptDirectory -PathType Container) {
        foreach ($file in @(Get-ChildItem -LiteralPath $script:GemmaPromptDirectory -Filter '*.md' -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
            $name = [System.IO.Path]::GetFileNameWithoutExtension($file.Name)
            if ([string]::IsNullOrWhiteSpace($name)) { continue }
            $alreadyPresent = $false
            foreach ($existingName in $names) {
                if ($existingName -ieq $name) { $alreadyPresent = $true; break }
            }
            if (-not $alreadyPresent) { [void]$names.Add($name) }
        }
    }
    return @($names.ToArray())
}

function Invoke-GemmaSystemPromptCommand {
    param([string]$Argument = '')

    $value = $Argument.Trim()
    $available = @(Get-GemmaSystemPromptNames)

    if ([string]::IsNullOrWhiteSpace($value)) {
        Write-Host ("[System prompt: {0}]" -f $script:ActiveSystemPromptName) -ForegroundColor Cyan
        Write-Host ("Available presets: " + ($available -join ', ')) -ForegroundColor DarkGray
        Write-Host 'Usage: .sysprompt <name> | .sysprompt default' -ForegroundColor DarkGray
        return
    }

    if ($value -ieq 'default') {
        $SystemInstruction.parts[0].text = Get-GemmaSystemPromptText -BasePrompt $GEMMA_DEFAULT_SYSTEM_PROMPT
        $script:ActiveSystemPromptName = 'default'
        Write-Host '[System prompt reset to default.]' -ForegroundColor Green
        return
    }

    if ($value -notmatch '^[a-zA-Z0-9_-]+$') {
        Write-Host 'Invalid preset name. Use .sysprompt to list available presets.' -ForegroundColor Yellow
        return
    }

    $promptPath = Join-Path $script:GemmaPromptDirectory ($value + '.md')
    if (-not (Test-Path -LiteralPath $promptPath -PathType Leaf)) {
        Write-Host ("Unknown system prompt '{0}'. Available: {1}" -f $value,($available -join ', ')) -ForegroundColor Yellow
        return
    }

    try {
        $promptText = Get-Content -LiteralPath $promptPath -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($promptText)) {
            Write-Host ("System prompt '{0}' is empty; active prompt unchanged." -f $value) -ForegroundColor Yellow
            return
        }
        $SystemInstruction.parts[0].text = Get-GemmaSystemPromptText -BasePrompt ($promptText.Trim())
        $script:ActiveSystemPromptName = [System.IO.Path]::GetFileNameWithoutExtension($promptPath)
        Write-Host ("[System prompt switched to: {0}]" -f $script:ActiveSystemPromptName) -ForegroundColor Green
    } catch {
        Write-Host ("[Could not load system prompt: {0}]" -f $_.Exception.Message) -ForegroundColor Red
    }
}


function Add-GemmaUsageRecord {
    param(
        [Parameter(Mandatory=$true)][ValidateSet('openai','gemini','antigravity','groq','nvidia','opencode','proxy')][string]$Provider,
        [Parameter(Mandatory=$true)][string]$Model,
        [bool]$Succeeded = $true,
        [int]$InputTokens = 0,
        [int]$OutputTokens = 0,
        [int]$HttpAttempts = 0,
        [int]$KeyIndex = -1,
        [int]$KeyCount = 0,
        [int[]]$KeySlotsTried = @(),
        [hashtable]$RateLimitHeaders = $null,
        [string]$RequestId = '',
        [int]$HttpStatus = 0,
        [string]$ErrorCode = '',
        [string]$ErrorMessage = ''
    )

    if ($null -eq $script:GemmaUsageStats) {
        $script:GemmaUsageStats = @{
            StartedAt = Get-Date
            Requests = 0
            SuccessfulRequests = 0
            FailedRequests = 0
            HttpAttempts = 0
            InputTokens = 0
            OutputTokens = 0
            ByProvider = @{}
            LastRequest = $null
            ProviderRateLimits = @{}
            OpenAIRateLimits = @{}
        }
    }

    $stats = $script:GemmaUsageStats
    if ($null -eq $stats.ProviderRateLimits) {
        $stats.ProviderRateLimits = @{}
        if ($null -ne $stats.OpenAIRateLimits -and $stats.OpenAIRateLimits.Count -gt 0) {
            $stats.ProviderRateLimits['openai'] = $stats.OpenAIRateLimits
        }
    }

    $inputCount = [Math]::Max(0,$InputTokens)
    $outputCount = [Math]::Max(0,$OutputTokens)
    $attemptCount = [Math]::Max(0,$HttpAttempts)
    $providerName = $Provider.ToLowerInvariant()

    $stats.Requests = [int]$stats.Requests + 1
    $stats.HttpAttempts = [int]$stats.HttpAttempts + $attemptCount
    $stats.InputTokens = [int64]$stats.InputTokens + $inputCount
    $stats.OutputTokens = [int64]$stats.OutputTokens + $outputCount
    if ($Succeeded) {
        $stats.SuccessfulRequests = [int]$stats.SuccessfulRequests + 1
    } else {
        $stats.FailedRequests = [int]$stats.FailedRequests + 1
    }

    if (-not $stats.ByProvider.ContainsKey($providerName)) {
        $stats.ByProvider[$providerName] = @{
            Requests = 0
            SuccessfulRequests = 0
            FailedRequests = 0
            InputTokens = 0
            OutputTokens = 0
        }
    }
    $providerStats = $stats.ByProvider[$providerName]
    $providerStats.Requests = [int]$providerStats.Requests + 1
    $providerStats.InputTokens = [int64]$providerStats.InputTokens + $inputCount
    $providerStats.OutputTokens = [int64]$providerStats.OutputTokens + $outputCount
    if ($Succeeded) {
        $providerStats.SuccessfulRequests = [int]$providerStats.SuccessfulRequests + 1
    } else {
        $providerStats.FailedRequests = [int]$providerStats.FailedRequests + 1
    }

    $keySlot = $null
    if ($KeyIndex -ge 0) { $keySlot = $KeyIndex + 1 }
    $stats.LastRequest = [pscustomobject]@{
        At = Get-Date
        Provider = $providerName
        Model = $Model
        Status = if ($Succeeded) { 'completed' } else { 'failed' }
        InputTokens = $inputCount
        OutputTokens = $outputCount
        HttpAttempts = $attemptCount
        KeySlot = $keySlot
        KeyCount = [Math]::Max(0,$KeyCount)
        KeySlotsTried = @($KeySlotsTried)
        HttpStatus = $HttpStatus
        RequestId = $RequestId
        ErrorCode = $ErrorCode
        ErrorMessage = $ErrorMessage
    }

    if ($null -ne $RateLimitHeaders -and $RateLimitHeaders.Count -gt 0) {
        $rateSnapshot = @{}
        foreach ($headerName in $RateLimitHeaders.Keys) {
            $rateSnapshot[[string]$headerName] = [string]$RateLimitHeaders[$headerName]
        }
        $stats.ProviderRateLimits[$providerName] = $rateSnapshot
        # Keep the old field as a compatibility alias for existing diagnostics.
        if ($providerName -eq 'openai') { $stats.OpenAIRateLimits = $rateSnapshot }
    }
}

function Invoke-GemmaUsageCommand {
    $stats = $script:GemmaUsageStats
    if ($null -eq $stats) {
        $stats = @{
            StartedAt = Get-Date
            Requests = 0
            SuccessfulRequests = 0
            FailedRequests = 0
            HttpAttempts = 0
            InputTokens = 0
            OutputTokens = 0
            ByProvider = @{}
            LastRequest = $null
            ProviderRateLimits = @{}
            OpenAIRateLimits = @{}
        }
    }
    if ($null -eq $stats.ProviderRateLimits) {
        $stats.ProviderRateLimits = @{}
        if ($null -ne $stats.OpenAIRateLimits -and $stats.OpenAIRateLimits.Count -gt 0) {
            $stats.ProviderRateLimits['openai'] = $stats.OpenAIRateLimits
        }
    }

    $activeProvider = ([string]$script:Provider).Trim().ToLowerInvariant()
    $activeModel = [string]$script:MODEL
    $providerLabel = switch ($activeProvider) {
        'openai' { 'OpenAI' }
        'gemini' { 'Google AI Studio API' }
        'antigravity' { 'Antigravity' }
        'groq' { 'Groq' }
        'nvidia' { 'NVIDIA NIM' }
        'opencode' { 'OpenCode' }
        'proxy' { 'Local Proxy' }
        default { if ($activeProvider) { $activeProvider } else { 'Unknown provider' } }
    }

    $totalTokens = [int64]$stats.InputTokens + [int64]$stats.OutputTokens
    $startedAt = [DateTime]$stats.StartedAt
    Write-Host ''
    Write-Host ("Session usage since {0}" -f $startedAt.ToString('yyyy-MM-dd HH:mm:ss')) -ForegroundColor Cyan
    Write-Host ("Active model: {0} | {1}" -f $providerLabel,$activeModel) -ForegroundColor Cyan
    Write-Host ("Requests: {0} total | {1} completed | {2} failed | {3} HTTP attempts" -f
        $stats.Requests,$stats.SuccessfulRequests,$stats.FailedRequests,$stats.HttpAttempts) -ForegroundColor Gray
    Write-Host ("Tokens: {0:N0} input | {1:N0} output | {2:N0} total" -f
        $stats.InputTokens,$stats.OutputTokens,$totalTokens) -ForegroundColor Gray

    if ($stats.ByProvider.Count -gt 0) {
        Write-Host 'By provider:' -ForegroundColor DarkGray
        foreach ($providerName in @($stats.ByProvider.Keys | Sort-Object)) {
            $providerStats = $stats.ByProvider[$providerName]
            $providerTotal = [int64]$providerStats.InputTokens + [int64]$providerStats.OutputTokens
            Write-Host ("  {0}: {1} requests ({2} failed) | {3:N0} in / {4:N0} out / {5:N0} total" -f
                $providerName,$providerStats.Requests,$providerStats.FailedRequests,
                $providerStats.InputTokens,$providerStats.OutputTokens,$providerTotal) -ForegroundColor Gray
        }
    }

    if ($null -ne $stats.LastRequest) {
        $last = $stats.LastRequest
        $keyText = ''
        if ($last.Provider -in @('openai','gemini','groq') -and $last.KeyCount -gt 0) {
            $triedText = ''
            if (@($last.KeySlotsTried).Count -gt 0) {
                $triedText = ' (tried ' + ((@($last.KeySlotsTried) | ForEach-Object { [string]$_ }) -join ',') + ')'
            }
            $keyText = " | key slot $($last.KeySlot)/$($last.KeyCount)$triedText"
        }
        Write-Host ("Last request: {0}/{1} | {2} | {3} | HTTP {4} | {5} attempts{6}" -f
            $last.Provider,$last.Model,$last.Status,$last.At.ToString('HH:mm:ss'),
            $last.HttpStatus,$last.HttpAttempts,$keyText) -ForegroundColor DarkGray
        if (-not [string]::IsNullOrWhiteSpace([string]$last.RequestId)) {
            Write-Host ("Request ID: {0}" -f $last.RequestId) -ForegroundColor DarkGray
        }
        if ($last.Status -eq 'failed' -and (-not [string]::IsNullOrWhiteSpace([string]$last.ErrorCode) -or -not [string]::IsNullOrWhiteSpace([string]$last.ErrorMessage))) {
            $failureText = [string]$last.ErrorMessage
            if ($failureText.Length -gt 240) { $failureText = $failureText.Substring(0,237) + '...' }
            if (-not [string]::IsNullOrWhiteSpace([string]$last.ErrorCode)) {
                Write-Host ("Failure [{0}]: {1}" -f $last.ErrorCode,$failureText) -ForegroundColor Yellow
            } else {
                Write-Host ("Failure: {0}" -f $failureText) -ForegroundColor Yellow
            }
        }
        Write-Host ("Last request tokens: {0:N0} input | {1:N0} output" -f $last.InputTokens,$last.OutputTokens) -ForegroundColor DarkGray
    } else {
        Write-Host 'No provider requests recorded in this session yet.' -ForegroundColor DarkGray
    }

    switch ($activeProvider) {
        'openai' {
            $activeKeys = @(Get-GemmaOpenAIApiKeys)
            $nextKeyIndex = 0
            if ($null -ne $script:GemmaOpenAIApiKeyIndex -and $activeKeys.Count -gt 0) {
                $nextKeyIndex = [int]$script:GemmaOpenAIApiKeyIndex % $activeKeys.Count
            }
            if ($activeKeys.Count -gt 0) {
                Write-Host ("OpenAI key candidates: {0} configured | next slot {1}/{2}" -f
                    $activeKeys.Count,($nextKeyIndex + 1),$activeKeys.Count) -ForegroundColor DarkGray
            } else {
                Write-Host 'OpenAI key candidates: none configured.' -ForegroundColor DarkGray
            }
        }
        'groq' {
            $activeKeys = @(Get-GroqApiKeys)
            $nextKeyIndex = 0
            if ($null -ne $script:GemmaGroqApiKeyIndex -and $activeKeys.Count -gt 0) {
                $nextKeyIndex = [int]$script:GemmaGroqApiKeyIndex % $activeKeys.Count
            }
            if ($activeKeys.Count -gt 0) {
                Write-Host ("Groq API key candidates: {0} configured | next slot {1}/{2}" -f $activeKeys.Count,($nextKeyIndex + 1),$activeKeys.Count) -ForegroundColor DarkGray
            } else {
                Write-Host 'Groq API key candidates: none configured.' -ForegroundColor DarkGray
            }
        }
        'nvidia' {
            $activeKeys = @()
            if (Get-Command Get-NvidiaApiKeys -ErrorAction SilentlyContinue) { $activeKeys = @(Get-NvidiaApiKeys) }
            $nextKeyIndex = 0
            if ($null -ne $script:GemmaNvidiaApiKeyIndex -and $activeKeys.Count -gt 0) {
                $nextKeyIndex = [int]$script:GemmaNvidiaApiKeyIndex % $activeKeys.Count
            }
            if ($activeKeys.Count -gt 0) {
                Write-Host ("NVIDIA API key candidates: {0} configured | next slot {1}/{2}" -f $activeKeys.Count,($nextKeyIndex + 1),$activeKeys.Count) -ForegroundColor DarkGray
            } else {
                Write-Host 'NVIDIA API key candidates: none configured.' -ForegroundColor DarkGray
            }
        }
        'opencode' {
            $openCodeUrl = ''
            if (Get-Command Get-GemmaOpenCodeServerUrl -ErrorAction SilentlyContinue) { $openCodeUrl = [string](Get-GemmaOpenCodeServerUrl) }
            if ($openCodeUrl) {
                Write-Host ("OpenCode server: {0}" -f $openCodeUrl) -ForegroundColor DarkGray
            } else {
                Write-Host 'OpenCode server: not found (set the existing MIRA_OPENCODE_SERVER_URL environment variable or start OpenCode locally).' -ForegroundColor Yellow
            }
        }
        'proxy' {
            $proxyClientUrl = ''
            if (Get-Command Get-GemmaProxyClientBaseUrl -ErrorAction SilentlyContinue) { $proxyClientUrl = [string](Get-GemmaProxyClientBaseUrl) }
            Write-Host ("Local proxy endpoint: {0}" -f $proxyClientUrl) -ForegroundColor DarkGray
        }
        'gemini' {
            $activeKeys = @(Get-GeminiApiKeys)
            $nextKeyIndex = 0
            if ($null -ne $script:GemmaGeminiApiKeyIndex -and $activeKeys.Count -gt 0) {
                $nextKeyIndex = [int]$script:GemmaGeminiApiKeyIndex % $activeKeys.Count
            }
            if ($activeKeys.Count -gt 0) {
                Write-Host ("Google AI Studio API key candidates: {0} configured | next slot {1}/{2}" -f
                    $activeKeys.Count,($nextKeyIndex + 1),$activeKeys.Count) -ForegroundColor DarkGray
            } else {
                Write-Host 'Google AI Studio API key candidates: none configured.' -ForegroundColor DarkGray
            }
        }
        'antigravity' {
            try {
                $tokenPath = Get-AntigravityTokenPath
                if (Test-Path -LiteralPath $tokenPath -PathType Leaf) {
                    Write-Host 'Antigravity OAuth: saved token file found (validity not checked; no refresh or probe).' -ForegroundColor DarkGray
                } else {
                    Write-Host 'Antigravity OAuth: not signed in (no saved token file).' -ForegroundColor Yellow
                }
            } catch {
                Write-Host 'Antigravity OAuth: could not inspect local token status.' -ForegroundColor Yellow
            }
        }
        default {
            Write-Host ("No credential diagnostics are defined for provider '{0}'." -f $activeProvider) -ForegroundColor DarkGray
        }
    }

    $limits = @{}
    if ($null -ne $stats.ProviderRateLimits -and $stats.ProviderRateLimits.ContainsKey($activeProvider)) {
        $limits = $stats.ProviderRateLimits[$activeProvider]
    } elseif ($activeProvider -eq 'openai' -and $null -ne $stats.OpenAIRateLimits) {
        $limits = $stats.OpenAIRateLimits
    }
    if ($null -ne $limits -and $limits.Count -gt 0) {
        Write-Host ("Last observed {0} rate-limit/response headers:" -f $providerLabel) -ForegroundColor DarkGray
        foreach ($headerName in @($limits.Keys | Sort-Object)) {
            Write-Host ("  {0}: {1}" -f $headerName,$limits[$headerName]) -ForegroundColor Gray
        }
    } else {
        Write-Host ("{0} rate-limit headers: not observed yet (no probe request is sent)." -f $providerLabel) -ForegroundColor DarkGray
    }

    Write-Host 'Chat/model calls only. Token totals use provider-reported usage; rate-limit headers appear only when returned. .usage sends no API request.' -ForegroundColor DarkGray
}

function Sync-GemmaConfig {
    if ($null -eq $script:GemmaConfig) { $script:GemmaConfig = @{} }
    $script:GemmaConfig.Provider = [string]$script:Provider
    $script:GemmaConfig.Model = [string]$script:MODEL
    $script:GemmaConfig.Effort = [string]$script:Effort
    $script:GemmaConfig.Permission = [string]$script:ExecutionPermission
    $script:GemmaConfig.Grounding = [bool]$script:GoogleSearchGrounding
    $script:GemmaConfig.Streaming = [string]$script:StreamingMode
    $script:GemmaConfig.Verbose = [bool]$script:VerboseOutput
    $script:GemmaConfig.CommandPrefix = [string]$script:CommandPrefixMode
    $script:GemmaConfig.ChatMode = [string]$script:ChatMode
    $script:GemmaConfig.ToolHistory = [string]$script:ToolHistoryMode
    $script:GemmaConfig.ThinkingFold = [string]$script:ThinkingFoldMode
    $script:GemmaConfig.Agent = [string]$script:ActiveAgentName
    $script:GemmaConfig.NoSession = [bool]$script:NoSession
    try {
        if ($script:GemmaSettingsPath) {
            $settingsDirectory = [IO.Path]::GetDirectoryName([string]$script:GemmaSettingsPath)
            if ($settingsDirectory) { [void][IO.Directory]::CreateDirectory($settingsDirectory) }
            ($script:GemmaConfig | ConvertTo-Json -Depth 4) | Set-Content -LiteralPath ([string]$script:GemmaSettingsPath) -Encoding UTF8
        }
    } catch {}
}

function Invoke-GemmaCmdStyleCommand {
    param([string]$Argument = '')
    $value = ([string]$Argument).Trim().ToLowerInvariant()
    if (-not $value) { Write-Host "[Command prefix: $($script:CommandPrefixMode)] (dot | slash | both)" -ForegroundColor Cyan; return }
    if ($value -notin @('dot', 'slash', 'both')) { Write-Host 'Usage: .cmdstyle dot | slash | both' -ForegroundColor Yellow; return }
    $script:CommandPrefixMode = $value
    Sync-GemmaConfig
    Write-Host "[Command prefix set to: $value]" -ForegroundColor Green
}

function Invoke-GemmaChatModeCommand {
    param([string]$Argument = '')
    $value = ([string]$Argument).Trim().ToLowerInvariant()
    if (-not $value) { Write-Host "[Chat mode: $($script:ChatMode)] (agent | chat | plan)" -ForegroundColor Cyan; return }
    if ($value -notin @('agent', 'chat', 'plan')) { Write-Host 'Usage: .chat agent | chat | plan' -ForegroundColor Yellow; return }
    $script:ChatMode = $value
    Sync-GemmaConfig
    Write-Host "[Chat mode set to: $value]" -ForegroundColor Green
}

function Invoke-GemmaToolHistoryCommand {
    param([string]$Argument = '')
    $value = ([string]$Argument).Trim().ToLowerInvariant()
    if (-not $value) { Write-Host "[Tool history: $($script:ToolHistoryMode)] (exclude | prune | keep)" -ForegroundColor Cyan; return }
    if ($value -notin @('exclude', 'prune', 'keep')) { Write-Host 'Usage: .toolhistory exclude | prune | keep' -ForegroundColor Yellow; return }
    $script:ToolHistoryMode = $value
    Sync-GemmaConfig
    Write-Host "[Tool history set to: $value]" -ForegroundColor Green
}

function Invoke-GemmaThinkingCommand {
    param([string]$Argument = '')
    $value = ([string]$Argument).Trim().ToLowerInvariant()
    if (-not $value) { Write-Host "[Thinking fold: $($script:ThinkingFoldMode)] (collapsed | live | off)" -ForegroundColor Cyan; return }
    if ($value -notin @('collapsed', 'live', 'off')) { Write-Host 'Usage: .thinking collapsed | live | off' -ForegroundColor Yellow; return }
    $script:ThinkingFoldMode = $value
    Sync-GemmaConfig
    Write-Host "[Thinking fold set to: $value]" -ForegroundColor Green
}

function Invoke-GemmaAgentCommand {
    param([string]$Argument = '')
    $value = ([string]$Argument).Trim().ToLowerInvariant()
    $registry = Get-GemmaAgentRegistry
    if (-not $value -or $value -eq 'list') {
        Write-Host ("[Agents: {0}] active={1}" -f (($registry.Values | Sort-Object Name | ForEach-Object { $_.Name + '(' + $_.Mode + ')' }) -join ', '), $script:ActiveAgentName) -ForegroundColor Cyan
        Write-Host 'Usage: .agent <name> | .agent reload' -ForegroundColor DarkGray
        return
    }
    if ($value -eq 'reload') { [void](Get-GemmaAgentRegistry -Refresh); Write-Host '[Agent registry reloaded.]' -ForegroundColor Green; return }
    [void](Set-GemmaActiveAgent -Name $value)
    Sync-GemmaConfig
}

function Invoke-GemmaSettingsCommand {
    param([string]$Argument = '')
    Sync-GemmaConfig
    $parts = @(([string]$Argument).Trim() -split '\s+' | Where-Object { $_ })
    if ($parts.Count -ge 2) {
        $key = $parts[0].ToLowerInvariant(); $val = $parts[1]
        switch ($key) {
            'cmdstyle' { Invoke-GemmaCmdStyleCommand -Argument $val }
            'chat' { Invoke-GemmaChatModeCommand -Argument $val }
            'toolhistory' { Invoke-GemmaToolHistoryCommand -Argument $val }
            'thinking' { Invoke-GemmaThinkingCommand -Argument $val }
            'streaming' { Invoke-GemmaStreamingCommand -Argument $val }
            'verbose' {
                if ($val -ieq 'on') { $script:VerboseOutput = $true } elseif ($val -ieq 'off') { $script:VerboseOutput = $false }
                else { Write-Host 'Usage: .settings verbose on|off' -ForegroundColor Yellow; return }
            }
            'grounding' { Invoke-GemmaSearchCommand -Argument $val }
            'effort' { Invoke-GemmaEffortCommand -Argument $val }
            'permission' { Invoke-GemmaPermissionCommand -Mode $(if ($val -ieq 'autopilot') { 'autopilot' } else { 'ask' }) }
            default { Write-Host 'Usage: .settings [key value]  keys: cmdstyle chat toolhistory thinking streaming verbose grounding effort permission' -ForegroundColor Yellow; return }
        }
        Sync-GemmaConfig
        return
    }
    Write-Host '[GEMMA settings]' -ForegroundColor Cyan
    foreach ($k in @($script:GemmaConfig.Keys | Sort-Object)) { Write-Host ("  {0,-14} {1}" -f $k, $script:GemmaConfig[$k]) -ForegroundColor Gray }
    Write-Host 'Change: .settings <key> <value> (see .cmdstyle/.chat/.toolhistory/.thinking)' -ForegroundColor DarkGray
}

function Invoke-GemmaCompactCommand {
    param([System.Collections.ArrayList]$Contents)
    if ($null -eq $Contents -or $Contents.Count -le 20) { Write-Host '[Nothing to compact (<= 20 turns).]' -ForegroundColor Yellow; return }
    if ($null -eq $script:TurnArchive) { $script:TurnArchive = New-Object 'System.Collections.Generic.List[object]' }

    $cutIndex = $Contents.Count - 20
    # Advance to a clean user turn (not a functionResponse) so role order and tool pairs stay valid.
    while ($cutIndex -lt $Contents.Count) {
        $t = $Contents[$cutIndex]
        $isCleanUser = ($null -ne $t -and $t.role -eq 'user' -and @($t.parts | Where-Object { $null -ne $_.functionResponse }).Count -eq 0)
        if ($isCleanUser) { break }
        $cutIndex++
    }
    if ($cutIndex -le 1) { Write-Host '[Nothing safe to compact without splitting active turn.]' -ForegroundColor Yellow; return }

    for ($i = 0; $i -lt $cutIndex; $i++) {
        try { [void]$script:TurnArchive.Add(($Contents[0] | ConvertTo-Json -Depth 12)) } catch {}
        $Contents.RemoveAt(0)
    }
    $Contents.Insert(0, @{ role = 'user'; parts = @(@{ text = '[System notice: earlier turns were archived to TurnArchive during compaction.]' }) })
    $Contents.Insert(1, @{ role = 'model'; parts = @(@{ text = '[Understood. Continuing from the retained recent turns.]' }) })
    Write-Host ("[Compacted {0} earlier turns into TurnArchive; {1} retained.]" -f $cutIndex, ($Contents.Count - 2)) -ForegroundColor Green
}
