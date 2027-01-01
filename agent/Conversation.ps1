function Get-GemmaEffortResolution {
    param(
        [ValidateSet('openai','gemini','antigravity','nvidia')][string]$Provider = $script:Provider,
        [string]$Model = $script:MODEL,
        [string]$OverrideValue = ''
    )

    # Resolution order: shared .effort -> provider override -> model override.
    # A configured, more-specific override always takes precedence. -OverrideValue
    # lets callers (the .effort command) validate a value before committing it.
    $value = if (-not [string]::IsNullOrWhiteSpace($OverrideValue)) { [string]$OverrideValue } else { [string]$script:Effort }
    $source = 'shared setting'
    $providerOverride = switch ($Provider) {
        'openai' { $MIRA_OPENAI_EFFORT }
        'gemini' { $MIRA_GEMINI_EFFORT }
        'antigravity' { $MIRA_ANTIGRAVITY_EFFORT }
        'nvidia' { $MIRA_NVIDIA_EFFORT }
    }
    # The provider config value is a startup default only. 'default' is inert (it
    # means "use the API default"), so it never overrides a real runtime choice;
    # a concrete provider override applies only while the runtime effort is still
    # the inert default. An explicit .effort selection always wins.
    $runtimeIsDefault = ([string]::IsNullOrWhiteSpace([string]$script:Effort) -or ([string]$script:Effort).Trim().ToLowerInvariant() -eq 'default')
    if (-not [string]::IsNullOrWhiteSpace([string]$providerOverride) -and
        ([string]$providerOverride).Trim().ToLowerInvariant() -ne 'default' -and $runtimeIsDefault) {
        $value = [string]$providerOverride
        $source = "$Provider override"
    }

    if ($Provider -eq 'openai' -and $Model -ieq 'gpt-6-luna' -and
        -not [string]::IsNullOrWhiteSpace([string]$MIRA_OPENAI_LUNA_EFFORT)) {
        $value = [string]$MIRA_OPENAI_LUNA_EFFORT
        $source = 'gpt-6-luna model override'
    }

    $value = $value.Trim().ToLowerInvariant()

    # 'default' means "use the API/model default": no reasoning_effort is sent.
    # 'max' means "highest level this model exposes", resolved per model below.
    # 'off' disables thinking where the model supports it.
    if ($value -eq 'default') {
        # Effort is left at the API/model default, but the model may still
        # expose a reasoning control the user could turn on. Report whether it
        # does, so the status line does not wrongly claim "no reasoning control"
        # for models that actually support effort/toggle/budget.
        $supportsReasoning = $false
        if ($Provider -eq 'nvidia') {
            if (Get-Command Get-GemmaNvidiaModelReasoningOptions -ErrorAction SilentlyContinue) {
                $opts = Get-GemmaNvidiaModelReasoningOptions -ModelId ([string]$Model)
                $supportsReasoning = ($opts.EffortValues.Count -gt 0 -or $opts.Toggle -or ($null -ne $opts.BudgetMax))
            }
        } elseif ($Provider -eq 'openai') {
            $supportsReasoning = $true
        } elseif ($Model -match '(?i)gemini[-.]?(3|2\.5)') {
            $supportsReasoning = $true
        } elseif ($Provider -eq 'antigravity' -or $Provider -eq 'gemini') {
            $supportsReasoning = $true
        }
        return [pscustomobject]@{
            Provider = $Provider
            Model = $Model
            Effort = 'default'
            Source = $source
            Parameter = $null
            Supported = $supportsReasoning
        }
    }

    if ($value -eq 'max' -and $Provider -eq 'nvidia') {
        # Resolve 'max' to whatever the model actually exposes (models.dev), the
        # same way OpenCode does. Effort models map to their highest level;
        # toggle-only models (qwen, nemotron super-vl) map to 'high', which the
        # payload builder turns into enable_thinking=true.
        $maxEffort = $null
        if (Get-Command Get-GemmaNvidiaMaxEffort -ErrorAction SilentlyContinue) {
            $maxEffort = Get-GemmaNvidiaMaxEffort -ModelId ([string]$Model)
        }
        if (-not [string]::IsNullOrWhiteSpace([string]$maxEffort)) {
            $value = [string]$maxEffort
            $source = "$source (max for $Model = $value)"
        } elseif ((Get-Command Get-GemmaNvidiaModelReasoningOptions -ErrorAction SilentlyContinue) -and
                  (Get-GemmaNvidiaModelReasoningOptions -ModelId ([string]$Model)).Toggle) {
            $value = 'high'
            $source = "$source (thinking on for $Model)"
        } else {
            # This provider/model cannot resolve 'max'; fall back to the API
            # default instead of throwing, so switching models never crashes.
            $value = 'default'
            $source = "$source (max unresolvable for $Provider/$Model; using API default)"
        }
    }

    if ($value -eq 'off' -and $Provider -eq 'nvidia') {
        # 'off' disables thinking; handled by the payload builder via enable_thinking=false.
        $source = "$source (thinking off)"
    }

    $allowed = if ($Provider -eq 'openai') {
        @('none','minimal','low','medium','high','xhigh','max')
    } elseif ($Provider -eq 'nvidia') {
        @('none','off','minimal','low','medium','high','ultra','xhigh','max')
    } else {
        # Gemini 3 thinkingLevel accepts HIGH; 'max'/'xhigh' are accepted as
        # aliases for the highest level and mapped below.
        @('low','medium','high','xhigh','max')
    }
    if ($value -notin $allowed) {
        # A stale effort value from a previous provider (e.g. 'max' after
        # switching away from OpenAI/NVIDIA) must not crash the session or the
        # model picker; fall back to the API default and tell the user once.
        if (-not $script:GemmaEffortFallbackWarned) {
            $script:GemmaEffortFallbackWarned = $true
            Write-Host "[effort] '$value' is not valid for $Provider; using the API default. Pick a level with .effort." -ForegroundColor Yellow
        }
        $value = 'default'
        $source = "$source (fallback: '$value' invalid for $Provider)"
    }

    $parameter = $null
    if ($Provider -eq 'openai') {
        $parameter = if ($Model -ieq 'gpt-6-luna') { 'reasoning.effort' } else { 'reasoning_effort' }
    } elseif ($Provider -eq 'nvidia') {
        # NVIDIA NIM uses OpenAI-compatible reasoning_effort on supported models.
        $parameter = 'reasoning_effort'
    } elseif ($Model -match '(?i)gemini[-.]?2\.5') {
        $parameter = 'generationConfig.thinkingConfig.thinkingBudget'
    } elseif ($Model -match '(?i)gemini[-.]?(3|helium|hydrogen|thinking|exp)' -or $Provider -eq 'gemini' -or $Provider -eq 'antigravity') {
        $parameter = 'generationConfig.thinkingConfig.thinkingLevel'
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
        [ValidateSet('openai','gemini','antigravity','nvidia')][string]$Provider = $script:Provider,
        [string]$Model = $script:MODEL
    )
    return (Get-GemmaEffortResolution -Provider $Provider -Model $Model).Effort
}

function Get-GemmaRequestEffort {
    param(
        [ValidateSet('openai','gemini','antigravity','nvidia')][string]$Provider = $script:Provider,
        [string]$Model = $script:MODEL
    )
    # Keep the reported value identical to the value serialized into the request.
    # Luna uses the Responses API, where reasoning effort and function tools coexist.
    return (Get-GemmaEffortResolution -Provider $Provider -Model $Model).Effort
}

