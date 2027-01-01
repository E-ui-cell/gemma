# WINDOWS POWERSHELL 5.1
# Nvidia NIM provider: OpenAI-compatible Chat Completions at integrate.api.nvidia.com.
# Only free/chat-capable models from the NVIDIA integrate catalog are exposed.

function Get-GemmaNvidiaApiKeys {
    # Explicit candidates only.
    return @($script:NvidiaApiKeys)
}

function Get-GemmaNvidiaDefaultModel {
    if (-not [string]::IsNullOrWhiteSpace([string]$GEMMA_NVIDIA_DEFAULT_MODEL)) {
        return [string]$GEMMA_NVIDIA_DEFAULT_MODEL
    }
    return 'nvidia/nemotron-3-nano-30b-a3b'
}

function Test-GemmaNvidiaFreeChatModel {
    param([string]$Id)
    if ([string]::IsNullOrWhiteSpace($Id)) { return $false }
    $lower = $Id.Trim().ToLowerInvariant()
    # Exclude non-chat / non-generative utility models from the integrate catalog.
    if ($lower -match '(embed|rerank|guard|safety|clip|nvclip|reranker|translate|tts|asr|rerankqa|ocr|detection|detector|parse|vlm-embed|vision-embed)') {
        return $false
    }
    return $true
}

function Get-GemmaNvidiaModels {
    $models = New-Object 'System.Collections.Generic.List[object]'
    try {
        $response = Invoke-RestMethod -Uri (Resolve-GemmaRequestUrl 'https://integrate.api.nvidia.com/v1/models') -Method Get -TimeoutSec 30 -ErrorAction Stop
        foreach ($item in @($response.data)) {
            if ($null -eq $item) { continue }
            $id = [string]$item.id
            if (-not (Test-GemmaNvidiaFreeChatModel -Id $id)) { continue }
            [void]$models.Add([pscustomobject]@{
                name = $id
                displayName = $id
                supportedGenerationMethods = @('generateContent')
            })
        }
    } catch {
        # Fall back to a small known-free default when catalog fetch fails.
        $fallback = Get-GemmaNvidiaDefaultModel
        if (-not [string]::IsNullOrWhiteSpace($fallback)) {
            [void]$models.Add([pscustomobject]@{
                name = $fallback
                displayName = $fallback
                supportedGenerationMethods = @('generateContent')
            })
        }
    }
    return @($models.ToArray() | Sort-Object -Property name -Unique)
}

# Model metadata is read from models.dev, the same free public catalog that
# OpenCode and other coding agents use. It publishes, per model: the context and
# output token limits, and the reasoning controls (a thinking toggle, a set of
# effort levels, or a token budget). Reading it means GEMMA never has to guess or
# probe the provider API. The catalog is fetched once per session and cached.
$script:GemmaModelsDevCache = $null
$script:GemmaModelsDevFetched = $false

function Get-GemmaModelsDevNvidiaCachePath {
    return (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'GEMMA\models-dev-nvidia.json')
}

function Get-GemmaModelsDevNvidia {
    # Returns the NVIDIA slice of the models.dev catalog (just the nvidia provider
    # object), or $null when unavailable. The full catalog is ~7 MB and slow to
    # fetch (~8s) and slow to deserialize, so we keep only the small NVIDIA piece
    # on disk. The first run downloads the catalog, extracts the NVIDIA slice, and
    # saves it; every later run loads the tiny file instantly. The disk copy is
    # refreshed at most once per day in a detached background process, so the slow
    # fetch never blocks a normal request.
    if ($script:GemmaModelsDevFetched) { return $script:GemmaModelsDevCache }
    $script:GemmaModelsDevFetched = $true

    $cachePath = Get-GemmaModelsDevNvidiaCachePath
    $cacheDir = Split-Path -Parent $cachePath

    # 1. Tiny local cache first (instant).
    if (Test-Path -LiteralPath $cachePath) {
        try {
            $script:GemmaModelsDevCache = Get-Content -LiteralPath $cachePath -Raw -ErrorAction Stop | ConvertFrom-Json
            if ($null -ne $script:GemmaModelsDevCache) {
                $age = (Get-Date) - (Get-Item -LiteralPath $cachePath).LastWriteTime
                if ($age.TotalHours -ge 24) { Start-GemmaModelsDevRefresh -CachePath $cachePath }
                return $script:GemmaModelsDevCache
            }
        } catch { $script:GemmaModelsDevCache = $null }
    }

    # 2. No usable cache: fetch the catalog now (one time), keep only the NVIDIA
    #    slice, and save that small file.
    try {
        $catalog = Invoke-RestMethod -Uri (Resolve-GemmaRequestUrl 'https://models.dev/api.json') -TimeoutSec 30 -ErrorAction Stop
        $nvidia = $null
        if ($null -ne $catalog) {
            $provider = $catalog.PSObject.Properties['nvidia']
            if ($null -ne $provider) { $nvidia = $provider.Value }
        }
        $script:GemmaModelsDevCache = $nvidia
        if ($null -ne $nvidia) {
            try {
                if (-not (Test-Path -LiteralPath $cacheDir)) { New-Item -ItemType Directory -Path $cacheDir -Force | Out-Null }
                $nvidia | ConvertTo-Json -Depth 20 -Compress | Set-Content -LiteralPath $cachePath -Encoding UTF8
            } catch {}
        }
    } catch { $script:GemmaModelsDevCache = $null }
    return $script:GemmaModelsDevCache
}

