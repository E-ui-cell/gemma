function Get-GemmaGoogleBlockDiagnostic {
    param([Parameter(Mandatory = $true)]$Response)

    $promptFeedback = $Response.promptFeedback
    $blockReason = [string]$promptFeedback.blockReason
    if (-not [string]::IsNullOrWhiteSpace($blockReason) -and $blockReason -notin @('BLOCK_REASON_UNSPECIFIED','UNSPECIFIED')) {
        $detail = [string]$promptFeedback.blockReasonMessage
        if ([string]::IsNullOrWhiteSpace($detail)) {
            $detail = "Google's prompt safety filter reported $blockReason."
        }
        return [pscustomobject]@{
            Blocked = $true
            Code = 'PROMPT_BLOCKED_' + $blockReason.ToUpperInvariant()
            Message = "Google blocked the prompt before generating a response ($blockReason). $detail"
        }
    }

    foreach ($candidate in @($Response.candidates)) {
        $finishReason = [string]$candidate.finishReason
        if ($finishReason -match '^(?i:SAFETY|RECITATION|BLOCKLIST|PROHIBITED_CONTENT|SPII|IMAGE_SAFETY|MODEL_ARMOR)$') {
            $detail = [string]$candidate.finishMessage
            if ([string]::IsNullOrWhiteSpace($detail)) { $detail = 'The response was blocked by Google content-safety controls.' }
            return [pscustomobject]@{
                Blocked = $true
                Code = 'CANDIDATE_BLOCKED_' + $finishReason.ToUpperInvariant()
                Message = "Google blocked candidate generation ($finishReason). $detail"
            }
        }
    }

    foreach ($rating in @($promptFeedback.safetyRatings)) {
        if ($rating.blocked -eq $true) {
            $category = [string]$rating.category
            $probability = [string]$rating.probability
            return [pscustomobject]@{
                Blocked = $true
                Code = 'PROMPT_BLOCKED_SAFETY_RATING'
                Message = "Google blocked the prompt based on safety rating $category ($probability)."
            }
        }
    }

    return [pscustomobject]@{
        Blocked = $false
        Code = ''
        Message = ''
    }
}

function Get-GemmaEffortResolution {
    param(
        [ValidateSet('openai','gemini','antigravity','groq','nvidia','opencode','proxy')][string]$Provider = $script:Provider,
        [string]$Model = $script:MODEL
    )

    # Resolution order: shared .effort -> provider override -> model override.
    # A configured, more-specific override always takes precedence.
    $value = [string]$script:Effort
    $source = 'shared setting'
    $providerOverride = switch ($Provider) {
        'openai' { $MIRA_OPENAI_EFFORT }
        'gemini' { $MIRA_GEMINI_EFFORT }
        'antigravity' { $MIRA_ANTIGRAVITY_EFFORT }
        'groq' { $MIRA_GROQ_EFFORT }
        'nvidia' { $MIRA_NVIDIA_EFFORT }
        'opencode' { $MIRA_OPENCODE_EFFORT }
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$providerOverride)) {
        $value = [string]$providerOverride
        $source = "$Provider override"
    }

    if ($Provider -eq 'openai' -and $Model -ieq 'gpt-6-luna' -and
        -not [string]::IsNullOrWhiteSpace([string]$MIRA_OPENAI_LUNA_EFFORT)) {
        $value = [string]$MIRA_OPENAI_LUNA_EFFORT
        $source = 'gpt-6-luna model override'
    }

    $value = $value.Trim().ToLowerInvariant()
    $allowed = if ($Provider -eq 'openai') {
        @('none','minimal','low','medium','high','xhigh','max')
    } elseif ($Provider -eq 'groq' -and $Model -match '(?i)^meta-models/muse-spark-open$') {
        @('low','medium','high','xhigh')
    } elseif ($Provider -eq 'groq' -and $Model -match '(?i)^qwen/qwen3\.8-27b$') {
        @('none','default','low','medium','high')
    } else {
        @('low','medium','high')
    }
    if ($value -notin $allowed) {
        throw "Invalid $Provider reasoning effort '$value'. Allowed values: $($allowed -join ', ')."
    }

    $parameter = $null
    if ($Provider -eq 'openai') {
        $parameter = if ($Model -ieq 'gpt-6-luna') { 'reasoning.effort' } else { 'reasoning_effort' }
    } elseif ($Model -match '(?i)gemini[-.]?3') {
        $parameter = 'generationConfig.thinkingConfig.thinkingLevel'
    } elseif ($Model -match '(?i)gemini[-.]?2.5') {
        $parameter = 'generationConfig.thinkingConfig.thinkingBudget'
    } elseif ($Provider -eq 'groq' -and (Test-GemmaGroqReasoningEffortModel -Model $Model)) {
        $parameter = 'reasoning_effort'
    } elseif ($Provider -eq 'nvidia' -and (Get-Command Test-GemmaNvidiaReasoningModel -ErrorAction SilentlyContinue) -and (Test-GemmaNvidiaReasoningModel -Model $Model)) {
        $parameter = 'reasoning_effort'
    }

    return [pscustomobject]@{
        Provider = $Provider
        Model = $Model
        Effort = $value
        Source = $source
        Parameter = $parameter
        Supported = (-not [string]::IsNullOrWhiteSpace([string]$parameter))
    }
}

