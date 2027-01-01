# WINDOWS POWERSHELL 5.1 / POWERSHELL 7+
# Local redirection HTTP proxy for external agents (hydrogen-rev step 10).
# Binds to 127.0.0.1 by default. A non-loopback bind requires MIRA_PROXY_TOKEN.
# Endpoints: GET /health, GET /v1/models, POST /v1/chat/completions (JSON+SSE).
# POST /v1/responses returns 501 (not yet translated). Requests are handled
# serially in this process; upstream keys are never returned to clients.
# Run foreground: gemma.ps1 -Serve [-ProxyHost 127.0.0.1] [-ProxyPort 11434]
# or in-session: .proxy start (Ctrl+C in this console stops the server loop).

if ($null -eq $script:GemmaProxyRunning) { $script:GemmaProxyRunning = $false }

function Write-GemmaProxyResponse {
    param($Context, [int]$Status, [string]$Body, [string]$ContentType = 'application/json')
    try {
        $Context.Response.StatusCode = $Status
        $Context.Response.ContentType = $ContentType
        try { $Context.Response.Headers.Add('Access-Control-Allow-Origin', '*') } catch {}
        try { $Context.Response.Headers.Add('Access-Control-Allow-Methods', 'GET, POST, OPTIONS') } catch {}
        try { $Context.Response.Headers.Add('Access-Control-Allow-Headers', 'Authorization, Content-Type, X-Api-Key, Anthropic-Version, Anthropic-Beta') } catch {}
        try { $Context.Response.Headers.Add('Access-Control-Max-Age', '86400') } catch {}
        $bytes = [Text.Encoding]::UTF8.GetBytes($Body)
        $Context.Response.ContentLength64 = $bytes.Length
        $Context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
        $Context.Response.OutputStream.Close()
    } catch {}
}

function Write-GemmaProxyError {
    param(
        $Context,
        [int]$Status,
        [string]$Message,
        [string]$ErrorType = 'invalid_request_error',
        [bool]$Anthropic = $false
    )
    if ($Anthropic) {
        $errorBody = @{ type = 'error'; error = @{ type = $ErrorType; message = $Message } } | ConvertTo-Json -Depth 5 -Compress
    } else {
        $errorBody = @{ error = @{ message = $Message; type = $ErrorType; code = $null } } | ConvertTo-Json -Depth 5 -Compress
    }
    Write-GemmaProxyResponse -Context $Context -Status $Status -Body $errorBody
}

function Read-GemmaProxyRequestJson {
    param($Context)
    $reader = New-Object IO.StreamReader($Context.Request.InputStream, [Text.Encoding]::UTF8)
    try { return ($reader.ReadToEnd() | ConvertFrom-Json) } finally { $reader.Dispose() }
}