function Start-GemmaModelsDevRefresh {
    param([string]$CachePath)
    # Re-download models.dev in a detached background process, extract the NVIDIA
    # slice, and overwrite the tiny cache. Best effort: failures are ignored and
    # the existing cache stays in use. Never blocks the current run.
    try {
        $cachePathBase64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([IO.Path]::GetFullPath($CachePath)))
        $body = @'
$ErrorActionPreference = 'SilentlyContinue'
$cachePath = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__CACHE_PATH__'))
try {
    $catalog = Invoke-RestMethod -Uri 'https://models.dev/api.json' -TimeoutSec 30 -ErrorAction Stop
    if ($null -ne $catalog) {
        $provider = $catalog.PSObject.Properties['nvidia']
        if ($null -ne $provider) {
            $provider.Value | ConvertTo-Json -Depth 20 -Compress | Set-Content -LiteralPath $cachePath -Encoding UTF8
        }
    }
} catch {}
'@
        $body = $body.Replace('__CACHE_PATH__', $cachePathBase64)
        $encodedBody = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($body))
        Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-EncodedCommand',$encodedBody) -WindowStyle Hidden
    } catch {}
}

function Get-GemmaNvidiaModelInfo {
    param([Parameter(Mandatory = $true)][string]$ModelId)
    # Returns the models.dev entry for an NVIDIA model: context/output limits and
    # reasoning options. $null when the catalog or the model is unavailable.
    $nvidia = Get-GemmaModelsDevNvidia
    if ($null -eq $nvidia) { return $null }
    $models = $nvidia.PSObject.Properties['models']
    if ($null -eq $models -or $null -eq $models.Value) { return $null }
    $entry = $models.Value.PSObject.Properties[$ModelId]
    if ($null -eq $entry) { return $null }
    return $entry.Value
}

function Get-GemmaNvidiaModelContextWindow {
    param([Parameter(Mandatory = $true)][string]$ModelId)
    # The model's context window (input + generated tokens) from models.dev, or
    # $null when unknown. Used as the proactive trimming limit.
    $info = Get-GemmaNvidiaModelInfo -ModelId $ModelId
    if ($null -eq $info) { return $null }
    $limit = $info.PSObject.Properties['limit']
    if ($null -eq $limit -or $null -eq $limit.Value.context) { return $null }
    $context = [int]$limit.Value.context
    if ($context -le 0) { return $null }
    return $context
}

function Get-GemmaNvidiaModelReasoningOptions {
    param([Parameter(Mandatory = $true)][string]$ModelId)
    # Returns the reasoning controls models.dev lists for the model as a small
    # object: @{ Toggle = <bool>; EffortValues = <string[]>; BudgetMax = <int or $null> }.
    $result = [pscustomobject]@{ Toggle = $false; EffortValues = @(); BudgetMax = $null }
    $info = Get-GemmaNvidiaModelInfo -ModelId $ModelId
    if ($null -eq $info) { return $result }
    $opts = $info.PSObject.Properties['reasoning_options']
    if ($null -eq $opts) { return $result }
    foreach ($opt in @($opts.Value)) {
        if ($null -eq $opt) { continue }
        $type = [string]$opt.type
        if ($type -eq 'toggle') { $result.Toggle = $true }
        elseif ($type -eq 'effort') {
            $vals = @()
            if ($null -ne $opt.effort) { $vals = @($opt.effort | ForEach-Object { [string]$_ }) }
            elseif ($null -ne $opt.values) { $vals = @($opt.values | ForEach-Object { [string]$_ }) }
            if ($vals.Count -gt 0) { $result.EffortValues = $vals }
        }
        elseif ($type -eq 'budget_tokens') {
            if ($null -ne $opt.max) { $result.BudgetMax = [int]$opt.max }
        }
    }
    return $result
}