function Get-GemmaEffectiveEffort {
    param(
        [ValidateSet('openai','gemini','antigravity','groq','nvidia','opencode','proxy')][string]$Provider = $script:Provider,
        [string]$Model = $script:MODEL
    )
    return (Get-GemmaEffortResolution -Provider $Provider -Model $Model).Effort
}

function Get-GemmaRequestEffort {
    param(
        [ValidateSet('openai','gemini','antigravity','groq','nvidia','opencode','proxy')][string]$Provider = $script:Provider,
        [string]$Model = $script:MODEL
    )
    # Keep the reported value identical to the value serialized into the request.
    # Luna uses the Responses API, where reasoning effort and function tools coexist.
    return (Get-GemmaEffortResolution -Provider $Provider -Model $Model).Effort
}

function Get-GemmaEffortStatusText {
    param(
        [ValidateSet('openai','gemini','antigravity','groq','nvidia','opencode','proxy')][string]$Provider = $script:Provider,
        [string]$Model = $script:MODEL
    )
    $resolution = Get-GemmaEffortResolution -Provider $Provider -Model $Model
    if (-not $resolution.Supported) {
        return 'model default (this model exposes no reasoning-effort control)'
    }
    return ('{0} ({1})' -f $resolution.Effort,$resolution.Source)
}

function New-GemmaFunctionResponseTurn {
    param([Parameter(Mandatory = $true)][object[]]$FunctionResponses)

    $parts = @(
        foreach ($functionResponse in $FunctionResponses) {
            if ($null -eq $functionResponse) { continue }
            @{ functionResponse = $functionResponse }
        }
    )
    if ($parts.Count -eq 0) { throw 'A Gemini function-response turn requires at least one response.' }
    return @{ role = 'user'; parts = $parts }
}