function Invoke-GemmaProxyChat {
    param([object]$RequestBody)
    $messages = @($RequestBody.messages)
    if ($messages.Count -eq 0) { throw 'chat completions request has no messages.' }
    $model = [string]$RequestBody.model
    if (-not $model) { $model = [string]$script:MODEL }
    $contents = ConvertTo-GemmaProxyContents -Messages $messages
    $systemInstruction = @{ parts = @(@{ text = (Get-GemmaProxySystemText -Messages $messages) }) }
    $contentText = ''; $reasoningText = ''
    $proxyToolCalls = @()
    # Generation parameters (previously ignored): pass upstream + enforce locally.
    $proxyMaxTokens = 0
    if ($RequestBody.max_tokens) { $proxyMaxTokens = [int]$RequestBody.max_tokens }
    elseif ($RequestBody.max_completion_tokens) { $proxyMaxTokens = [int]$RequestBody.max_completion_tokens }
    elseif ($RequestBody.max_output_tokens) { $proxyMaxTokens = [int]$RequestBody.max_output_tokens }
    $proxyTemperature = $null
    if ($null -ne $RequestBody.PSObject.Properties['temperature'] -and $null -ne $RequestBody.temperature) { $proxyTemperature = [double]$RequestBody.temperature }
    $proxyTopP = $null
    if ($null -ne $RequestBody.PSObject.Properties['top_p'] -and $null -ne $RequestBody.top_p) { $proxyTopP = [double]$RequestBody.top_p }
    $proxyStopSequences = @()
    if ($null -ne $RequestBody.stop) { $proxyStopSequences = @($RequestBody.stop) }
    $proxyResponseFormat = ''
    if ($null -ne $RequestBody.response_format) {
        if ($RequestBody.response_format -is [string]) { $proxyResponseFormat = [string]$RequestBody.response_format }
        elseif ($RequestBody.response_format.type) { $proxyResponseFormat = [string]$RequestBody.response_format.type }
    }
    # tool_choice: auto | required | none | {type:function,function:{name}}
    $proxyToolChoiceMode = 'auto'
    $proxyToolChoiceName = ''
    if ($null -ne $RequestBody.tool_choice) {
        $rawToolChoice = $RequestBody.tool_choice
        if ($rawToolChoice -is [string]) {
            if ($rawToolChoice -in @('auto', 'required', 'none')) { $proxyToolChoiceMode = $rawToolChoice }
        } elseif ($rawToolChoice.type -eq 'function') {
            $proxyToolChoiceMode = 'required'
            if ($rawToolChoice.function -and $rawToolChoice.function.name) { $proxyToolChoiceName = [string]$rawToolChoice.function.name }
            elseif ($rawToolChoice.name) { $proxyToolChoiceName = [string]$rawToolChoice.name }
        } elseif ($rawToolChoice.type -in @('auto', 'any', 'none')) {
            $proxyToolChoiceMode = switch ([string]$rawToolChoice.type) { 'any' { 'required' } default { [string]$rawToolChoice.type } }
            if ($rawToolChoice.name) { $proxyToolChoiceName = [string]$rawToolChoice.name }
        }
    }
    # Convert client-supplied OpenAI tools to Gemini functionDeclarations for
    # the Build-* payload builders (dynamic scope via local $GeminiTools).
    $proxyGeminiTools = $null
    if ($proxyToolChoiceMode -ne 'none' -and $null -ne $RequestBody.tools -and @($RequestBody.tools).Count -gt 0) {
        $proxyDeclarations = @()
        foreach ($proxyTool in @($RequestBody.tools)) {
            if ($null -eq $proxyTool) { continue }
            $proxyFunction = $proxyTool.function
            if ($null -eq $proxyFunction -or -not $proxyFunction.name) { continue }
            $proxyParameters = if ($proxyFunction.parameters) { $proxyFunction.parameters } else { @{ type = 'object'; properties = @{} } }
            $proxyDeclarations += @{ name = [string]$proxyFunction.name; description = [string]$proxyFunction.description; parameters = $proxyParameters }
        }
        if ($proxyDeclarations.Count -gt 0) { $proxyGeminiTools = @(@{ functionDeclarations = $proxyDeclarations }) }
    }
    $GeminiTools = $proxyGeminiTools
    $proxyUsage = $null
    $applyProxyParams = {
        param($PayloadObj, [string]$Kind)
        if ($Kind -eq 'gemini') {
            if ($null -eq $PayloadObj.generationConfig) { $PayloadObj.generationConfig = @{} }
            if ($proxyMaxTokens -gt 0) { $PayloadObj.generationConfig.maxOutputTokens = $proxyMaxTokens }
            if ($null -ne $proxyTemperature) { $PayloadObj.generationConfig.temperature = $proxyTemperature }
            if ($null -ne $proxyTopP) { $PayloadObj.generationConfig.topP = $proxyTopP }
            if (@($proxyStopSequences).Count -gt 0) { $PayloadObj.generationConfig.stopSequences = @($proxyStopSequences) }
            if ($proxyResponseFormat -eq 'json_object') { $PayloadObj.generationConfig.responseMimeType = 'application/json' }
            if ($proxyGeminiTools) {
                $geminiMode = switch ($proxyToolChoiceMode) { 'required' { 'ANY' } 'none' { 'NONE' } default { 'AUTO' } }
                $geminiToolConfig = @{ functionCallingConfig = @{ mode = $geminiMode } }
                if ($proxyToolChoiceName) { $geminiToolConfig.functionCallingConfig.allowedFunctionNames = @($proxyToolChoiceName) }
                $PayloadObj.toolConfig = $geminiToolConfig
            }
        } else {
            if ($proxyMaxTokens -gt 0) { $PayloadObj['max_tokens'] = $proxyMaxTokens }
            if ($null -ne $proxyTemperature) { $PayloadObj['temperature'] = $proxyTemperature }
            if ($null -ne $proxyTopP) { $PayloadObj['top_p'] = $proxyTopP }
            if (@($proxyStopSequences).Count -gt 0) { $PayloadObj['stop'] = @($proxyStopSequences) }
            if ($proxyResponseFormat) { $PayloadObj['response_format'] = @{ type = $proxyResponseFormat } }
            if ($proxyGeminiTools) {
                $PayloadObj['tool_choice'] = if ($proxyToolChoiceName) { @{ type = 'function'; function = @{ name = $proxyToolChoiceName } } } else { $proxyToolChoiceMode }
            }
        }
    }
    $savedProvider = [string]$script:Provider
    $savedModel = [string]$script:MODEL
    try {
        if ($RequestBody.model -and (Get-Command Split-GemmaQualifiedModel -ErrorAction SilentlyContinue)) {
            $qualifiedProxyModel = Split-GemmaQualifiedModel -Value ([string]$RequestBody.model)
            if ($null -ne $qualifiedProxyModel) {
                $script:Provider = [string]$qualifiedProxyModel.Provider
                $script:MODEL = [string]$qualifiedProxyModel.Model
                $model = [string]$qualifiedProxyModel.Model
            }
        }
        switch ([string]$script:Provider) {
            'antigravity' {
                $payload = @{
                    systemInstruction = @{ role = 'user'; parts = @(@{ text = [string]$systemInstruction.parts[0].text }) }
                    contents = @($contents)
                }
                if ($proxyGeminiTools) { $payload.tools = $proxyGeminiTools }
                & $applyProxyParams $payload 'gemini'
                $rawResponse = Invoke-GemmaAntigravityRequest -Payload $payload -Model ([string]$script:MODEL) -RequestType 'agent'
                $result = $rawResponse.response
                if ($null -eq $result -or $null -eq $result.candidates -or @($result.candidates).Count -eq 0) { throw 'Antigravity returned no candidates.' }
                $candidate = @($result.candidates)[0]
                if ($null -ne $result.usageMetadata) {
                    $proxyUsage = @{ prompt_tokens = [int]$result.usageMetadata.promptTokenCount; completion_tokens = ([int]$result.usageMetadata.candidatesTokenCount + [int]$result.usageMetadata.thoughtsTokenCount) }
                }
                $contentText = [string]::Join("`n", @($candidate.content.parts | Where-Object { $_.text -and -not $_.thought } | ForEach-Object { [string]$_.text }))
                $reasoningText = [string]::Join("`n", @($candidate.content.parts | Where-Object { $_.thought -and $_.text } | ForEach-Object { [string]$_.text }))
                foreach ($proxyPart in @($candidate.content.parts)) {
                    if ($null -ne $proxyPart.functionCall) {
                        $proxyCallId = [string]$proxyPart.functionCall.id
                        if (-not $proxyCallId) { $proxyCallId = 'call_' + [string]$proxyToolCalls.Count }
                        if ($proxyPart.thoughtSignature) { Set-GemmaThoughtSignature -CallId $proxyCallId -Signature ([string]$proxyPart.thoughtSignature) }
                        $proxyToolCalls += @{ id = $proxyCallId; name = [string]$proxyPart.functionCall.name; arguments = ($proxyPart.functionCall.args | ConvertTo-Json -Depth 10 -Compress) }
                    }
                }
            }
            'openai' {
                $payload = Build-GemmaOpenAIChatPayload -SystemInstruction $systemInstruction -Contents $contents
                & $applyProxyParams $payload 'openai'
                $keys = @(Get-GemmaOpenAIApiKeys)
                if ($keys.Count -eq 0) { throw 'OpenAI API key is not configured.' }
                $rawResponse = Invoke-RestMethod -Uri (Resolve-GemmaRequestUrl 'https://api.openai.com/v1/chat/completions') -Method Post -Headers @{ Authorization = ('Bearer ' + [string]$keys[0]) } -ContentType 'application/json' -Body ($payload | ConvertTo-Json -Depth 30) -TimeoutSec 120 -ErrorAction Stop
                if ($null -ne $rawResponse.usage) { $proxyUsage = @{ prompt_tokens = [int]$rawResponse.usage.prompt_tokens; completion_tokens = [int]$rawResponse.usage.completion_tokens } }
                $contentText = [string]$rawResponse.choices[0].message.content
                $reasoningText = [string]$rawResponse.choices[0].message.reasoning_content
                foreach ($proxyToolCall in @($rawResponse.choices[0].message.tool_calls)) {
                    if ($null -eq $proxyToolCall) { continue }
                    $proxyToolCalls += @{ id = [string]$proxyToolCall.id; name = [string]$proxyToolCall.function.name; arguments = [string]$proxyToolCall.function.arguments }
                }
            }
            'groq' {
                $payload = Build-GemmaGroqChatPayload -SystemInstruction $systemInstruction -Contents $contents
                & $applyProxyParams $payload 'openai'
                $keys = @(Get-GroqApiKeys)
                if ($keys.Count -eq 0) { throw 'Groq API key is not configured.' }
                $rawResponse = Invoke-RestMethod -Uri (Resolve-GemmaRequestUrl 'https://api.groq.com/openai/v1/chat/completions') -Method Post -Headers @{ Authorization = ('Bearer ' + [string]$keys[0]) } -ContentType 'application/json' -Body ($payload | ConvertTo-Json -Depth 30) -TimeoutSec 120 -ErrorAction Stop
                if ($null -ne $rawResponse.usage) { $proxyUsage = @{ prompt_tokens = [int]$rawResponse.usage.prompt_tokens; completion_tokens = [int]$rawResponse.usage.completion_tokens } }
                $contentText = [string]$rawResponse.choices[0].message.content
                $reasoningText = [string]$rawResponse.choices[0].message.reasoning_content + [string]$rawResponse.choices[0].message.reasoning
                foreach ($proxyToolCall in @($rawResponse.choices[0].message.tool_calls)) {
                    if ($null -eq $proxyToolCall) { continue }
                    $proxyToolCalls += @{ id = [string]$proxyToolCall.id; name = [string]$proxyToolCall.function.name; arguments = [string]$proxyToolCall.function.arguments }
                }
            }
            'nvidia' {
                $payload = Build-GemmaNvidiaChatPayload -SystemInstruction $systemInstruction -Contents $contents
                & $applyProxyParams $payload 'openai'
                $keys = @(Get-NvidiaApiKeys)
                if ($keys.Count -eq 0) { throw 'NVIDIA API key is not configured.' }
                $rawResponse = Invoke-RestMethod -Uri (Resolve-GemmaRequestUrl (([string]$GEMMA_NVIDIA_BASE_URL).TrimEnd('/') + '/chat/completions')) -Method Post -Headers @{ Authorization = ('Bearer ' + [string]$keys[0]) } -ContentType 'application/json' -Body ($payload | ConvertTo-Json -Depth 30) -TimeoutSec 120 -ErrorAction Stop
                if ($null -ne $rawResponse.usage) { $proxyUsage = @{ prompt_tokens = [int]$rawResponse.usage.prompt_tokens; completion_tokens = [int]$rawResponse.usage.completion_tokens } }
                $contentText = [string]$rawResponse.choices[0].message.content
                $reasoningText = [string]$rawResponse.choices[0].message.reasoning_content
                foreach ($proxyToolCall in @($rawResponse.choices[0].message.tool_calls)) {
                    if ($null -eq $proxyToolCall) { continue }
                    $proxyToolCalls += @{ id = [string]$proxyToolCall.id; name = [string]$proxyToolCall.function.name; arguments = [string]$proxyToolCall.function.arguments }
                }
            }
            default {
                $payload = Build-GeminiPayload -SystemInstruction $systemInstruction -Contents $contents
                & $applyProxyParams $payload 'gemini'
                $keys = @(Get-GeminiApiKeys)
                if ($keys.Count -eq 0) { throw 'Gemini API key is not configured.' }
                $uri = 'https://generativelanguage.googleapis.com/v1beta/models/' + [string]$script:MODEL + ':generateContent'
                $rawResponse = Invoke-RestMethod -Uri (Resolve-GemmaRequestUrl $uri) -Method Post -Headers @{ 'x-goog-api-key' = [string]$keys[0] } -ContentType 'application/json' -Body ($payload | ConvertTo-Json -Depth 30) -TimeoutSec 120 -ErrorAction Stop
                $candidate = @($rawResponse.candidates)[0]
                if ($null -ne $rawResponse.usageMetadata) {
                    $proxyUsage = @{ prompt_tokens = [int]$rawResponse.usageMetadata.promptTokenCount; completion_tokens = ([int]$rawResponse.usageMetadata.candidatesTokenCount + [int]$rawResponse.usageMetadata.thoughtsTokenCount) }
                }
                $contentText = [string]::Join("`n", @($candidate.content.parts | Where-Object { $_.text -and -not $_.thought } | ForEach-Object { [string]$_.text }))
                $reasoningText = [string]::Join("`n", @($candidate.content.parts | Where-Object { $_.thought -and $_.text } | ForEach-Object { [string]$_.text }))
                foreach ($proxyPart in @($candidate.content.parts)) {
                    if ($null -ne $proxyPart.functionCall) {
                        $proxyCallId = [string]$proxyPart.functionCall.id
                        if (-not $proxyCallId) { $proxyCallId = 'call_' + [string]$proxyToolCalls.Count }
                        if ($proxyPart.thoughtSignature) { Set-GemmaThoughtSignature -CallId $proxyCallId -Signature ([string]$proxyPart.thoughtSignature) }
                        $proxyToolCalls += @{ id = $proxyCallId; name = [string]$proxyPart.functionCall.name; arguments = ($proxyPart.functionCall.args | ConvertTo-Json -Depth 10 -Compress) }
                    }
                }
            }
        }
    } finally {
        $script:Provider = $savedProvider
        $script:MODEL = $savedModel
    }
    # Fallback: some upstreams answer with a JSON text blob instead of structured
    # tool_calls. Convert it when a client tool was offered (reference bridge behavior).
    if ($proxyToolCalls.Count -eq 0 -and $proxyGeminiTools -and $proxyToolChoiceMode -ne 'none' -and $contentText) {
        $offeredToolNames = @($proxyGeminiTools[0].functionDeclarations | ForEach-Object { [string]$_.name })
        $extractedTextToolCall = ConvertFrom-GemmaProxyTextToolCall -Text $contentText -ToolNames $offeredToolNames
        if ($null -ne $extractedTextToolCall) {
            $proxyToolCalls += @{ id = ('call_' + [guid]::NewGuid().ToString('N').Substring(0, 16)); name = [string]$extractedTextToolCall.Name; arguments = [string]$extractedTextToolCall.ArgumentsJson }
            $contentWithoutFence = [regex]::Replace($contentText, '(?s)```(?:json)?\s*.*?\s*```', '', 1).Trim()
            $contentText = $contentWithoutFence
            if ($contentText) {
                try {
                    $remainingParsed = $contentText | ConvertFrom-Json -ErrorAction Stop
                    $remainingName = ''
                    if ($remainingParsed.name) { $remainingName = [string]$remainingParsed.name }
                    elseif ($remainingParsed.tool) { $remainingName = [string]$remainingParsed.tool }
                    if ($remainingName -eq [string]$extractedTextToolCall.Name) { $contentText = '' }
                } catch {}
            }
        }
    }
    $proxyLimits = Apply-GemmaProxyGenerationLimits -Content $contentText -StopSequences $proxyStopSequences -MaxTokens $proxyMaxTokens -ResponseFormat $proxyResponseFormat
    $contentText = [string]$proxyLimits.Content
    if ($null -eq $proxyUsage) {
        $proxyUsage = @{
            prompt_tokens = Get-GemmaProxyEstimateTokens -Text (($messages | ConvertTo-Json -Depth 6 -Compress))
            completion_tokens = Get-GemmaProxyEstimateTokens -Text $contentText
        }
    }
    $proxyFinishReason = if ($proxyLimits.LengthLimited -and $proxyToolCalls.Count -eq 0) { 'length' } elseif ($proxyToolCalls.Count -gt 0) { 'tool_calls' } else { 'stop' }
    return [pscustomobject]@{ Content = $contentText; Reasoning = $reasoningText; Model = $model; ToolCalls = @($proxyToolCalls); Usage = $proxyUsage; FinishReason = $proxyFinishReason }
}

