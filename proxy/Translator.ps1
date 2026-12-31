# WINDOWS POWERSHELL 5.1 / POWERSHELL 7+
# OpenAI-compatible <-> GEMMA translation helpers for the local proxy (step 10).
# Gemini 3 thoughtSignature LRU (2-helper.md section 6): OpenAI tool_calls have
# no signature field, so call_id -> thoughtSignature is cached here (bounded,
# thread-safe) and re-attached when translating tool_calls back to Gemini parts.

if ($null -eq $script:GemmaThoughtSignatureCache) { $script:GemmaThoughtSignatureCache = [hashtable]::Synchronized(@{}) }
if ($null -eq $script:GemmaThoughtSignatureOrder) { $script:GemmaThoughtSignatureOrder = New-Object 'System.Collections.ArrayList' }
if ($null -eq $script:GemmaThoughtSignatureLock) { $script:GemmaThoughtSignatureLock = New-Object object }
$script:GemmaThoughtSignatureMax = 256

function Set-GemmaThoughtSignature {
    param([string]$CallId, [string]$Signature)
    if (-not $CallId -or -not $Signature) { return }
    $lockTaken = $false
    [System.Threading.Monitor]::Enter($script:GemmaThoughtSignatureLock, [ref]$lockTaken)
    try {
        if ($script:GemmaThoughtSignatureCache.ContainsKey($CallId)) {
            [void]$script:GemmaThoughtSignatureOrder.Remove($CallId)
        }
        $script:GemmaThoughtSignatureCache[$CallId] = $Signature
        [void]$script:GemmaThoughtSignatureOrder.Add($CallId)
        while ($script:GemmaThoughtSignatureOrder.Count -gt [int]$script:GemmaThoughtSignatureMax) {
            $evictId = [string]$script:GemmaThoughtSignatureOrder[0]
            [void]$script:GemmaThoughtSignatureOrder.RemoveAt(0)
            [void]$script:GemmaThoughtSignatureCache.Remove($evictId)
        }
    } finally {
        if ($lockTaken) { [System.Threading.Monitor]::Exit($script:GemmaThoughtSignatureLock) }
    }
}

function Get-GemmaThoughtSignature {
    param([string]$CallId)
    if (-not $CallId) { return '' }
    $lockTaken = $false
    [System.Threading.Monitor]::Enter($script:GemmaThoughtSignatureLock, [ref]$lockTaken)
    try {
        if (-not $script:GemmaThoughtSignatureCache.ContainsKey($CallId)) { return '' }
        $signatureValue = [string]$script:GemmaThoughtSignatureCache[$CallId]
        [void]$script:GemmaThoughtSignatureOrder.Remove($CallId)
        [void]$script:GemmaThoughtSignatureOrder.Add($CallId)
        return $signatureValue
    } finally {
        if ($lockTaken) { [System.Threading.Monitor]::Exit($script:GemmaThoughtSignatureLock) }
    }
}