function Get-GemmaEffortStatusText {
    param(
        [ValidateSet('openai','gemini','antigravity','nvidia')][string]$Provider = $script:Provider,
        [string]$Model = $script:MODEL
    )
    $resolution = Get-GemmaEffortResolution -Provider $Provider -Model $Model
    if (-not $resolution.Supported) {
        return 'model default (this model exposes no reasoning-effort control)'
    }
    # At the API default, also tell the user which effort levels the model
    # actually exposes, so they know what .effort <level> they can pick.
    if ([string]$resolution.Effort -eq 'default') {
        $levels = @()
        if ($Provider -eq 'nvidia' -and (Get-Command Get-GemmaNvidiaModelReasoningOptions -ErrorAction SilentlyContinue)) {
            $opts = Get-GemmaNvidiaModelReasoningOptions -ModelId ([string]$resolution.Model)
            $levels = @($opts.EffortValues)
            if ($opts.Toggle) { $levels += @('off/on') }
            if ($null -ne $opts.BudgetMax) { $levels += @('budget') }
        }
        if ($levels.Count -gt 0) {
            return ('default (this model supports: ' + ($levels -join ', ') + ')')
        }
        return 'default (reasoning control available)'
    }
    return ('{0} ({1})' -f $resolution.Effort,$resolution.Source)
}