function ConvertTo-GemmaProxyAnthropicSseBody {
    param([Parameter(Mandatory = $true)][object]$AnthropicMessage)
    $events = New-Object 'System.Collections.Generic.List[string]'
    $inputTokens = 0; $outputTokens = 1
    if ($null -ne $AnthropicMessage.usage) {
        $inputTokens = [int]$AnthropicMessage.usage.input_tokens
        $outputTokens = [Math]::Max(1, [int]$AnthropicMessage.usage.output_tokens)
    }
    [void]$events.Add("event: message_start`ndata: " + (@{
        type = 'message_start'
        message = @{ id = [string]$AnthropicMessage.id; type = 'message'; role = 'assistant'; model = [string]$AnthropicMessage.model; content = @(); stop_reason = $null; stop_sequence = $null; usage = @{ input_tokens = $inputTokens; output_tokens = 1 } }
    } | ConvertTo-Json -Depth 8 -Compress) + "`n`n")
    $blockIndex = 0
    foreach ($block in @($AnthropicMessage.content)) {
        if ($null -eq $block) { continue }
        if ([string]$block.type -eq 'text' -and [string]$block.text) {
            [void]$events.Add("event: content_block_start`ndata: " + (@{ type = 'content_block_start'; index = $blockIndex; content_block = @{ type = 'text'; text = '' } } | ConvertTo-Json -Depth 6 -Compress) + "`n`n")
            [void]$events.Add("event: content_block_delta`ndata: " + (@{ type = 'content_block_delta'; index = $blockIndex; delta = @{ type = 'text_delta'; text = [string]$block.text } } | ConvertTo-Json -Depth 6 -Compress) + "`n`n")
            [void]$events.Add("event: content_block_stop`ndata: " + (@{ type = 'content_block_stop'; index = $blockIndex } | ConvertTo-Json -Depth 4 -Compress) + "`n`n")
            $blockIndex++
        } elseif ([string]$block.type -eq 'tool_use') {
            $toolInputJson = '{}'
            try { if ($null -ne $block.input) { $toolInputJson = [string]($block.input | ConvertTo-Json -Depth 10 -Compress) } } catch {}
            [void]$events.Add("event: content_block_start`ndata: " + (@{ type = 'content_block_start'; index = $blockIndex; content_block = @{ type = 'tool_use'; id = [string]$block.id; name = [string]$block.name; input = @{} } } | ConvertTo-Json -Depth 6 -Compress) + "`n`n")
            [void]$events.Add("event: content_block_delta`ndata: " + (@{ type = 'content_block_delta'; index = $blockIndex; delta = @{ type = 'input_json_delta'; partial_json = $toolInputJson } } | ConvertTo-Json -Depth 6 -Compress) + "`n`n")
            [void]$events.Add("event: content_block_stop`ndata: " + (@{ type = 'content_block_stop'; index = $blockIndex } | ConvertTo-Json -Depth 4 -Compress) + "`n`n")
            $blockIndex++
        }
    }
    [void]$events.Add("event: message_delta`ndata: " + (@{ type = 'message_delta'; delta = @{ stop_reason = [string]$AnthropicMessage.stop_reason; stop_sequence = $null }; usage = @{ output_tokens = $outputTokens } } | ConvertTo-Json -Depth 6 -Compress) + "`n`n")
    [void]$events.Add("event: message_stop`ndata: " + (@{ type = 'message_stop' } | ConvertTo-Json -Depth 3 -Compress) + "`n`n")
    return ($events -join '')
}