function Build-GeminiPayload {
    param(
        [object]$SystemInstruction,
        [object]$Contents
    )

    # OpenAI Responses history can carry provider-only fields such as
    # openaiOutputItems. Gemini Content accepts only role/parts at this level.
    # Project each turn into the Gemini schema without mutating the shared
    # history: the original OpenAI items are still needed if the user switches
    # back to GPT-6 Luna later.
    $geminiContents = @(
        foreach ($turn in $Contents) {
            if ($null -eq $turn) { continue }
            [ordered]@{
                role  = [string]$turn.role
                parts = @($turn.parts)
            }
        }
    )

    $payload = [ordered]@{
        systemInstruction = $SystemInstruction
        contents          = $geminiContents
    }

    if ($null -ne $GeminiTools) {
        $payload.tools = $GeminiTools
        if ($null -ne $GeminiToolConfig) {
            $payload.toolConfig = $GeminiToolConfig
        }
    } else {
        $payload.toolConfig = @{ functionCallingConfig = @{ mode = 'NONE' } }
    }

    if ($null -ne $GeminiSafetySettings) {
        $payload.safetySettings = $GeminiSafetySettings
    }

    if ($null -ne $GeminiGenerationConfig) {
        $payload.generationConfig = $GeminiGenerationConfig
    }

    # This payload is shared by Gemini Developer API and Antigravity OAuth.
    $effortProvider = if ($script:Provider -eq 'antigravity') { 'antigravity' } else { 'gemini' }
    $effortResolution = Get-GemmaEffortResolution -Provider $effortProvider -Model $script:MODEL
    if ($effortResolution.Supported) {
        if ($null -eq $payload.generationConfig) { $payload.generationConfig = @{} }
        switch ($effortResolution.Parameter) {
            'generationConfig.thinkingConfig.thinkingLevel' {
                $payload.generationConfig.thinkingConfig = @{
                    thinkingLevel = $effortResolution.Effort.ToUpperInvariant()
                    includeThoughts = [bool]$script:VerboseOutput
                }
            }
            'generationConfig.thinkingConfig.thinkingBudget' {
                $thinkingBudget = switch ($effortResolution.Effort) {
                    'low' { 1024 }
                    'medium' { 8192 }
                    'high' { 24576 }
                }
                $payload.generationConfig.thinkingConfig = @{
                    thinkingBudget = $thinkingBudget
                    includeThoughts = [bool]$script:VerboseOutput
                }
            }
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($GeminiCachedContent)) {
        $payload.cachedContent = $GeminiCachedContent
    }

    return $payload
}


function Add-GemmaAntigravitySearchCapabilityInstruction {
    param(
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Payload,
        [bool]$GroundingEnabled
    )

    if ($GroundingEnabled) {
        $policy = 'Native Google Search is host-managed and runs for explicit web-search requests and requests needing current information. It is not a callable function tool. Never claim it ran unless grounded results are attached. When grounded results are attached to the current user turn, answer the requested task using those results; do not turn a completed search into an unrelated refusal or roleplay. Meta-questions about prior searches use chat history; quick_web is limited to weather, public IP, and command help.'
    } else {
        $policy = 'Google Search grounding is OFF. Do not claim searches or verified sources. quick_web is limited to weather, public IP, and command help.'
    }

    $instruction = $Payload['systemInstruction']
    if ($null -eq $instruction) {
        $instruction = [ordered]@{}
    } elseif ($instruction -is [System.Collections.IDictionary]) {
        $instructionCopy = [ordered]@{}
        foreach ($key in $instruction.Keys) {
            $instructionCopy[[string]$key] = $instruction[$key]
        }
        $instruction = $instructionCopy
    } else {
        $instructionCopy = [ordered]@{}
        foreach ($property in $instruction.PSObject.Properties) {
            $instructionCopy[[string]$property.Name] = $property.Value
        }
        $instruction = $instructionCopy
    }

    $parts = @()
    if ($null -ne $instruction['parts']) {
        $parts = @($instruction['parts'])
    }
    $instruction['parts'] = @($parts) + @([ordered]@{ text = $policy })
    $Payload['systemInstruction'] = $instruction
}

function Limit-GemmaToolResultOutput {
    param(
        [Parameter(Mandatory = $true)][AllowNull()][object]$ToolResult,
        [int]$RemainingChars = 0
    )

    if ($null -eq $ToolResult) {
        return [pscustomobject]@{ Result = @{}; UsedChars = 0; Truncated = $false }
    }

    $fieldName = $null
    $fieldValue = ''
    $isDictionary = ($ToolResult -is [System.Collections.IDictionary])
    if ($isDictionary) {
        if ($ToolResult.Contains('output')) {
            $fieldName = 'output'
            $fieldValue = [string]$ToolResult['output']
        } elseif ($ToolResult.Contains('error')) {
            $fieldName = 'error'
            $fieldValue = [string]$ToolResult['error']
        }
    } else {
        $outputProperty = $ToolResult.PSObject.Properties['output']
        $errorProperty = $ToolResult.PSObject.Properties['error']
        if ($null -ne $outputProperty) {
            $fieldName = 'output'
            $fieldValue = [string]$outputProperty.Value
        } elseif ($null -ne $errorProperty) {
            $fieldName = 'error'
            $fieldValue = [string]$errorProperty.Value
        }
    }

    if ([string]::IsNullOrEmpty($fieldName)) {
        return [pscustomobject]@{ Result = $ToolResult; UsedChars = 0; Truncated = $false }
    }

    $remaining = [Math]::Max(0,[int]$RemainingChars)
    $limitedValue = $fieldValue
    $truncated = ($fieldValue.Length -gt $remaining)
    if ($truncated) {
        $limitedValue = if ($remaining -gt 0) { $fieldValue.Substring(0,$remaining) } else { '' }
        if ($isDictionary) {
            $ToolResult[$fieldName] = $limitedValue
            $ToolResult[$fieldName + '_truncated'] = $true
        } else {
            $ToolResult | Add-Member -MemberType NoteProperty -Name $fieldName -Value $limitedValue -Force
            $ToolResult | Add-Member -MemberType NoteProperty -Name ($fieldName + '_truncated') -Value $true -Force
        }
    }

    return [pscustomobject]@{
        Result = $ToolResult
        UsedChars = [int]$limitedValue.Length
        Truncated = $truncated
    }
}

function Test-GemmaToolCancelledByUser {
    param([AllowNull()][object]$ToolResult)

    if ($null -eq $ToolResult) { return $false }
    if ($ToolResult -is [System.Collections.IDictionary]) {
        return ($ToolResult.Contains('gemma_user_cancelled') -and
            $ToolResult['gemma_user_cancelled'] -is [bool] -and
            $ToolResult['gemma_user_cancelled'])
    }

    $marker = $ToolResult.PSObject.Properties['gemma_user_cancelled']
    return ($null -ne $marker -and $marker.Value -is [bool] -and $marker.Value)
}

function Get-GemmaToolResultStatusText {
    param(
        [Parameter(Mandatory = $true)][string]$ToolName,
        [object]$ToolResult
    )

    $status = 'complete'
    $textLength = 0
    if ($null -ne $ToolResult -and
        ($ToolResult -is [System.Array] -or $ToolResult -is [System.Collections.IList])) {
        $itemCount = [int]$ToolResult.Count
        return ('{0}: ok ({1} items)' -f $ToolName,$itemCount)
    }
    if ($null -ne $ToolResult) {
        if ($ToolResult -is [System.Collections.IDictionary]) {
            if ($ToolResult.Contains('skipped') -and [bool]$ToolResult['skipped']) {
                $status = 'not run'
            } elseif (Test-GemmaToolCancelledByUser -ToolResult $ToolResult) {
                $status = 'cancelled'
            } elseif ($ToolResult.Contains('error') -and -not [string]::IsNullOrWhiteSpace([string]$ToolResult['error'])) {
                $status = 'error'
            } elseif ($ToolResult.Contains('success')) {
                $status = if ([bool]$ToolResult['success']) { 'ok' } else { 'failed' }
            }
            if ($ToolResult.Contains('output')) { $textLength = ([string]$ToolResult['output']).Length }
            elseif ($ToolResult.Contains('error')) { $textLength = ([string]$ToolResult['error']).Length }
        } else {
            if ($null -ne $ToolResult.PSObject.Properties['skipped'] -and [bool]$ToolResult.skipped) {
                $status = 'not run'
            } elseif (Test-GemmaToolCancelledByUser -ToolResult $ToolResult) {
                $status = 'cancelled'
            } elseif (-not [string]::IsNullOrWhiteSpace([string]$ToolResult.error)) {
                $status = 'error'
            } elseif ($null -ne $ToolResult.PSObject.Properties['success']) {
                $status = if ([bool]$ToolResult.success) { 'ok' } else { 'failed' }
            }
            if ($null -ne $ToolResult.PSObject.Properties['output']) { $textLength = ([string]$ToolResult.output).Length }
            elseif ($null -ne $ToolResult.PSObject.Properties['error']) { $textLength = ([string]$ToolResult.error).Length }
        }
    }

    return ('{0}: {1} ({2} chars)' -f $ToolName,$status,$textLength)
}

function Add-GemmaRetainedTurnNote {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][System.Collections.ArrayList]$History,
        [Parameter(Mandatory = $true)][string]$Message
    )

    [void]$History.Add(@{
        role = 'model'
        parts = @(@{ text = $Message })
    })
}

