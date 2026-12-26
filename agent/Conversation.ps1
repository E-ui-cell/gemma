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
        [ValidateSet('openai','gemini','antigravity','groq')][string]$Provider = $script:Provider,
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

    # 'default' means "use the API/model default": send no effort parameter.
    if ($value -eq 'default') {
        $supportsReasoning = $false
        if ($Provider -eq 'openai') {
            $supportsReasoning = $true
        } elseif ($Model -match '(?i)gemini[-.]?(3|2\.5)') {
            $supportsReasoning = $true
        } elseif ($Provider -eq 'antigravity' -or $Provider -eq 'gemini') {
            $supportsReasoning = $true
        } elseif ($Provider -eq 'groq' -and (Get-Command Test-GemmaGroqReasoningEffortModel -ErrorAction SilentlyContinue) -and (Test-GemmaGroqReasoningEffortModel -Model $Model)) {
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

    $allowed = if ($Provider -eq 'openai') {
        @('none','minimal','low','medium','high','xhigh','max')
    } elseif ($Provider -eq 'groq' -and $Model -match '(?i)^meta-models/muse-spark-open$') {
        @('low','medium','high','xhigh')
    } elseif ($Provider -eq 'groq' -and $Model -match '(?i)^qwen/qwen3\.8-27b$') {
        @('none','default','low','medium','high')
    } else {
        # Gemini 3 thinkingLevel accepts HIGH; 'max'/'xhigh' are accepted as
        # aliases for the highest level and mapped below.
        @('low','medium','high','xhigh','max')
    }
    if ($value -notin $allowed) {
        # A stale effort value from a previous provider (e.g. 'xhigh' after
        # switching to groq/antigravity) must not crash the session or the model
        # picker; fall back to the API default and tell the user once.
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
    } elseif ($Model -match '(?i)gemini[-.]?3') {
        $parameter = 'generationConfig.thinkingConfig.thinkingLevel'
    } elseif ($Model -match '(?i)gemini[-.]?2.5') {
        $parameter = 'generationConfig.thinkingConfig.thinkingBudget'
    } elseif ($Provider -eq 'groq' -and (Test-GemmaGroqReasoningEffortModel -Model $Model)) {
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
        [ValidateSet('openai','gemini','antigravity','groq')][string]$Provider = $script:Provider,
        [string]$Model = $script:MODEL
    )
    return (Get-GemmaEffortResolution -Provider $Provider -Model $Model).Effort
}

function Get-GemmaRequestEffort {
    param(
        [ValidateSet('openai','gemini','antigravity','groq')][string]$Provider = $script:Provider,
        [string]$Model = $script:MODEL
    )
    # Keep the reported value identical to the value serialized into the request.
    # Luna uses the Responses API, where reasoning effort and function tools coexist.
    return (Get-GemmaEffortResolution -Provider $Provider -Model $Model).Effort
}

function Get-GemmaEffortStatusText {
    param(
        [ValidateSet('openai','gemini','antigravity','groq')][string]$Provider = $script:Provider,
        [string]$Model = $script:MODEL
    )
    $resolution = Get-GemmaEffortResolution -Provider $Provider -Model $Model
    if (-not $resolution.Supported) {
        return 'model default (this model exposes no reasoning-effort control)'
    }
    return ('{0} ({1})' -f $resolution.Effort,$resolution.Source)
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
    # Attach image bytes as-is (no re-encode, no quality settings).
    param([byte[]]$Bytes, [string]$MimeType = 'image/png')
    if (-not $MimeType) { $MimeType = 'image/png' }
    return @{ inline_data = @{ mime_type = $MimeType; data = [Convert]::ToBase64String($Bytes) } }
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
            $inlineObj = $null
            if ($null -ne $part -and $null -ne $part.inline_data) { $inlineObj = $part.inline_data }
            elseif ($null -ne $part -and $null -ne $part.inlineData) { $inlineObj = $part.inlineData }
            if ($null -ne $inlineObj) {
                $bytes = Get-GemmaMediaBase64Length -InlineData $inlineObj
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
                $inlineObj = $null
                if ($null -ne $part -and $null -ne $part.inline_data) { $inlineObj = $part.inline_data }
                elseif ($null -ne $part -and $null -ne $part.inlineData) { $inlineObj = $part.inlineData }
                if ($null -ne $inlineObj) {
                    $size = Get-GemmaMediaBase64Length -InlineData $inlineObj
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
            $inlineObj = $null
            if ($null -ne $part -and $null -ne $part.inline_data) { $inlineObj = $part.inline_data }
            elseif ($null -ne $part -and $null -ne $part.inlineData) { $inlineObj = $part.inlineData }
            if ($null -ne $inlineObj) {
                $isKept = $false
                if ($inCurrent) { $isKept = [bool]$keptSet[$imgIdx]; $imgIdx++ }
                if (-not $isKept) {
                    $bytes = Get-GemmaMediaBase64Length -InlineData $inlineObj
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

function Get-GemmaToolResponseValue {
    param([AllowNull()][object]$Response, [Parameter(Mandatory = $true)][string]$Name)
    if ($null -eq $Response) { return $null }
    if ($Response -is [System.Collections.IDictionary]) {
        if ($Response.Contains($Name)) { return $Response[$Name] }
        return $null
    }
    $prop = $Response.PSObject.Properties[$Name]
    if ($null -eq $prop) { return $null }
    return $prop.Value
}

function Copy-GemmaToolResponse {
    param([AllowNull()][object]$Response)
    $copy = @{}
    if ($null -eq $Response) { return $copy }
    if ($Response -is [System.Collections.IDictionary]) {
        foreach ($key in @($Response.Keys)) { $copy[[string]$key] = $Response[$key] }
        return $copy
    }
    foreach ($prop in @($Response.PSObject.Properties)) { $copy[[string]$prop.Name] = $prop.Value }
    return $copy
}

function ConvertTo-GemmaOffloadedToolResponse {
    # Shrink one functionResponse.response. Keeps ids, status, and a short head
    # of the bulky text so later requests remember what ran without the body.
    param([AllowNull()][object]$Response, [int]$KeepChars = 2000)
    if ($KeepChars -lt 200) { $KeepChars = 200 }
    $copy = Copy-GemmaToolResponse -Response $Response
    $changed = $false
    $omitted = 0
    foreach ($key in @('output','result','error','research','chunk','stdout','stderr','content')) {
        if (-not $copy.Contains($key)) { continue }
        $val = $copy[$key]
        if ($val -isnot [string]) { continue }
        if ($val.Length -le $KeepChars) { continue }
        $omitted += ($val.Length - $KeepChars)
        $copy[$key] = $val.Substring(0, $KeepChars) + ('{0}[...tool output offloaded: {1} chars omitted. Re-run the tool if the full output is needed.]' -f [Environment]::NewLine, ($val.Length - $KeepChars))
        $copy[$key + '_truncated'] = $true
        $changed = $true
        break
    }
    $image = $copy['image']
    $imageData = $null
    if ($image -is [System.Collections.IDictionary] -and $image.Contains('data')) { $imageData = [string]$image['data'] }
    elseif ($null -ne $image -and $null -ne $image.PSObject.Properties['data']) { $imageData = [string]$image.data }
    if (-not [string]::IsNullOrEmpty($imageData) -and $imageData.Length -gt 256) {
        $note = @{ omitted = $true; note = 'Screenshot bytes were delivered inline for that step and are not kept in later payloads.' }
        if ($copy.Contains('bytes')) { $note.bytes = $copy['bytes'] }
        if ($copy.Contains('width')) { $note.width = $copy['width'] }
        if ($copy.Contains('height')) { $note.height = $copy['height'] }
        $copy['image'] = $note
        $omitted += $imageData.Length
        $changed = $true
    }
    return [pscustomobject]@{ Response = $copy; Changed = $changed; OmittedChars = $omitted }
}

function Remove-GemmaConsumedToolOutputs {
    # Once the model has already consumed a tool result, replace the bulky body
    # in history so later turns do not re-send it. Pairing (name/id) stays.
    # UntilIndex is exclusive; -1 means the end of history.
    param(
        [Parameter(Mandatory = $true)][object]$History,
        [int]$FromIndex = 0,
        [int]$UntilIndex = -1
    )
    $count = @($History).Count
    if ($UntilIndex -lt 0 -or $UntilIndex -gt $count) { $UntilIndex = $count }
    if ($FromIndex -lt 0) { $FromIndex = 0 }
    $keepChars = [int]$MIRA_TOOL_OUTPUT_KEEP_CHARS
    $offloaded = 0
    $omittedChars = 0
    for ($i = $FromIndex; $i -lt $UntilIndex; $i++) {
        $turn = @($History)[$i]
        if ($null -eq $turn -or $null -eq $turn.parts) { continue }
        $changed = $false
        $newParts = New-Object System.Collections.Generic.List[object]
        foreach ($part in @($turn.parts)) {
            if ($null -ne $part -and $null -ne $part.functionResponse) {
                if ([string]$part.functionResponse.name -eq 'web_search') {
                    $resp = $part.functionResponse.response
                    if ($null -ne $resp) {
                        $q = if ($resp -is [System.Collections.IDictionary]) { $resp['query'] } else { $resp.query }
                        $sq = if ($resp -is [System.Collections.IDictionary]) { $resp['search_queries'] } else { $resp.search_queries }
                        $res = if ($resp -is [System.Collections.IDictionary]) { [string]$resp['research'] } else { [string]$resp.research }
                        
                        # Keep query and compact summary/snippet (first 300 chars) to save tokens in history
                        $keepSnippet = if (-not [string]::IsNullOrEmpty($res) -and $res.Length -gt 300) { $res.Substring(0, 300) + "
[...research offloaded to save tokens...]" } else { $res }
                        
                        $shrunkResp = @{
                            query = $q
                            search_queries = $sq
                            research = $keepSnippet
                            offloaded = $true
                        }
                        if ($resp -is [System.Collections.IDictionary] -and $resp.Contains('sources')) { $shrunkResp.sources = $resp['sources'] }
                        elseif ($null -ne $resp.sources) { $shrunkResp.sources = $resp.sources }

                        $fr = @{ name = 'web_search'; response = $shrunkResp }
                        if ($null -ne $part.functionResponse.id -and -not [string]::IsNullOrEmpty([string]$part.functionResponse.id)) {
                            $fr.id = [string]$part.functionResponse.id
                        }
                        [void]$newParts.Add(@{ functionResponse = $fr })
                        $changed = $true
                        $offloaded++
                        continue
                    }
                    [void]$newParts.Add($part)
                    continue
                }
                $shrunk = ConvertTo-GemmaOffloadedToolResponse -Response $part.functionResponse.response -KeepChars $keepChars
                if ($shrunk.Changed) {
                    $fr = @{ name = $part.functionResponse.name; response = $shrunk.Response }
                    if ($null -ne $part.functionResponse.id -and -not [string]::IsNullOrEmpty([string]$part.functionResponse.id)) {
                        $fr.id = [string]$part.functionResponse.id
                    }
                    [void]$newParts.Add(@{ functionResponse = $fr })
                    $changed = $true
                    $offloaded++
                    $omittedChars += [int]$shrunk.OmittedChars
                    continue
                }
            }
            [void]$newParts.Add($part)
        }
        if ($changed) {
            $newTurn = @{ role = $turn.role; parts = @($newParts.ToArray()) }
            if ($null -ne $turn.openaiOutputItems) { $newTurn.openaiOutputItems = @($turn.openaiOutputItems) }
            $History[$i] = $newTurn
        }
    }
# Offloaded notification removed to keep console clean.
    return $offloaded
}

function ConvertTo-GemmaBoundedToolOutputs {
    # Request-time tool-output bounding. Tool results from earlier user turns
    # are offloaded to a stub even when there are only a few of them. Inside
    # the current turn the newest results stay verbatim so the model can finish
    # the task; older results in that same turn are stubbed. History is not
    # mutated here - only the request projection.
    param([object]$ContentsObject, [int]$CurrentTurnStart = 0)
    $keepCount = [int]$MIRA_TOOL_OUTPUT_KEEP_COUNT
    $keepChars = [int]$MIRA_TOOL_OUTPUT_KEEP_CHARS
    if ($keepCount -lt 0) { $keepCount = 0 }
    if ($keepChars -lt 200) { $keepChars = 200 }

    $responseSlots = New-Object System.Collections.Generic.List[object]
    $turnIndex = 0
    foreach ($turn in @($ContentsObject)) {
        $partIndex = 0
        foreach ($part in @($turn.parts)) {
            if ($null -ne $part -and $null -ne $part.functionResponse) {
                # web_search briefs stay in the session so later turns can cite them.
                if ([string]$part.functionResponse.name -eq 'web_search') { $partIndex++; continue }
                [void]$responseSlots.Add(@{ turn = $turnIndex; part = $partIndex; prior = ($turnIndex -lt $CurrentTurnStart) })
            }
            $partIndex++
        }
        $turnIndex++
    }
    # Among current-turn results, only the oldest past the keep window are stubs.
    $currentSlots = @($responseSlots | Where-Object { -not $_.prior })
    $currentCut = 0
    if ($currentSlots.Count -gt $keepCount) { $currentCut = $currentSlots.Count - $keepCount }
    $offloadKeys = @{}
    $currentSeen = 0
    foreach ($slot in $responseSlots) {
        $offload = $false
        if ($slot.prior) { $offload = $true }
        else {
            if ($currentSeen -lt $currentCut) { $offload = $true }
            $currentSeen++
        }
        if ($offload) { $offloadKeys["$($slot.turn):$($slot.part)"] = $true }
    }
    if ($offloadKeys.Count -eq 0) { return $ContentsObject }

    $newContents = New-Object System.Collections.Generic.List[object]
    $changed = $false
    $turnIndex = 0
    foreach ($turn in @($ContentsObject)) {
        if ($null -eq $turn) { $newContents.Add($turn); $turnIndex++; continue }
        $parts = @($turn.parts)
        $turnChanged = $false
        $newParts = New-Object System.Collections.Generic.List[object]
        $partIndex = 0
        foreach ($part in $parts) {
            $doOffload = $false
            if ($null -ne $part -and $null -ne $part.functionResponse -and $offloadKeys.ContainsKey("${turnIndex}:${partIndex}")) {
                $doOffload = $true
            }
            if ($doOffload) {
                $shrunk = ConvertTo-GemmaOffloadedToolResponse -Response $part.functionResponse.response -KeepChars $keepChars
                if ($shrunk.Changed) {
                    $fr = @{ name = $part.functionResponse.name; response = $shrunk.Response }
                    if ($null -ne $part.functionResponse.id -and -not [string]::IsNullOrEmpty([string]$part.functionResponse.id)) { $fr.id = [string]$part.functionResponse.id }
                    [void]$newParts.Add(@{ functionResponse = $fr })
                    $turnChanged = $true
                    $changed = $true
                } else {
                    [void]$newParts.Add($part)
                }
            }
            else {
                [void]$newParts.Add($part)
            }
            $partIndex++
        }
        if ($turnChanged) {
            $projected = @{ role = $turn.role; parts = @($newParts.ToArray()) }
            if ($null -ne $turn.openaiOutputItems) { $projected.openaiOutputItems = @($turn.openaiOutputItems) }
            $newContents.Add($projected)
        }
        else { $newContents.Add($turn) }
        $turnIndex++
    }
    if (-not $changed) { return $ContentsObject }
    return @($newContents.ToArray())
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

    # Request-time tool-output bounding: prior turns are offloaded; current turn keeps the newest results.
    $geminiContents = @(ConvertTo-GemmaBoundedToolOutputs -ContentsObject @($geminiContents) -CurrentTurnStart $CurrentTurnStart)

    # Request-time image bounding: only current-turn images are sent inline.
    $geminiContents = @(ConvertTo-GemmaRequestContents -ContentsObject $geminiContents -CurrentTurnStart $CurrentTurnStart)

    # ConvertTo-GemmaRequestContents already bounds images for this request
    # (current-turn inline, older turns as text stubs). A second
    # ConvertTo-GemmaBoundedContents pass was redundant and could double-trim.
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


function Add-GemmaAntigravitySearchCapabilityInstruction {
    param(
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Payload,
        [bool]$GroundingEnabled
    )

    if ($GroundingEnabled) {
        $policy = 'Search is model-driven via the web_search tool. Call web_search whenever you need current or unverified information; never guess live data. Never claim a search ran unless web_search returned grounded results with sources. Meta-questions about prior searches use chat history; quick_web is limited to weather, public IP, and command help.'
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

function Get-GemmaContextTokenLimit {
    param([string]$Provider = $script:Provider, [string]$Model = $script:MODEL)
    # Optional per-model/per-provider override in $MIRA_CONTEXT_TOKENS enables
    # proactive trimming. Defaults to 900,000 tokens if unset to prevent exceeding model limits.
    $table = if ($null -ne $MIRA_CONTEXT_TOKENS -and $MIRA_CONTEXT_TOKENS -is [hashtable]) { $MIRA_CONTEXT_TOKENS } else { @{} }
    if ($null -ne $Model -and $table.ContainsKey($Model) -and $null -ne $table[$Model]) { return [int]$table[$Model] }
    if ($null -ne $Provider -and $table.ContainsKey($Provider) -and $table[$Provider]) { return [int]$table[$Provider] }
    return 1048576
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
    param($ErrorRecord, [int]$Status = 0)
    # Detects provider "context window exceeded" failures so the caller can
    # trim history and retry instead of leaving the session permanently stuck.
    $text = ''
    if ($null -ne $ErrorRecord) { $text = [string]$ErrorRecord.Exception.Message }
    if ([string]::IsNullOrWhiteSpace($text)) { return $false }
    if ($text -match '(?i)context_length_exceeded|request_too_large|maximum context length|context length exceeded|context window|reduce the length|prompt is too long|too many tokens|token limit|exceeds the model|input tokens.*exceed') { return $true }
    if ($Status -eq 400 -and $text -match '(?i)tokens') { return $true }
    return $false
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

function Get-GemmaTurnIsFunctionResponseOnly {
    param($Turn)
    # A user turn that only carries tool results (functionResponse parts) is not
    # a logical turn start; it belongs to the preceding model(functionCall) turn.
    if ($null -eq $Turn) { return $false }
    $parts = @($Turn.parts)
    if ($parts.Count -eq 0) { return $false }
    foreach ($part in $parts) {
        if ($null -eq $part) { continue }
        if ($null -eq $part.functionResponse) { return $false }
    }
    return $true
}

function Get-GemmaLogicalTurnRanges {
    param($History)
    # Groups $History into logical user-initiated turn blocks. A block starts at
    # a user turn that is NOT a functionResponse-only turn and extends through
    # every following entry (model tool-call turns, user functionResponse turns,
    # the final model turn) up to but not including the next logical user turn.
    # Returns a list of @{ Start = <index>; End = <index exclusive> }.
    $ranges = New-Object System.Collections.Generic.List[object]
    $turns = @($History)
    $start = -1
    for ($i = 0; $i -lt $turns.Count; $i++) {
        $turn = $turns[$i]
        $role = if ($null -ne $turn) { [string]$turn.role } else { '' }
        $isLogicalUserStart = ($role -eq 'user') -and (-not (Get-GemmaTurnIsFunctionResponseOnly -Turn $turn))
        if ($isLogicalUserStart) {
            if ($start -ge 0) { [void]$ranges.Add(@{ Start = $start; End = $i }) }
            $start = $i
        }
    }
    if ($start -ge 0) { [void]$ranges.Add(@{ Start = $start; End = $turns.Count }) }
    return $ranges
}

function Limit-GemmaHistoryToLogicalTurns {
    param(
        [Parameter(Mandatory = $true)][System.Collections.ArrayList]$History,
        [Parameter(Mandatory = $true)][int]$LimitTokens,
        [switch]$Force
    )
    # Drops whole logical turn groups from the oldest end while always preserving
    # the newest logical group. Never leaves $History[0] as a model turn or an
    # orphaned functionResponse turn, so functionCall/functionResponse pairing and
    # OpenAI tool-output matching stay intact. Returns the number of entries dropped.
    $estimated = Get-GemmaHistoryEstimatedTokens -Contents $History
    if (-not $Force -and $estimated -le $LimitTokens) { return 0 }
    if ($History.Count -eq 0) { return 0 }
    if ($History.Count -le 1) { return 0 }

    $ranges = @(Get-GemmaLogicalTurnRanges -History $History)
    if ($ranges.Count -eq 0) { return 0 }

    $removed = 0
    # Drop complete oldest groups, but never the newest group (last range).
    for ($r = 0; $r -lt ($ranges.Count - 1); $r++) {
        if ($estimated -le $LimitTokens) { break }
        $start = [int]$ranges[$r].Start
        $end = [int]$ranges[$r].End
        if ($start -lt 0 -or $end -le $start) { continue }
        for ($i = $start; $i -lt $end -and $i -lt $History.Count; $i++) {
            $turnTokens = Get-GemmaTurnEstimatedTokens -Turn $History[$i]
            if ($turnTokens -le 0) { $turnTokens = 1 }
            $estimated -= $turnTokens
        }
        $count = [Math]::Min($end, $History.Count) - $start
        if ($count -gt 0) {
            $History.RemoveRange($start, $count)
            $removed += $count
            for ($q = $r + 1; $q -lt $ranges.Count; $q++) {
                $ranges[$q] = @{ Start = [int]$ranges[$q].Start - $count; End = [int]$ranges[$q].End - $count }
            }
        }
    }
    if ($removed -gt 0 -and $estimated -gt $LimitTokens) {
        Write-Host ('[context] Dropped {0} oldest entr(ies) but ~{1} tokens remain over the {2} token limit; the newest turn alone is too large.' -f $removed, $estimated, $LimitTokens) -ForegroundColor Yellow
    }
    return $removed
}

function Limit-GemmaHistory {
    param(
        [Parameter(Mandatory = $true)][System.Collections.ArrayList]$History,
        [Parameter(Mandatory = $true)][int]$LimitTokens,
        [switch]$Force
    )
    # Keeps the conversation under the estimated token limit by dropping whole
    # logical turn groups (user -> model(functionCall) -> user(functionResponse)
    # -> model) so functionCall/functionResponse pairing is never broken and
    # $History[0] is never a model or orphaned functionResponse turn.
    return (Limit-GemmaHistoryToLogicalTurns -History $History -LimitTokens $LimitTokens -Force:$Force)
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
    $before = $History.Count
    [void](Limit-GemmaHistory -History $History -LimitTokens $limit)
    return ($History.Count -ne $before)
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

function Get-GemmaContextTokenLimit {
    param([string]$Provider = $script:Provider, [string]$Model = $script:MODEL)
    # Optional per-model/per-provider override in $MIRA_CONTEXT_TOKENS enables
    # proactive trimming. Defaults to 900,000 tokens if unset to prevent exceeding model limits.
    $table = if ($null -ne $MIRA_CONTEXT_TOKENS -and $MIRA_CONTEXT_TOKENS -is [hashtable]) { $MIRA_CONTEXT_TOKENS } else { @{} }
    if ($null -ne $Model -and $table.ContainsKey($Model) -and $null -ne $table[$Model]) { return [int]$table[$Model] }
    if ($null -ne $Provider -and $table.ContainsKey($Provider) -and $table[$Provider]) { return [int]$table[$Provider] }
    return 1048576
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
    param($ErrorRecord, [int]$Status = 0)
    # Detects provider "context window exceeded" failures so the caller can
    # trim history and retry instead of leaving the session permanently stuck.
    $text = ''
    if ($null -ne $ErrorRecord) { $text = [string]$ErrorRecord.Exception.Message }
    if ([string]::IsNullOrWhiteSpace($text)) { return $false }
    if ($text -match '(?i)context_length_exceeded|request_too_large|maximum context length|context length exceeded|context window|reduce the length|prompt is too long|too many tokens|token limit|exceeds the model|input tokens.*exceed') { return $true }
    if ($Status -eq 400 -and $text -match '(?i)tokens') { return $true }
    return $false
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

function Get-GemmaTurnIsFunctionResponseOnly {
    param($Turn)
    # A user turn that only carries tool results (functionResponse parts) is not
    # a logical turn start; it belongs to the preceding model(functionCall) turn.
    if ($null -eq $Turn) { return $false }
    $parts = @($Turn.parts)
    if ($parts.Count -eq 0) { return $false }
    foreach ($part in $parts) {
        if ($null -eq $part) { continue }
        if ($null -eq $part.functionResponse) { return $false }
    }
    return $true
}

function Get-GemmaLogicalTurnRanges {
    param($History)
    # Groups $History into logical user-initiated turn blocks. A block starts at
    # a user turn that is NOT a functionResponse-only turn and extends through
    # every following entry (model tool-call turns, user functionResponse turns,
    # the final model turn) up to but not including the next logical user turn.
    # Returns a list of @{ Start = <index>; End = <index exclusive> }.
    $ranges = New-Object System.Collections.Generic.List[object]
    $turns = @($History)
    $start = -1
    for ($i = 0; $i -lt $turns.Count; $i++) {
        $turn = $turns[$i]
        $role = if ($null -ne $turn) { [string]$turn.role } else { '' }
        $isLogicalUserStart = ($role -eq 'user') -and (-not (Get-GemmaTurnIsFunctionResponseOnly -Turn $turn))
        if ($isLogicalUserStart) {
            if ($start -ge 0) { [void]$ranges.Add(@{ Start = $start; End = $i }) }
            $start = $i
        }
    }
    if ($start -ge 0) { [void]$ranges.Add(@{ Start = $start; End = $turns.Count }) }
    return $ranges
}

function Limit-GemmaHistoryToLogicalTurns {
    param(
        [Parameter(Mandatory = $true)][System.Collections.ArrayList]$History,
        [Parameter(Mandatory = $true)][int]$LimitTokens,
        [switch]$Force
    )
    # Drops whole logical turn groups from the oldest end while always preserving
    # the newest logical group. Never leaves $History[0] as a model turn or an
    # orphaned functionResponse turn, so functionCall/functionResponse pairing and
    # OpenAI tool-output matching stay intact. Returns the number of entries dropped.
    $estimated = Get-GemmaHistoryEstimatedTokens -Contents $History
    if (-not $Force -and $estimated -le $LimitTokens) { return 0 }
    if ($History.Count -eq 0) { return 0 }
    if ($History.Count -le 1) { return 0 }

    $ranges = @(Get-GemmaLogicalTurnRanges -History $History)
    if ($ranges.Count -eq 0) { return 0 }

    $removed = 0
    # Drop complete oldest groups, but never the newest group (last range).
    for ($r = 0; $r -lt ($ranges.Count - 1); $r++) {
        if ($estimated -le $LimitTokens) { break }
        $start = [int]$ranges[$r].Start
        $end = [int]$ranges[$r].End
        if ($start -lt 0 -or $end -le $start) { continue }
        for ($i = $start; $i -lt $end -and $i -lt $History.Count; $i++) {
            $turnTokens = Get-GemmaTurnEstimatedTokens -Turn $History[$i]
            if ($turnTokens -le 0) { $turnTokens = 1 }
            $estimated -= $turnTokens
        }
        $count = [Math]::Min($end, $History.Count) - $start
        if ($count -gt 0) {
            $History.RemoveRange($start, $count)
            $removed += $count
            for ($q = $r + 1; $q -lt $ranges.Count; $q++) {
                $ranges[$q] = @{ Start = [int]$ranges[$q].Start - $count; End = [int]$ranges[$q].End - $count }
            }
        }
    }
    if ($removed -gt 0 -and $estimated -gt $LimitTokens) {
        Write-Host ('[context] Dropped {0} oldest entr(ies) but ~{1} tokens remain over the {2} token limit; the newest turn alone is too large.' -f $removed, $estimated, $LimitTokens) -ForegroundColor Yellow
    }
    return $removed
}

function Limit-GemmaHistory {
    param(
        [Parameter(Mandatory = $true)][System.Collections.ArrayList]$History,
        [Parameter(Mandatory = $true)][int]$LimitTokens,
        [switch]$Force
    )
    # Keeps the conversation under the estimated token limit by dropping whole
    # logical turn groups (user -> model(functionCall) -> user(functionResponse)
    # -> model) so functionCall/functionResponse pairing is never broken and
    # $History[0] is never a model or orphaned functionResponse turn.
    return (Limit-GemmaHistoryToLogicalTurns -History $History -LimitTokens $LimitTokens -Force:$Force)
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
    $before = $History.Count
    [void](Limit-GemmaHistory -History $History -LimitTokens $limit)
    return ($History.Count -ne $before)
}




