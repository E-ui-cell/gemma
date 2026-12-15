# WINDOWS POWERSHELL 5.1
# Nvidia NIM provider: OpenAI-compatible Chat Completions at integrate.api.nvidia.com.
# Only free/chat-capable models from the NVIDIA integrate catalog are exposed.

function Get-GemmaNvidiaApiKeys {
    # Explicit candidates only.
    return @($script:NvidiaApiKeys)
}

function Get-GemmaNvidiaDefaultModel {
    if (-not [string]::IsNullOrWhiteSpace([string]$MIRA_NVIDIA_DEFAULT_MODEL)) {
        return [string]$MIRA_NVIDIA_DEFAULT_MODEL
    }
    return 'nvidia/nemotron-3-ultra-550b-a55b'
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
        $response = Invoke-RestMethod -Uri 'https://integrate.api.nvidia.com/v1/models' -Method Get -TimeoutSec 30 -ErrorAction Stop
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
    param([object]$SystemInstruction,[System.Collections.IList]$Contents)

    $payload = [ordered]@{
        model = [string]$script:MODEL
        messages = (ConvertTo-GemmaNvidiaMessages -SystemInstruction $SystemInstruction -Contents $Contents)
        stream = $false
    }
    $tools = @(ConvertTo-GemmaNvidiaTools -GeminiTools $GeminiTools)
    if ($tools.Count -gt 0) { $payload.tools = $tools; $payload.tool_choice = 'auto' }

    $effectiveEffort = Get-GemmaRequestEffort -Provider 'nvidia' -Model $script:MODEL
    if (-not [string]::IsNullOrWhiteSpace($effectiveEffort) -and $effectiveEffort -ne 'none') {
        # NVIDIA NIM accepts reasoning_effort on supported reasoning models.
        $payload.reasoning_effort = $effectiveEffort
        # Also request thinking via chat_template_kwargs for Nemotron-style models.
        $payload.chat_template_kwargs = @{ enable_thinking = $true }
    } else {
        # Keep thoughts available by default for NVIDIA per product behavior.
        $payload.chat_template_kwargs = @{ enable_thinking = $true }
    }

    if ($null -ne $MIRA_NVIDIA_MAX_TOKENS) { $payload.max_tokens = [int]$MIRA_NVIDIA_MAX_TOKENS }
    if ($null -ne $MIRA_NVIDIA_TEMPERATURE) { $payload.temperature = [double]$MIRA_NVIDIA_TEMPERATURE }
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