function Get-GemmaNvidiaModelEfforts {
    param([Parameter(Mandatory = $true)][string]$ModelId)
    # The reasoning-effort levels the model exposes, per models.dev (lowest first).
    # Empty when the model has no effort control (toggle-only or no reasoning).
    $opts = Get-GemmaNvidiaModelReasoningOptions -ModelId $ModelId
    $vals = @($opts.EffortValues)
    if ($vals.Count -eq 0) { return @() }
    # 'default' is the provider default, not a selectable level; drop it.
    $vals = @($vals | Where-Object { $_ -ne 'default' })
    $order = @{ none = 0; off = 0; minimal = 1; low = 2; medium = 3; high = 4; ultra = 5; xhigh = 6; max = 7 }
    return @($vals | Sort-Object -Property @{ Expression = { if ($order.ContainsKey($_)) { $order[$_] } else { 99 } } })
}

function Get-GemmaNvidiaMaxEffort {
    param([Parameter(Mandatory = $true)][string]$ModelId)
    # Highest reasoning-effort level the model exposes, or $null when it has none.
    $levels = @(Get-GemmaNvidiaModelEfforts -ModelId $ModelId)
    if ($levels.Count -eq 0) { return $null }
    return [string]$levels[$levels.Count - 1]
}

function Test-GemmaNvidiaThinkingSupported {
    param([Parameter(Mandatory = $true)][string]$ModelId)
    # $true when the model exposes any reasoning control (toggle, effort, budget).
    $opts = Get-GemmaNvidiaModelReasoningOptions -ModelId $ModelId
    return ($opts.Toggle -or $opts.EffortValues.Count -gt 0 -or $null -ne $opts.BudgetMax)
}

function GemmaNvidiaAuthHeader {
    $key = ''
    $keys = @(Get-GemmaNvidiaApiKeys)
    if ($keys.Count -gt 0) { $key = [string]$keys[0] }
    return @{ Authorization = "Bearer $key"; 'Content-Type' = 'application/json' }
}

function ConvertTo-GemmaNvidiaMessages {
    param([object]$SystemInstruction,[System.Collections.IList]$Contents)
    # Reuse OpenAI message normalization; NVIDIA NIM is OpenAI-compatible.
    return ConvertTo-GemmaOpenAIMessages -SystemInstruction $SystemInstruction -Contents $Contents
}

function ConvertTo-GemmaNvidiaTools {
    param([object]$GeminiTools)
    return ConvertTo-GemmaOpenAITools -GeminiTools $GeminiTools
}

function Build-GemmaNvidiaChatPayload {
    param([object]$SystemInstruction,[System.Collections.IList]$Contents, [int]$CurrentTurnStart = 0)
    # Shared request projection bounds historical tool output and media without
    # mutating the conversation retained for session resume.
    $Contents = @(ConvertTo-GemmaRequestContents -ContentsObject @($Contents) -CurrentTurnStart $CurrentTurnStart)

    $payload = [ordered]@{
        model = [string]$script:MODEL
        messages = (ConvertTo-GemmaNvidiaMessages -SystemInstruction $SystemInstruction -Contents $Contents)
        stream = $false
        # stream_options is added by Turn.ps1 only when streaming is actually
        # enabled. Sending it with stream=false is an invalid combination on
        # OpenAI-compatible servers (the same class of 400 as audit J3), and it
        # made every .streaming-off request look like a model failure.
    }
    $tools = @(ConvertTo-GemmaNvidiaTools -GeminiTools $GeminiTools)
    if ($tools.Count -gt 0) { $payload.tools = $tools; $payload.tool_choice = 'auto' }

    # Reasoning control follows what the model actually exposes (models.dev), the
    # same way OpenCode handles NVIDIA models:
    #   - effort models (e.g. kimi, nemotron-3-ultra): send reasoning_effort,
    #     clamped to the levels the model documents.
    #   - toggle models (e.g. qwen, nemotron super-vl): flip chat_template_kwargs.enable_thinking.
    #   - 'default', no-reasoning models, and models MISSING from the catalog:
    #     send NOTHING. Unknown models must never receive reasoning controls or
    #     chat_template_kwargs - their endpoints reject them with 400/404.
    $effectiveEffort = Get-GemmaRequestEffort -Provider 'nvidia' -Model $script:MODEL
    $opts = Get-GemmaNvidiaModelReasoningOptions -ModelId ([string]$script:MODEL)
    $isEffortModel = ($opts.EffortValues.Count -gt 0)
    $catalogKnown = ($null -ne (Get-GemmaNvidiaModelInfo -ModelId ([string]$script:MODEL)))

    if ([string]::IsNullOrWhiteSpace($effectiveEffort) -or $effectiveEffort -eq 'default') {
        # API default: send no reasoning control.
    } elseif ($isEffortModel) {
        # Effort model: clamp to documented levels; off/none disables thinking.
        $levels = @(Get-GemmaNvidiaModelEfforts -ModelId ([string]$script:MODEL))
        if ($effectiveEffort -eq 'off' -or $effectiveEffort -eq 'none') {
            $payload.chat_template_kwargs = @{ enable_thinking = $false }
        } elseif ($levels.Count -gt 0) {
            $order = @{ none = 0; off = 0; minimal = 1; low = 2; medium = 3; high = 4; ultra = 5; xhigh = 6; max = 7 }
            $rank = if ($order.ContainsKey($effectiveEffort)) { $order[$effectiveEffort] } else { -1 }
            $best = $null
            foreach ($lvl in $levels) {
                $lrank = if ($order.ContainsKey($lvl)) { $order[$lvl] } else { 99 }
                if ($lrank -le $rank) { $best = $lvl }
            }
            if ($null -eq $best) { $best = [string]$levels[0] }
            $payload.reasoning_effort = $best
        } else {
            $payload.reasoning_effort = $effectiveEffort
        }
    } elseif ($opts.Toggle) {
        # Documented toggle model: control thinking on/off via the chat template.
        $thinkingOn = -not ($effectiveEffort -eq 'off' -or $effectiveEffort -eq 'none')
        $payload.chat_template_kwargs = @{ enable_thinking = $thinkingOn }
    } else {
        # No reasoning control (including models missing from the catalog):
        # send nothing and let the API decide.
    }

    if ($null -ne $GEMMA_NVIDIA_MAX_TOKENS) { $payload.max_tokens = [int]$GEMMA_NVIDIA_MAX_TOKENS }
    if ($null -ne $GEMMA_NVIDIA_TEMPERATURE) { $payload.temperature = [double]$GEMMA_NVIDIA_TEMPERATURE }
    return $payload
}