function Rollback-MiraTurn {
    param(
        [System.Collections.ArrayList]$History,
        [int]$StartCount
    )

    while ($History.Count -gt $StartCount) {
        $History.RemoveAt($History.Count - 1)
    }
}

function Save-GemmaToolOutputSpill {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text,
        [string]$ToolName = 'tool'
    )
    $threshold = 8192
    if ($null -ne $MIRA_TOOL_SPILL_THRESHOLD_CHARS -and [int]$MIRA_TOOL_SPILL_THRESHOLD_CHARS -gt 0) { $threshold = [int]$MIRA_TOOL_SPILL_THRESHOLD_CHARS }
    if ($Text.Length -le $threshold) { return @{ Spilled = $false; Text = $Text; Path = '' } }
    $dir = Join-Path (Join-Path $HOME '.gemma') 'tool-output'
    [void][IO.Directory]::CreateDirectory($dir)
    if (Get-Command Remove-GemmaStaleCacheFiles -ErrorAction SilentlyContinue) {
        $maxMb = 100; if ($MIRA_TOOL_SPILL_MAX_MB) { $maxMb = [int]$MIRA_TOOL_SPILL_MAX_MB }
        $ttl = 7; if ($MIRA_TOOL_SPILL_TTL_DAYS) { $ttl = [int]$MIRA_TOOL_SPILL_TTL_DAYS }
        Remove-GemmaStaleCacheFiles -Directory $dir -MaxMB $maxMb -TtlDays $ttl
    }
    $safeTool = ($ToolName -replace '[^\w-]', '_')
    $path = Join-Path $dir ('{0}-{1}-{2}.txt' -f (Get-Date -Format 'yyyyMMddHHmmss'), $safeTool, [guid]::NewGuid().ToString('N').Substring(0, 8))
    [IO.File]::WriteAllText($path, $Text, [Text.UTF8Encoding]::new($false))
    $head = $Text.Substring(0, 2000)
    $tailStart = [Math]::Max(2000, $Text.Length - 1500)
    $tail = $Text.Substring($tailStart)
    $preview = $head + [Environment]::NewLine + ("[... spilled {0} chars to {1}; read with the get_spilled_output tool ...]" -f $Text.Length, $path) + [Environment]::NewLine + $tail
    return @{ Spilled = $true; Text = $preview; Path = $path }
}