function ConvertTo-GemmaProxyContents {
    param([object[]]$Messages)
    $contents = New-Object 'System.Collections.ArrayList'
    $callNameById = @{}
    $pendingToolParts = New-Object 'System.Collections.Generic.List[object]'
    $flushPendingToolParts = {
        if ($pendingToolParts.Count -gt 0) {
            [void]$contents.Add(@{ role = 'user'; parts = @($pendingToolParts.ToArray()) })
            $pendingToolParts.Clear()
        }
    }
    foreach ($message in @($Messages)) {
        if ($null -eq $message) { continue }
        $role = [string]$message.role
        if ($role -eq 'tool') {
            $toolText = ''
            if ($message.content -is [string]) { $toolText = [string]$message.content }
            elseif ($null -ne $message.content) {
                $toolText = [string]::Join("`n", @($message.content | Where-Object { $_.type -eq 'text' -or $_.text } | ForEach-Object { [string]$_.text }))
            }
            $toolCallId = [string]$message.tool_call_id
            $resolvedToolName = 'tool'
            if ($callNameById.ContainsKey($toolCallId)) { $resolvedToolName = [string]$callNameById[$toolCallId] }
            elseif ($message.name) { $resolvedToolName = [string]$message.name }
            [void]$pendingToolParts.Add(@{ functionResponse = @{ id = $toolCallId; name = $resolvedToolName; response = @{ output = $toolText } } })
            continue
        }
        if ($role -eq 'system') { continue }
        & $flushPendingToolParts
        $geminiRole = if ($role -eq 'assistant') { 'model' } else { 'user' }
        $text = ''
        if ($message.content -is [string]) { $text = [string]$message.content }
        elseif ($null -ne $message.content) {
            $text = [string]::Join("`n", @($message.content | Where-Object { $_.type -eq 'text' -or $_.text } | ForEach-Object { [string]$_.text }))
        }
        $parts = @()
        if ($text) { $parts += @{ text = $text } }
        foreach ($toolCall in @($message.tool_calls)) {
            if ($null -eq $toolCall) { continue }
            $callId = [string]$toolCall.id
            $callName = [string]$toolCall.function.name
            if (-not $callName -and $toolCall.name) { $callName = [string]$toolCall.name }
            if ($callId -and $callName) { $callNameById[$callId] = $callName }
            $callArgs = @{}
            $rawArguments = [string]$toolCall.function.arguments
            if (-not $rawArguments -and $toolCall.function.args) { $rawArguments = $toolCall.function.args | ConvertTo-Json -Depth 10 -Compress }
            if ($rawArguments) {
                try { $callArgs = $rawArguments | ConvertFrom-Json -ErrorAction Stop } catch { $callArgs = @{ _raw_arguments = $rawArguments } }
            }
            $functionCallPart = @{ functionCall = @{ id = $callId; name = $callName; args = $callArgs } }
            $cachedSignature = Get-GemmaThoughtSignature -CallId $callId
            if ($cachedSignature) { $functionCallPart.thoughtSignature = $cachedSignature }
            $parts += $functionCallPart
        }
        if ($message.content -is [System.Collections.IList]) {
            foreach ($contentPart in @($message.content)) {
                if ($null -eq $contentPart) { continue }
                if ([string]$contentPart.type -in @('image_url', 'input_image', 'image')) {
                    $proxyImagePart = ConvertTo-GemmaProxyImagePart -Part $contentPart
                    if ($null -ne $proxyImagePart) { $parts += $proxyImagePart }
                }
            }
        }
        if ($parts.Count -eq 0) { $parts = @(@{ text = $text }) }
        [void]$contents.Add(@{ role = $geminiRole; parts = $parts })
    }
    & $flushPendingToolParts
    return $contents
}

function Get-GemmaProxySystemText {
    param([object[]]$Messages)
    $systemParts = @()
    foreach ($message in @($Messages)) {
        if ($null -ne $message -and [string]$message.role -eq 'system' -and $message.content) {
            $systemParts += [string]$message.content
        }
    }
    return [string]::Join("`n", $systemParts)
}

function ConvertTo-GemmaProxyChatCompletion {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Content,
        [string]$Model = '',
        [string]$Reasoning = '',
        [object[]]$ToolCalls = @(),
        [object]$Usage = $null,
        [string]$FinishReason = '',
        [string]$CompletionId = ''
    )
    $message = @{ role = 'assistant'; content = $Content }
    if ($Reasoning) { $message.reasoning_content = $Reasoning }
    if (@($ToolCalls).Count -gt 0) {
        $message.tool_calls = @(@($ToolCalls) | ForEach-Object {
            @{ id = [string]$_.id; type = 'function'; function = @{ name = [string]$_.name; arguments = [string]$_.arguments } }
        })
    }
    $effectiveFinishReason = [string]$FinishReason
    if (-not $effectiveFinishReason) {
        $effectiveFinishReason = if (@($ToolCalls).Count -gt 0) { 'tool_calls' } else { 'stop' }
    }
    $completionObject = @{
        id = if ($CompletionId) { $CompletionId } else { ('chatcmpl-' + [guid]::NewGuid().ToString('N')) }
        object = 'chat.completion'
        created = [int][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        model = if ($Model) { $Model } else { [string]$script:MODEL }
        choices = @(@{
            index = 0
            message = $message
            finish_reason = $effectiveFinishReason
        })
    }
    if ($null -ne $Usage) {
        $completionObject.usage = @{
            prompt_tokens = [int]$Usage.prompt_tokens
            completion_tokens = [int]$Usage.completion_tokens
            total_tokens = ([int]$Usage.prompt_tokens + [int]$Usage.completion_tokens)
        }
    }
    return $completionObject
}