function ConvertFrom-GemmaNvidiaChatResponse {
    param([Parameter(Mandatory=$true)]$Response)

    if ($null -eq $Response.choices -or $Response.choices.Count -eq 0) {
        $detail = if ($Response.error.message) { [string]$Response.error.message } else { 'No choices returned.' }
        throw "NVIDIA returned no chat completion choices. $detail"
    }
    $choice = $Response.choices[0]
    $message = $choice.message
    $parts = New-Object System.Collections.Generic.List[object]

    # NVIDIA reasoning models may return reasoning in reasoning_content/reasoning.
    $reasoningText = ''
    if ($null -ne $message.reasoning_content -and -not [string]::IsNullOrWhiteSpace([string]$message.reasoning_content)) {
        $reasoningText = [string]$message.reasoning_content
    } elseif ($null -ne $message.reasoning -and -not [string]::IsNullOrWhiteSpace([string]$message.reasoning)) {
        $reasoningText = [string]$message.reasoning
    }
    if (-not [string]::IsNullOrWhiteSpace($reasoningText)) {
        [void]$parts.Add(@{ thought = $true; text = $reasoningText })
    }

    if ($null -ne $message.content) {
        if ($message.content -is [string] -and -not [string]::IsNullOrWhiteSpace($message.content)) {
            [void]$parts.Add(@{ text=[string]$message.content })
        } elseif ($message.content -is [array]) {
            foreach ($item in $message.content) {
                if ($item.type -eq 'text' -and $item.text) { [void]$parts.Add(@{ text=[string]$item.text }) }
            }
        }
    }

    foreach ($toolCall in @($message.tool_calls)) {
        if ($null -eq $toolCall) { continue }
        $name = ''
        try { $name = [string]$toolCall.function.name } catch {}
        if ([string]::IsNullOrWhiteSpace($name)) { continue }
        $arguments = @{}
        try { if ($toolCall.function.arguments) { $arguments = [string]$toolCall.function.arguments | ConvertFrom-Json -ErrorAction Stop } }
        catch { $arguments = @{ _raw_arguments=[string]$toolCall.function.arguments } }
        $callId = ''
        try { $callId = [string]$toolCall.id } catch {}
        [void]$parts.Add(@{ functionCall=@{ id=$callId; name=$name; args=$arguments } })
    }

    $usage = $Response.usage
    return [pscustomobject]@{
        candidates = @([pscustomobject]@{ content=[pscustomobject]@{ parts=@($parts.ToArray()) }; finishReason=[string]$choice.finish_reason })
        usageMetadata = [pscustomobject]@{
            promptTokenCount = if ($null -ne $usage) { [int]$usage.prompt_tokens } else { 0 }
            candidatesTokenCount = if ($null -ne $usage) { [int]$usage.completion_tokens } else { 0 }
        }
        nvidiaModel = [string]$Response.model
    }
}