function Get-GemmaSpilledToolOutput {
    param([Parameter(Mandatory = $true)][string]$Path)
    $full = [IO.Path]::GetFullPath($Path)
    $root = [IO.Path]::GetFullPath((Join-Path (Join-Path $HOME '.gemma') 'tool-output'))
    if (-not $full.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { throw 'Spilled output path is outside ~/.gemma/tool-output.' }
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { throw "Spilled output not found: $full" }
    return [IO.File]::ReadAllText($full, [Text.Encoding]::UTF8)
}

function Invoke-GemmaPruneHistoryToolOutputs {
    param([Parameter(Mandatory = $true)][System.Collections.ArrayList]$History)
    $budget = 40000
    if ($null -ne $MIRA_HISTORY_RECENT_TOOL_CHARS -and [int]$MIRA_HISTORY_RECENT_TOOL_CHARS -gt 0) { $budget = [int]$MIRA_HISTORY_RECENT_TOOL_CHARS }
    $remaining = $budget
    for ($i = $History.Count - 1; $i -ge 0; $i--) {
        $turn = $History[$i]
        if ($null -eq $turn -or $null -eq $turn.parts) { continue }
        foreach ($part in @($turn.parts)) {
            $response = $part.functionResponse
            if ($null -eq $response) { continue }
            $payload = $response.response
            if ($null -eq $payload) { continue }
            $isDict = ($payload -is [System.Collections.IDictionary])
            foreach ($field in @('output', 'content', 'error')) {
                $hasField = if ($isDict) { $payload.Contains($field) } else { $null -ne $payload.PSObject.Properties[$field] }
                if (-not $hasField) { continue }
                $value = [string]$(if ($isDict) { $payload[$field] } else { $payload.$field })
                if ($value.Length -le $remaining) { $remaining -= $value.Length; continue }
                if ($value.Length -gt 512) {
                    $spill = Save-GemmaToolOutputSpill -Text $value -ToolName 'history-prune'
                    $replacement = if ($spill.Spilled) { $spill.Text } else { "[... pruned older tool $field ($($value.Length) chars) ...]" }
                    if ($isDict) { $payload[$field] = $replacement } else { $payload.$field = $replacement }
                }
                $remaining = 0
            }
        }
    }
}

function Remove-GemmaCompletedTurnToolExchanges {
    param(
        [Parameter(Mandatory = $true)][System.Collections.ArrayList]$History,
        [Parameter(Mandatory = $true)][int]$StartCount
    )
    $toolNames = New-Object 'System.Collections.Generic.List[string]'
    if ($null -eq $script:TurnArchive) { $script:TurnArchive = New-Object 'System.Collections.Generic.List[object]' }
    $toRemove = New-Object 'System.Collections.Generic.List[int]'
    for ($i = $StartCount; $i -lt $History.Count; $i++) {
        $turn = $History[$i]
        if ($null -eq $turn) { continue }
        $hasFunctionCall = $false; $hasFunctionResponse = $false
        $keptParts = @()
        foreach ($part in @($turn.parts)) {
            if ($part.text -and ([string]$part.text).StartsWith('Mandatory Google Search results')) { continue }
            $keptParts += $part
            if ($null -ne $part.functionCall) {
                $hasFunctionCall = $true
                $n = [string]$part.functionCall.name
                if ($n -and -not $toolNames.Contains($n)) { [void]$toolNames.Add($n) }
            }
            if ($null -ne $part.functionResponse) { $hasFunctionResponse = $true }
        }
        if ($keptParts.Count -ne @($turn.parts).Count) { $turn.parts = $keptParts }
        if (($hasFunctionCall -or $hasFunctionResponse) -and $i -ne ($History.Count - 1)) { [void]$toRemove.Add($i) }
        elseif ($hasFunctionResponse) { [void]$toRemove.Add($i) }
        if ($turn -is [System.Collections.IDictionary] -and $turn.Contains('openaiOutputItems')) {
            $hasFnItem = $false
            foreach ($item in @($turn['openaiOutputItems'])) { if ([string]$item.type -eq 'function_call') { $hasFnItem = $true } }
            if ($hasFnItem) { [void]$turn.Remove('openaiOutputItems') }
        }
    }
    foreach ($index in @($toRemove.ToArray() | Sort-Object -Descending)) {
        try { [void]$script:TurnArchive.Add(($History[$index] | ConvertTo-Json -Depth 12)) } catch {}
        $History.RemoveAt([int]$index)
    }
    return [pscustomobject]@{ Removed = $toRemove.Count; ToolNames = @($toolNames.ToArray()) }
}

function ConvertTo-GemmaNormalizedTurn {
    param([AllowNull()][object]$InputObject)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [string]) { return @{ role = 'user'; parts = @(@{ text = [string]$InputObject }) } }
    $role = [string]$InputObject.role
    if (-not $role) {
        if ($null -ne $InputObject.PSObject.Properties['role']) { $role = [string]$InputObject.role }
    }
    if ($role -ieq 'assistant') { $role = 'model' }
    if (-not $role) { $role = 'user' }
    $parts = @()
    if ($null -ne $InputObject.parts) { $parts = @($InputObject.parts) }
    elseif ($InputObject.PSObject.Properties['text']) { $parts = @(@{ text = [string]$InputObject.text }) }
    elseif ($InputObject.PSObject.Properties['content']) { $parts = @(@{ text = [string]$InputObject.content }) }
    else { $parts = @(@{ text = [string]($InputObject | ConvertTo-Json -Depth 6 -Compress) }) }
    $normalizedParts = @()
    foreach ($part in $parts) {
        if ($part -is [string]) { $normalizedParts += @{ text = [string]$part } } else { $normalizedParts += $part }
    }
    return @{ role = $role; parts = $normalizedParts }
}

function Resolve-GemmaSessionPath {
    param([Parameter(Mandatory = $true)][string]$Name)
    $trimmed = $Name.Trim().Trim('"').Trim("'")
    if (-not $trimmed) { return $null }
    if ($trimmed -match '(^|[\\/])\.\.([\\/]|$)') { return $null }
    $cwd = [IO.Path]::GetFullPath([Environment]::CurrentDirectory)
    $candidate = $trimmed
    if (-not [IO.Path]::IsPathRooted($candidate)) { $candidate = Join-Path $cwd $candidate }
    $full = [IO.Path]::GetFullPath($candidate)
    if (-not $full.StartsWith($cwd, [StringComparison]::OrdinalIgnoreCase)) { return $null }
    if (-not $full.EndsWith('.json', [StringComparison]::OrdinalIgnoreCase)) { $full += '.json' }
    return $full
}