function ConvertTo-GemmaProxyResponsesSseBody {
    param([Parameter(Mandatory = $true)][object]$ResponsesObject)
    $events = New-Object 'System.Collections.Generic.List[string]'
    $responseId = [string]$ResponsesObject.id
    $addEvent = {
        param([string]$Type, [object]$Data)
        [void]$events.Add("event: $Type`ndata: " + ($Data | ConvertTo-Json -Depth 10 -Compress) + "`n`n")
    }
    & $addEvent 'response.created' @{ type = 'response.created'; response = $ResponsesObject }
    $outputIndex = 0
    foreach ($outputItem in @($ResponsesObject.output)) {
        if ($null -eq $outputItem) { continue }
        & $addEvent 'response.output_item.added' @{ type = 'response.output_item.added'; output_index = $outputIndex; item = $outputItem }
        if ([string]$outputItem.type -eq 'message') {
            & $addEvent 'response.content_part.added' @{ type = 'response.content_part.added'; output_index = $outputIndex; content_index = 0; part = @{ type = 'output_text'; text = ''; annotations = @() } }
            $partText = ''
            if (@($outputItem.content).Count -gt 0) { $partText = [string]@($outputItem.content)[0].text }
            if ($partText) { & $addEvent 'response.output_text.delta' @{ type = 'response.output_text.delta'; output_index = $outputIndex; content_index = 0; delta = $partText } }
            & $addEvent 'response.output_text.done' @{ type = 'response.output_text.done'; output_index = $outputIndex; content_index = 0; text = $partText }
            & $addEvent 'response.content_part.done' @{ type = 'response.content_part.done'; output_index = $outputIndex; content_index = 0; part = @{ type = 'output_text'; text = $partText; annotations = @() } }
        }
        & $addEvent 'response.output_item.done' @{ type = 'response.output_item.done'; output_index = $outputIndex; item = $outputItem }
        $outputIndex++
    }
    & $addEvent 'response.completed' @{ type = 'response.completed'; response = $ResponsesObject }
    return ($events -join '')
}