# ===== hydro additions =====

function Get-NvidiaApiKeys {
    # Merge the startup pool with the current environment (Process, then
    # User/Machine registry) so keys set after GEMMA started are still found.
    $envCandidates = @()
    foreach ($envName in @('NVIDIA_API_KEY', 'NVIDIA_API_KEY2', 'NVIDIA_APIKEY', 'NVIDIA_APIJ', 'NVAPI_KEY', 'NGC_API_KEY')) {
        $envValue = ''
        if (Get-Command Get-GemmaEnvironmentValue -ErrorAction SilentlyContinue) {
            $envValue = [string](Get-GemmaEnvironmentValue -Name $envName)
        } else {
            $envValue = [string][Environment]::GetEnvironmentVariable($envName, 'Process')
        }
        if ($envValue) { $envCandidates += $envValue }
    }
    if ($envCandidates.Count -eq 0) { return @($script:NvidiaApiKeys) }
    if (Get-Command ConvertTo-GemmaDistinctKeyArray -ErrorAction SilentlyContinue) {
        return @(ConvertTo-GemmaDistinctKeyArray -Candidates (@($script:NvidiaApiKeys) + @($envCandidates)))
    }
    return @($script:NvidiaApiKeys) + @($envCandidates)
}


# ===== hydro additions =====

function Get-NvidiaModels {
    # The NIM catalog endpoint is public: the opencode-gemma branch fetches it
    # anonymously. Try configured keys first (entitlement may differ), then
    # anonymous, then fall back to the known default model instead of failing.
    $keys = @(Get-NvidiaApiKeys)
    $lastFailure = ''
    $catalogResponse = $null
    for ($offset = 0; $offset -lt $keys.Count; $offset++) {
        $keyIndex = ($script:GemmaNvidiaApiKeyIndex + $offset) % $keys.Count
        try {
            $catalogResponse = Invoke-RestMethod -Uri (Resolve-GemmaRequestUrl ($GEMMA_NVIDIA_BASE_URL + '/models')) -Method Get -Headers @{
                Authorization = ('Bearer ' + [string]$keys[$keyIndex])
            } -TimeoutSec 20 -ErrorAction Stop
            $script:GemmaNvidiaApiKeyIndex = $keyIndex
            break
        } catch {
            $lastFailure = [string]$_.Exception.Message
            $status = 0
            try { $status = [int]$_.Exception.Response.StatusCode } catch {}
            if ($status -notin @(0,401,403,408,429,500,502,503,504)) { break }
        }
    }
    if ($null -eq $catalogResponse) {
        try {
            $catalogResponse = Invoke-RestMethod -Uri (Resolve-GemmaRequestUrl ($GEMMA_NVIDIA_BASE_URL + '/models')) -Method Get -TimeoutSec 30 -ErrorAction Stop
        } catch {
            $lastFailure = [string]$_.Exception.Message
            $catalogResponse = $null
        }
    }
    if ($null -eq $catalogResponse) {
        $fallbackModel = Get-GemmaNvidiaDefaultModel
        if ($fallbackModel) {
            return @([pscustomobject]@{ name = $fallbackModel; displayName = $fallbackModel })
        }
        throw ('NVIDIA model catalogue request failed: ' + $lastFailure)
    }
    $models = New-Object 'System.Collections.Generic.List[object]'
    foreach ($item in @($catalogResponse.data)) {
        if ($null -eq $item) { continue }
        $id = ([string]$item.id).Trim()
        if (-not (Test-GemmaNvidiaFreeChatModel -Id $id)) { continue }
        [void]$models.Add([pscustomobject]@{ name = $id; displayName = $id })
    }
    return @($models.ToArray() | Sort-Object -Property name -Unique)
}

function Test-GemmaNvidiaReasoningModel {
    param([string]$Model)
    $id = ([string]$Model).Trim().ToLowerInvariant()
    return ($id -match '(deepseek-ai/deepseek-r1|deepseek-ai/deepseek-v3|qwen/qwen3|meta/llama-3\.1-405b|microsoft/phi-4|nvidia/nemotron|openai/gpt-oss)')
}

function Test-GemmaNvidiaThinkingModel {
    param([string]$Model)
    $id = ([string]$Model).Trim().ToLowerInvariant()
    return ($id -match '(qwen/qwen3|deepseek-ai/deepseek-r1|nvidia/nemotron)')
}