function Build-GeminiPayload {
    param(
        [object]$SystemInstruction,
        [object]$Contents,
        [int]$CurrentTurnStart = 0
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

    # Request-time image bounding: only current-turn images are sent inline.
    $geminiContents = @(ConvertTo-GemmaRequestContents -ContentsObject $geminiContents -CurrentTurnStart $CurrentTurnStart)

    $payload = [ordered]@{
        systemInstruction = $SystemInstruction
        contents          = (ConvertTo-GemmaBoundedContents -ContentsObject $geminiContents)
    }

    if ($null -ne $GeminiTools) {
        $payload.tools = $GeminiTools
    }

    if ($null -ne $GeminiToolConfig) {
        $payload.toolConfig = $GeminiToolConfig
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
                $level = switch ($effortResolution.Effort) {
                    'max' { 'HIGH' }
                    'xhigh' { 'HIGH' }
                    default { $effortResolution.Effort.ToUpperInvariant() }
                }
                $payload.generationConfig.thinkingConfig = @{
                    thinkingLevel = $level
                    includeThoughts = [bool]$script:VerboseOutput
                }
            }
            'generationConfig.thinkingConfig.thinkingBudget' {
                $thinkingBudget = switch ($effortResolution.Effort) {
                    'low' { 1024 }
                    'medium' { 8192 }
                    'high' { 24576 }
                    'xhigh' { 24576 }
                    'max' { 24576 }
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

function Resolve-GemmaRetryAfterSeconds {
    param([string]$Value)
    # Accept both forms RFC 9110 allows for Retry-After: a count of seconds
    # (possibly fractional) or an HTTP-date. Returns whole seconds to wait.
    $trimmed = ([string]$Value).Trim()
    if ([string]::IsNullOrWhiteSpace($trimmed)) { return 0 }
    $seconds = 0.0
    if ([double]::TryParse($trimmed, [ref]$seconds)) { return [int][Math]::Max(0, [Math]::Ceiling($seconds)) }
    $when = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse($trimmed, [ref]$when)) { return [int][Math]::Max(0, [Math]::Ceiling(($when - [DateTimeOffset]::UtcNow).TotalSeconds)) }
    return 0
}

# ==============================================================================
# MEDIA (IMAGE) CONTEXT ECONOMY
# Inline images are kept only for the newest budget-worth per request; older
# ones become a short text note (opencode boundMedia pattern). Nothing is ever
# written to disk. $Contents (and .exportsession) keep full fidelity; only the
# request payload is trimmed.
# ==============================================================================
function Get-GemmaMediaBase64Length {
    param([object]$InlineData)
    if ($null -eq $InlineData) { return 0 }
    $data = $InlineData.data
    if ($null -eq $data) { return 0 }
    return ([string]$data).Length
}

function New-GemmaMediaStubText {
    param([string]$Label, [int]$Bytes, [string]$Note)
    $sizeKb = [Math]::Round($Bytes / 1KB)
    return "[Image: $Label, $sizeKb KB. $Note It is not re-sent inline to save context. Ask the user to attach it again or re-run the capture tool if you need to see it once more.]"
}
function ConvertTo-GemmaInlineImagePart {
    # Pass-through: keeps the original bytes and format. No re-encoding.
    param([byte[]]$Bytes, [string]$MimeType = 'image/png')
    $base64 = [Convert]::ToBase64String($Bytes)
    return @{ inline_data = @{ mime_type = $MimeType; data = $base64 } }
}
function Remove-GemmaConsumedImages {
    # Once a turn's final answer is produced, the model has already seen every
    # inline image attached earlier in that turn. Replace those image parts with
    # lightweight text stubs in $Contents so their base64 is never re-sent on
    # later turns. This is the primary defense against screenshot token burn.
    param([Parameter(Mandatory = $true)][object]$History, [int]$FromIndex = 0)
    $dropped = 0
    $droppedBytes = 0
    for ($i = $FromIndex; $i -lt @($History).Count; $i++) {
        $turn = @($History)[$i]
        if ($null -eq $turn -or $null -eq $turn.parts) { continue }
        $parts = @($turn.parts)
        $changed = $false
        $newParts = New-Object System.Collections.Generic.List[object]
        foreach ($part in $parts) {
            if ($null -ne $part -and $null -ne $part.inline_data) {
                $bytes = Get-GemmaMediaBase64Length -InlineData $part.inline_data
                $droppedBytes += $bytes
                [void]$newParts.Add(@{ text = (New-GemmaMediaStubText -Label 'image already analyzed' -Bytes $bytes -Note 'This image was already analyzed in an earlier step.') })
                $changed = $true
                $dropped++
                continue
            }
            [void]$newParts.Add($part)
        }
        if ($changed) {
            $History[$i] = @{ role = $turn.role; parts = @($newParts.ToArray()) }
        }
    }
    if ($dropped -gt 0) {
        Write-Host "[context] dropped $dropped consumed image(s) (~$([math]::Round($droppedBytes/1MB,1)) MB) from history; they will not be re-sent." -ForegroundColor DarkCyan
    }
    return $dropped
}

function ConvertTo-GemmaRequestContents {
    # Request-time image bounding (opencode boundMedia pattern): only images
    # attached in the CURRENT turn are sent inline; images from older turns are
    # replaced by text stubs in the request copy. $Contents keeps full fidelity
    # for .exportsession; only the payload is trimmed. This prevents a single
    # screenshot from being re-sent on every subsequent round and turn.
    param([object]$ContentsObject, [int]$CurrentTurnStart = 0)
    $imageParts = New-Object System.Collections.Generic.List[object]
    $turnIndex = 0
    foreach ($turn in @($ContentsObject)) {
        if ($turnIndex -ge $CurrentTurnStart) {
            foreach ($part in @($turn.parts)) {
                if ($null -ne $part -and $null -ne $part.inline_data) {
                    $size = Get-GemmaMediaBase64Length -InlineData $part.inline_data
                    [void]$imageParts.Add(@{ turnIndex = $turnIndex; part = $part; size = $size })
                }
            }
        }
        $turnIndex++
    }
    if ($imageParts.Count -eq 0) { return $ContentsObject }

    $trigger = [int]$MIRA_MEDIA_TRIGGER_BYTES
    $target = [int]$MIRA_MEDIA_TARGET_BYTES
    $maxCount = [int]$MIRA_MEDIA_MAX_COUNT
    $total = 0
    foreach ($ip in $imageParts) { $total += [int]$ip.size }
    $cut = 0; $kept = 0
    if ($total -gt $trigger -or $imageParts.Count -gt $maxCount) {
        for ($i = 0; $i -lt $imageParts.Count; $i++) {
            $kept += [int]$imageParts[$i].size
            if ($kept -le $trigger -and ($i + 1 - $cut) -le $maxCount) { continue }
            while ($kept -gt $target -or ($i + 1 - $cut) -gt $maxCount) {
                if ($cut -gt $i) { break }
                $kept -= [int]$imageParts[$cut].size
                $cut++
            }
        }
    }

    $keptSet = @{}
    for ($i = $cut; $i -lt $imageParts.Count; $i++) { $keptSet[$i] = $true }
    $newContents = New-Object System.Collections.Generic.List[object]
    $imgIdx = 0
    $turnIdx = 0
    foreach ($turn in @($ContentsObject)) {
        $inCurrent = ($turnIdx -ge $CurrentTurnStart)
        $parts = @($turn.parts)
        $changed = $false
        $newParts = New-Object System.Collections.Generic.List[object]
        foreach ($part in $parts) {
            if ($null -ne $part -and $null -ne $part.inline_data) {
                $isKept = $false
                if ($inCurrent) { $isKept = [bool]$keptSet[$imgIdx]; $imgIdx++ }
                if (-not $isKept) {
                    $bytes = Get-GemmaMediaBase64Length -InlineData $part.inline_data
                    [void]$newParts.Add(@{ text = (New-GemmaMediaStubText -Label 'image from an earlier step' -Bytes $bytes -Note 'Not re-sent to save context.') })
                    $changed = $true
                    continue
                }
            }
            [void]$newParts.Add($part)
        }
        if ($changed) { $newContents.Add(@{ role = $turn.role; parts = @($newParts.ToArray()) }) }
        else { $newContents.Add($turn) }
        $turnIdx++
    }
    return @($newContents.ToArray())
}
function ConvertTo-GemmaBoundedContents {
    param([object]$ContentsObject)
    $trigger = [int]$MIRA_MEDIA_TRIGGER_BYTES
    $target = [int]$MIRA_MEDIA_TARGET_BYTES
    $maxCount = [int]$MIRA_MEDIA_MAX_COUNT
    $imageParts = New-Object System.Collections.Generic.List[object]
    foreach ($turn in @($ContentsObject)) {
        foreach ($part in @($turn.parts)) {
            if ($null -ne $part -and $null -ne $part.inline_data) {
                $size = Get-GemmaMediaBase64Length -InlineData $part.inline_data
                [void]$imageParts.Add(@{ turn = $turn; part = $part; size = $size })
            }
        }
    }
    if ($imageParts.Count -eq 0) { return $ContentsObject }
    $total = 0
    foreach ($ip in $imageParts) { $total += [int]$ip.size }
    if ($total -le $trigger -and $imageParts.Count -le $maxCount) { return $ContentsObject }
    $cut = 0; $kept = 0
    for ($i = 0; $i -lt $imageParts.Count; $i++) {
        $kept += [int]$imageParts[$i].size
        if ($kept -le $trigger -and ($i + 1 - $cut) -le $maxCount) { continue }
        while ($kept -gt $target -or ($i + 1 - $cut) -gt $maxCount) {
            if ($cut -gt $i) { break }
            $kept -= [int]$imageParts[$cut].size
            $cut++
        }
    }
    if ($cut -eq 0) { return $ContentsObject }
    $newContents = New-Object System.Collections.Generic.List[object]
    $idx = 0
    foreach ($turn in @($ContentsObject)) {
        $parts = @($turn.parts)
        $changed = $false
        $newParts = New-Object System.Collections.Generic.List[object]
        foreach ($part in $parts) {
            if ($null -ne $part -and $null -ne $part.inline_data -and $idx -lt $cut) {
                $idx++
                $bytes = Get-GemmaMediaBase64Length -InlineData $part.inline_data
                [void]$newParts.Add(@{ text = (New-GemmaMediaStubText -Label 'attached image' -Bytes $bytes -Note 'Removed from this request to reduce size.') })
                $changed = $true
                continue
            }
            [void]$newParts.Add($part)
        }
        if ($changed) { $newContents.Add(@{ role = $turn.role; parts = @($newParts.ToArray()) }) }
        else { $newContents.Add($turn) }
    }
    return @($newContents.ToArray())
}

function New-GemmaFunctionResponseTurn {
    param([Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$FunctionResponses)

    $parts = @(
        foreach ($functionResponse in $FunctionResponses) {
            if ($null -eq $functionResponse) { continue }
            @{ functionResponse = $functionResponse }
        }
    )
    if ($parts.Count -eq 0) { throw 'A Gemini function-response turn requires at least one response.' }
    return @{ role = 'user'; parts = $parts }
}


function Get-GemmaContextTokenLimit {
    param([string]$Provider = $script:Provider, [string]$Model = $script:MODEL)
    # Automatic by default: an empty/missing entry returns $null, which disables
    # proactive trimming. Reactive recovery (trim + retry on a context-length
    # error) always runs regardless, so no configuration is required. A model or
    # provider entry in $MIRA_CONTEXT_TOKENS opts into proactive trimming.
    $table = if ($null -ne $MIRA_CONTEXT_TOKENS -and $MIRA_CONTEXT_TOKENS -is [hashtable]) { $MIRA_CONTEXT_TOKENS } else { @{} }
    if ($null -ne $Model -and $table.ContainsKey($Model) -and $null -ne $table[$Model]) { return [int]$table[$Model] }
    if ($null -ne $Provider -and $table.ContainsKey($Provider) -and $null -ne $table[$Provider]) { return [int]$table[$Provider] }
    # No explicit override: ask the provider for the model's real context window.
    # NVIDIA advertises context_window in its /v1/models catalog, so it needs no
    # hardcoding. Other providers return $null here and rely on reactive recovery.
    if ($Provider -eq 'nvidia' -and $null -ne $Model -and (Get-Command Get-GemmaNvidiaModelContextWindow -ErrorAction SilentlyContinue)) {
        $window = Get-GemmaNvidiaModelContextWindow -ModelId $Model
        if ($null -ne $window -and $window -gt 0) { return [int]$window }
    }
    return $null
}

function Get-GemmaTurnEstimatedTokens {
    param($Turn)
    # Cheap estimate: ~4 characters per token. No tokenizer dependency; the
    # value only drives when trimming kicks in.
    $chars = 0
    if ($null -eq $Turn -or $null -eq $Turn.parts) { return 0 }
    foreach ($part in @($Turn.parts)) {
        if ($null -eq $part) { continue }
        if ($null -ne $part.text) { $chars += ([string]$part.text).Length }
        if ($null -ne $part.functionCall) {
            $chars += ([string]$part.functionCall.name).Length
            try { $chars += ([string]($part.functionCall.args | ConvertTo-Json -Depth 20 -Compress)).Length } catch { $chars += 64 }
        }
        if ($null -ne $part.functionResponse) {
            $chars += ([string]$part.functionResponse.name).Length
            try { $chars += ([string]($part.functionResponse.response | ConvertTo-Json -Depth 20 -Compress)).Length } catch { $chars += 64 }
        }
        if ($null -ne $part.inline_data) { $chars += (Get-GemmaMediaBase64Length -InlineData $part.inline_data) }
        elseif ($null -ne $part.inlineData) {
            $b64len = 0
            try { $b64len = ([string]$part.inlineData.data).Length } catch { $b64len = 4096 }
            if ($b64len -le 0) { $b64len = 4096 }
            $chars += $b64len
        }
    }
    return [int]($chars / 4.0)
}

function Get-GemmaHistoryEstimatedTokens {
    param($Contents)
    $total = 0
    foreach ($turn in @($Contents)) { $total += Get-GemmaTurnEstimatedTokens -Turn $turn }
    return $total
}

function Test-GemmaContextOverflowError {
    param($ErrorRecord, [int]$Status = 0, [string]$ErrorText = $null)
    # Detects provider "context window exceeded" failures so the caller can
    # trim history and retry instead of leaving the session permanently stuck.
    $text = ''
    if (-not [string]::IsNullOrWhiteSpace($ErrorText)) { $text = [string]$ErrorText }

    if ([string]::IsNullOrWhiteSpace($text) -and $null -ne $ErrorRecord) { $text = [string]$ErrorRecord.Exception.Message }
    if ([string]::IsNullOrWhiteSpace($text)) { return $false }
    if ($text -match '(?i)context_length_exceeded|request_too_large|maximum context length|context length exceeded|context window|reduce the length|prompt is too long|too many tokens|token limit|exceeds the model|input tokens.*exceed') { return $true }
    if ($Status -eq 400 -and $text -match '(?i)tokens') { return $true }
    return $false
}

$script:GemmaCompactionMarker = '[compacted work summary]'

function New-GemmaDroppedWorkSummary {
    param(
        [Parameter(Mandatory = $true)][object[]]$Turns
    )
    # Deterministic trace of work that compaction removed from the history
    # (Cline's dropped-work summary pattern): user requests, tool calls and
    # results, and the most recent assistant statements. No LLM call is made,
    # so recovery never depends on another successful request.
    $userLines = [System.Collections.Generic.List[string]]::new()
    $toolLines = [System.Collections.Generic.List[string]]::new()
    $assistantTexts = [System.Collections.Generic.List[string]]::new()
    foreach ($turn in @($Turns)) {
        if ($null -eq $turn) { continue }
        $role = [string]$turn.role
        foreach ($part in @($turn.parts)) {
            if ($null -eq $part) { continue }
            if ($null -ne $part.functionCall) {
                $argsText = ''
                try { $argsText = ([string]($part.functionCall.args | ConvertTo-Json -Depth 10 -Compress)) } catch { $argsText = '' }
                $argsText = ($argsText -replace '\s+', ' ').Trim()
                if ($argsText.Length -gt 120) { $argsText = $argsText.Substring(0, 120) + '...' }
                [void]$toolLines.Add(('call {0}({1})' -f [string]$part.functionCall.name, $argsText))
            }
            elseif ($null -ne $part.functionResponse) {
                $text = ''
                $resp = $part.functionResponse.response
                if ($resp -is [System.Collections.IDictionary] -and $resp.Contains('result')) { $text = [string]$resp['result'] }
                elseif ($null -ne $resp) { $text = [string]$resp }
                $text = ($text -replace '\s+', ' ').Trim()
                if ($text.Length -gt 160) { $text = $text.Substring(0, 160) + '...' }
                [void]$toolLines.Add(('result {0}: {1}' -f [string]$part.functionResponse.name, $text))
            }
            elseif ($null -ne $part.text -and -not [string]::IsNullOrWhiteSpace([string]$part.text)) {
                $t = ([string]$part.text -replace '\s+', ' ').Trim()
                if ($role -eq 'model') {
                    if ($t.Length -gt 240) { $t = $t.Substring(0, 240) + '...' }
                    [void]$assistantTexts.Add($t)
                }
                else {
                    if ($t.Length -gt 120) { $t = $t.Substring(0, 120) + '...' }
                    [void]$userLines.Add($t)
                }
            }
        }
    }

    $nl = [Environment]::NewLine
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append($script:GemmaCompactionMarker)
    [void]$sb.Append(' Earlier turns were removed to fit the context window. This note is a trace of the compacted work, not new instructions; the files and repository hold the authoritative state.')
    if ($userLines.Count -gt 0) {
        [void]$sb.Append($nl + $nl + 'User requests (oldest first):')
        foreach ($line in @($userLines | Select-Object -Last 8)) { [void]$sb.Append($nl + '- ' + $line) }
    }
    if ($toolLines.Count -gt 0) {
        [void]$sb.Append($nl + $nl + 'Tool work (oldest first):')
        foreach ($line in @($toolLines | Select-Object -Last 24)) { [void]$sb.Append($nl + '- ' + $line) }
    }
    # Keep only the most recent assistant statements (Cline preserves the last
    # three) so the note stays bounded across repeated compactions.
    $keptAssistant = @($assistantTexts | Select-Object -Last 3)
    if ($keptAssistant.Count -gt 0) {
        [void]$sb.Append($nl + $nl + 'Assistant conclusions (most recent):')
        foreach ($line in $keptAssistant) { [void]$sb.Append($nl + '- ' + $line) }
    }
    return $sb.ToString()
}function Complete-GemmaCompactionNote {
    param([Parameter(Mandatory = $true)][string]$Text, [int]$MaxChars = 6000)
    # Enforces the rolling-note invariants: the note always starts with the
    # marker (so Limit-GemmaHistory can find and merge it next time) and stays
    # within the character budget by keeping the newest tail.
    $nl = [Environment]::NewLine
    if ($MaxChars -gt 200 -and $Text.Length -gt $MaxChars) {
        $tail = $Text.Substring($Text.Length - ($MaxChars - $script:GemmaCompactionMarker.Length - 40))
        $Text = $script:GemmaCompactionMarker + ' ...[earlier compacted work omitted]...' + $nl + $tail
    }
    if (-not $Text.StartsWith($script:GemmaCompactionMarker, [StringComparison]::Ordinal)) {
        $Text = $script:GemmaCompactionMarker + ' ' + $Text
    }
    return $Text
}

function ConvertTo-GemmaBoundedToolOutputs {
    param([object]$ContentsObject)
    # Request-time tool-output bounding (Cline's TOOL_RESULT_CHAR_LIMIT
    # pattern): the newest tool results are sent verbatim; older ones are
    # truncated to a small stub so long tool loops cannot eat the window.
    # The shared history is never mutated - only the request projection.
    $keepCount = [int]$MIRA_TOOL_OUTPUT_KEEP_COUNT
    $keepChars = [int]$MIRA_TOOL_OUTPUT_KEEP_CHARS
    if ($keepCount -lt 0) { $keepCount = 0 }
    if ($keepChars -lt 200) { $keepChars = 200 }

    # Count functionResponse parts in order to find the cut index.
    $total = 0
    foreach ($turn in @($ContentsObject)) {
        if ($null -eq $turn) { continue }
        foreach ($part in @($turn.parts)) {
            if ($null -ne $part -and $null -ne $part.functionResponse) { $total++ }
        }
    }
    if ($total -le $keepCount) { return $ContentsObject }
    # Keep the NEWEST $keepCount responses verbatim; truncate everything older.
    $cutFrom = $total - $keepCount

    $newContents = New-Object System.Collections.Generic.List[object]
    $seen = 0
    $changed = $false
    foreach ($turn in @($ContentsObject)) {
        if ($null -eq $turn) { $newContents.Add($turn); continue }
        $parts = @($turn.parts)
        $turnChanged = $false
        $newParts = New-Object System.Collections.Generic.List[object]
        foreach ($part in $parts) {
            $isResponse = ($null -ne $part -and $null -ne $part.functionResponse)
            $truncate = $false
            $longField = $null
            if ($isResponse) {
                if ($seen -lt $cutFrom) {
                    $resp = $part.functionResponse.response
                    if ($resp -is [System.Collections.IDictionary]) {
                        # Already-offloaded results carry a recall id; never re-stub
                        # them (the stub IS the pointer back to the session store).
                        $alreadyOffloaded = ($resp.Contains('offloaded_id') -and -not [string]::IsNullOrWhiteSpace([string]$resp['offloaded_id']))
                        if (-not $alreadyOffloaded) {
                            foreach ($key in @('output','result','error','research','chunk')) {
                                if ($resp.Contains($key)) {
                                    $val = [string]$resp[$key]
                                    if ($val.Length -gt $keepChars) { $truncate = $true; $longField = $key; break }
                                }
                            }
                        }
                    }
                }
                $seen++
            }
            if ($truncate) {
                $resp = $part.functionResponse.response
                $text = [string]$resp[$longField]
                $omitted = $text.Length - $keepChars
                $stub = $text.Substring(0, $keepChars) + ('{0}[...older tool output truncated to save context: {1} chars omitted. Re-run the tool if the full output is needed.]' -f [Environment]::NewLine, $omitted)
                $newResp = @{}
                foreach ($key in @($resp.Keys)) { $newResp[$key] = $resp[$key] }
                $newResp[$longField] = $stub
                $fr = @{ name = $part.functionResponse.name; response = $newResp }
                if ($null -ne $part.functionResponse.id -and -not [string]::IsNullOrEmpty([string]$part.functionResponse.id)) { $fr.id = [string]$part.functionResponse.id }
                [void]$newParts.Add(@{ functionResponse = $fr })
                $turnChanged = $true
                $changed = $true
            }
            else {
                [void]$newParts.Add($part)
            }
        }
        if ($turnChanged) { $newContents.Add(@{ role = $turn.role; parts = @($newParts.ToArray()) }) }
        else { $newContents.Add($turn) }
    }
    if (-not $changed) { return $ContentsObject }
    return @($newContents.ToArray())
}

function Limit-GemmaHistory {
    param(
        [Parameter(Mandatory = $true)][System.Collections.ArrayList]$History,
        [Parameter(Mandatory = $true)][int]$LimitTokens,
        [string]$Provider = $script:Provider,
        [string]$Model = $script:MODEL,
        [switch]$Force
    )
    # Keeps the conversation under the estimated token limit by dropping the
    # oldest turns. Whole turns are removed so functionCall/functionResponse
    # pairing is never broken. Returns the number of turns dropped.
    $estimated = Get-GemmaHistoryEstimatedTokens -Contents $History
    if (-not $Force -and $estimated -le $LimitTokens) { return 0 }
    if ($History.Count -eq 0) { return 0 }

    # Never trim while the current turn is still appending its first user turn.
    if ($History.Count -le 1) { return 0 }

    $removed = 0
    $dropped = New-Object System.Collections.Generic.List[object]
    $carriedNote = ''
    while ($History.Count -gt 1 -and $estimated -gt $LimitTokens) {
        $oldest = $History[0]
        $oldestTokens = Get-GemmaTurnEstimatedTokens -Turn $oldest
        if ($oldestTokens -le 0) { $oldestTokens = 1 }
        # Carry a pre-existing rolling note forward instead of re-summarizing
        # it as ordinary user text.
        $isNoteTurn = $false
        if ($null -ne $oldest -and [string]$oldest.role -eq 'user') {
            $oldestParts = @($oldest.parts)
            if ($oldestParts.Count -gt 0 -and $null -ne $oldestParts[0] -and $null -ne $oldestParts[0].text -and
                ([string]$oldestParts[0].text).StartsWith($script:GemmaCompactionMarker, [StringComparison]::Ordinal)) {
                $isNoteTurn = $true
                $carriedNote = [string]$oldestParts[0].text
            }
        }
        if (-not $isNoteTurn) { [void]$dropped.Add($oldest) }
        $History.RemoveAt(0)
        $estimated -= $oldestTokens
        $removed++
    }

    if ($removed -gt 0 -and $History.Count -gt 0) {
        # Keep the note well under the limit it is trimming toward.
        $summaryMaxChars = [Math]::Min(6000, [Math]::Max(400, [int]($LimitTokens * 2)))
        $nl = [Environment]::NewLine
        $existingNote = $null
        $first = $History[0]
        if ($null -ne $first -and [string]$first.role -eq 'user') {
            $firstParts = @($first.parts)
            if ($firstParts.Count -gt 0 -and $null -ne $firstParts[0] -and $null -ne $firstParts[0].text -and
                ([string]$firstParts[0].text).StartsWith($script:GemmaCompactionMarker, [StringComparison]::Ordinal)) {
                $existingNote = [string]$firstParts[0].text
            }
        }
        $note = New-GemmaDroppedWorkSummary -Turns @($dropped.ToArray())
        $noteBase = $carriedNote
        if ([string]::IsNullOrWhiteSpace($noteBase)) { $noteBase = $existingNote }
        if (-not [string]::IsNullOrWhiteSpace($noteBase)) {
            # Roll forward into the single existing note instead of stacking.
            $note = ([string]$noteBase).TrimEnd() + ($nl + $nl) + $note
        }
        $note = Complete-GemmaCompactionNote -Text $note -MaxChars $summaryMaxChars
        if ($null -ne $existingNote) {
            # Replace the note part in place (the turn keeps its other parts).
            $first.parts[0].text = $note
        } elseif ($null -ne $first -and [string]$first.role -eq 'user') {
            # Prepend the note to the first surviving user turn.
            $first.parts = @(@{ text = $note }) + @($first.parts)
        } else {
            # First surviving turn is a model turn: insert a user note turn.
            $History.Insert(0, @{ role = 'user'; parts = @(@{ text = $note }) })
        }
        $estimated = Get-GemmaHistoryEstimatedTokens -Contents $History
    }

    # Routine trimming is silent: dropping the oldest turns to fit the limit is
    # normal housekeeping, not something worth interrupting the chat for. Only a
    # genuine problem (the newest turn alone is still too large) is surfaced.
    if ($removed -gt 0 -and $estimated -gt $LimitTokens) {
        Write-Host ('[context] Dropped {0} oldest turn(s) but ~{1} tokens remain over the {2} token limit; the newest turn alone is too large.' -f $removed, $estimated, $LimitTokens) -ForegroundColor Yellow
    }
    return $removed
}

function Get-GemmaHistoryNoteText {
    param([object]$History)
    # Returns the rolling dropped-work note at the head of the history, or ''.
    # Used to detect compaction changes when a drop that inserts a note leaves
    # the turn count unchanged.
    if ($null -eq $History -or @($History).Count -eq 0) { return '' }
    $first = @($History)[0]
    if ($null -eq $first -or [string]$first.role -ne 'user') { return '' }
    $parts = @($first.parts)
    if ($parts.Count -eq 0 -or $null -eq $parts[0] -or $null -eq $parts[0].text) { return '' }
    $text = [string]$parts[0].text
    if ($text.StartsWith($script:GemmaCompactionMarker, [StringComparison]::Ordinal)) { return $text }
    return ''
}

function Invoke-GemmaHistoryCompaction {
    param(
        [Parameter(Mandatory = $true)][System.Collections.ArrayList]$History,
        [string]$Provider = $script:Provider,
        [string]$Model = $script:MODEL
    )
    # Entry point used before every request and reactively on context errors.
    # Returns $true when the history changed.
    $limit = Get-GemmaContextTokenLimit -Provider $Provider -Model $Model
    if ($null -eq $limit) { return $false }
    # Leave headroom below the window (Cline's target-ratio pattern) so a
    # small estimate error does not bounce straight into a context overflow.
    $ratio = 0.85
    if ($null -ne $MIRA_CONTEXT_TARGET_RATIO) { try { $ratio = [double]$MIRA_CONTEXT_TARGET_RATIO } catch { $ratio = 0.85 } }
    if ($ratio -lt 0.5 -or $ratio -gt 1.0) { $ratio = 0.85 }
    $limit = [Math]::Max(1024, [int]([double]$limit * $ratio))
    $before = $History.Count
    $noteBefore = Get-GemmaHistoryNoteText -History $History
    [void](Limit-GemmaHistory -History $History -LimitTokens $limit -Provider $Provider -Model $Model)
    # The history changed if turns were dropped or the rolling note changed
    # (a drop that inserts a note can leave the turn count unchanged).
    return (($History.Count -ne $before) -or ((Get-GemmaHistoryNoteText -History $History) -ne $noteBefore))
}

function Get-GemmaTurnText {
    param($Turn)
    $out = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $Turn -or $null -eq $Turn.parts) { return "" }
    $role = if ($null -ne $Turn.role) { [string]$Turn.role } else { "?" }
    foreach ($part in @($Turn.parts)) {
        if ($null -eq $part) { continue }
        if ($null -ne $part.text -and -not [string]::IsNullOrWhiteSpace([string]$part.text)) { [void]$out.Add([string]$part.text) }
        if ($null -ne $part.functionCall) { [void]$out.Add("[tool call: " + [string]$part.functionCall.name + "]") }
        if ($null -ne $part.functionResponse) { [void]$out.Add("[tool result: " + [string]$part.functionResponse.name + "]") }
    }
    if ($out.Count -eq 0) { return "" }
    return ($role.ToUpperInvariant() + ": " + ($out -join [Environment]::NewLine))
}

function Get-GemmaTranscriptText {
    param($Contents, [int]$MaxChars = 200000)
    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($turn in @($Contents)) {
        $t = Get-GemmaTurnText -Turn $turn
        if (-not [string]::IsNullOrWhiteSpace($t)) { [void]$lines.Add($t) }
    }
    $text = $lines -join ([Environment]::NewLine + [Environment]::NewLine)
    if ($text.Length -gt $MaxChars) {
        $text = "...[earlier conversation truncated]..." + [Environment]::NewLine + [Environment]::NewLine + $text.Substring($text.Length - $MaxChars)
    }
    return $text
}

function Invoke-GemmaSimpleCompletion {
    param([Parameter(Mandatory = $true)][string]$Prompt, [int]$MaxTokens = 8192)
    $contents = @(@{ role = "user"; parts = @(@{ text = $Prompt }) })
    $usingOpenAI = ($script:Provider -eq "openai")
    $usingNvidia = ($script:Provider -eq "nvidia")
    if ($usingOpenAI) { $payload = Build-GemmaOpenAIChatPayload -SystemInstruction $null -Contents $contents }
    elseif ($usingNvidia) { $payload = Build-GemmaNvidiaChatPayload -SystemInstruction $null -Contents $contents }
    else { $payload = Build-GeminiPayload -SystemInstruction $null -Contents $contents }
    $payload.stream = $false
    $payload.max_tokens = $MaxTokens
    if ($payload.Contains("tools")) { $payload.Remove("tools") }
    if ($payload.Contains("tool_choice")) { $payload.Remove("tool_choice") }
    $json = $payload | ConvertTo-Json -Depth 30
    if ($usingOpenAI) {
        $keys = @(Get-GemmaOpenAIApiKeys); if ($keys.Count -eq 0) { throw "No OpenAI API key configured." }
        $key = [string]$keys[[int]($script:MiraOpenAIApiKeyIndex % $keys.Count)]
        $resp = Invoke-RestMethod -Uri "https://api.openai.com/v1/chat/completions" -Method Post -Headers @{ Authorization = "Bearer $key"; "Content-Type" = "application/json" } -Body $json -TimeoutSec 1980 -ErrorAction Stop
        return [string]$resp.choices[0].message.content
    } elseif ($usingNvidia) {
        $keys = @(Get-GemmaNvidiaApiKeys); if ($keys.Count -eq 0) { throw "No NVIDIA API key configured." }
        $key = [string]$keys[[int]($script:MiraNvidiaApiKeyIndex % $keys.Count)]
        $resp = Invoke-RestMethod -Uri "https://integrate.api.nvidia.com/v1/chat/completions" -Method Post -Headers @{ Authorization = "Bearer $key"; "Content-Type" = "application/json" } -Body $json -TimeoutSec 1980 -ErrorAction Stop
        return [string]$resp.choices[0].message.content
    } else {
        $keys = @(Get-GeminiApiKeys); if ($keys.Count -eq 0) { throw "No Gemini API key configured." }
        $key = [string]$keys[[int]($script:MiraGeminiApiKeyIndex % $keys.Count)]
        $model = [string]$script:MODEL
        $uri = "https://generativelanguage.googleapis.com/v1beta/models/$($model):generateContent"
        $resp = Invoke-RestMethod -Uri $uri -Method Post -Headers @{ "x-goog-api-key" = $key } -ContentType "application/json" -Body $json -TimeoutSec 1980 -ErrorAction Stop
        $cands = $resp.candidates; if ($null -eq $cands -or $cands.Count -eq 0) { throw "Gemini returned no candidates." }
        $text = ""; foreach ($part in @($cands[0].content.parts)) { if ($null -ne $part.text) { $text += [string]$part.text } }
        return $text
    }
}

$script:GemmaCompactTemplate = ("## Objective" + [Environment]::NewLine +
    "- [what the user is trying to accomplish]" + [Environment]::NewLine + [Environment]::NewLine +
    "## Requirements" + [Environment]::NewLine +
    "- [constraints, preferences, scope boundaries, or (none)]" + [Environment]::NewLine + [Environment]::NewLine +
    "## Decisions" + [Environment]::NewLine +
    "- [decisions already made and why, or (none)]" + [Environment]::NewLine + [Environment]::NewLine +
    "## Work State" + [Environment]::NewLine +
    "### Completed" + [Environment]::NewLine + "- [done goals, or (none)]" + [Environment]::NewLine +
    "### Active" + [Environment]::NewLine + "- [in-progress goals, or (none)]" + [Environment]::NewLine +
    "### Blocked" + [Environment]::NewLine + "- [blockers, or (none)]" + [Environment]::NewLine + [Environment]::NewLine +
    "## Next Move" + [Environment]::NewLine + "1. [ordered next actions, or (none)]" + [Environment]::NewLine + [Environment]::NewLine +
    "## Relevant Files" + [Environment]::NewLine + "- `[path]`: [why it matters] (max 15, most important first, or (none))" + [Environment]::NewLine + [Environment]::NewLine +
    "## Important Context" + [Environment]::NewLine + "- [facts needed to continue that cannot be recovered from files, or (none)]")

function Invoke-GemmaCompact {
    param([Parameter(Mandatory = $true)][System.Collections.ArrayList]$History, [int]$KeepRecentTurns = 6)
    $before = Get-GemmaHistoryEstimatedTokens -Contents $History
    if ($History.Count -le $KeepRecentTurns) { return [pscustomobject]@{ Changed = $false; Message = "Nothing to compact (history too short)." } }
    $transcript = Get-GemmaTranscriptText -Contents $History
    if ([string]::IsNullOrWhiteSpace($transcript)) { return [pscustomobject]@{ Changed = $false; Message = "Nothing to compact (empty history)." } }
    $nl = [Environment]::NewLine
    $prompt = "Summarize the conversation below into a structured summary that will be given to another agent to resume the work. Summarize only what the user and assistant said and did." + $nl + $nl +
        "You MUST use exactly this format (omit sections that do not apply; no commentary):" + $nl + $nl +
        $script:GemmaCompactTemplate + $nl + $nl +
        "Rules:" + $nl +
        "- Terse single-line bullets, not prose." + $nl +
        "- Preserve exact file paths, symbols, commands, error strings, URLs, identifiers." + $nl +
        "- Carry forward only unresolved requests; preserve exact wording of open questions." + $nl +
        "- Preserve workflow state: uncommitted / committed / pushed / under review / merged." + $nl +
        "- Do not mention the summary process or that context was compacted." + $nl +
        "- Do not continue the task or call tools. Return only the structured summary." + $nl + $nl +
        "CONVERSATION:" + $nl + $transcript
    $summary = Invoke-GemmaSimpleCompletion -Prompt $prompt -MaxTokens 8192
    if ([string]::IsNullOrWhiteSpace($summary)) { return [pscustomobject]@{ Changed = $false; Message = "Compact failed: model returned no summary." } }
    $keepFrom = [Math]::Max(0, $History.Count - $KeepRecentTurns)
    while ($keepFrom -gt 0 -and [string]$History[$keepFrom].role -ne "user") { $keepFrom-- }
    $tail = [System.Collections.ArrayList]::new()
    for ($i = $keepFrom; $i -lt $History.Count; $i++) { [void]$tail.Add($History[$i]) }
    $History.Clear()
    [void]$History.Add(@{ role = "user"; parts = @(@{ text = "[Previous conversation summarized for context. Continue from this summary.]" }) })
    [void]$History.Add(@{ role = "model"; parts = @(@{ text = [string]$summary }) })
    foreach ($t in $tail) { [void]$History.Add($t) }
    $after = Get-GemmaHistoryEstimatedTokens -Contents $History
    $msg = ("Compacted: ~{0} -> ~{1} est. tokens ({2} turns kept verbatim)." -f $before, $after, $tail.Count)
    return [pscustomobject]@{ Changed = $true; Message = $msg; Summary = [string]$summary }
}

# ==========================================================================
function Rollback-MiraTurn {
    param(
        [System.Collections.ArrayList]$History,
        [int]$StartCount
    )

    while ($History.Count -gt $StartCount) {
        $History.RemoveAt($History.Count - 1)
    }
}

function ConvertTo-GemmaTurnHashtable {
    param([object]$Turn)
    if ($null -eq $Turn) { return $null }

    $role = [string]$Turn.role
    if ([string]::IsNullOrWhiteSpace($role)) { $role = 'user' }
    if ($role -ieq 'assistant') { $role = 'model' }

    $parts = @(
        foreach ($part in @($Turn.parts)) {
            if ($part -is [string]) { @{ text = [string]$part } }
            elseif ($null -ne $part) { $part }
        }
    )

    $ht = @{ role = $role; parts = @($parts) }
    if ($null -ne $Turn.PSObject.Properties['id'] -and $null -ne $Turn.id) {
        $ht.id = [string]$Turn.id
    }
    if ($null -ne $Turn.PSObject.Properties['openaiOutputItems'] -and $null -ne $Turn.openaiOutputItems) {
        $ht.openaiOutputItems = @($Turn.openaiOutputItems)
    }
    return $ht
}

function New-GemmaTurnLedger {
    return [pscustomobject]@{
        TurnId          = ([guid]::NewGuid().ToString('N').Substring(0, 8))
        StartedAt       = (Get-Date).ToString('o')
        Step            = 0
        Status          = 'running'
        CompletedTools  = New-Object System.Collections.ArrayList
        PendingCalls    = New-Object System.Collections.ArrayList
        PartialBuilder  = New-Object System.Text.StringBuilder
        ThoughtBuilder  = New-Object System.Text.StringBuilder
        LastError       = $null
    }
}

function Reset-GemmaTurnLedgerStep {
    param($Ledger, [int]$Step)
    if ($null -eq $Ledger) { return }
    $Ledger.Step = $Step
    $Ledger.PendingCalls.Clear()
    [void]$Ledger.PartialBuilder.Clear()
    [void]$Ledger.ThoughtBuilder.Clear()
}

function Format-GemmaCompletedToolsSummary {
    param($Ledger, [int]$MaxItems = 12)
    if ($null -eq $Ledger -or $Ledger.CompletedTools.Count -eq 0) { return '' }
    $items = @($Ledger.CompletedTools)
    $start = [Math]::Max(0, $items.Count - $MaxItems)
    $lines = New-Object System.Collections.Generic.List[string]
    if ($start -gt 0) {
        [void]$lines.Add(('- ... ({0} earlier tool call(s) omitted)' -f $start))
    }
    for ($i = $start; $i -lt $items.Count; $i++) {
        $t = $items[$i]
        $status = if ($t.ok) { 'ok' } else { 'error' }
        $extra = if ($t.offloadId) { " [offload=$($t.offloadId)]" } else { '' }
        [void]$lines.Add(('- step {0}: {1}({2}) -> {3}{4}: {5}' -f $t.step, $t.name, $t.argsPreview, $status, $extra, $t.summary))
    }
    return ($lines -join [char]10)
}

function Format-GemmaPartialForNote {
    param([string]$Text, [int]$InlineLimit = 4000)
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    $trimmed = $Text.Trim()
    if ($trimmed.Length -le $InlineLimit) { return $trimmed }

    $offloadNote = ''
    if (Get-Command Save-GemmaToolOutputOffload -ErrorAction SilentlyContinue) {
        try {
            $id = Save-GemmaToolOutputOffload -Text $trimmed
            $offloadNote = (" [full partial saved as id={0}; {1} chars; use recall_tool_output]" -f $id, $trimmed.Length)
        } catch {}
    }
    $half = [int]($InlineLimit / 2)
    return ($trimmed.Substring(0, $half) + "`n... [truncated" + $offloadNote + "] ...`n" + $trimmed.Substring($trimmed.Length - $half))
}

function Repair-GemmaHistoryPairing {
    param([System.Collections.ArrayList]$History)
    if ($null -eq $History -or $History.Count -eq 0) { return 0 }
    $repaired = 0

    for ($i = 0; $i -lt $History.Count; $i++) {
        $turn = $History[$i]
        if ($null -eq $turn -or [string]$turn.role -ne 'model') { continue }

        $calls = @($turn.parts | Where-Object { $null -ne $_ -and $null -ne $_.functionCall } | ForEach-Object { $_.functionCall })
        if ($calls.Count -eq 0) { continue }

        $next = if ($i + 1 -lt $History.Count) { $History[$i + 1] } else { $null }
        $existingIds = @{}
        $existingNames = @{}
        if ($null -ne $next -and [string]$next.role -eq 'user') {
            foreach ($p in @($next.parts)) {
                if ($null -ne $p -and $null -ne $p.functionResponse) {
                    $fr = $p.functionResponse
                    if ($null -ne $fr.id -and -not [string]::IsNullOrEmpty([string]$fr.id)) {
                        $existingIds[[string]$fr.id] = $true
                    } else {
                        $existingNames[[string]$fr.name] = $true
                    }
                }
            }
        }

        $missing = New-Object System.Collections.ArrayList
        foreach ($call in $calls) {
            $cid = if ($null -ne $call.id) { [string]$call.id } else { '' }
            $cname = [string]$call.name
            $matched = ($cid -ne '' -and $existingIds.ContainsKey($cid)) -or ($cid -eq '' -and $existingNames.ContainsKey($cname))
            if (-not $matched) {
                $fr = @{
                    name     = $cname
                    response = @{
                        interrupted = $true
                        error       = 'Tool call was interrupted before its result was recorded. Inspect current state before retrying.'
                    }
                }
                if ($cid -ne '') { $fr.id = $cid }
                [void]$missing.Add(@{ functionResponse = $fr })
            }
        }

        if ($missing.Count -gt 0) {
            if ($null -ne $next -and [string]$next.role -eq 'user') {
                $next.parts = @(@($next.parts) + @($missing.ToArray()))
            } else {
                $History.Insert($i + 1, @{ role = 'user'; parts = @($missing.ToArray()) })
            }
            $repaired += $missing.Count
        }
    }

    return $repaired
}

function Commit-GemmaInterruptedTurn {
    param(
        [Parameter(Mandatory = $true)][System.Collections.ArrayList]$History,
        $Ledger,
        [string]$Reason = 'failed',
        [string]$ErrorMessage = '',
        [string]$PartialText = '',
        [string]$ThoughtText = '',
        [object[]]$CompletedBatchResponses = @()
    )

    if ($null -ne $Ledger) {
        $Ledger.Status = $Reason
        $Ledger.LastError = $ErrorMessage
        if ([string]::IsNullOrEmpty($PartialText) -and $Ledger.PartialBuilder.Length -gt 0) {
            $PartialText = $Ledger.PartialBuilder.ToString()
        }
        if ([string]::IsNullOrEmpty($ThoughtText) -and $Ledger.ThoughtBuilder.Length -gt 0) {
            $ThoughtText = $Ledger.ThoughtBuilder.ToString()
        }
    }

    $noteLines = New-Object System.Collections.Generic.List[string]
    $label = if ($Reason -eq 'cancelled') { 'cancelled by user' } else { 'failed' }
    $errTail = $ErrorMessage
    if ($errTail.Length -gt 400) { $errTail = $errTail.Substring(0, 400) + ' ...' }
    if (-not [string]::IsNullOrWhiteSpace($errTail)) {
        [void]$noteLines.Add("[interrupted turn - $label] $errTail")
    } else {
        [void]$noteLines.Add("[interrupted turn - $label]")
    }

    $toolsSummary = Format-GemmaCompletedToolsSummary -Ledger $Ledger
    if (-not [string]::IsNullOrWhiteSpace($toolsSummary)) {
        [void]$noteLines.Add("Tools already completed in this turn (do not repeat blindly):`n$toolsSummary")
    }

    $partialFormatted = Format-GemmaPartialForNote -Text $PartialText -InlineLimit 4000
    if (-not [string]::IsNullOrWhiteSpace($partialFormatted)) {
        [void]$noteLines.Add("Partial response emitted before interruption:`n$partialFormatted")
    } elseif (-not [string]::IsNullOrWhiteSpace($ThoughtText)) {
        $thoughtFormatted = Format-GemmaPartialForNote -Text $ThoughtText -InlineLimit 1200
        [void]$noteLines.Add("Partial reasoning before interruption:`n$thoughtFormatted")
    }

    [void]$noteLines.Add('Continue from this state when the user replies. No further tool results were produced after this point.')
    $notePart = @{ text = ($noteLines -join "`n`n") }

    $last = if ($History.Count -gt 0) { $History[$History.Count - 1] } else { $null }
    $lastHasCalls = ($null -ne $last -and [string]$last.role -eq 'model' -and
        @($last.parts | Where-Object { $null -ne $_ -and $null -ne $_.functionCall }).Count -gt 0)

    if ($lastHasCalls) {
        $batchParts = New-Object System.Collections.ArrayList
        $doneById = @{}
        $doneByName = @{}
        foreach ($fr in @($CompletedBatchResponses)) {
            if ($null -eq $fr) { continue }
            [void]$batchParts.Add(@{ functionResponse = $fr })
            if ($null -ne $fr.id -and -not [string]::IsNullOrEmpty([string]$fr.id)) {
                $doneById[[string]$fr.id] = $true
            } else {
                $doneByName[[string]$fr.name] = $true
            }
        }
        $calls = @($last.parts | Where-Object { $null -ne $_ -and $null -ne $_.functionCall } | ForEach-Object { $_.functionCall })
        foreach ($call in $calls) {
            $cid = if ($null -ne $call.id) { [string]$call.id } else { '' }
            $cname = [string]$call.name
            $done = ($cid -ne '' -and $doneById.ContainsKey($cid)) -or ($cid -eq '' -and $doneByName.ContainsKey($cname))
            if (-not $done) {
                $fr = @{
                    name     = $cname
                    response = @{
                        interrupted = $true
                        error       = "Interrupted ($label) before this tool finished: $errTail"
                    }
                }
                if ($cid -ne '') { $fr.id = $cid }
                [void]$batchParts.Add(@{ functionResponse = $fr })
            }
        }
        [void]$batchParts.Add($notePart)
        [void]$History.Add(@{ role = 'user'; parts = @($batchParts.ToArray()) })
    } elseif ($null -ne $last -and [string]$last.role -eq 'model') {
        $last.parts = @(@($last.parts) + @($notePart))
    } else {
        [void]$History.Add(@{ role = 'model'; parts = @($notePart) })
    }

    
}