function Start-GemmaProxyServer {
    param(
        [string]$HostAddress = '',
        [int]$Port = 0
    )
    if (-not $HostAddress) { $HostAddress = if ($script:CliProxyHost) { [string]$script:CliProxyHost } elseif ($GEMMA_PROXY_DEFAULT_HOST) { [string]$GEMMA_PROXY_DEFAULT_HOST } else { '127.0.0.1' } }
    if ($Port -le 0) { $Port = if ($script:CliProxyPort) { [int]$script:CliProxyPort } elseif ($GEMMA_PROXY_DEFAULT_PORT) { [int]$GEMMA_PROXY_DEFAULT_PORT } else { 11434 } }
    $proxyToken = [string]$GEMMA_PROXY_TOKEN
    $isLoopback = ($HostAddress -in @('127.0.0.1', 'localhost', '::1'))
    if (-not $isLoopback -and -not $proxyToken) {
        throw 'Refusing non-loopback proxy bind without MIRA_PROXY_TOKEN. Set the env var or bind 127.0.0.1.'
    }
    $listener = $null
    try {
        $listener = New-Object System.Net.HttpListener
        $prefix = 'http://' + $HostAddress + ':' + $Port + '/'
        $listener.Prefixes.Add($prefix)
        $listener.Start()
    } catch {
        throw ("Failed to start proxy on {0}:{1}: {2} (HttpListener may need a URLACL reservation: netsh http add urlacl url=http://{0}:{1}/ user=Everyone)" -f $HostAddress, $Port, $_.Exception.Message)
    }
    $script:GemmaProxyRunning = $true
    Write-Host ("[GEMMA proxy listening on {0} (provider={1} model={2}); Ctrl+C stops]" -f $prefix, $script:Provider, $script:MODEL) -ForegroundColor Green
    try {
        while ($script:GemmaProxyRunning) {
            $asyncContext = $listener.BeginGetContext($null, $null)
            while (-not $asyncContext.IsCompleted -and $script:GemmaProxyRunning) {
                try {
                    if (-not [Console]::IsInputRedirected -and [Console]::KeyAvailable) {
                        $proxyKey = [Console]::ReadKey($true)
                        if (Add-GemmaTypeAheadKey -Key $proxyKey) { $script:GemmaProxyRunning = $false; break }
                    }
                } catch {}
                Start-Sleep -Milliseconds 100
            }
            if (-not $script:GemmaProxyRunning) { break }
            $context = $listener.EndGetContext($asyncContext)
            $request = $context.Request
            $path = ([string]$request.Url.AbsolutePath).TrimEnd('/')
            if (-not $path) { $path = '/' }
            if ($request.HttpMethod -eq 'OPTIONS') {
                Write-GemmaProxyResponse -Context $context -Status 204 -Body ''
                continue
            }
            $isAnthropicPath = $path.StartsWith('/v1/messages')
            if ($proxyToken) {
                $authHeader = [string]$request.Headers['Authorization']
                $apiKeyHeader = [string]$request.Headers['X-Api-Key']
                if ($authHeader -ne ('Bearer ' + $proxyToken) -and $apiKeyHeader -ne $proxyToken) {
                    Write-GemmaProxyError -Context $context -Status 401 -Message 'unauthorized' -ErrorType 'authentication_error' -Anthropic $isAnthropicPath
                    continue
                }
            }
            try {
                if ($path -eq '/' -and $request.HttpMethod -eq 'GET') {
                    $rootInfo = @{ status = 'ok'; service = 'GEMMA proxy'; provider = [string]$script:Provider; model = [string]$script:MODEL; endpoints = @('/health', '/v1/models', '/v1/chat/completions', '/v1/messages', '/v1/messages/count_tokens', '/v1/responses', '/v1/completions', '/v1/embeddings', '/api/tags', '/api/chat') }
                    Write-GemmaProxyResponse -Context $context -Status 200 -Body ($rootInfo | ConvertTo-Json -Depth 4 -Compress)
                    continue
                }
                if ($path -eq '/health' -and $request.HttpMethod -eq 'GET') {
                    $health = @{ status = 'ok'; provider = [string]$script:Provider; model = [string]$script:MODEL }
                    Write-GemmaProxyResponse -Context $context -Status 200 -Body ($health | ConvertTo-Json -Compress)
                    continue
                }
                if ($path -eq '/v1/models' -and $request.HttpMethod -eq 'GET') {
                    Write-GemmaProxyResponse -Context $context -Status 200 -Body ((Get-GemmaProxyModels) | ConvertTo-Json -Depth 6 -Compress)
                    continue
                }
                if ($path -eq '/v1/messages/count_tokens' -and $request.HttpMethod -eq 'POST') {
                    $countBody = Read-GemmaProxyRequestJson -Context $context
                    $countText = [string]($countBody.messages | ConvertTo-Json -Depth 8 -Compress) + [string]$countBody.system
                    $countResponse = @{ input_tokens = Get-GemmaProxyEstimateTokens -Text $countText }
                    Write-GemmaProxyResponse -Context $context -Status 200 -Body ($countResponse | ConvertTo-Json -Compress)
                    continue
                }
                if ($path -eq '/v1/messages' -and $request.HttpMethod -eq 'POST') {
                    $anthropicBody = Read-GemmaProxyRequestJson -Context $context
                    $anthropicToolsError = Test-GemmaProxyToolsValid -Tools $anthropicBody.tools -Anthropic $true
                    if ($anthropicToolsError) {
                        Write-GemmaProxyError -Context $context -Status 400 -Message $anthropicToolsError -Anthropic $true
                        continue
                    }
                    $anthropicChatRequest = ConvertTo-GemmaProxyAnthropicRequest -Body $anthropicBody
                    $anthropicResult = Invoke-GemmaProxyChat -RequestBody $anthropicChatRequest
                    $anthropicMessage = ConvertFrom-GemmaProxyChatResultToAnthropic -Result $anthropicResult -Model ([string]$anthropicBody.model) -Usage $anthropicResult.Usage
                    if ([bool]$anthropicBody.stream) {
                        $anthropicSseBody = ConvertTo-GemmaProxyAnthropicSseBody -AnthropicMessage $anthropicMessage
                        Write-GemmaProxyResponse -Context $context -Status 200 -Body $anthropicSseBody -ContentType 'text/event-stream'
                    } else {
                        Write-GemmaProxyResponse -Context $context -Status 200 -Body ($anthropicMessage | ConvertTo-Json -Depth 10 -Compress)
                    }
                    continue
                }
                if ($path -eq '/v1/responses' -and $request.HttpMethod -eq 'POST') {
                    $responsesBody = Read-GemmaProxyRequestJson -Context $context
                    $responsesToolsError = Test-GemmaProxyToolsValid -Tools $responsesBody.tools
                    if ($responsesToolsError) {
                        Write-GemmaProxyError -Context $context -Status 400 -Message $responsesToolsError
                        continue
                    }
                    $responsesChatRequest = ConvertTo-GemmaProxyResponsesRequest -Body $responsesBody
                    $responsesResult = Invoke-GemmaProxyChat -RequestBody $responsesChatRequest
                    $responsesObject = ConvertFrom-GemmaProxyChatResultToResponses -Result $responsesResult -Model ([string]$responsesBody.model) -Usage $responsesResult.Usage
                    if ([bool]$responsesBody.stream) {
                        $responsesSseBody = ConvertTo-GemmaProxyResponsesSseBody -ResponsesObject $responsesObject
                        Write-GemmaProxyResponse -Context $context -Status 200 -Body $responsesSseBody -ContentType 'text/event-stream'
                    } else {
                        Write-GemmaProxyResponse -Context $context -Status 200 -Body ($responsesObject | ConvertTo-Json -Depth 10 -Compress)
                    }
                    continue
                }
                if ($path -eq '/v1/completions' -and $request.HttpMethod -eq 'POST') {
                    $legacyBody = Read-GemmaProxyRequestJson -Context $context
                    $legacyPromptText = ''
                    if ($legacyBody.prompt -is [System.Collections.IList]) { $legacyPromptText = [string]::Join("`n", @($legacyBody.prompt | ForEach-Object { [string]$_ })) }
                    else { $legacyPromptText = [string]$legacyBody.prompt }
                    $legacyChatRequest = [pscustomobject]@{ model = [string]$legacyBody.model; messages = @([pscustomobject]@{ role = 'user'; content = $legacyPromptText }); stream = [bool]$legacyBody.stream }
                    if ($legacyBody.max_tokens) { $legacyChatRequest | Add-Member -NotePropertyName max_tokens -NotePropertyValue ([int]$legacyBody.max_tokens) }
                    $legacyResult = Invoke-GemmaProxyChat -RequestBody $legacyChatRequest
                    $legacyCompletionId = 'cmpl-' + [guid]::NewGuid().ToString('N')
                    $legacyCreated = [int][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
                    if ([bool]$legacyBody.stream) {
                        $legacyChunk1 = @{ id = $legacyCompletionId; object = 'text_completion'; created = $legacyCreated; model = [string]$legacyResult.Model; choices = @(@{ index = 0; text = [string]$legacyResult.Content; finish_reason = $null }) }
                        $legacyChunk2 = @{ id = $legacyCompletionId; object = 'text_completion'; created = $legacyCreated; model = [string]$legacyResult.Model; choices = @(@{ index = 0; text = ''; finish_reason = [string]$legacyResult.FinishReason }) }
                        $legacySseBody = 'data: ' + ($legacyChunk1 | ConvertTo-Json -Depth 6 -Compress) + "`n`n" + 'data: ' + ($legacyChunk2 | ConvertTo-Json -Depth 6 -Compress) + "`n`n" + "data: [DONE]`n`n"
                        Write-GemmaProxyResponse -Context $context -Status 200 -Body $legacySseBody -ContentType 'text/event-stream'
                    } else {
                        $legacyCompletion = @{ id = $legacyCompletionId; object = 'text_completion'; created = $legacyCreated; model = [string]$legacyResult.Model; choices = @(@{ index = 0; text = [string]$legacyResult.Content; finish_reason = [string]$legacyResult.FinishReason }); usage = @{ prompt_tokens = [int]$legacyResult.Usage.prompt_tokens; completion_tokens = [int]$legacyResult.Usage.completion_tokens; total_tokens = ([int]$legacyResult.Usage.prompt_tokens + [int]$legacyResult.Usage.completion_tokens) } }
                        Write-GemmaProxyResponse -Context $context -Status 200 -Body ($legacyCompletion | ConvertTo-Json -Depth 8 -Compress)
                    }
                    continue
                }
                if ($path -eq '/v1/embeddings' -and $request.HttpMethod -eq 'POST') {
                    $embedBody = Read-GemmaProxyRequestJson -Context $context
                    $geminiEmbedKeys = @(Get-GeminiApiKeys)
                    if ($geminiEmbedKeys.Count -eq 0) {
                        Write-GemmaProxyError -Context $context -Status 501 -Message 'embeddings require a configured Gemini API key (GEMINI_API_KEY).' -ErrorType 'not_implemented'
                        continue
                    }
                    $embedModelName = [string]$embedBody.model
                    if ($embedModelName -and (Get-Command Split-GemmaQualifiedModel -ErrorAction SilentlyContinue)) {
                        $embedSplit = Split-GemmaQualifiedModel -Value $embedModelName
                        if ($null -ne $embedSplit) { $embedModelName = [string]$embedSplit.Model }
                    }
                    if ($embedModelName -notmatch 'embed') { $embedModelName = 'gemini-embedding-001' }
                    $embedInputs = @($embedBody.input)
                    $embedData = @()
                    $embedIndex = 0
                    foreach ($embedInput in $embedInputs) {
                        $embedPayloadJson = @{ content = @{ parts = @(@{ text = [string]$embedInput }) } } | ConvertTo-Json -Depth 6
                        $embedUri = 'https://generativelanguage.googleapis.com/v1beta/models/' + $embedModelName + ':embedContent'
                        $embedResponse = Invoke-RestMethod -Uri (Resolve-GemmaRequestUrl $embedUri) -Method Post -Headers @{ 'x-goog-api-key' = [string]$geminiEmbedKeys[0] } -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($embedPayloadJson)) -TimeoutSec 30 -ErrorAction Stop
                        $embedData += @{ object = 'embedding'; index = $embedIndex; embedding = @($embedResponse.embedding.values) }
                        $embedIndex++
                    }
                    $embedOut = @{ object = 'list'; data = @($embedData); model = $embedModelName; usage = @{ prompt_tokens = 0; total_tokens = 0 } }
                    Write-GemmaProxyResponse -Context $context -Status 200 -Body ($embedOut | ConvertTo-Json -Depth 8 -Compress)
                    continue
                }
                if ($path -eq '/api/tags' -and $request.HttpMethod -eq 'GET') {
                    $tagModels = @((Get-GemmaProxyModels).data | ForEach-Object { @{ name = [string]$_.id; model = [string]$_.id; modified_at = (Get-Date).ToUniversalTime().ToString('o'); size = 0; digest = ''; details = @{ format = 'gemma'; parameter_size = ''; family = '' } } })
                    Write-GemmaProxyResponse -Context $context -Status 200 -Body (@{ models = @($tagModels) } | ConvertTo-Json -Depth 6 -Compress)
                    continue
                }
                if ($path -eq '/api/chat' -and $request.HttpMethod -eq 'POST') {
                    $ollamaBody = Read-GemmaProxyRequestJson -Context $context
                    $ollamaChatRequest = [pscustomobject]@{ model = [string]$ollamaBody.model; messages = @($ollamaBody.messages); stream = [bool]$ollamaBody.stream }
                    if ($null -ne $ollamaBody.options -and $ollamaBody.options.num_predict) { $ollamaChatRequest | Add-Member -NotePropertyName max_tokens -NotePropertyValue ([int]$ollamaBody.options.num_predict) }
                    if ($null -ne $ollamaBody.options -and $null -ne $ollamaBody.options.PSObject.Properties['temperature']) { $ollamaChatRequest | Add-Member -NotePropertyName temperature -NotePropertyValue ([double]$ollamaBody.options.temperature) }
                    if ($null -ne $ollamaBody.tools -and @($ollamaBody.tools).Count -gt 0) { $ollamaChatRequest | Add-Member -NotePropertyName tools -NotePropertyValue @($ollamaBody.tools) }
                    $ollamaResult = Invoke-GemmaProxyChat -RequestBody $ollamaChatRequest
                    $ollamaMessage = @{ role = 'assistant'; content = [string]$ollamaResult.Content }
                    if (@($ollamaResult.ToolCalls).Count -gt 0) {
                        $ollamaToolCalls = @()
                        foreach ($ollamaToolCall in @($ollamaResult.ToolCalls)) {
                            $ollamaArgsObject = @{}
                            try { if ($ollamaToolCall.arguments) { $ollamaArgsObject = ([string]$ollamaToolCall.arguments | ConvertFrom-Json -ErrorAction Stop) } } catch {}
                            $ollamaToolCalls += @{ function = @{ name = [string]$ollamaToolCall.name; arguments = $ollamaArgsObject } }
                        }
                        $ollamaMessage.tool_calls = @($ollamaToolCalls)
                    }
                    $ollamaModelName = if ($ollamaResult.Model) { [string]$ollamaResult.Model } else { [string]$ollamaBody.model }
                    $ollamaDoneReason = if ([string]$ollamaResult.FinishReason -eq 'length') { 'length' } elseif ([string]$ollamaResult.FinishReason -eq 'tool_calls') { 'tool_calls' } else { 'stop' }
                    if ([bool]$ollamaBody.stream) {
                        $ollamaLines = @()
                        $ollamaLines += (@{ model = $ollamaModelName; message = $ollamaMessage; done = $false } | ConvertTo-Json -Depth 8 -Compress)
                        $ollamaLines += (@{ model = $ollamaModelName; message = @{ role = 'assistant'; content = '' }; done = $true; done_reason = $ollamaDoneReason; total_duration = 0; prompt_eval_count = [int]$ollamaResult.Usage.prompt_tokens; eval_count = [int]$ollamaResult.Usage.completion_tokens } | ConvertTo-Json -Depth 8 -Compress)
                        Write-GemmaProxyResponse -Context $context -Status 200 -Body ([string]::Join("`n", $ollamaLines) + "`n") -ContentType 'application/x-ndjson'
                    } else {
                        $ollamaResponse = @{ model = $ollamaModelName; message = $ollamaMessage; done = $true; done_reason = $ollamaDoneReason; prompt_eval_count = [int]$ollamaResult.Usage.prompt_tokens; eval_count = [int]$ollamaResult.Usage.completion_tokens }
                        Write-GemmaProxyResponse -Context $context -Status 200 -Body ($ollamaResponse | ConvertTo-Json -Depth 8 -Compress)
                    }
                    continue
                }
                if ($path -eq '/v1/chat/completions' -and $request.HttpMethod -eq 'POST') {
                    $requestBody = Read-GemmaProxyRequestJson -Context $context
                    $chatToolsValidationError = Test-GemmaProxyToolsValid -Tools $requestBody.tools
                    if ($chatToolsValidationError) {
                        Write-GemmaProxyError -Context $context -Status 400 -Message $chatToolsValidationError
                        continue
                    }
                    $chatResult = Invoke-GemmaProxyChat -RequestBody $requestBody
                    $completionId = 'chatcmpl-' + [guid]::NewGuid().ToString('N')
                    if ([bool]$requestBody.stream) {
                        $sseBody = ''
                        $includeRoleForNextChunk = $true
                        if ($chatResult.Reasoning) {
                            $sseBody += ConvertTo-GemmaProxySseChunk -Content '' -Model $chatResult.Model -Reasoning ([string]$chatResult.Reasoning) -CompletionId $completionId -IncludeRole $true
                            $includeRoleForNextChunk = $false
                        }
                        $sseBody += ConvertTo-GemmaProxySseChunk -Content ([string]$chatResult.Content) -Model $chatResult.Model -ToolCalls @($chatResult.ToolCalls) -CompletionId $completionId -IncludeRole $includeRoleForNextChunk
                        $sseBody += ConvertTo-GemmaProxySseChunk -Content '' -Model $chatResult.Model -Final $true -ToolCalls @($chatResult.ToolCalls) -CompletionId $completionId -FinishReason ([string]$chatResult.FinishReason)
                        if ($null -ne $requestBody.stream_options -and [bool]$requestBody.stream_options.include_usage) {
                            $sseBody += ConvertTo-GemmaProxySseChunk -Content '' -Model $chatResult.Model -CompletionId $completionId -Usage $chatResult.Usage -UsageChunkOnly $true
                        }
                        $sseBody += "data: [DONE]`n`n"
                        Write-GemmaProxyResponse -Context $context -Status 200 -Body $sseBody -ContentType 'text/event-stream'
                    } else {
                        $completion = ConvertTo-GemmaProxyChatCompletion -Content ([string]$chatResult.Content) -Model $chatResult.Model -Reasoning ([string]$chatResult.Reasoning) -ToolCalls @($chatResult.ToolCalls) -Usage $chatResult.Usage -FinishReason ([string]$chatResult.FinishReason) -CompletionId $completionId
                        Write-GemmaProxyResponse -Context $context -Status 200 -Body ($completion | ConvertTo-Json -Depth 8 -Compress)
                    }
                    continue
                }
                Write-GemmaProxyError -Context $context -Status 404 -Message 'not found' -Anthropic $isAnthropicPath
            } catch {
                Write-GemmaProxyError -Context $context -Status 500 -Message ([string]$_.Exception.Message) -ErrorType 'api_error' -Anthropic $isAnthropicPath
            }
        }
    } finally {
        $script:GemmaProxyRunning = $false
        try { $listener.Stop() } catch {}
        try { $listener.Close() } catch {}
        Write-Host '[GEMMA proxy stopped.]' -ForegroundColor Yellow
    }
}

function Invoke-GemmaProxyCommand {
    param([string]$Argument = '')
    $value = ([string]$Argument).Trim().ToLowerInvariant()
    switch ($value) {
        'stop' { $script:GemmaProxyRunning = $false; Write-Host '[Proxy stop requested (takes effect at the next server poll).]' -ForegroundColor Yellow }
        'status' { Write-Host ("[Proxy running: {0}; host={1} port={2} provider={3} model={4}]" -f $script:GemmaProxyRunning, $script:CliProxyHost, $script:CliProxyPort, $script:Provider, $script:MODEL) -ForegroundColor Cyan }
        'start' { Start-GemmaProxyServer }
        default { Write-Host 'Usage: .proxy start | stop | status' -ForegroundColor Yellow }
    }
}