function ConvertTo-GemmaProxySseChunk {
    param(
        [string]$Content,
        [string]$Model = '',
        [string]$Reasoning = '',
        [bool]$Final = $false,
        [object[]]$ToolCalls = @(),
        [string]$CompletionId = '',
        [bool]$IncludeRole = $false,
        [object]$Usage = $null,
        [bool]$UsageChunkOnly = $false,
        [string]$FinishReason = ''
    )
    $delta = @{}
    if ($IncludeRole) { $delta.role = 'assistant' }
    if ($Reasoning) { $delta.reasoning_content = $Reasoning }
    if ($Content) { $delta.content = $Content }
    if (@($ToolCalls).Count -gt 0) {
        $indexedToolCalls = @()
        $toolCallIndex = 0
        foreach ($toolCallItem in @($ToolCalls)) {
            $indexedToolCalls += @{ index = $toolCallIndex; id = [string]$toolCallItem.id; type = 'function'; function = @{ name = [string]$toolCallItem.name; arguments = [string]$toolCallItem.arguments } }
            $toolCallIndex++
        }
        $delta.tool_calls = @($indexedToolCalls)
    }
    $chunkFinishReason = [string]$FinishReason
    if ($Final -and -not $chunkFinishReason) {
        $chunkFinishReason = if (@($ToolCalls).Count -gt 0) { 'tool_calls' } else { 'stop' }
    }
    if ($Final) { $delta = @{ role = 'assistant' } }
    $chunkChoices = @()
    if (-not $UsageChunkOnly) {
        $chunkChoices = @(@{
            index = 0
            delta = $delta
            finish_reason = if ($Final) { $chunkFinishReason } else { $null }
        })
    }
    $chunk = @{
        id = if ($CompletionId) { $CompletionId } else { ('chatcmpl-' + [guid]::NewGuid().ToString('N')) }
        object = 'chat.completion.chunk'
        created = [int][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        model = if ($Model) { $Model } else { [string]$script:MODEL }
        choices = @($chunkChoices)
    }
    if ($null -ne $Usage) {
        $chunk.usage = @{
            prompt_tokens = [int]$Usage.prompt_tokens
            completion_tokens = [int]$Usage.completion_tokens
            total_tokens = ([int]$Usage.prompt_tokens + [int]$Usage.completion_tokens)
        }
    }
    return ('data: ' + ($chunk | ConvertTo-Json -Depth 8 -Compress) + "`n`n")
}

function Get-GemmaProxyEstimateTokens {
    param([AllowEmptyString()][string]$Text)
    if (-not $Text) { return 1 }
    return [Math]::Max(1, [int][Math]::Ceiling($Text.Length / 4.0))
}

function ConvertTo-GemmaProxyImagePart {
    param([object]$Part)
    if ($null -eq $Part) { return $null }
    $url = ''
    if ($Part.image_url) {
        if ($Part.image_url -is [string]) { $url = [string]$Part.image_url }
        elseif ($Part.image_url.url) { $url = [string]$Part.image_url.url }
    }
    if (-not $url -and $Part.imageUrl) { $url = [string]$Part.imageUrl }
    if (-not $url) { return $null }
    if ($url -match '^data:([^;,]+)?(;base64)?,(.*)$') {
        $mimeType = if ($matches[1]) { [string]$matches[1] } else { 'image/png' }
        return @{ inline_data = @{ mime_type = $mimeType; data = [string]$matches[3] } }
    }
    if ($url -match '^https?://') {
        try {
            $imageRequest = [System.Net.HttpWebRequest]::Create($url)
            $imageRequest.Timeout = 15000
            $imageRequest.ReadWriteTimeout = 15000
            $imageResponse = $imageRequest.GetResponse()
            try {
                $mimeType = [string]$imageResponse.ContentType
                if (-not $mimeType) { $mimeType = 'image/png' }
                $responseStream = $imageResponse.GetResponseStream()
                $memory = New-Object System.IO.MemoryStream
                $responseStream.CopyTo($memory)
                $imageBytes = $memory.ToArray()
                $memory.Dispose()
                if ($imageBytes.Length -gt 10MB) { return $null }
                return @{ inline_data = @{ mime_type = ($mimeType -split ';')[0].Trim(); data = [Convert]::ToBase64String($imageBytes) } }
            } finally { $imageResponse.Close() }
        } catch { return $null }
    }
    return $null
}

function Apply-GemmaProxyGenerationLimits {
    param(
        [AllowEmptyString()][string]$Content,
        [object]$StopSequences = $null,
        [int]$MaxTokens = 0,
        [string]$ResponseFormat = ''
    )
    $text = [string]$Content
    $lengthLimited = $false
    if ($null -ne $StopSequences) {
        foreach ($stopSequence in @($StopSequences)) {
            if (-not $stopSequence) { continue }
            $stopText = [string]$stopSequence
            $stopIndex = $text.IndexOf($stopText, [StringComparison]::Ordinal)
            if ($stopIndex -ge 0) { $text = $text.Substring(0, $stopIndex) }
        }
    }
    if ($MaxTokens -gt 0 -and $text.Length -gt ($MaxTokens * 4)) {
        $cutLength = $MaxTokens * 4
        $lastSpace = $text.LastIndexOf(' ', $cutLength)
        if ($lastSpace -gt ($cutLength / 2)) { $cutLength = $lastSpace }
        $text = $text.Substring(0, $cutLength)
        $lengthLimited = $true
    }
    if ($ResponseFormat -eq 'json_object') {
        $trimmed = $text.Trim()
        if ($trimmed.StartsWith('```')) {
            $trimmed = $trimmed -replace '(?s)^```(?:json)?\s*', ''
            $trimmed = $trimmed -replace '(?s)\s*```\s*$', ''
            $text = $trimmed
        }
    }
    return [pscustomobject]@{ Content = $text; LengthLimited = $lengthLimited }
}

function ConvertFrom-GemmaProxyTextToolCall {
    param(
        [AllowEmptyString()][string]$Text,
        [object[]]$ToolNames = @()
    )
    if (-not $Text -or @($ToolNames).Count -eq 0) { return $null }
    $candidates = New-Object 'System.Collections.Generic.List[string]'
    foreach ($fenceMatch in [regex]::Matches($Text, '(?s)```(?:json)?\s*(.*?)\s*```')) { [void]$candidates.Add($fenceMatch.Groups[1].Value) }
    [void]$candidates.Add($Text.Trim())
    foreach ($candidate in $candidates) {
        if (-not $candidate) { continue }
        $parsedCall = $null
        try { $parsedCall = $candidate | ConvertFrom-Json -ErrorAction Stop } catch { continue }
        if ($null -eq $parsedCall -or $parsedCall -is [System.Collections.IList]) { continue }
        $callSource = $parsedCall
        if ($null -ne $parsedCall.PSObject.Properties['tool_call'] -and $null -ne $parsedCall.tool_call) { $callSource = $parsedCall.tool_call }
        $callName = ''
        foreach ($nameField in @('name', 'tool', 'tool_name')) {
            if ($null -ne $callSource.PSObject.Properties[$nameField] -and $callSource.$nameField) { $callName = [string]$callSource.$nameField; break }
        }
        if (-not $callName -and $null -ne $callSource.PSObject.Properties['function'] -and $callSource.function -and $callSource.function.name) { $callName = [string]$callSource.function.name }
        if (-not $callName -or @($ToolNames) -notcontains $callName) { continue }
        $rawArgs = $null
        $hasArgs = $false
        foreach ($argsField in @('arguments', 'input', 'parameters', 'args')) {
            if ($null -ne $callSource.PSObject.Properties[$argsField]) { $rawArgs = $callSource.$argsField; $hasArgs = $true; break }
        }
        if (-not $hasArgs -and $null -ne $callSource.PSObject.Properties['function'] -and $callSource.function -and $null -ne $callSource.function.PSObject.Properties['arguments']) {
            $rawArgs = $callSource.function.arguments; $hasArgs = $true
        }
        $argsObject = @{}
        if ($rawArgs -is [string]) {
            if ($rawArgs.Trim()) { try { $argsObject = $rawArgs | ConvertFrom-Json -ErrorAction Stop } catch { $argsObject = @{} } }
        } elseif ($null -ne $rawArgs) { $argsObject = $rawArgs }
        return [pscustomobject]@{ Name = $callName; Arguments = $argsObject; ArgumentsJson = ($argsObject | ConvertTo-Json -Depth 10 -Compress) }
    }
    return $null
}

function ConvertTo-GemmaProxyAnthropicRequest {
    param([Parameter(Mandatory = $true)][object]$Body)
    $messages = New-Object 'System.Collections.Generic.List[object]'
    $systemText = ''
    if ($Body.system -is [string]) { $systemText = [string]$Body.system }
    elseif ($null -ne $Body.system) {
        $systemText = [string]::Join("`n", @($Body.system | Where-Object { $_.type -eq 'text' -or $_.text } | ForEach-Object { [string]$_.text }))
    }
    if ($systemText) { [void]$messages.Add([pscustomobject]@{ role = 'system'; content = $systemText }) }
    foreach ($message in @($Body.messages)) {
        if ($null -eq $message) { continue }
        $isAssistant = ([string]$message.role -eq 'assistant')
        if ($message.content -is [string]) {
            [void]$messages.Add([pscustomobject]@{ role = $(if ($isAssistant) { 'assistant' } else { 'user' }); content = [string]$message.content })
            continue
        }
        $blocks = @($message.content)
        if ($isAssistant) {
            $textParts = @()
            $toolCalls = @()
            foreach ($block in $blocks) {
                if ($null -eq $block) { continue }
                if ([string]$block.type -eq 'text') { $textParts += [string]$block.text }
                elseif ([string]$block.type -eq 'tool_use') {
                    $toolCalls += [pscustomobject]@{ id = [string]$block.id; type = 'function'; function = [pscustomobject]@{ name = [string]$block.name; arguments = ([string]($block.input | ConvertTo-Json -Depth 10 -Compress)) } }
                }
            }
            $assistantMessage = [pscustomobject]@{ role = 'assistant'; content = [string]::Join("`n", $textParts) }
            if ($toolCalls.Count -gt 0) { $assistantMessage | Add-Member -NotePropertyName tool_calls -NotePropertyValue @($toolCalls) }
            [void]$messages.Add($assistantMessage)
        } else {
            $toolResultMessages = @()
            $userTexts = @()
            $userImages = @()
            foreach ($block in $blocks) {
                if ($null -eq $block) { continue }
                if ([string]$block.type -eq 'text') { $userTexts += [string]$block.text }
                elseif ([string]$block.type -eq 'tool_result') {
                    $resultText = ''
                    if ($block.content -is [string]) { $resultText = [string]$block.content }
                    elseif ($null -ne $block.content) { $resultText = [string]::Join("`n", @($block.content | Where-Object { $_.type -eq 'text' -or $_.text } | ForEach-Object { [string]$_.text })) }
                    $toolResultMessages += [pscustomobject]@{ role = 'tool'; tool_call_id = [string]$block.tool_use_id; content = $resultText }
                } elseif ([string]$block.type -eq 'image') {
                    $source = $block.source
                    if ($null -ne $source -and [string]$source.type -eq 'base64') {
                        $userImages += [pscustomobject]@{ type = 'image_url'; image_url = [pscustomobject]@{ url = ('data:{0};base64,{1}' -f [string]$source.media_type, [string]$source.data) } }
                    } elseif ($null -ne $source -and [string]$source.type -eq 'url') {
                        $userImages += [pscustomobject]@{ type = 'image_url'; image_url = [pscustomobject]@{ url = [string]$source.url } }
                    }
                }
            }
            foreach ($toolResultMessage in $toolResultMessages) { [void]$messages.Add($toolResultMessage) }
            if ($userImages.Count -gt 0) {
                $contentParts = @($userImages)
                if ($userTexts.Count -gt 0) { $contentParts += [pscustomobject]@{ type = 'text'; text = [string]::Join("`n", $userTexts) } }
                [void]$messages.Add([pscustomobject]@{ role = 'user'; content = @($contentParts) })
            } elseif ($userTexts.Count -gt 0) {
                [void]$messages.Add([pscustomobject]@{ role = 'user'; content = [string]::Join("`n", $userTexts) })
            }
        }
    }
    $openAiTools = @()
    foreach ($anthropicTool in @($Body.tools)) {
        if ($null -eq $anthropicTool -or -not $anthropicTool.name) { continue }
        $parameters = if ($null -ne $anthropicTool.PSObject.Properties['input_schema']) { $anthropicTool.input_schema } else { @{ type = 'object'; properties = @{} } }
        $openAiTools += [pscustomobject]@{ type = 'function'; function = [pscustomobject]@{ name = [string]$anthropicTool.name; description = [string]$anthropicTool.description; parameters = $parameters } }
    }
    $openAiToolChoice = $null
    if ($null -ne $Body.tool_choice) {
        switch ([string]$Body.tool_choice.type) {
            'auto' { $openAiToolChoice = 'auto' }
            'any' { $openAiToolChoice = 'required' }
            'none' { $openAiToolChoice = 'none' }
            'tool' { $openAiToolChoice = [pscustomobject]@{ type = 'function'; function = [pscustomobject]@{ name = [string]$Body.tool_choice.name } } }
        }
    }
    $chatRequest = [pscustomobject]@{
        model = [string]$Body.model
        messages = @($messages.ToArray())
        stream = [bool]$Body.stream
    }
    if ($Body.max_tokens) { $chatRequest | Add-Member -NotePropertyName max_tokens -NotePropertyValue ([int]$Body.max_tokens) }
    if ($null -ne $Body.PSObject.Properties['temperature'] -and $null -ne $Body.temperature) { $chatRequest | Add-Member -NotePropertyName temperature -NotePropertyValue ([double]$Body.temperature) }
    if ($null -ne $Body.PSObject.Properties['top_p'] -and $null -ne $Body.top_p) { $chatRequest | Add-Member -NotePropertyName top_p -NotePropertyValue ([double]$Body.top_p) }
    if ($null -ne $Body.stop_sequences -and @($Body.stop_sequences).Count -gt 0) { $chatRequest | Add-Member -NotePropertyName stop -NotePropertyValue @($Body.stop_sequences) }
    if ($openAiTools.Count -gt 0) {
        $chatRequest | Add-Member -NotePropertyName tools -NotePropertyValue @($openAiTools)
        if ($null -ne $openAiToolChoice) { $chatRequest | Add-Member -NotePropertyName tool_choice -NotePropertyValue $openAiToolChoice }
    }
    return $chatRequest
}

function ConvertFrom-GemmaProxyChatResultToAnthropic {
    param(
        [Parameter(Mandatory = $true)][object]$Result,
        [string]$Model = '',
        [object]$Usage = $null
    )
    $contentBlocks = @()
    $contentText = [string]$Result.Content
    if ($contentText) { $contentBlocks += @{ type = 'text'; text = $contentText } }
    foreach ($toolCall in @($Result.ToolCalls)) {
        if ($null -eq $toolCall) { continue }
        $parsedArguments = @{}
        if ($toolCall.arguments) { try { $parsedArguments = ([string]$toolCall.arguments | ConvertFrom-Json -ErrorAction Stop) } catch { $parsedArguments = @{} } }
        $contentBlocks += @{ type = 'tool_use'; id = [string]$toolCall.id; name = [string]$toolCall.name; input = $parsedArguments }
    }
    if ($contentBlocks.Count -eq 0) { $contentBlocks = @(@{ type = 'text'; text = '' }) }
    $hasToolUse = @($contentBlocks | Where-Object { $_.type -eq 'tool_use' }).Count -gt 0
    $stopReason = 'end_turn'
    if ($Result.FinishReason -eq 'length') { $stopReason = 'max_tokens' }
    elseif ($hasToolUse -or $Result.FinishReason -eq 'tool_calls') { $stopReason = 'tool_use' }
    $inputTokens = 0; $outputTokens = 0
    if ($null -ne $Usage) { $inputTokens = [int]$Usage.prompt_tokens; $outputTokens = [int]$Usage.completion_tokens }
    return @{
        id = ('msg_' + [guid]::NewGuid().ToString('N'))
        type = 'message'
        role = 'assistant'
        model = if ($Model) { $Model } else { [string]$Result.Model }
        content = @($contentBlocks)
        stop_reason = $stopReason
        stop_sequence = $null
        usage = @{ input_tokens = $inputTokens; output_tokens = $outputTokens }
    }
}

function ConvertTo-GemmaProxyResponsesRequest {
    param([Parameter(Mandatory = $true)][object]$Body)
    $messages = New-Object 'System.Collections.Generic.List[object]'
    if ($Body.instructions) { [void]$messages.Add([pscustomobject]@{ role = 'system'; content = [string]$Body.instructions }) }
    if ($Body.input -is [string]) {
        [void]$messages.Add([pscustomobject]@{ role = 'user'; content = [string]$Body.input })
    } else {
        foreach ($inputItem in @($Body.input)) {
            if ($null -eq $inputItem) { continue }
            $itemType = [string]$inputItem.type
            if ($itemType -eq 'function_call') {
                $callArgs = [string]$inputItem.arguments
                [void]$messages.Add([pscustomobject]@{ role = 'assistant'; content = ''; tool_calls = @([pscustomobject]@{ id = [string]$inputItem.call_id; type = 'function'; function = [pscustomobject]@{ name = [string]$inputItem.name; arguments = $callArgs } }) })
                continue
            }
            if ($itemType -eq 'function_call_output') {
                [void]$messages.Add([pscustomobject]@{ role = 'tool'; tool_call_id = [string]$inputItem.call_id; content = [string]$inputItem.output })
                continue
            }
            $itemRole = if ($inputItem.role) { [string]$inputItem.role } else { 'user' }
            if ($inputItem.content -is [string]) {
                [void]$messages.Add([pscustomobject]@{ role = $itemRole; content = [string]$inputItem.content })
            } elseif ($null -ne $inputItem.content) {
                $convertedParts = @()
                foreach ($inputPart in @($inputItem.content)) {
                    if ($null -eq $inputPart) { continue }
                    if ([string]$inputPart.type -in @('input_text', 'output_text', 'text')) {
                        $convertedParts += [pscustomobject]@{ type = 'text'; text = [string]$inputPart.text }
                    } elseif ([string]$inputPart.type -in @('input_image', 'image_url')) {
                        $convertedParts += $inputPart
                    }
                }
                [void]$messages.Add([pscustomobject]@{ role = $itemRole; content = @($convertedParts) })
            }
        }
    }
    $chatRequest = [pscustomobject]@{ model = [string]$Body.model; messages = @($messages.ToArray()); stream = [bool]$Body.stream }
    if ($Body.max_output_tokens) { $chatRequest | Add-Member -NotePropertyName max_tokens -NotePropertyValue ([int]$Body.max_output_tokens) }
    if ($null -ne $Body.PSObject.Properties['temperature'] -and $null -ne $Body.temperature) { $chatRequest | Add-Member -NotePropertyName temperature -NotePropertyValue ([double]$Body.temperature) }
    if ($null -ne $Body.PSObject.Properties['top_p'] -and $null -ne $Body.top_p) { $chatRequest | Add-Member -NotePropertyName top_p -NotePropertyValue ([double]$Body.top_p) }
    if ($null -ne $Body.tools -and @($Body.tools).Count -gt 0) {
        $responsesTools = @()
        foreach ($responsesTool in @($Body.tools)) {
            if ($null -eq $responsesTool) { continue }
            if ([string]$responsesTool.type -eq 'web_search') { continue }
            $toolName = [string]$responsesTool.name
            if (-not $toolName -and $null -ne $responsesTool.function) { $toolName = [string]$responsesTool.function.name }
            if (-not $toolName) { continue }
            $toolParameters = $responsesTool.parameters
            if (-not $toolParameters -and $null -ne $responsesTool.function) { $toolParameters = $responsesTool.function.parameters }
            if (-not $toolParameters) { $toolParameters = @{ type = 'object'; properties = @{} } }
            $responsesTools += [pscustomobject]@{ type = 'function'; function = [pscustomobject]@{ name = $toolName; description = [string]$responsesTool.description; parameters = $toolParameters } }
        }
        if ($responsesTools.Count -gt 0) {
            $chatRequest | Add-Member -NotePropertyName tools -NotePropertyValue @($responsesTools)
            if ($null -ne $Body.PSObject.Properties['tool_choice']) { $chatRequest | Add-Member -NotePropertyName tool_choice -NotePropertyValue $Body.tool_choice }
        }
    }
    return $chatRequest
}

function ConvertFrom-GemmaProxyChatResultToResponses {
    param(
        [Parameter(Mandatory = $true)][object]$Result,
        [string]$Model = '',
        [object]$Usage = $null
    )
    $outputItems = @()
    $outputText = [string]$Result.Content
    $messageContent = @()
    if ($outputText -or @($Result.ToolCalls).Count -eq 0) {
        $messageContent += @{ type = 'output_text'; text = $outputText; annotations = @() }
    }
    if ($messageContent.Count -gt 0) {
        $outputItems += @{ type = 'message'; id = ('msg_' + [guid]::NewGuid().ToString('N')); role = 'assistant'; status = 'completed'; content = @($messageContent) }
    }
    foreach ($toolCall in @($Result.ToolCalls)) {
        if ($null -eq $toolCall) { continue }
        $outputItems += @{ type = 'function_call'; id = ('fc_' + [guid]::NewGuid().ToString('N')); call_id = [string]$toolCall.id; name = [string]$toolCall.name; arguments = [string]$toolCall.arguments; status = 'completed' }
    }
    $promptTokens = 0; $completionTokens = 0
    if ($null -ne $Usage) { $promptTokens = [int]$Usage.prompt_tokens; $completionTokens = [int]$Usage.completion_tokens }
    return @{
        id = ('resp_' + [guid]::NewGuid().ToString('N'))
        object = 'response'
        created_at = [int][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        model = if ($Model) { $Model } else { [string]$Result.Model }
        status = 'completed'
        output = @($outputItems)
        usage = @{ input_tokens = $promptTokens; output_tokens = $completionTokens; total_tokens = ($promptTokens + $completionTokens) }
    }
}

function Test-GemmaProxyToolsValid {
    param([object]$Tools, [bool]$Anthropic = $false)
    if ($null -eq $Tools) { return '' }
    foreach ($tool in @($Tools)) {
        if ($null -eq $tool) { return 'tools entries must be objects with a name.' }
        if ($Anthropic) {
            if (-not $tool.name) { return 'each Anthropic tool requires a name.' }
            if ($null -ne $tool.PSObject.Properties['input_schema'] -and $null -ne $tool.input_schema) {
                $schemaValue = $tool.input_schema
                $isObjectSchema = ($schemaValue -is [System.Collections.IDictionary]) -or ($schemaValue -is [System.Management.Automation.PSCustomObject])
                if (-not $isObjectSchema) { return 'tool input_schema must be a JSON object.' }
            }
        } else {
            $toolFunction = $tool.function
            $toolNameValue = ''
            if ($null -ne $toolFunction -and $toolFunction.name) { $toolNameValue = [string]$toolFunction.name }
            elseif ($tool.name) { $toolNameValue = [string]$tool.name }
            if (-not $toolNameValue) { return 'each OpenAI tool requires function.name.' }
            $parametersValue = $null
            if ($null -ne $toolFunction -and $null -ne $toolFunction.PSObject.Properties['parameters']) { $parametersValue = $toolFunction.parameters }
            elseif ($null -ne $tool.PSObject.Properties['parameters']) { $parametersValue = $tool.parameters }
            if ($null -ne $parametersValue) {
                $isObjectParameters = ($parametersValue -is [System.Collections.IDictionary]) -or ($parametersValue -is [System.Management.Automation.PSCustomObject])
                if (-not $isObjectParameters) { return 'tool parameters must be a JSON object schema.' }
            }
        }
    }
    return ''
}

function Get-GemmaProxyModels {
    $models = New-Object 'System.Collections.Generic.List[object]'
    [void]$models.Add(@{ id = [string]$script:MODEL; object = 'model'; owned_by = [string]$script:Provider })
    if ([string]$script:MODEL -ne [string]$GEMMA_OPENAI_DEFAULT_MODEL -and @(Get-GemmaOpenAIApiKeys).Count -gt 0) {
        [void]$models.Add(@{ id = [string]$GEMMA_OPENAI_DEFAULT_MODEL; object = 'model'; owned_by = 'openai' })
    }
    return @{ object = 'list'; data = @($models.ToArray()) }
}
