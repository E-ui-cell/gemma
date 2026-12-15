# WINDOWS POWERSHELL 5.1 / POWERSHELL 7+
# NVIDIA NIM provider (hydrogen-rev step 6). OpenAI-compatible Chat Completions.
# Model-safe thinking: chat_template_kwargs.enable_thinking is sent only to
# models that accept it; reasoning_effort only to known reasoning models.
# On HTTP 400/422 the Turn loop retries once without thinking parameters
# (see Build-GemmaNvidiaChatPayload -RetryWithoutThinking).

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

function Get-NvidiaModels {
    $keys = @(Get-NvidiaApiKeys)
    if ($keys.Count -eq 0) { return @() }
    $lastFailure = ''
    for ($offset = 0; $offset -lt $keys.Count; $offset++) {
        $keyIndex = ($script:MiraNvidiaApiKeyIndex + $offset) % $keys.Count
        try {
            $response = Invoke-RestMethod -Uri ($MIRA_NVIDIA_BASE_URL + '/models') -Method Get -Headers @{
                Authorization = ('Bearer ' + [string]$keys[$keyIndex])
            } -TimeoutSec 20 -ErrorAction Stop
            $models = New-Object 'System.Collections.Generic.List[object]'
            $script:MiraNvidiaApiKeyIndex = $keyIndex
            foreach ($item in @($response.data)) {
                if ($null -eq $item) { continue }
                $id = ([string]$item.id).Trim()
                if ([string]::IsNullOrWhiteSpace($id)) { continue }
                if ($id -match '(?i)(embed|rerank|reward|vision|image|tts|whisper)') { continue }
                [void]$models.Add([pscustomobject]@{ name = $id; displayName = $id })
            }
            return @($models.ToArray())
        } catch {
            $lastFailure = [string]$_.Exception.Message
            $status = 0
            try { $status = [int]$_.Exception.Response.StatusCode } catch {}
            if ($status -notin @(0,401,403,408,429,500,502,503,504) -or $offset -ge ($keys.Count - 1)) { break }
        }
    }
    throw ('NVIDIA model catalogue request failed: ' + $lastFailure)
}

function Build-GemmaNvidiaChatPayload {
    param(
        [object]$SystemInstruction,
        [System.Collections.IList]$Contents,
        [bool]$Streaming = $false,
        [switch]$RetryWithoutThinking
    )
    $payload = [ordered]@{
        model    = [string]$script:MODEL
        messages = (ConvertTo-GemmaOpenAIMessages -SystemInstruction $SystemInstruction -Contents $Contents)
    }
    $tools = @(ConvertTo-GemmaOpenAITools -GeminiTools $GeminiTools)
    if ($tools.Count -gt 0) {
        $payload.tools = $tools
        $payload.tool_choice = 'auto'
    }
    if (-not $RetryWithoutThinking) {
        if ((Test-GemmaNvidiaReasoningModel -Model $script:MODEL) -and $MIRA_NVIDIA_EFFORT) {
            $payload.reasoning_effort = [string]$MIRA_NVIDIA_EFFORT
        }
        if (Test-GemmaNvidiaThinkingModel -Model $script:MODEL) {
            $payload.chat_template_kwargs = @{ enable_thinking = [bool]$script:VerboseOutput }
        }
    }
    if ($null -ne $MIRA_NVIDIA_MAX_TOKENS) { $payload.max_tokens = [int]$MIRA_NVIDIA_MAX_TOKENS }
    if ($null -ne $MIRA_NVIDIA_TEMPERATURE) { $payload.temperature = [double]$MIRA_NVIDIA_TEMPERATURE }
    if ($null -ne $MIRA_NVIDIA_TOP_P) { $payload.top_p = [double]$MIRA_NVIDIA_TOP_P }
    if ($Streaming) { $payload.stream = $true }
    return $payload
}
