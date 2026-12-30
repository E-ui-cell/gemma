    $toolConfiguration = Get-GemmaToolConfiguration -InputText $rawInput -History $Contents
    $GeminiTools = $toolConfiguration.Tools
    $GeminiToolConfig = $toolConfiguration.ToolConfig

    # Everything added for this user turn is rolled back on cancellation or
    # request failure. This prevents stale/empty context on the next loop.

    # A request can require one or more tool calls before Gemini produces the
    # final answer. Keep the tool exchange inside the same user turn.
    $toolLoop = $true
    $toolRounds = 0
    $unlimitedTools = [bool]$MIRA_TOOL_LIMITS_UNLIMITED
    $maxToolRounds = if ($unlimitedTools) { 0 } else { [int]$MIRA_MAX_TOOL_ROUNDS }
    # One stopwatch and token accumulator cover the entire turn, including
    # function-call rounds, so the editable prompt reports total request time.
    $turnStopwatch = [Diagnostics.Stopwatch]::StartNew()
    $turnPromptTokens = 0
    $turnCompletionTokens = 0
    $script:GemmaPromptStatus = $null
    $toolExchangeCommitted = $false
    $turnSearchResultsAttached = $false
    $turnToolOutputChars = 0
    $turnToolCallCount = 0
    # Bounded reactive recovery from provider context-length errors.
    $script:ContextOverflowRetriesUsed = 0

    try {
        # Grounding is model-driven: no mandatory search-intent gate and no
        # separate preflight round-trip. The model calls the web_search tool
        # when it needs current information; with grounding OFF the handler
        # falls back to the Bing scrape engine.

        while ($toolLoop) {
        $toolRounds++
        if ($maxToolRounds -gt 0 -and $toolRounds -gt $maxToolRounds) {
            if ($null -ne $GeminiTools -or $null -ne $GeminiToolConfig) {
                # Stop granting tools and ask for a final answer instead of dropping completed tool work.
                Write-Host "[Tool limit reached ($maxToolRounds rounds); requesting a final answer without tools...]" -ForegroundColor Yellow
                $GeminiTools = $null
                $GeminiToolConfig = $null
            } else {
                throw "Tool loop exceeded $maxToolRounds rounds; aborting this turn to prevent an infinite request cycle."
            }
        }

        # Keep the transcript within the estimated context window before every
        # request. Oldest turns are dropped first; whole turns are removed so
        # functionCall/functionResponse pairing is never broken.
        [void](Invoke-GemmaHistoryCompaction -History $Contents)

        $usingOpenAI = ($script:Provider -eq 'openai')
        $usingGroq = ($script:Provider -eq 'groq')
        $usingOpenAICompatible = ($usingOpenAI -or $usingGroq)
        $usingOpenAIResponses = ($usingOpenAI -and [string]$script:MODEL -ieq 'gpt-6-luna')
        $streamMode = [string]$script:StreamingMode
        $streamOpenAIResponses = ($usingOpenAIResponses -and $streamMode -ne 'off')
        $streamGroqChat = ($usingGroq -and $streamMode -ne 'off')
        $streamOpenAICompatible = ($streamOpenAIResponses -or $streamGroqChat)
        $streamGoogle = (-not $usingOpenAICompatible -and $streamMode -ne 'off')
        $streamingActive = ($streamOpenAICompatible -or $streamGoogle)

        if ($usingOpenAIResponses) {
            $payloadObj = Build-GemmaOpenAIResponsesPayload -SystemInstruction $SystemInstruction -Contents $Contents -CurrentTurnStart $turnStartCount
        } elseif ($usingOpenAI) {
            $payloadObj = Build-GemmaOpenAIChatPayload -SystemInstruction $SystemInstruction -Contents $Contents -CurrentTurnStart $turnStartCount
        } elseif ($usingGroq) {
            $payloadObj = Build-GemmaGroqChatPayload -SystemInstruction $SystemInstruction -Contents $Contents -CurrentTurnStart $turnStartCount -Streaming ($streamMode -ne 'off')
        } else {
            $payloadObj = Build-GeminiPayload -SystemInstruction $SystemInstruction -Contents $Contents -CurrentTurnStart $turnStartCount
        }
        if ($streamOpenAIResponses) {
            # Luna uses the Responses API SSE stream when streaming is enabled.
            $payloadObj.stream = $true
        }
        $usingAntigravityOAuth = ($script:Provider -eq 'antigravity')
        if ($usingAntigravityOAuth -and -not $script:CommandMode) {
            Add-GemmaAntigravitySearchCapabilityInstruction -Payload $payloadObj -GroundingEnabled ([bool]$script:GoogleSearchGrounding)
        }
        $requestApiKeys = @()
        $requestKeyIndex = 0
        $requestProviderName = 'gemini'
        $requestPayloadsByKey = @()
        $requestHeadersByKey = @()

        if ($usingAntigravityOAuth) {
            $requestProviderName = 'antigravity'
            $payloadObj.systemInstruction.role = "user"
            if ($payloadObj.Contains("safetySettings")) { [void]$payloadObj.Remove("safetySettings") }
            if ($streamGoogle) { $url = "https://daily-cloudcode-pa.googleapis.com/v1internal:streamGenerateContent?alt=sse" }
            else { $url = "https://daily-cloudcode-pa.googleapis.com/v1internal:generateContent" }

            $requestApiKeys = @(Get-AntigravityTokenFiles)
            if ($requestApiKeys.Count -eq 0) { throw 'Google loadCodeAssist did not return cloudaicompanionProject.' }
            $requestPayloadsByKey = New-Object System.Collections.ArrayList
            $requestHeadersByKey = New-Object System.Collections.ArrayList
            $requestId = "agent-" + [guid]::NewGuid().ToString("N")
            $lastAntigravityProjectError = $null
            # Prepare the primary token eagerly (it keeps the -OpenValidation flow
            # for VALIDATION_REQUIRED challenges); secondary tokens are prepared
            # lazily via $gemmaAntigravityPrepareToken only when rotation needs
            # them, so unused secondary tokens never cost a loadCodeAssist call.
            $gemmaAntigravityPrepareToken = {
                param([string]$TokenFile)
                $accessToken = Get-AntigravityAccessToken -Path $TokenFile
                $project = Get-AntigravityProjectForTokenFile -TokenFile $TokenFile
                $envelope = @{
                    project = $project
                    requestId = $requestId
                    request = $payloadObj
                    model = $MODEL
                    userAgent = (Get-AntigravityRequestUserAgent)
                    requestType = "agent"
                }
                return @{
                    Payload = [System.Text.Encoding]::UTF8.GetBytes(($envelope | ConvertTo-Json -Depth 30))
                    Headers = (Get-AntigravityHeaders -AccessToken $accessToken)
                }
            }
            $primaryPrepared = $null
            try {
                $primaryPrepared = & $gemmaAntigravityPrepareToken -TokenFile $requestApiKeys[0]
                [void]$requestPayloadsByKey.Add($primaryPrepared.Payload)
                [void]$requestHeadersByKey.Add($primaryPrepared.Headers)
            } catch {
                $lastAntigravityProjectError = $_
            }
            if ($requestPayloadsByKey.Count -eq 0) {
                if ($null -ne $lastAntigravityProjectError) { throw $lastAntigravityProjectError }
                throw 'Google loadCodeAssist did not return cloudaicompanionProject.'
            }
            $jsonPayload = '{}'
            $requestHeaders = @{}
        } elseif ($usingOpenAI) {
            $requestApiKeys = @(Get-GemmaOpenAIApiKeys)
            if ($requestApiKeys.Count -eq 0) { throw 'OpenAI API key is not configured in the OpenAI candidate list in Defaults.ps1.' }
            if ($null -ne $script:MiraOpenAIApiKeyIndex) { $requestKeyIndex = [int]($script:MiraOpenAIApiKeyIndex % $requestApiKeys.Count) }
            $jsonPayload = $payloadObj | ConvertTo-Json -Depth 30
            if ($usingOpenAIResponses) { $url = 'https://api.openai.com/v1/responses' }
            else { $url = 'https://api.openai.com/v1/chat/completions' }
            $requestHeaders = @{}
            $requestProviderName = 'openai'
        } elseif ($usingGroq) {
            $requestApiKeys = @(Get-GroqApiKeys)
            if ($requestApiKeys.Count -eq 0) { throw 'Groq API key is not configured in the Groq candidate list in Defaults.ps1.' }
            if ($null -ne $script:MiraGroqApiKeyIndex) { $requestKeyIndex = [int]($script:MiraGroqApiKeyIndex % $requestApiKeys.Count) }
            $jsonPayload = $payloadObj | ConvertTo-Json -Depth 30
            $url = 'https://api.groq.com/openai/v1/chat/completions'
            $requestHeaders = @{}
            $requestProviderName = 'groq'
        } else {
            $requestApiKeys = @(Get-GeminiApiKeys)
            if ($requestApiKeys.Count -eq 0) { throw 'Gemini API keys are not configured in the Gemini candidate list in Defaults.ps1.' }
            if ($null -ne $script:MiraGeminiApiKeyIndex) { $requestKeyIndex = [int]($script:MiraGeminiApiKeyIndex % $requestApiKeys.Count) }
            $jsonPayload = $payloadObj | ConvertTo-Json -Depth 30
            if ($streamGoogle) { $url = "https://generativelanguage.googleapis.com/v1beta/models/$($MODEL):streamGenerateContent?alt=sse" }
            else { $url = "https://generativelanguage.googleapis.com/v1beta/models/$($MODEL):generateContent" }
            $requestHeaders = @{ 'x-goog-api-key' = $requestApiKeys[$requestKeyIndex] }
        }

        $requestKeyRotationErrorCodes = if ($usingGroq) { @($script:GroqKeyRotationErrorCodes) } else { @($script:OpenAIKeyRotationErrorCodes) }
        $requestStats = [hashtable]::Synchronized(@{
            HttpAttempts = 0
            LastKeyIndex = -1
            KeyCount = [int]$requestApiKeys.Count
            KeySlotsTried = (New-Object System.Collections.ArrayList)
            RateLimitHeaders = @{}
            RequestId = ''
            HttpStatus = 0
            ErrorCode = ''
            ErrorType = ''
            StreamEventType = ''
            ErrorMessage = ''
        })

        $oldTreatControlCAsInput = $null
        $runspace = $null
        $powershell = $null

        try {
            $utf8Bytes = [System.Text.Encoding]::UTF8.GetBytes($jsonPayload)
            if (-not $requestPayloadsByKey -or $requestPayloadsByKey.Count -eq 0) { $requestPayloadsByKey = @(,$utf8Bytes) }
            if (-not $requestHeadersByKey -or $requestHeadersByKey.Count -eq 0) { $requestHeadersByKey = @($requestHeaders) }
            $frames = @('.  ', '.. ', '...', '   ')
            $i = 0
            $sw = [Diagnostics.Stopwatch]::StartNew()

            $streamQueue = $null
            $streamState = $null
            if ($streamingActive) {
                $streamQueue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
                $streamState = [hashtable]::Synchronized(@{
                    TextStarted = $false
                    Request = $null
                    Response = $null
                    # Answer-only text accumulated in the runspace. Verbose thought
                    # summaries are displayed but never stored here, so $Contents
                    # history stays free of internal reasoning text.
                    AnswerText = ''
                    AttemptAnswerText = ''
                })
            }

            $canReadConsoleKeys = $false
            try {
                $canReadConsoleKeys = -not [Console]::IsInputRedirected
                if ($canReadConsoleKeys) {
                    $oldTreatControlCAsInput = [Console]::TreatControlCAsInput
                    [Console]::TreatControlCAsInput = $true
                }
            } catch {
                $canReadConsoleKeys = $false
                $oldTreatControlCAsInput = $null
            }

            $runspace = [Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
            $runspace.Open()
            $powershell = [Management.Automation.PowerShell]::Create()
            $powershell.Runspace = $runspace
            [void]$powershell.AddScript({
                param($u, $b, $h, $keyPool, $keyStart, $providerName, $streamResponses, $streamQueue, $streamState, $streamGoogle, $includeThoughts, $requestStats, $keyRotationErrorCodes, $maxTransientRetries, $retryBaseDelaySeconds, $retryMaxDelaySeconds, $maxRetryAfterSeconds, $maxTimeoutRetries, $requestPayloadsByKey, $requestHeadersByKey)
                $getProviderRateHeaders = {
                    param($Headers)
                    $snapshot = @{}
                    $headerNames = @()
                    try { $headerNames = @($Headers.AllKeys) } catch {}
                    foreach ($headerName in $headerNames) {
                        $normalizedName = ([string]$headerName).ToLowerInvariant()
                        if ($normalizedName -notmatch '^x-ratelimit-' -and
                            $normalizedName -notin @('retry-after','x-request-id','x-goog-request-id','request-id')) {
                            continue
                        }
                        $headerValue = ''
                        try { $headerValue = [string]$Headers[$headerName] } catch {}
                        if (-not [string]::IsNullOrWhiteSpace($headerValue)) {
                            $snapshot[$normalizedName] = $headerValue
                        }
                    }
                    return $snapshot
                }
                $captureProviderResponse = {
                    param($Response)
                    if ($null -eq $Response) { return }
                    try { $requestStats.HttpStatus = [int]$Response.StatusCode } catch {}
                    try {
                        $snapshot = & $getProviderRateHeaders $Response.Headers
                        if ($snapshot.Count -gt 0) { $requestStats.RateLimitHeaders = $snapshot }
                        foreach ($requestIdHeader in @('x-request-id','x-goog-request-id','request-id')) {
                            if ($snapshot.ContainsKey($requestIdHeader)) {
                                $requestStats.RequestId = [string]$snapshot[$requestIdHeader]
                                break
                            }
                        }
                    } catch {}
                }
                $timeoutRetryCount = 0
                $getRetryDelay = {
                    param([int]$Attempt,[int]$RetryAfterSeconds)
                    $retryPower = [Math]::Max(0,[int]$Attempt)
                    $baseDelay = [double]$retryBaseDelaySeconds * [Math]::Pow(2,$retryPower)
                    if ($baseDelay -gt [double]$retryMaxDelaySeconds) {
                        $baseDelay = [double]$retryMaxDelaySeconds
                    }
                    $jitterPermille = Get-Random -Minimum 800 -Maximum 1201
                    $delay = [int][Math]::Max(1,[Math]::Ceiling($baseDelay * $jitterPermille / 1000.0))
                    if ($RetryAfterSeconds -gt 0) {
                        $providerDelay = [Math]::Min([double]$maxRetryAfterSeconds,[double]$RetryAfterSeconds)
                        $delay = [int][Math]::Max($delay,[Math]::Ceiling($providerDelay))
                    }
                    return $delay
                }
                if ($streamGoogle) {
                    $lastFailure = ''
                    $keyCount = if ($providerName -eq 'gemini') { [int]$keyPool.Count } elseif ($providerName -eq 'antigravity') { [int]$requestPayloadsByKey.Count } else { 1 }
                    if ($keyCount -lt 1) { throw 'Gemini streaming has no configured API key candidates.' }

                    # Replay after recoverable interruptions and suppress the exact
                    # prefix already shown, avoiding duplicated visible text.
                    $retryState = @{ Text = ''; ReplayLimit = 0; ReplayOffset = 0 }
                    $convertFunctionCall = {
                        param($Call)
                        $callMap = @{}
                        $argsSource = $null
                        if ($Call -is [System.Collections.IDictionary]) {
                            foreach ($callKey in $Call.Keys) {
                                if ([string]$callKey -eq 'args') { $argsSource = $Call[$callKey] }
                                else { $callMap[[string]$callKey] = $Call[$callKey] }
                            }
                        } elseif ($null -ne $Call) {
                            foreach ($callProperty in $Call.PSObject.Properties) {
                                if ($callProperty.Name -eq 'args') { $argsSource = $callProperty.Value }
                                else { $callMap[$callProperty.Name] = $callProperty.Value }
                            }
                        }
                        $argsMap = @{}
                        if ($argsSource -is [System.Collections.IDictionary]) {
                            foreach ($argKey in $argsSource.Keys) { $argsMap[[string]$argKey] = $argsSource[$argKey] }
                        } elseif ($null -ne $argsSource) {
                            foreach ($argProperty in $argsSource.PSObject.Properties) { $argsMap[$argProperty.Name] = $argProperty.Value }
                        }
                        $callMap['args'] = $argsMap
                        return $callMap
                    }
                    $emitGoogleText = {
                        param([string]$Value, [int]$CurrentAttempt, [bool]$IsThought = $false)
                        if ([string]::IsNullOrEmpty($Value)) { return }
                        if ($retryState.ReplayLimit -gt 0 -and $retryState.ReplayOffset -lt $retryState.ReplayLimit) {
                            $matched = 0
                            while ($matched -lt $Value.Length -and
                                   $retryState.ReplayOffset -lt $retryState.ReplayLimit -and
                                   $Value[$matched] -ceq $retryState.Text[$retryState.ReplayOffset]) {
                                $matched++
                                $retryState.ReplayOffset++
                            }
                            if ($matched -gt 0) { $Value = $Value.Substring($matched) }
                            if ($Value.Length -gt 0 -and $retryState.ReplayOffset -lt $retryState.ReplayLimit) {
                                # Preserve both streams if regenerated text diverges.
                                $retryState.ReplayOffset = $retryState.ReplayLimit
                            }
                        }
                        if (-not [string]::IsNullOrEmpty($Value)) {
                            $retryState.Text += $Value
                            $streamState.TextStarted = $true
                            $streamQueue.Enqueue([pscustomobject]@{ Text = $Value; IsThought = [bool]$IsThought })
                            if (-not $IsThought) {
                                $streamState.AttemptAnswerText += $Value
                            }
                        }
                    }
                    $processGoogleEvent = {
                        param(
                            [string]$EventJson,
                            [hashtable]$ParseState,
                            [int]$CurrentAttempt,
                            [scriptblock]$EmitText,
                            [scriptblock]$ConvertCall,
                            [bool]$IncludeThoughts
                        )
                        $EventJson = $EventJson.Trim()
                        if ([string]::IsNullOrWhiteSpace($EventJson) -or $EventJson -eq '[DONE]') { return }
                        try { $eventObject = $EventJson | ConvertFrom-Json -ErrorAction Stop }
                        catch { throw "Google returned malformed streaming data: $($_.Exception.Message)" }

                        if ($null -ne $eventObject.error) {
                            $eventMessage = [string]$eventObject.error.message
                            if ([string]::IsNullOrWhiteSpace($eventMessage)) { $eventMessage = $EventJson }
                            $eventCode = [string]$eventObject.error.code
                            if ($eventCode -match '^\d{3}$') { throw "Google streaming API error ($eventCode): $eventMessage" }
                            throw "Google streaming API error: $eventMessage"
                        }

                        # Public Gemini sends candidates at the top level. Antigravity
                        # wraps the same GenerateContent response in { response: ... }.
                        if ($null -ne $eventObject.response -and $null -ne $eventObject.response.error) {
                            $eventMessage = [string]$eventObject.response.error.message
                            if ([string]::IsNullOrWhiteSpace($eventMessage)) { $eventMessage = $EventJson }
                            $eventCode = [string]$eventObject.response.error.code
                            if ($eventCode -match '^\d{3}$') { throw "Google streaming API error ($eventCode): $eventMessage" }
                            throw "Google streaming API error: $eventMessage"
                        }

                        $chunkResponse = $eventObject
                        if ($null -ne $eventObject.response -and @($eventObject.response.candidates).Count -gt 0) {
                            $chunkResponse = $eventObject.response
                        }
                        if ($null -ne $eventObject.response -and $null -ne $eventObject.response.usageMetadata) {
                            $ParseState.Usage = $eventObject.response.usageMetadata
                        } elseif ($null -ne $eventObject.usageMetadata) {
                            $ParseState.Usage = $eventObject.usageMetadata
                        }
                        if ($null -ne $eventObject.response -and $null -ne $eventObject.response.promptFeedback) {
                            $ParseState.PromptFeedback = $eventObject.response.promptFeedback
                        } elseif ($null -ne $eventObject.promptFeedback) {
                            $ParseState.PromptFeedback = $eventObject.promptFeedback
                        }
                        $candidates = @($chunkResponse.candidates)
                        if ($candidates.Count -eq 0) { return }

                        $candidate = $candidates[0]
                        foreach ($candidateProperty in $candidate.PSObject.Properties) {
                            if ($candidateProperty.Name -notin @('content','finishReason','finishMessage','groundingMetadata')) {
                                $ParseState.Candidate[$candidateProperty.Name] = $candidateProperty.Value
                            }
                        }
                        if ($null -ne $candidate.content) {
                            foreach ($contentProperty in $candidate.content.PSObject.Properties) {
                                if ($contentProperty.Name -notin @('role','parts')) {
                                    $ParseState.Candidate.content[$contentProperty.Name] = $contentProperty.Value
                                }
                            }
                        }
                        if ($null -ne $candidate.content -and -not [string]::IsNullOrWhiteSpace([string]$candidate.content.role)) {
                            $ParseState.Candidate.content.role = [string]$candidate.content.role
                        }
                        if (-not [string]::IsNullOrWhiteSpace([string]$candidate.finishReason)) {
                            $ParseState.Candidate.finishReason = [string]$candidate.finishReason
                        }
                        if (-not [string]::IsNullOrWhiteSpace([string]$candidate.finishMessage)) {
                            $ParseState.Candidate.finishMessage = [string]$candidate.finishMessage
                        }
                        if ($null -ne $candidate.groundingMetadata) {
                            $ParseState.Candidate.groundingMetadata = $candidate.groundingMetadata
                        }

                        $incomingParts = @()
                        if ($null -ne $candidate.content -and $null -ne $candidate.content.parts) {
                            $incomingParts = @($candidate.content.parts)
                        }
                        for ($partIndex = 0; $partIndex -lt $incomingParts.Count; $partIndex++) {
                            $incomingPart = $incomingParts[$partIndex]
                            if ($null -eq $incomingPart) { continue }

                            $incomingCallMap = $null
                            if ($null -ne $incomingPart.functionCall) {
                                $incomingCallMap = & $ConvertCall $incomingPart.functionCall
                            }

                            if ($null -ne $incomingCallMap) {
                                $existingPartIndex = -1
                                $incomingCallId = [string]$incomingCallMap.id
                                if (-not [string]::IsNullOrWhiteSpace($incomingCallId)) {
                                    for ($existingIndex = 0; $existingIndex -lt $ParseState.Candidate.content.parts.Count; $existingIndex++) {
                                        $existingPart = $ParseState.Candidate.content.parts[$existingIndex]
                                        if ($null -ne $existingPart.functionCall -and [string]$existingPart.functionCall.id -eq $incomingCallId) {
                                            $existingPartIndex = $existingIndex
                                            break
                                        }
                                    }
                                } elseif ($ParseState.AnonymousCalls.ContainsKey($partIndex)) {
                                    $existingPartIndex = [int]$ParseState.AnonymousCalls[$partIndex]
                                }

                                if ($existingPartIndex -ge 0) {
                                    $existingPart = $ParseState.Candidate.content.parts[$existingPartIndex]
                                    $existingCall = $existingPart.functionCall
                                    if ($existingCall -isnot [System.Collections.IDictionary]) {
                                        $existingCall = & $ConvertCall $existingCall
                                    }
                                    foreach ($callField in @('id','name')) {
                                        if (-not [string]::IsNullOrWhiteSpace([string]$incomingCallMap[$callField])) {
                                            $existingCall[$callField] = $incomingCallMap[$callField]
                                        }
                                    }
                                    if ($existingCall.args -isnot [System.Collections.IDictionary]) {
                                        $existingCall.args = @{}
                                    }
                                    foreach ($argKey in $incomingCallMap.args.Keys) {
                                        $existingCall.args[[string]$argKey] = $incomingCallMap.args[$argKey]
                                    }
                                    $existingPart.functionCall = $existingCall
                                    if (-not [string]::IsNullOrWhiteSpace([string]$incomingPart.thoughtSignature)) {
                                        $existingPart.thoughtSignature = [string]$incomingPart.thoughtSignature
                                    }
                                } else {
                                    $partCopy = @{}
                                    if ($incomingPart -is [System.Collections.IDictionary]) {
                                        foreach ($partKey in $incomingPart.Keys) { $partCopy[[string]$partKey] = $incomingPart[$partKey] }
                                    } else {
                                        foreach ($partProperty in $incomingPart.PSObject.Properties) { $partCopy[$partProperty.Name] = $partProperty.Value }
                                    }
                                    $partCopy.functionCall = $incomingCallMap
                                    if ([string]::IsNullOrWhiteSpace($incomingCallId)) {
                                        $ParseState.AnonymousCalls[$partIndex] = $ParseState.Candidate.content.parts.Count
                                    }
                                    [void]$ParseState.Candidate.content.parts.Add($partCopy)
                                }
                                $ParseState.HasToolCall = $true
                            } else {
                                # Text fragments remain separate response parts, as
                                # Gemini streams them. Only function-call fragments
                                # are coalesced for tool execution/history.
                                $partCopy = @{}
                                if ($incomingPart -is [System.Collections.IDictionary]) {
                                    foreach ($partKey in $incomingPart.Keys) { $partCopy[[string]$partKey] = $incomingPart[$partKey] }
                                } else {
                                    foreach ($partProperty in $incomingPart.PSObject.Properties) { $partCopy[$partProperty.Name] = $partProperty.Value }
                                }
                                [void]$ParseState.Candidate.content.parts.Add($partCopy)
                            }

                            $isThought = [bool]$incomingPart.thought
                            if ($isThought) { $ParseState.HasThoughts = $true }
                            if (-not $isThought -and -not [string]::IsNullOrEmpty([string]$incomingPart.text)) {
                                $ParseState.HasResponseText = $true
                            }

                            if (-not [string]::IsNullOrEmpty([string]$incomingPart.text) -and (-not $isThought -or $IncludeThoughts)) {
                                if (-not $isThought -and $ParseState.LastPartWasThought) {
                                    # Keep this newline on the thought color. Marking it as
                                    # answer text made the whole thought line print cyan in
                                    # line mode, because that mode colors a line from the
                                    # chunk that contains the newline.
                                    & $EmitText ([string][char]10) $CurrentAttempt $true
                                }
                                & $EmitText ([string]$incomingPart.text) $CurrentAttempt $isThought
                            }
                            $ParseState.LastPartWasThought = $isThought
                        }
                    }

                    for ($keyOffset = 0; $keyOffset -lt $keyCount; $keyOffset++) {
                        $keyIndex = if ($providerName -eq 'gemini') { ($keyStart + $keyOffset) % $keyCount } elseif ($providerName -eq 'antigravity') { $keyOffset } else { -1 }
                        for ($attempt = 0; $attempt -le $maxTransientRetries; $attempt++) {
                            $requestStats.HttpAttempts = [int]$requestStats.HttpAttempts + 1
                            $requestStats.LastKeyIndex = $keyIndex
                            $requestStats.KeyCount = $keyCount
                            if ($keyIndex -ge 0 -and -not $requestStats.KeySlotsTried.Contains($keyIndex + 1)) {
                                [void]$requestStats.KeySlotsTried.Add($keyIndex + 1)
                            }
                            # Reset per-attempt answer accumulator so retries do not
                            # double-count text already shown to the user.
                            $streamState.AttemptAnswerText = '' 
                            # Lazily prepare secondary Antigravity tokens only when rotation
                            # actually reaches them; the primary token was prepared upfront.
                            if ($providerName -eq 'antigravity' -and $keyOffset -lt $requestPayloadsByKey.Count) {
                                # already prepared
                            } elseif ($providerName -eq 'antigravity' -and $keyOffset -lt $requestApiKeys.Count) {
                                try {
                                    $prepared = & $gemmaAntigravityPrepareToken -TokenFile $requestApiKeys[$keyOffset]
                                    [void]$requestPayloadsByKey.Add($prepared.Payload)
                                    [void]$requestHeadersByKey.Add($prepared.Headers)
                                } catch {
                                    if ($null -eq $requestPayloadsByKey[$keyOffset - 1]) { throw $_ }
                                }
                            }
                            $httpRequest = $null
                            $httpResponse = $null
                            $sseReader = $null
                            try {
                                $retryState.ReplayLimit = $retryState.Text.Length
                                $retryState.ReplayOffset = 0
                                $parseState = @{
                                    Candidate = @{
                                        content = @{
                                            role = 'model'
                                            parts = [System.Collections.ArrayList]::new()
                                        }
                                        finishReason = ''
                                        finishMessage = ''
                                        groundingMetadata = $null
                                    }
                                    AnonymousCalls = @{}
                                    Usage = $null
                                    PromptFeedback = $null
                                    HasToolCall = $false
                                    HasThoughts = $false
                                    HasResponseText = $false
                                    LastPartWasThought = $false
                                }

                                $attemptRequestBytes = $b
                                $attemptRequestHeaders = $h
                                if ($providerName -eq 'antigravity') {
                                    if ($requestPayloadsByKey.Count -gt $keyIndex) { $attemptRequestBytes = [byte[]]$requestPayloadsByKey[$keyIndex] }
                                    if ($requestHeadersByKey.Count -gt $keyIndex) { $attemptRequestHeaders = $requestHeadersByKey[$keyIndex] }
                                }

                                $httpRequest = [System.Net.HttpWebRequest]::Create($u)
                                $httpRequest.Method = 'POST'
                                $httpRequest.ContentType = 'application/json; charset=utf-8'
                                $httpRequest.Accept = 'text/event-stream'
                                $httpRequest.Timeout = 180000
                                $httpRequest.ReadWriteTimeout = 180000
                                $httpRequest.ContentLength = [long]$attemptRequestBytes.Length
                                $httpRequest.AllowReadStreamBuffering = $false

                                if ($providerName -eq 'gemini') {
                                    $httpRequest.Headers['x-goog-api-key'] = [string]$keyPool[$keyIndex]
                                } else {
                                    foreach ($headerName in $attemptRequestHeaders.Keys) {
                                        if ([string]$headerName -ieq 'User-Agent') {
                                            $httpRequest.UserAgent = [string]$attemptRequestHeaders[$headerName]
                                        } elseif ([string]$headerName -ieq 'Authorization') {
                                            $httpRequest.Headers['Authorization'] = [string]$attemptRequestHeaders[$headerName]
                                        } elseif ([string]$headerName -ieq 'Accept' -or [string]$headerName -ieq 'Content-Type') {
                                            continue
                                        } else {
                                            $httpRequest.Headers[[string]$headerName] = [string]$attemptRequestHeaders[$headerName]
                                        }
                                    }
                                }
                                $streamState.Request = $httpRequest

                                $requestStream = $httpRequest.GetRequestStream()
                                try { $requestStream.Write($attemptRequestBytes, 0, $attemptRequestBytes.Length) }
                                finally { $requestStream.Dispose() }

                                $httpResponse = $httpRequest.GetResponse()
                                & $captureProviderResponse $httpResponse
                                if ([int]$httpResponse.StatusCode -ge 300) {
                                    throw "Google streaming endpoint returned HTTP $([int]$httpResponse.StatusCode) $($httpResponse.StatusDescription)"
                                }
                                $responseStream = $httpResponse.GetResponseStream()
                                $sseReader = New-Object System.IO.StreamReader($responseStream, [System.Text.Encoding]::UTF8, $true)
                                $eventData = New-Object 'System.Collections.Generic.List[string]'

                                while (($sseLine = $sseReader.ReadLine()) -ne $null) {
                                    if ($sseLine.Length -eq 0) {
                                        if ($eventData.Count -eq 0) { continue }
                                        $eventJson = [string]::Join(([string][char]10), $eventData.ToArray())
                                        $eventData.Clear()
                                        & $processGoogleEvent $eventJson $parseState $attempt $emitGoogleText $convertFunctionCall ([bool]$includeThoughts)
                                    } elseif ($sseLine.StartsWith(':')) {
                                        continue
                                    } elseif ($sseLine.StartsWith('data:')) {
                                        [void]$eventData.Add($sseLine.Substring(5).TrimStart())
                                    }
                                }
                                if ($eventData.Count -gt 0) {
                                    $eventJson = [string]::Join(([string][char]10), $eventData.ToArray())
                                    $eventData.Clear()
                                    & $processGoogleEvent $eventJson $parseState $attempt $emitGoogleText $convertFunctionCall ([bool]$includeThoughts)
                                }

                                $streamParts = @($parseState.Candidate.content.parts)
                                $promptBlockReason = [string]$parseState.PromptFeedback.blockReason
                                if (-not [string]::IsNullOrWhiteSpace($promptBlockReason) -and $promptBlockReason -notin @('BLOCK_REASON_UNSPECIFIED','UNSPECIFIED')) {
                                    $promptBlockDetail = [string]$parseState.PromptFeedback.blockReasonMessage
                                    if ([string]::IsNullOrWhiteSpace($promptBlockDetail)) {
                                        $promptBlockDetail = "Google's prompt safety filter reported $promptBlockReason."
                                    }
                                    throw "Google blocked the prompt before generating a response ($promptBlockReason). $promptBlockDetail"
                                }
                                foreach ($safetyRating in @($parseState.PromptFeedback.safetyRatings)) {
                                    if ($safetyRating.blocked -eq $true) {
                                        $safetyCategory = [string]$safetyRating.category
                                        $safetyProbability = [string]$safetyRating.probability
                                        throw "Google blocked the prompt based on safety rating $safetyCategory ($safetyProbability)."
                                    }
                                }
                                $blockedFinishReason = [string]$parseState.Candidate.finishReason
                                if ($blockedFinishReason -match '^(?i:SAFETY|RECITATION|BLOCKLIST|PROHIBITED_CONTENT|SPII|IMAGE_SAFETY|MODEL_ARMOR)$') {
                                    $blockDetail = [string]$parseState.Candidate.finishMessage
                                    if ([string]::IsNullOrWhiteSpace($blockDetail)) { $blockDetail = 'The response was blocked by Google content-safety controls.' }
                                    throw "Google blocked candidate generation ($blockedFinishReason). $blockDetail"
                                }
                                if ($streamParts.Count -eq 0) {
                                    $finishReason = [string]$parseState.Candidate.finishReason
                                    $finishDetail = if ([string]::IsNullOrWhiteSpace($finishReason)) { 'unspecified' } else { $finishReason }
                                    throw "Google streaming response ended without candidate content (finishReason=$finishDetail)."
                                }
                                if (-not $parseState.HasToolCall -and -not $parseState.HasResponseText) {
                                    if ([string]$parseState.Candidate.finishReason -match '(?i)MAX_TOKENS') {
                                        $finishMessage = [string]$parseState.Candidate.finishMessage
                                        $finishDetail = if ([string]::IsNullOrWhiteSpace($finishMessage)) { '' } else { " ($finishMessage)" }
                                        throw "Google streaming response reached MAX_TOKENS without response text$finishDetail."
                                    }
                                    if ($parseState.HasThoughts) {
                                        # Graceful fallback for thought-only responses: extract thought text and use it as response text
                                        $thoughtTexts = @()
                                        foreach ($p in $parseState.Candidate.content.parts) {
                                            if ($p.PSObject.Properties['thought'] -and $p.thought -and $p.PSObject.Properties['text'] -and -not [string]::IsNullOrWhiteSpace($p.text)) {
                                                $thoughtTexts += [string]$p.text
                                            }
                                        }
                                        if ($thoughtTexts.Count -gt 0) {
                                            $fallbackText = $thoughtTexts -join "`n"
                                            $synthPart = @{ text = $fallbackText }
                                            [void]$parseState.Candidate.content.parts.Add($synthPart)
                                            $parseState.HasResponseText = $true
                                            & $emitText $fallbackText $CurrentAttempt $false
                                            break
                                        }
                                    } else {
                                        throw "Google streaming response contained thought summaries but no final response text$finishDetail."
                                    }
                                    $finishReason = [string]$parseState.Candidate.finishReason
                                    $finishDetail = if ([string]::IsNullOrWhiteSpace($finishReason)) { 'unspecified' } else { $finishReason }
                                    throw "Google streaming response finished without response text or function calls (finishReason=$finishDetail)."
                                }

                                $requestStats.ErrorMessage = ''
                                # Commit this attempt's answer-only text to the session
                                # accumulator. Verbose thought summaries are display-only.
                                $streamState.AnswerText += [string]$streamState.AttemptAnswerText
                                $streamState.AttemptAnswerText = ''
                                $completedResponse = [pscustomobject]@{
                                    candidates = @($parseState.Candidate)
                                    usageMetadata = $parseState.Usage
                                }
                                if ($providerName -eq 'gemini') {
                                    $streamResponse = ($completedResponse | Add-Member -NotePropertyName _gemmaKeyIndex -NotePropertyValue $keyIndex -Force -PassThru)
                                } else {
                                    $streamResponse = [pscustomobject]@{ response = $completedResponse }
                                }
                                # Preserve the exact assembled object across the runspace boundary.
                                $streamState.Response = $streamResponse
                                return $streamResponse
                            } catch {
                                $failure = $_
                                $responseObject = $failure.Exception.Response
                                if ($null -eq $responseObject) {
                                    # GetResponse() wraps WebException in a PowerShell method exception.
                                    $exceptionCursor = $failure.Exception
                                    while ($null -ne $exceptionCursor -and $null -eq $responseObject) {
                                        try { $responseObject = $exceptionCursor.Response } catch {}
                                        if ($null -eq $responseObject) {
                                            try { $exceptionCursor = $exceptionCursor.InnerException } catch { $exceptionCursor = $null }
                                        }
                                    }
                                }
                                if ($null -ne $responseObject) { & $captureProviderResponse $responseObject }
                                $status = 0
                                $retryAfter = 0
                                $errorBody = ''
                                $errorReason = ''
                                $apiErrorMessage = ''
                                if ($null -ne $responseObject) {
                                    try { $status = [int]$responseObject.StatusCode } catch {}
                                    try { $retryAfter = Resolve-GemmaRetryAfterSeconds ([string]$responseObject.Headers['Retry-After']) } catch {}
                                    try {
                                        $errorStream = $responseObject.GetResponseStream()
                                        if ($null -ne $errorStream) {
                                            $errorReader = New-Object System.IO.StreamReader($errorStream)
                                            $errorBody = $errorReader.ReadToEnd()
                                            $errorReader.Dispose()
                                            $errorStream.Dispose()
                                        }
                                    } catch {}
                                    try { $responseObject.Close() } catch {}
                                }
                                try {
                                    if (-not [string]::IsNullOrWhiteSpace($errorBody)) {
                                        $errorObject = $errorBody | ConvertFrom-Json -ErrorAction Stop
                                        $apiErrorMessage = [string]$errorObject.error.message
                                        $errorReason = [string]$errorObject.error.status
                                        if ([string]::IsNullOrWhiteSpace($errorReason)) { $errorReason = [string]$errorObject.error.code }
                                        foreach ($errorDetail in @($errorObject.error.details)) {
                                            if ([string]$errorDetail.reason -match '(?i)MODEL_CAPACITY_EXHAUSTED') {
                                                $errorReason = [string]$errorDetail.reason
                                            }
                                            $detailType = ''
                                            try { $detailType = [string]$errorDetail.PSObject.Properties['@type'].Value } catch {}
                                            $detailRetry = ([string]$errorDetail.retryDelay).Trim().TrimEnd('s')
                                            $delaySeconds = 0.0
                                            if ($detailType -match 'google\.rpc\.RetryInfo' -and $retryAfter -le 0 -and
                                                [double]::TryParse($detailRetry,[ref]$delaySeconds)) {
                                                $retryAfter = [Math]::Max(0,[int][Math]::Ceiling($delaySeconds))
                                            }
                                        }
                                    }
                                } catch {}
                                $failureMessage = [string]$failure.Exception.Message
                                try {
                                    $baseException = $failure.Exception.GetBaseException()
                                    if ($null -ne $baseException -and -not [string]::IsNullOrWhiteSpace([string]$baseException.Message)) {
                                        $failureMessage = [string]$baseException.Message
                                    }
                                } catch {}
                                if ($status -eq 0 -and $failureMessage -match '(?i)\((?<httpStatus>408|409|429|499|500|502|503|504)\)(?:\s|:|$)') {
                                    $status = [int]$Matches['httpStatus']
                                }
                                $capacityExhausted = ($errorReason -match '(?i)MODEL_CAPACITY_EXHAUSTED') -or
                                    ($errorBody -match '(?i)MODEL_CAPACITY_EXHAUSTED|error_number["\s:]+2010') -or
                                    ($failureMessage -match '(?i)MODEL_CAPACITY_EXHAUSTED|error_number["\s:]+2010')
                                $requestStats.ErrorCode = $errorReason
                                $diagnosticMessage = $apiErrorMessage
                                if ([string]::IsNullOrWhiteSpace($diagnosticMessage)) {
                                    $diagnosticMessage = if (-not [string]::IsNullOrWhiteSpace($errorBody)) { $errorBody } else { $failureMessage }
                                }
                                $requestStats.ErrorMessage = $diagnosticMessage
                                $lastFailure = if ($status -gt 0) {
                                    "HTTP $status $errorReason $diagnosticMessage"
                                } else {
                                    $diagnosticMessage
                                }
                                $transportTimeout = ($status -eq 0 -and $failureMessage -match '(?i)timeout|timed out')
                                if ($transportTimeout) {
                                    $timeoutRetryCount++
                                    if ($timeoutRetryCount -gt $maxTimeoutRetries) { throw $lastFailure }
                                }

                                $antigravityRotateText = "$errorReason $errorBody $failureMessage"
                                $antigravityRotateReason = ($status -eq 429 -or
                                    $status -eq 401 -or
                                    $antigravityRotateText -match '(?i)\b(?:VALIDATION_REQUIRED|SUBSCRIPTION_REQUIRED|RESOURCE_EXHAUSTED|QUOTA_EXCEEDED|QUOTA_EXHAUSTED|RATE_LIMIT_EXCEEDED|RATE_LIMIT_EXHAUSTED|MODEL_CAPACITY_EXHAUSTED|NON_RETRYABLE_QUOTA_EXCEEDED|EXHAUSTED)\b' -or
                                    $antigravityRotateText -match '(?i)exhausted your capacity|exhausted.*quota|quota.*exhausted|rate.?limit.*exceeded' -or
                                    ($status -eq 403 -and $antigravityRotateText -match '(?i)VALIDATION_REQUIRED|SUBSCRIPTION_REQUIRED|RESOURCE_EXHAUSTED|QUOTA|RATE_LIMIT|INELIGIBLE|NOT_ELIGIBLE|UNSUPPORTED_CLIENT|VERIFY|TOS_VIOLATION'))
                                if ($providerName -eq 'antigravity' -and $antigravityRotateReason -and $keyOffset -lt ($keyCount - 1)) {
                                    break
                                }

                                if ($status -eq 429 -and $errorReason -match '(?i)BILLING_DISABLED') {
                                    throw $lastFailure
                                }
                                $invalidGeminiKey = ($status -eq 401 -or
                                    ($status -in @(400,403) -and
                                        ($errorReason -match '(?i)PERMISSION_DENIED|API_KEY_INVALID|API_KEY_SERVICE_BLOCKED' -or
                                         $errorBody -match '(?i)api.?key|permission denied')))
                                if ($providerName -eq 'gemini' -and $invalidGeminiKey) {
                                    if ($keyOffset -lt ($keyCount - 1)) { break }
                                    throw $lastFailure
                                }
                                if ($status -eq 403) { throw $lastFailure }

                                $thoughtOnlyResponse = ($failureMessage -match '(?i)thought summaries but no final response text')
                                $emptyStreamResponse = ($failureMessage -match '(?i)Google streaming response (?:finished without response text or function calls|ended without candidate content)')
                                if (($thoughtOnlyResponse -or $emptyStreamResponse) -and $attempt -gt 2) {
                                    if ($providerName -eq 'antigravity' -and $keyOffset -lt ($keyCount - 1)) { break }
                                    # Bounded retries and token rotation are exhausted.
                                    # Never store the incomplete thought-only candidate in
                                    # $Contents; surface an actionable diagnostic instead.
                                    $finishHint = [string]$parseState.Candidate.finishReason
                                    $effortHint = if ([string]::IsNullOrWhiteSpace($finishHint)) { 'finishReason=MALFORMED_RESPONSE' } else { "finishReason=$finishHint" }
                                    throw ("The reasoning model returned thought summaries but no final answer ($effortHint) after the retry limit. " +
                                        "Try a lower reasoning effort with .effort low or .effort medium, retry the request, or rephrase the prompt. " +
                                        "No incomplete thought content was saved to the conversation.")
                                }
                                # Capacity exhaustion is a transient provider failure, not a one-retry special case.
                                $transient = (($thoughtOnlyResponse -or $emptyStreamResponse) -and $attempt -lt 3) -or $capacityExhausted -or
                                    ($status -in @(408,409,429,499,500,502,503,504)) -or
                                    ($status -eq 0 -and $failureMessage -match '(?i)timeout|connection reset|connection aborted|connection closed|underlying connection was closed|unable to read data from the transport connection|unexpected end|unexpected eof|unexpected error occurred on a receive|broken pipe|name resolution|forcibly closed|stream reset|goaway')
                                if (-not $transient) { throw $lastFailure }
                                if ($attempt -ge $maxTransientRetries) {
                                    # HTTP 503 / model-capacity errors are model-wide; rotating API keys cannot create model capacity.
                                    if ($status -eq 503 -or $capacityExhausted) { throw $lastFailure }
                                    if ($keyOffset -lt ($keyCount - 1)) { break }
                                    throw $lastFailure
                                }
                                $delay = & $getRetryDelay $attempt $retryAfter
                                Start-Sleep -Seconds ([int]$delay)
                            } finally {
                                if ($null -ne $sseReader) { try { $sseReader.Dispose() } catch {} }
                                if ($null -ne $httpResponse) { try { $httpResponse.Close() } catch {} }
                                if ($null -ne $httpRequest) { try { $httpRequest.Abort() } catch {} }
                                if ($null -ne $streamState) { $streamState.Request = $null }
                            }
                        }
                    }
                    throw "Google streaming request failed with all available credentials. $lastFailure"
                }
                if ($providerName -eq 'antigravity') {
                    $lastFailure = ''
                    $keyCount = [int]$requestPayloadsByKey.Count
                    for ($keyOffset = 0; $keyOffset -lt $keyCount; $keyOffset++) {
                        for ($attempt = 0; $attempt -le $maxTransientRetries; $attempt++) {
                            $requestStats.HttpAttempts = [int]$requestStats.HttpAttempts + 1
                            $requestStats.LastKeyIndex = $keyOffset
                            $requestStats.KeyCount = $keyCount
                            if (-not $requestStats.KeySlotsTried.Contains($keyOffset + 1)) { [void]$requestStats.KeySlotsTried.Add($keyOffset + 1) }
                            try {
                                return Invoke-RestMethod -Uri $u -Method Post -Headers $requestHeadersByKey[$keyOffset] -ContentType 'application/json; charset=utf-8' -Body $requestPayloadsByKey[$keyOffset] -TimeoutSec 180 -ErrorAction Stop
                            } catch {
                                $failure = $_; $response = $failure.Exception.Response; $status = 0; $retryAfter = 0; $bodyText = ''; $reason = ''
                                if ($null -ne $response) {
                                    & $captureProviderResponse $response
                                    try { $status = [int]$response.StatusCode } catch {}
                                    try { $retryAfter = Resolve-GemmaRetryAfterSeconds ([string]$response.Headers['Retry-After']) } catch {}
                                    try {
                                        $stream = $response.GetResponseStream()
                                        if ($null -ne $stream) { $reader = New-Object System.IO.StreamReader($stream); $bodyText = $reader.ReadToEnd(); $reader.Dispose(); $stream.Dispose() }
                                    } catch {}
                                }
                                $message = [string]$failure.Exception.Message
                                $lastFailure = "HTTP $status $reason $message $bodyText"
                                $transportTimeout = ($status -eq 0 -and $message -match '(?i)timeout|timed out')
                                if ($transportTimeout) {
                                    $timeoutRetryCount++
                                    if ($timeoutRetryCount -gt $maxTimeoutRetries) { throw $lastFailure }
                                }
                                $rotateText = "$reason $bodyText $message"
                                $rotateReason = ($status -eq 429 -or
                                    $status -eq 401 -or
                                    $rotateText -match '(?i)\b(?:VALIDATION_REQUIRED|SUBSCRIPTION_REQUIRED|RESOURCE_EXHAUSTED|QUOTA_EXCEEDED|QUOTA_EXHAUSTED|RATE_LIMIT_EXCEEDED|RATE_LIMIT_EXHAUSTED|MODEL_CAPACITY_EXHAUSTED|NON_RETRYABLE_QUOTA_EXCEEDED|EXHAUSTED)\b' -or
                                    $rotateText -match '(?i)exhausted your capacity|exhausted.*quota|quota.*exhausted|rate.?limit.*exceeded' -or
                                    ($status -eq 403 -and $rotateText -match '(?i)VALIDATION_REQUIRED|SUBSCRIPTION_REQUIRED|RESOURCE_EXHAUSTED|QUOTA|RATE_LIMIT|INELIGIBLE|NOT_ELIGIBLE|UNSUPPORTED_CLIENT|VERIFY|TOS_VIOLATION'))
                                if ($rotateReason -and $keyOffset -lt ($keyCount - 1)) { break }
                                if ($status -eq 429 -and $rotateText -match '(?i)BILLING_DISABLED') { throw $lastFailure }
                                if ($status -eq 403) { throw $lastFailure }
                                $transient = ($status -in @(0,408,409,429,500,502,503,504)) -or $message -match '(?i)timeout|temporarily unavailable|connection reset|connection closed|name resolution'
                                if (-not $transient) { throw $lastFailure }
                                if ($attempt -ge $maxTransientRetries) {
                                    if ($keyOffset -lt ($keyCount - 1)) { break }
                                    throw $lastFailure
                                }
                                $delay = & $getRetryDelay $attempt $retryAfter
                                Start-Sleep -Seconds ([int]$delay)
                            }
                        }
                    }
                    throw "Google request failed with all available credentials. $lastFailure"
                }
                if ($providerName -eq 'gemini') {
                    $lastFailure = ''
                    for ($keyOffset = 0; $keyOffset -lt $keyPool.Count; $keyOffset++) {
                        $keyIndex = ($keyStart + $keyOffset) % $keyPool.Count
                        $keyHeaders = @{ 'x-goog-api-key' = [string]$keyPool[$keyIndex] }
                        for ($attempt = 0; $attempt -le $maxTransientRetries; $attempt++) {
                            $requestStats.HttpAttempts = [int]$requestStats.HttpAttempts + 1
                            $requestStats.LastKeyIndex = $keyIndex
                            $requestStats.KeyCount = $keyPool.Count
                            if (-not $requestStats.KeySlotsTried.Contains($keyIndex + 1)) {
                                [void]$requestStats.KeySlotsTried.Add($keyIndex + 1)
                            }
                            try { $successResponse = Invoke-RestMethod -Uri $u -Method Post -Headers $keyHeaders -ContentType 'application/json; charset=utf-8' -Body $b -TimeoutSec 180 -ErrorAction Stop; return ($successResponse | Add-Member -NotePropertyName _gemmaKeyIndex -NotePropertyValue $keyIndex -Force -PassThru) }
                            catch {
                                $failure = $_; $response = $failure.Exception.Response; $status = 0; $retryAfter = 0; $bodyText = ''; $reason = ''
                                if ($null -ne $response) {
                                    & $captureProviderResponse $response
                                    try { $status = [int]$response.StatusCode } catch {}
                                    try { $retryAfter = Resolve-GemmaRetryAfterSeconds ([string]$response.Headers['Retry-After']) } catch {}
                                    try {
                                        $stream = $response.GetResponseStream()
                                        if ($null -ne $stream) { $reader = New-Object System.IO.StreamReader($stream); $bodyText = $reader.ReadToEnd(); $reader.Dispose(); $stream.Dispose() }
                                    } catch {}
                                }
                                try { $parsedError = $bodyText | ConvertFrom-Json -ErrorAction Stop; $reason = [string]$parsedError.error.status } catch {}
                                $lastFailure = "HTTP $status $reason $($failure.Exception.Message) $bodyText"
                                $transportTimeout = ($status -eq 0 -and [string]$failure.Exception.Message -match '(?i)timeout|timed out')
                                if ($transportTimeout) {
                                    $timeoutRetryCount++
                                    if ($timeoutRetryCount -gt $maxTimeoutRetries) { throw $lastFailure }
                                }
                                if ($status -eq 401 -or ($status -eq 403 -and ($reason -match '(?i)PERMISSION_DENIED|API_KEY_INVALID|API_KEY_SERVICE_BLOCKED' -or $bodyText -match '(?i)api.?key|permission denied'))) {
                                    if ($keyOffset -lt ($keyPool.Count - 1)) { break }
                                    throw $lastFailure
                                }
                                if ($status -eq 403) { throw $lastFailure }
                                if ($status -eq 429 -and $reason -match '(?i)BILLING_DISABLED|QUOTA_EXCEEDED|RESOURCE_EXHAUSTED') {
                                    if ($reason -match '(?i)BILLING_DISABLED') { throw $lastFailure }
                                }
                                $transient = ($status -in @(0,408,409,429,500,502,503,504)) -or ([string]$failure.Exception.Message -match '(?i)timeout|connection reset|connection closed|name resolution')
                                if (-not $transient) { throw $lastFailure }
                                if ($attempt -ge $maxTransientRetries) {
                                    if ($status -eq 503 -or $bodyText -match '(?i)MODEL_CAPACITY_EXHAUSTED') { throw $lastFailure }
                                    if ($keyOffset -lt ($keyPool.Count - 1)) { break }
                                    throw $lastFailure
                                }
                                $delay = & $getRetryDelay $attempt $retryAfter
                                Start-Sleep -Seconds ([int]$delay)
                            }
                        }
                    }
                    throw "Gemini request failed with all configured API keys. $lastFailure"
                }
                if ($providerName -eq 'groq') {
                    $lastFailure = ''
                    $groqReplayState = @{ Text = ''; ReplayLimit = 0; ReplayOffset = 0 }
                    $emitGroqText = {
                        param([string]$Value)
                        if ([string]::IsNullOrEmpty($Value)) { return }
                        if ($groqReplayState.ReplayLimit -gt 0 -and $groqReplayState.ReplayOffset -lt $groqReplayState.ReplayLimit) {
                            $matched = 0
                            while ($matched -lt $Value.Length -and
                                   $groqReplayState.ReplayOffset -lt $groqReplayState.ReplayLimit -and
                                   $Value[$matched] -ceq $groqReplayState.Text[$groqReplayState.ReplayOffset]) {
                                $matched++
                                $groqReplayState.ReplayOffset++
                            }
                            if ($matched -gt 0) { $Value = $Value.Substring($matched) }
                            if ($Value.Length -gt 0 -and $groqReplayState.ReplayOffset -lt $groqReplayState.ReplayLimit) {
                                $groqReplayState.ReplayOffset = $groqReplayState.ReplayLimit
                            }
                        }
                        if (-not [string]::IsNullOrEmpty($Value)) {
                            $groqReplayState.Text += $Value
                            $streamState.TextStarted = $true
                            $streamQueue.Enqueue([pscustomobject]@{ Text = $Value; IsThought = $false })
                        }
                    }

                    for ($keyOffset = 0; $keyOffset -lt $keyPool.Count; $keyOffset++) {
                        $keyIndex = ($keyStart + $keyOffset) % $keyPool.Count
                        for ($attempt = 0; $attempt -lt 3; $attempt++) {
                            $requestStats.ErrorCode = ''
                            $requestStats.ErrorType = ''
                            $requestStats.ErrorMessage = ''
                            if ($groqReplayState.Text.Length -gt 0) {
                                $groqReplayState.ReplayLimit = $groqReplayState.Text.Length
                                $groqReplayState.ReplayOffset = 0
                            }
                            $requestStats.HttpAttempts = [int]$requestStats.HttpAttempts + 1
                            $requestStats.LastKeyIndex = $keyIndex
                            $requestStats.KeyCount = $keyPool.Count
                            if (-not $requestStats.KeySlotsTried.Contains($keyIndex + 1)) {
                                [void]$requestStats.KeySlotsTried.Add($keyIndex + 1)
                            }

                            $httpRequest = $null
                            $httpResponse = $null
                            $errorResponse = $null
                            $responseReader = $null
                            try {
                                $httpRequest = [System.Net.HttpWebRequest]::Create($u)
                                $httpRequest.Method = 'POST'
                                $httpRequest.ContentType = 'application/json; charset=utf-8'
                                if ($streamResponses) { $httpRequest.Accept = 'text/event-stream' }
                                else { $httpRequest.Accept = 'application/json' }
                                $httpRequest.Headers['Authorization'] = ('Bearer ' + [string]$keyPool[$keyIndex])
                                $httpRequest.Timeout = 180000
                                $httpRequest.ReadWriteTimeout = 180000
                                $httpRequest.ContentLength = [long]$b.Length
                                if ($streamResponses) {
                                    $httpRequest.AllowReadStreamBuffering = $false
                                    $streamState.Request = $httpRequest
                                }

                                $requestStream = $httpRequest.GetRequestStream()
                                try { $requestStream.Write($b,0,$b.Length) }
                                finally { $requestStream.Dispose() }

                                $httpResponse = $httpRequest.GetResponse()
                                & $captureProviderResponse $httpResponse
                                $responseStream = $httpResponse.GetResponseStream()
                                $responseReader = New-Object System.IO.StreamReader($responseStream,[System.Text.Encoding]::UTF8,$true)

                                if (-not $streamResponses) {
                                    $responseText = $responseReader.ReadToEnd()
                                    $successResponse = $responseText | ConvertFrom-Json -ErrorAction Stop
                                    if ($null -ne $successResponse.error) {
                                        $requestStats.ErrorCode = [string]$successResponse.error.code
                                        $requestStats.ErrorType = [string]$successResponse.error.type
                                        $requestStats.ErrorMessage = [string]$successResponse.error.message
                                        throw ('Groq Chat Completions request failed: ' + [string]$requestStats.ErrorMessage)
                                    }
                                    if ($null -eq $successResponse.choices -or @($successResponse.choices).Count -eq 0) {
                                        throw 'Groq returned no Chat Completions choices.'
                                    }
                                    return ($successResponse | Add-Member -NotePropertyName _gemmaKeyIndex -NotePropertyValue $keyIndex -Force -PassThru)
                                }

                                $eventData = New-Object 'System.Collections.Generic.List[string]'
                                $chatState = @{
                                    Id = ''
                                    Model = ''
                                    Created = 0
                                    Content = ''
                                    Reasoning = ''
                                    FinishReason = ''
                                    Usage = $null
                                    ToolCalls = @{}
                                    Done = $false
                                }
                                while (($sseLine = $responseReader.ReadLine()) -ne $null) {
                                    if ($sseLine.Length -eq 0) {
                                        if ($eventData.Count -eq 0) { continue }
                                        $eventJson = [string]::Join("`n",$eventData.ToArray())
                                        $eventData.Clear()
                                        if ([string]::IsNullOrWhiteSpace($eventJson)) { continue }
                                        if ($eventJson -eq '[DONE]') {
                                            $chatState.Done = $true
                                            break
                                        }
                                        try { $chunk = $eventJson | ConvertFrom-Json -ErrorAction Stop }
                                        catch { throw "Groq returned malformed Chat Completions SSE data: $($_.Exception.Message)" }

                                        if ($null -ne $chunk.error) {
                                            $requestStats.ErrorCode = [string]$chunk.error.code
                                            $requestStats.ErrorType = [string]$chunk.error.type
                                            $requestStats.ErrorMessage = [string]$chunk.error.message
                                            throw ('Groq Chat Completions stream failed: ' + [string]$requestStats.ErrorMessage)
                                        }
                                        if ($null -ne $chunk.id) { $chatState.Id = [string]$chunk.id }
                                        if ($null -ne $chunk.model) { $chatState.Model = [string]$chunk.model }
                                        if ($null -ne $chunk.created) { $chatState.Created = [long]$chunk.created }
                                        if ($null -ne $chunk.usage) { $chatState.Usage = $chunk.usage }

                                        foreach ($choice in @($chunk.choices)) {
                                            if ($null -ne $choice.finish_reason) { $chatState.FinishReason = [string]$choice.finish_reason }
                                            $delta = $choice.delta
                                            if ($null -eq $delta) { continue }
                                            if (-not [string]::IsNullOrEmpty([string]$delta.content)) {
                                                $deltaText = [string]$delta.content
                                                $chatState.Content += $deltaText
                                                & $emitGroqText $deltaText
                                            }
                                            if (-not [string]::IsNullOrEmpty([string]$delta.reasoning)) {
                                                $chatState.Reasoning += [string]$delta.reasoning
                                            }
                                            foreach ($toolDelta in @($delta.tool_calls)) {
                                                # Text chunks commonly omit tool_calls. In PowerShell @($null)
                                                # is a one-item array, so discard that null delta explicitly.
                                                if ($null -eq $toolDelta) { continue }
                                                $toolIndex = 0
                                                if ($null -ne $toolDelta.index) { $toolIndex = [int]$toolDelta.index }
                                                if (-not $chatState.ToolCalls.ContainsKey($toolIndex)) {
                                                    $chatState.ToolCalls[$toolIndex] = @{
                                                        id = ''
                                                        type = 'function'
                                                        name = ''
                                                        arguments = ''
                                                    }
                                                }
                                                $toolState = $chatState.ToolCalls[$toolIndex]
                                                if (-not [string]::IsNullOrWhiteSpace([string]$toolDelta.id)) { $toolState.id = [string]$toolDelta.id }
                                                if (-not [string]::IsNullOrWhiteSpace([string]$toolDelta.type)) { $toolState.type = [string]$toolDelta.type }
                                                if ($null -ne $toolDelta.function) {
                                                    if (-not [string]::IsNullOrWhiteSpace([string]$toolDelta.function.name)) {
                                                        $toolState.name += [string]$toolDelta.function.name
                                                    }
                                                    if ($null -ne $toolDelta.function.arguments) {
                                                        $toolState.arguments += [string]$toolDelta.function.arguments
                                                    }
                                                }
                                            }
                                        }
                                    } elseif ($sseLine.StartsWith('data:')) {
                                        $dataLine = $sseLine.Substring(5).TrimStart()
                                        if ($dataLine -eq '[DONE]') {
                                            $chatState.Done = $true
                                            break
                                        }
                                        [void]$eventData.Add($dataLine)
                                    }
                                }

                                if (-not $chatState.Done) {
                                    throw 'Groq Chat Completions stream ended before [DONE].'
                                }

                                $toolCalls = @(
                                    foreach ($toolIndex in @($chatState.ToolCalls.Keys | Sort-Object { [int]$_ })) {
                                        $toolState = $chatState.ToolCalls[$toolIndex]
                                        [pscustomobject]@{
                                            id = [string]$toolState.id
                                            type = [string]$toolState.type
                                            function = [pscustomobject]@{
                                                name = [string]$toolState.name
                                                arguments = [string]$toolState.arguments
                                            }
                                        }
                                    }
                                )
                                $successResponse = [pscustomobject]@{
                                    id = [string]$chatState.Id
                                    model = [string]$chatState.Model
                                    created = [long]$chatState.Created
                                    choices = @([pscustomobject]@{
                                        index = 0
                                        finish_reason = [string]$chatState.FinishReason
                                        message = [pscustomobject]@{
                                            role = 'assistant'
                                            content = [string]$chatState.Content
                                            reasoning = [string]$chatState.Reasoning
                                            tool_calls = @($toolCalls)
                                        }
                                    })
                                    usage = $chatState.Usage
                                }
                                return ($successResponse | Add-Member -NotePropertyName _gemmaKeyIndex -NotePropertyValue $keyIndex -Force -PassThru)
                            } catch {
                                $failure = $_
                                $response = $failure.Exception.Response
                                if ($null -eq $response) {
                                    # HttpWebRequest.GetResponse() nests WebException under MethodInvocationException.
                                    $exceptionCursor = $failure.Exception
                                    while ($null -ne $exceptionCursor -and $null -eq $response) {
                                        try { $response = $exceptionCursor.Response } catch {}
                                        if ($null -eq $response) {
                                            try { $exceptionCursor = $exceptionCursor.InnerException } catch { $exceptionCursor = $null }
                                        }
                                    }
                                }
                                if ($null -ne $response) { $errorResponse = $response }
                                if ($null -eq $response -and $null -ne $httpResponse) { $response = $httpResponse }
                                $status = 0
                                $retryAfter = 0
                                $errorBody = ''
                                if ($null -ne $response) {
                                    try { $status = [int]$response.StatusCode } catch {}
                                    $requestStats.HttpStatus = $status
                                    try { & $captureProviderResponse $response } catch {}
                                    try { $retryAfter = Resolve-GemmaRetryAfterSeconds ([string]$response.Headers['Retry-After']) } catch {}
                                    try {
                                        if ($null -ne $response) {
                                            $errorStream = $response.GetResponseStream()
                                            if ($null -ne $errorStream) {
                                                $errorReader = New-Object System.IO.StreamReader($errorStream)
                                                $errorBody = $errorReader.ReadToEnd()
                                                $errorReader.Dispose()
                                                $errorStream.Dispose()
                                            }
                                        }
                                    } catch {}
                                }

                                try {
                                    $errorObject = $errorBody | ConvertFrom-Json -ErrorAction Stop
                                    if ([string]::IsNullOrWhiteSpace([string]$requestStats.ErrorCode)) {
                                        $requestStats.ErrorCode = [string]$errorObject.error.code
                                    }
                                    if ([string]::IsNullOrWhiteSpace([string]$requestStats.ErrorType)) {
                                        $requestStats.ErrorType = [string]$errorObject.error.type
                                    }
                                    if ([string]::IsNullOrWhiteSpace([string]$requestStats.ErrorMessage)) {
                                        $requestStats.ErrorMessage = [string]$errorObject.error.message
                                    }
                                } catch {}

                                $errorCode = [string]$requestStats.ErrorCode
                                $errorType = [string]$requestStats.ErrorType
                                $errorMessage = [string]$requestStats.ErrorMessage
                                if ([string]::IsNullOrWhiteSpace($errorMessage)) { $errorMessage = [string]$failure.Exception.Message }
                                if ([string]::IsNullOrWhiteSpace($errorCode)) {
                                    if ($errorMessage -match '(?i)rate limit|tokens per minute|requests per minute') {
                                        $errorCode = 'rate_limit_exceeded'
                                    } elseif ($errorMessage -match '(?i)invalid api key|incorrect api key') {
                                        $errorCode = 'invalid_api_key'
                                    }
                                    $requestStats.ErrorCode = $errorCode
                                }
                                if ([string]::IsNullOrWhiteSpace([string]$requestStats.ErrorMessage)) {
                                    $requestStats.ErrorMessage = $errorMessage
                                }
                                $lastFailure = "HTTP $status $errorCode $errorMessage $errorBody"

                                # Never replay a Groq generation after visible text was emitted.
                                # A stream can lose its terminal [DONE] marker after delivering a
                                # complete-looking answer; retrying then bills another generation
                                # and prints a second greeting. Preserve the partial answer and stop.
                                if ($groqReplayState.Text.Length -gt 0) {
                                    throw "Groq stream was interrupted after emitting text; automatic retry suppressed to prevent duplicate generations. $lastFailure"
                                }

                                # A 429 is a provider-wide rate-limit signal in many cases. Do not
                                # hammer Groq with retries or rotate through keys in a tight loop.
                                if ($status -eq 429) {
                                    throw "Groq rate limit reached (HTTP 429); automatic retries and key rotation are disabled. $lastFailure"
                                }

                                $rotateKey = ($keyRotationErrorCodes -contains $errorCode.ToLowerInvariant()) -or
                                    ($keyRotationErrorCodes -contains $errorType.ToLowerInvariant()) -or
                                    ($status -eq 401) -or
                                    ($status -eq 403 -and ($errorMessage -match '(?i)api.?key|permission denied'))
                                if ($rotateKey) {
                                    if ($keyOffset -lt ($keyPool.Count - 1)) { break }
                                    throw $lastFailure
                                }
                                $transient = ($status -in @(0,408,409,429,500,502,503,504)) -or
                                    ($errorMessage -match '(?i)timeout|connection reset|connection closed|name resolution|stream ended before \[DONE\]')
                                if (-not $transient) { throw $lastFailure }
                                if ($attempt -ge 2) {
                                    if ($keyOffset -lt ($keyPool.Count - 1)) { break }
                                    throw $lastFailure
                                }
                                if ($retryAfter -gt 0) {
                                    if ($retryAfter -gt 60) { throw "Groq Retry-After is $retryAfter seconds; deferring request. $lastFailure" }
                                    $delay = $retryAfter
                                } else {
                                    $delay = [Math]::Min(8,[Math]::Pow(2,$attempt))
                                }
                                Start-Sleep -Seconds ([int]$delay)
                            } finally {
                                if ($null -ne $responseReader) { try { $responseReader.Dispose() } catch {} }
                                if ($null -ne $httpResponse) { try { $httpResponse.Close() } catch {} }
                                if ($null -ne $errorResponse -and $null -eq $httpResponse) { try { $errorResponse.Close() } catch {} }
                                if ($null -ne $httpRequest) { try { $httpRequest.Abort() } catch {} }
                                if ($null -ne $streamState) { $streamState.Request = $null }
                            }
                        }
                    }
                    throw "Groq request failed with all configured API keys. $lastFailure"
                }

                if ($providerName -eq 'openai') {
                    $lastFailure = ''
                    $openAIReplayState = @{ Text = ''; ReplayLimit = 0; ReplayOffset = 0 }
                    $emitOpenAIText = {
                        param([string]$Value)
                        if ([string]::IsNullOrEmpty($Value)) { return }
                        if ($openAIReplayState.ReplayLimit -gt 0 -and $openAIReplayState.ReplayOffset -lt $openAIReplayState.ReplayLimit) {
                            $matched = 0
                            while ($matched -lt $Value.Length -and
                                   $openAIReplayState.ReplayOffset -lt $openAIReplayState.ReplayLimit -and
                                   $Value[$matched] -ceq $openAIReplayState.Text[$openAIReplayState.ReplayOffset]) {
                                $matched++
                                $openAIReplayState.ReplayOffset++
                            }
                            if ($matched -gt 0) { $Value = $Value.Substring($matched) }
                            if ($Value.Length -gt 0 -and $openAIReplayState.ReplayOffset -lt $openAIReplayState.ReplayLimit) {
                                # The regenerated prefix diverged; keep the visible
                                # first attempt and append only the new suffix.
                                $openAIReplayState.ReplayOffset = $openAIReplayState.ReplayLimit
                            }
                        }
                        if (-not [string]::IsNullOrEmpty($Value)) {
                            $openAIReplayState.Text += $Value
                            $streamState.TextStarted = $true
                            $streamQueue.Enqueue([pscustomobject]@{ Text = $Value; IsThought = $false })
                        }
                    }
                    for ($keyOffset = 0; $keyOffset -lt $keyPool.Count; $keyOffset++) {
                        $keyIndex = ($keyStart + $keyOffset) % $keyPool.Count
                        $authHeaders = @{ Authorization = ('Bearer ' + [string]$keyPool[$keyIndex]) }
                        for ($attempt = 0; $attempt -lt 3; $attempt++) {
                            $requestStats.ErrorCode = ''
                            $requestStats.ErrorType = ''
                            $requestStats.StreamEventType = ''
                            $requestStats.ErrorMessage = ''
                            if ($openAIReplayState.Text.Length -gt 0) {
                                $openAIReplayState.ReplayLimit = $openAIReplayState.Text.Length
                                $openAIReplayState.ReplayOffset = 0
                            }
                            $requestStats.HttpAttempts = [int]$requestStats.HttpAttempts + 1
                            $requestStats.LastKeyIndex = $keyIndex
                            $requestStats.KeyCount = $keyPool.Count
                            if (-not $requestStats.KeySlotsTried.Contains($keyIndex + 1)) {
                                [void]$requestStats.KeySlotsTried.Add($keyIndex + 1)
                            }
                            $httpResponse = $null
                            $httpRequest = $null
                            $sseReader = $null
                            try {
                                if (-not $streamResponses) {
                                    $httpRequest = [System.Net.HttpWebRequest]::Create($u)
                                    $httpRequest.Method = 'POST'
                                    $httpRequest.ContentType = 'application/json; charset=utf-8'
                                    $httpRequest.Accept = 'application/json'
                                    $httpRequest.Headers['Authorization'] = ('Bearer ' + [string]$keyPool[$keyIndex])
                                    $httpRequest.Timeout = 180000
                                    $httpRequest.ReadWriteTimeout = 180000
                                    $httpRequest.ContentLength = [long]$b.Length
                                    $requestStream = $httpRequest.GetRequestStream()
                                    try { $requestStream.Write($b,0,$b.Length) }
                                    finally { $requestStream.Dispose() }
                                    $httpResponse = $httpRequest.GetResponse()
                                    & $captureProviderResponse $httpResponse
                                    $responseStream = $httpResponse.GetResponseStream()
                                    $responseReader = New-Object System.IO.StreamReader($responseStream,[System.Text.Encoding]::UTF8,$true)
                                    $responseText = $responseReader.ReadToEnd()
                                    $responseReader.Dispose()
                                    $successResponse = $responseText | ConvertFrom-Json -ErrorAction Stop
                                    if ([string]$successResponse.status -in @('failed','incomplete') -or $null -ne $successResponse.error) {
                                        if ($null -ne $successResponse.error) {
                                            $requestStats.ErrorCode = [string]$successResponse.error.code
                                            $requestStats.ErrorType = [string]$successResponse.error.type
                                            $requestStats.ErrorMessage = [string]$successResponse.error.message
                                        } elseif ($null -ne $successResponse.incomplete_details) {
                                            $requestStats.ErrorMessage = [string]$successResponse.incomplete_details.reason
                                        }
                                        if ([string]::IsNullOrWhiteSpace([string]$requestStats.ErrorCode) -and
                                            [string]$requestStats.ErrorMessage -match '(?i)rate limit reached|tokens per minute|tokens per min') {
                                            $requestStats.ErrorCode = 'rate_limit_exceeded'
                                        }
                                        throw ("OpenAI Responses request failed: " + [string]$requestStats.ErrorMessage)
                                    }
                                    return ($successResponse | Add-Member -NotePropertyName _gemmaKeyIndex -NotePropertyValue $keyIndex -Force -PassThru)
                                }

                                # PowerShell 5.1 has no native SSE client. Read the
                                # Responses event stream directly from HttpWebRequest.
                                $httpRequest = [System.Net.HttpWebRequest]::Create($u)
                                $httpRequest.Method = 'POST'
                                $httpRequest.ContentType = 'application/json; charset=utf-8'
                                $httpRequest.Accept = 'text/event-stream'
                                $httpRequest.Headers['Authorization'] = ('Bearer ' + [string]$keyPool[$keyIndex])
                                $httpRequest.Timeout = 180000
                                $httpRequest.ReadWriteTimeout = 180000
                                $httpRequest.ContentLength = [long]$b.Length
                                $httpRequest.AllowReadStreamBuffering = $false
                                $streamState.Request = $httpRequest

                                $requestStream = $httpRequest.GetRequestStream()
                                try { $requestStream.Write($b, 0, $b.Length) }
                                finally { $requestStream.Dispose() }

                                $httpResponse = $httpRequest.GetResponse()
                                & $captureProviderResponse $httpResponse
                                $responseStream = $httpResponse.GetResponseStream()
                                $sseReader = New-Object System.IO.StreamReader($responseStream, [System.Text.Encoding]::UTF8, $true)
                                $eventData = New-Object 'System.Collections.Generic.List[string]'
                                $completedResponse = $null

                                while (($sseLine = $sseReader.ReadLine()) -ne $null) {
                                    if ($sseLine.Length -eq 0) {
                                        if ($eventData.Count -eq 0) { continue }
                                        $eventJson = [string]::Join("`n", $eventData.ToArray())
                                        $eventData.Clear()
                                        if ($eventJson -eq '[DONE]') { continue }

                                        try { $sseEvent = $eventJson | ConvertFrom-Json -ErrorAction Stop }
                                        catch { throw "OpenAI returned malformed Responses SSE data: $($_.Exception.Message)" }

                                        $eventType = [string]$sseEvent.type
                                        $webItem = $null
                                        if ($null -ne $sseEvent.item -and [string]$sseEvent.item.type -eq 'web_search_call') { $webItem = $sseEvent.item }
                                        elseif ($null -ne $sseEvent.output_item -and [string]$sseEvent.output_item.type -eq 'web_search_call') { $webItem = $sseEvent.output_item }
                                        elseif ($eventType -like 'response.web_search_call.*') { $webItem = $sseEvent }
                                        if ($null -ne $webItem) {
                                            $webId = [string]$webItem.id
                                            if ([string]::IsNullOrWhiteSpace($webId)) { $webId = [string]$webItem.item_id }
                                            if ([string]::IsNullOrWhiteSpace($webId)) { $webId = 'web_search' }
                                            if (-not $script:GemmaAnnouncedWebSearches) { $script:GemmaAnnouncedWebSearches = @{} }
                                            if (-not $script:GemmaAnnouncedWebSearches.ContainsKey($webId)) {
                                                $webQuery = ''
                                                try { if ($null -ne $webItem.action) { $webQuery = [string]$webItem.action.query } } catch {}
                                                $webDone = ($eventType -match 'completed|done|added')
                                                if ([string]::IsNullOrWhiteSpace($webQuery) -and -not $webDone) { }
                                                else {
                                                    $script:GemmaAnnouncedWebSearches[$webId] = $true
                                                    $webNotice = if ([string]::IsNullOrWhiteSpace($webQuery)) { '[Web search]' } else { '[Web search] ' + $webQuery.Trim() }
                                                    $streamQueue.Enqueue([pscustomobject]@{ Text = ($webNotice + [string][char]10); IsThought = $false; Notice = $true })
                                                }
                                            }
                                        }
                                        if ($eventType -eq 'response.output_text.delta' -or $eventType -eq 'response.refusal.delta') {
                                            $deltaText = [string]$sseEvent.delta
                                            if (-not [string]::IsNullOrEmpty($deltaText)) {
                                                & $emitOpenAIText $deltaText
                                            }
                                        } elseif ($eventType -eq 'response.completed') {
                                            $completedResponse = $sseEvent.response
                                            break
                                        } elseif ($eventType -eq 'response.failed' -or $eventType -eq 'response.incomplete' -or $eventType -eq 'error') {
                                            $streamError = ''
                                            $streamErrorCode = ''
                                            $streamErrorType = ''
                                            $streamErrorObject = $null
                                            if ($null -ne $sseEvent.response -and $null -ne $sseEvent.response.error) {
                                                $streamErrorObject = $sseEvent.response.error
                                            } elseif ($null -ne $sseEvent.error) {
                                                $streamErrorObject = $sseEvent.error
                                            }
                                            if ($null -ne $streamErrorObject) {
                                                $streamError = [string]$streamErrorObject.message
                                                $streamErrorCode = [string]$streamErrorObject.code
                                                $streamErrorType = [string]$streamErrorObject.type
                                            }
                                            if ([string]::IsNullOrWhiteSpace($streamError) -and $null -ne $sseEvent.response.incomplete_details) {
                                                $streamError = [string]$sseEvent.response.incomplete_details.reason
                                            }
                                            if ([string]::IsNullOrWhiteSpace($streamError)) { $streamError = $eventJson }
                                            if ([string]::IsNullOrWhiteSpace($streamErrorCode)) {
                                                if ($streamError -match '(?i)rate limit reached|tokens per minute|tokens per min|requests per minute|requests per min') {
                                                    $streamErrorCode = 'rate_limit_exceeded'
                                                } elseif ($streamError -match '(?i)invalid api key|incorrect api key') {
                                                    $streamErrorCode = 'invalid_api_key'
                                                } elseif ($streamError -match '(?i)credit balance exhausted') {
                                                    $streamErrorCode = 'credit_balance_exhausted'
                                                } elseif ($streamError -match '(?i)insufficient quota') {
                                                    $streamErrorCode = 'insufficient_quota'
                                                }
                                            }
                                            $requestStats.StreamEventType = $eventType
                                            $requestStats.ErrorCode = $streamErrorCode
                                            $requestStats.ErrorType = $streamErrorType
                                            $requestStats.ErrorMessage = $streamError
                                            throw "OpenAI Responses stream failed: $streamError"
                                        }
                                    } elseif ($sseLine.StartsWith('data:')) {
                                        [void]$eventData.Add($sseLine.Substring(5).TrimStart())
                                    }
                                }

                                if ($null -eq $completedResponse) {
                                    throw 'OpenAI Responses stream ended before response.completed.'
                                }
                                if ([string]$completedResponse.status -ne 'completed') {
                                    $incompleteReason = ''
                                    if ($null -ne $completedResponse.incomplete_details) {
                                        $incompleteReason = [string]$completedResponse.incomplete_details.reason
                                    }
                                    if ($null -ne $completedResponse.error -and $completedResponse.error.message) {
                                        $incompleteReason = [string]$completedResponse.error.message
                                    }
                                    throw "OpenAI Responses stream finished with status '$($completedResponse.status)'. $incompleteReason"
                                }

                                return ($completedResponse | Add-Member -NotePropertyName _gemmaKeyIndex -NotePropertyValue $keyIndex -Force -PassThru)
                            } catch {
                                $failure = $_
                                $response = $failure.Exception.Response
                                if ($null -eq $response) {
                                    # HttpWebRequest.GetResponse() nests WebException under MethodInvocationException.
                                    $exceptionCursor = $failure.Exception
                                    while ($null -ne $exceptionCursor -and $null -eq $response) {
                                        try { $response = $exceptionCursor.Response } catch {}
                                        if ($null -eq $response) {
                                            try { $exceptionCursor = $exceptionCursor.InnerException } catch { $exceptionCursor = $null }
                                        }
                                    }
                                }
                                if ($null -eq $response -and $null -ne $httpResponse) { $response = $httpResponse }
                                $status = 0; $retryAfter = 0; $errorCode = ''; $errorBody = ''
                                if ($null -ne $response) {
                                    try { $status = [int]$response.StatusCode } catch {}
                                    $requestStats.HttpStatus = $status
                                    try {
                                        & $captureProviderResponse $response
                                    } catch {}
                                    try { $retryAfter = Resolve-GemmaRetryAfterSeconds ([string]$response.Headers['Retry-After']) } catch {}
                                    try {
                                        if ($null -ne $response) {
                                            $errorStream = $response.GetResponseStream()
                                            if ($null -ne $errorStream) {
                                                $errorReader = New-Object System.IO.StreamReader($errorStream)
                                                $errorBody = $errorReader.ReadToEnd()
                                                $errorReader.Dispose(); $errorStream.Dispose()
                                            }
                                        }
                                    } catch {}
                                }
                                try {
                                    $httpError = $errorBody | ConvertFrom-Json -ErrorAction Stop
                                    if ([string]::IsNullOrWhiteSpace([string]$requestStats.ErrorCode)) {
                                        $requestStats.ErrorCode = [string]$httpError.error.code
                                    }
                                    if ([string]::IsNullOrWhiteSpace([string]$requestStats.ErrorType)) {
                                        $requestStats.ErrorType = [string]$httpError.error.type
                                    }
                                } catch {}
                                $errorCode = [string]$requestStats.ErrorCode
                                $errorType = [string]$requestStats.ErrorType
                                $errorMessage = [string]$requestStats.ErrorMessage
                                if ([string]::IsNullOrWhiteSpace($errorMessage)) { $errorMessage = [string]$failure.Exception.Message }
                                if ([string]::IsNullOrWhiteSpace($errorCode)) {
                                    if ($errorMessage -match '(?i)rate limit reached|tokens per minute|tokens per min|requests per minute|requests per min') {
                                        $errorCode = 'rate_limit_exceeded'
                                    } elseif ($errorMessage -match '(?i)invalid api key|incorrect api key') {
                                        $errorCode = 'invalid_api_key'
                                    } elseif ($errorMessage -match '(?i)credit balance exhausted') {
                                        $errorCode = 'credit_balance_exhausted'
                                    } elseif ($errorMessage -match '(?i)insufficient quota') {
                                        $errorCode = 'insufficient_quota'
                                    }
                                    $requestStats.ErrorCode = $errorCode
                                }
                                $lastFailure = "HTTP $status $errorCode $($failure.Exception.Message) $errorBody"
                                if ([string]::IsNullOrWhiteSpace([string]$requestStats.ErrorMessage)) { $requestStats.ErrorMessage = $lastFailure }

                                # These failures belong to a key/account/project candidate:
                                # try the next explicitly configured key immediately.
                                $rotateKey = ($keyRotationErrorCodes -contains $errorCode.ToLowerInvariant()) -or
                                    ($keyRotationErrorCodes -contains $errorType.ToLowerInvariant()) -or
                                    ($status -eq 401) -or
                                    ($status -eq 403 -and ($errorType -match '(?i)permission' -or
                                        $errorCode -match '(?i)permission|access|api_key' -or
                                        $errorMessage -match '(?i)api.?key|permission denied'))
                                if ($rotateKey) {
                                    if ($keyOffset -lt ($keyPool.Count - 1)) { break }
                                    throw $lastFailure
                                }
                                if ($status -eq 403) { throw $lastFailure }

                                # Transient service/ramp-limit errors retry the same key first.
                                # The replay buffer suppresses text already shown to the user.
                                $retryErrorCodes = @('rate_limit_error','slow_down','server_error','server_overloaded','server_is_overloaded','internal_server_error','service_unavailable_error')
                                $transient = ($status -in @(0,408,409,429,500,502,503,504)) -or
                                    ($retryErrorCodes -contains $errorCode.ToLowerInvariant()) -or
                                    ($retryErrorCodes -contains $errorType.ToLowerInvariant()) -or
                                    ([string]$failure.Exception.Message -match '(?i)timeout|connection reset|connection closed|name resolution|stream ended before response.completed|unexpected end|unexpected eof')
                                if (-not $transient) { throw $lastFailure }
                                if ($attempt -ge 2) {
                                    if ($keyOffset -lt ($keyPool.Count - 1)) { break }
                                    throw $lastFailure
                                }
                                if ($retryAfter -gt 0) {
                                    if ($retryAfter -gt 60) { throw "OpenAI Retry-After is $retryAfter seconds; deferring request. $lastFailure" }
                                    $delay = $retryAfter
                                } else { $delay = [Math]::Min(8,[Math]::Pow(2,$attempt)) }
                                Start-Sleep -Seconds ([int]$delay)
                            } finally {
                                if ($null -ne $sseReader) { try { $sseReader.Dispose() } catch {} }
                                if ($null -ne $httpResponse) { try { $httpResponse.Close() } catch {} }
                                if ($null -ne $httpRequest) { try { $httpRequest.Abort() } catch {} }
                                if ($null -ne $streamState) { $streamState.Request = $null }
                            }
                        }
                    }
                    throw "OpenAI request failed with all configured API keys. $lastFailure"
                }
                for ($attempt = 0; $attempt -le $maxTransientRetries; $attempt++) {
                    $requestStats.HttpAttempts = [int]$requestStats.HttpAttempts + 1
                    try { return Invoke-RestMethod -Uri $u -Method Post -Headers $h -ContentType 'application/json; charset=utf-8' -Body $b -TimeoutSec 180 -ErrorAction Stop }
                    catch {
                        $failure = $_; $response = $failure.Exception.Response; $status = 0; $retryAfter = 0
                        if ($null -ne $response) {
                            & $captureProviderResponse $response
                            try { $status = [int]$response.StatusCode } catch {}
                            try { $retryAfter = Resolve-GemmaRetryAfterSeconds ([string]$response.Headers['Retry-After']) } catch {}
                        }
                        $message = [string]$failure.Exception.Message
                        $transportTimeout = ($status -eq 0 -and $message -match '(?i)timeout|timed out')
                        if ($transportTimeout) {
                            $timeoutRetryCount++
                            if ($timeoutRetryCount -gt $maxTimeoutRetries) { throw }
                        }
                        $transient = ($status -in @(408,409,429,500,502,503,504)) -or ($message -match '(?i)timeout|temporarily unavailable|connection reset|connection closed|name resolution')
                        if (-not $transient -or $attempt -ge $maxTransientRetries) { throw }
                        $delay = & $getRetryDelay $attempt $retryAfter
                        Start-Sleep -Seconds ([int]$delay)
                    }
                }
            }).AddArgument($url).AddArgument($utf8Bytes).AddArgument($requestHeaders).AddArgument($requestApiKeys).AddArgument($requestKeyIndex).AddArgument($requestProviderName).AddArgument([bool]$streamOpenAICompatible).AddArgument($streamQueue).AddArgument($streamState).AddArgument([bool]$streamGoogle).AddArgument([bool]$script:VerboseOutput).AddArgument($requestStats).AddArgument(@($requestKeyRotationErrorCodes)).AddArgument([int]$MIRA_MAX_TRANSIENT_RETRIES).AddArgument([int]$MIRA_RETRY_BASE_DELAY_SECONDS).AddArgument([int]$MIRA_RETRY_MAX_DELAY_SECONDS).AddArgument([int]$MIRA_MAX_RETRY_AFTER_SECONDS).AddArgument([int]$MIRA_MAX_TIMEOUT_RETRIES).AddArgument(@($requestPayloadsByKey)).AddArgument(@($requestHeadersByKey))
            $asyncResult = $powershell.BeginInvoke()

            $cancelled = $false
            $streamTextThisRequest = $false
            $streamDelta = ''
            $streamDisplayState = @{
                Mode = $streamMode
                LineBuffer = ''
                LineIsThought = $false
                OutputText = ''
                HasOutput = $false
                LastChar = [char]0
                CommandMode = [bool]$script:CommandMode
                ShowStatus = (-not $script:CommandMode -and -not $script:OneShot)
            }
            $prepareStreamBody = {
                # Clear the live spinner once. Stream output and completion status
                # are append-only; do not seek back into console scrollback.
                try { $clearWidth = [Math]::Max(1,[Console]::WindowWidth - 1) }
                catch { $clearWidth = 59 }
                [Console]::Write(([string][char]13) + (' ' * $clearWidth) + [string][char]13)
                [Console]::Out.Flush()
            }
            $flushStreamLine = {
                param([string]$Text, [bool]$AsThought)
                if ([string]::IsNullOrEmpty($Text)) { return }
                if (-not $streamDisplayState.HasOutput) {
                    & $prepareStreamBody
                    $streamDisplayState.HasOutput = $true
                }
                $color = if ($AsThought) { 'DarkGray' } else { 'Cyan' }
                if ($streamDisplayState.CommandMode) {
                    [Console]::Out.Write($Text)
                    [Console]::Out.Flush()
                } else {
                    Write-Host $Text.TrimEnd([char]13,[char]10) -ForegroundColor $color
                }
                $streamDisplayState.LastChar = [char]10
            }
            $writeStreamChunk = {
                param($Item)
                $Chunk = if ($Item -is [psobject] -or $Item -is [hashtable]) { [string]$Item.Text } else { [string]$Item }
                $isThoughtChunk = if ($Item -is [psobject] -or $Item -is [hashtable]) { [bool]$Item.IsThought } else { $false }
                $isNotice = $false
                if ($Item -is [psobject] -or $Item -is [hashtable]) {
                    $noticeProp = $Item.PSObject.Properties['Notice']
                    if ($null -ne $noticeProp) { $isNotice = [bool]$noticeProp.Value }
                }
                $fgColor = if ($isThoughtChunk) { 'DarkGray' } else { 'Cyan' }

                if ([string]::IsNullOrEmpty($Chunk)) { return }
                $Chunk = $Chunk.Replace(([string][char]9),'    ')
                if ($isNotice) {
                    if ($streamDisplayState.LineBuffer.Length -gt 0) {
                        & $flushStreamLine $streamDisplayState.LineBuffer ([bool]$streamDisplayState.LineIsThought)
                        $streamDisplayState.LineBuffer = ''
                    }
                    if (-not $streamDisplayState.HasOutput) {
                        & $prepareStreamBody
                        $streamDisplayState.HasOutput = $true
                    }
                    Write-Host $Chunk.TrimEnd([char]13,[char]10) -ForegroundColor DarkCyan
                    $streamDisplayState.LastChar = [char]10
                    return
                }
                $streamDisplayState.OutputText += $Chunk
                if ($streamDisplayState.Mode -eq 'delta') {
                    if (-not $streamDisplayState.HasOutput) {
                        & $prepareStreamBody
                        $streamDisplayState.HasOutput = $true
                    }
                    if ($streamDisplayState.CommandMode) {
                        [Console]::Out.Write($Chunk)
                        [Console]::Out.Flush()
                    } else {
                        Write-Host $Chunk -NoNewline -ForegroundColor $fgColor
                    }
                    $streamDisplayState.LastChar = $Chunk[$Chunk.Length - 1]
                    return
                }

                if ($streamDisplayState.LineBuffer.Length -gt 0 -and [bool]$streamDisplayState.LineIsThought -ne $isThoughtChunk) {
                    & $flushStreamLine $streamDisplayState.LineBuffer ([bool]$streamDisplayState.LineIsThought)
                    $streamDisplayState.LineBuffer = ''
                }
                $streamDisplayState.LineIsThought = $isThoughtChunk
                $streamDisplayState.LineBuffer += $Chunk
                while (($newlineIndex = $streamDisplayState.LineBuffer.IndexOf([char]10)) -ge 0) {
                    $completeLine = $streamDisplayState.LineBuffer.Substring(0,$newlineIndex + 1)
                    $streamDisplayState.LineBuffer = $streamDisplayState.LineBuffer.Substring($newlineIndex + 1)
                    if (-not $streamDisplayState.HasOutput) {
                        & $prepareStreamBody
                        $streamDisplayState.HasOutput = $true
                    }
                    if ($streamDisplayState.CommandMode) {
                        [Console]::Out.Write($completeLine)
                        [Console]::Out.Flush()
                    } else {
                        Write-Host $completeLine.TrimEnd([char]13,[char]10) -ForegroundColor $fgColor
                    }
                    $streamDisplayState.LastChar = [char]10
                }
            }
            while (-not $asyncResult.IsCompleted) {
                if ($streamingActive -and $null -ne $streamQueue) {
                    while ($streamQueue.TryDequeue([ref]$streamDelta)) {
                        & $writeStreamChunk $streamDelta
                    }
                }
                if ($canReadConsoleKeys -and [Console]::KeyAvailable) {
                    $key = [Console]::ReadKey($true)
                    if ($key.Key -eq [ConsoleKey]::C -and (($key.Modifiers -band [ConsoleModifiers]::Control) -ne 0)) {
                        $cancelled = $true
                        if ($streamState -and $null -ne $streamState.Request) {
                            try { $streamState.Request.Abort() } catch {}
                        }
                        Write-Host "`rStopping request...                                           " -NoNewline -ForegroundColor Yellow
                        try { $powershell.Stop() } catch {}
                        break
                    }
                }

                if (-not $streamDisplayState.HasOutput) {
                    $frame = $frames[$i % $frames.Length]
                    $elapsed = [int]$sw.ElapsedMilliseconds
                    Write-Host "`r$frame  $([math]::Round($elapsed/1000, 1))s " -NoNewline -ForegroundColor DarkGray
                    $i++
                }
                if ($streamDisplayState.HasOutput) { Start-Sleep -Milliseconds 25 }
                else { Start-Sleep -Milliseconds $MIRA_SPINNER_INTERVAL_MS }
            }

            # Drain the final chunks queued immediately before worker completion.
            if (-not $cancelled -and $streamingActive -and $null -ne $streamQueue) {
                while ($streamQueue.TryDequeue([ref]$streamDelta)) {
                    & $writeStreamChunk $streamDelta
                }
            }
            if (-not $cancelled -and $streamingActive -and
                $streamDisplayState.Mode -eq 'line' -and
                $streamDisplayState.LineBuffer.Length -gt 0) {
                if (-not $streamDisplayState.HasOutput) {
                    & $prepareStreamBody
                    $streamDisplayState.HasOutput = $true
                }
                $remainingLine = $streamDisplayState.LineBuffer
                $streamDisplayState.LineBuffer = ''
                if ($streamDisplayState.CommandMode) {
                    [Console]::Out.Write($remainingLine)
                    [Console]::Out.WriteLine()
                    [Console]::Out.Flush()
                } else {
                    $remainColor = if ($streamDisplayState.LineIsThought) { 'DarkGray' } else { 'Cyan' }
                    Write-Host $remainingLine -ForegroundColor $remainColor
                }
                $streamDisplayState.LastChar = [char]10
            }
            if ($streamingActive -and $streamDisplayState.HasOutput -and
                [char]$streamDisplayState.LastChar -ne [char]10) {
                if ($streamDisplayState.CommandMode) {
                    [Console]::Out.WriteLine()
                    [Console]::Out.Flush()
                } else {
                    Write-Host ""
                }
                $streamDisplayState.LastChar = [char]10
            }
            $streamTextThisRequest = [bool]$streamDisplayState.HasOutput
            $sw.Stop()

            if ($cancelled) {
                try { $powershell.EndInvoke($asyncResult) | Out-Null }
                catch [Management.Automation.PipelineStoppedException] {}
                catch {}

                if ($toolExchangeCommitted -or $turnSearchResultsAttached) {
                    Add-GemmaRetainedTurnNote -History $Contents -Message 'GEMMA execution note: the request was interrupted after the Search/tool results recorded above. Those results are retained. Do not repeat completed local commands unless the user explicitly asks.'
                    Write-Host "`r" -NoNewline
                    Write-Host (" " * 60) -NoNewline
                    Write-Host "`r[Request cancelled; completed results retained]" -ForegroundColor Yellow
                } else {
                    Rollback-MiraTurn -History $Contents -StartCount $turnStartCount
                    Write-Host "`r" -NoNewline
                    Write-Host (" " * 60) -NoNewline
                    Write-Host "`r[Request cancelled]" -ForegroundColor Yellow
                }

                $toolLoop = $false
                break
            }

            if (-not $streamTextThisRequest) {
                Write-Host (" " * 40) -NoNewline
                Write-Host "`r" -NoNewline
            }

            $response = $null
            $endInvokeFailure = $null
            try {
                $response = $powershell.EndInvoke($asyncResult)
            } catch {
                # EndInvoke throws on terminating HTTP errors before the error
                # stream can be inspected. Preserve the original exception.
                $endInvokeFailure = $_
            }
            if ($null -eq $endInvokeFailure -and $streamGoogle -and $null -ne $streamState.Response) {
                $response = $streamState.Response
            }
            $hasRunspaceError = ($null -ne $endInvokeFailure -or $powershell.Streams.Error.Count -gt 0)
            $runspaceErrors = @($powershell.Streams.Error)

            if ($hasRunspaceError) {
                if ($usingOpenAI -and $requestApiKeys.Count -gt 1 -and
                    $requestStats.KeySlotsTried.Count -gt 1 -and $requestStats.LastKeyIndex -ge 0) {
                    $script:MiraOpenAIApiKeyIndex = ($requestStats.LastKeyIndex + 1) % $requestApiKeys.Count
                } elseif ($usingGroq -and $requestApiKeys.Count -gt 1 -and
                    $requestStats.KeySlotsTried.Count -gt 1 -and $requestStats.LastKeyIndex -ge 0) {
                    $script:MiraGroqApiKeyIndex = ($requestStats.LastKeyIndex + 1) % $requestApiKeys.Count
                } elseif ($requestProviderName -eq 'gemini' -and $requestApiKeys.Count -gt 1 -and
                    $requestStats.KeySlotsTried.Count -gt 1 -and $requestStats.LastKeyIndex -ge 0) {
                    $script:MiraGeminiApiKeyIndex = ($requestStats.LastKeyIndex + 1) % $requestApiKeys.Count
                }
                Add-GemmaUsageRecord -Provider $requestProviderName -Model ([string]$script:MODEL) -Succeeded $false -HttpAttempts ([int]$requestStats.HttpAttempts) -KeyIndex ([int]$requestStats.LastKeyIndex) -KeyCount ([int]$requestStats.KeyCount) -KeySlotsTried @($requestStats.KeySlotsTried.ToArray()) -RateLimitHeaders $requestStats.RateLimitHeaders -RequestId ([string]$requestStats.RequestId) -HttpStatus ([int]$requestStats.HttpStatus) -ErrorCode ([string]$requestStats.ErrorCode) -ErrorMessage ([string]$requestStats.ErrorMessage)
                if ($null -ne $endInvokeFailure) {
                    # EndInvoke may wrap the WebException in one or more
                    # MethodInvocationException/RuntimeException layers.
                    # Walk the full chain so HTTP status and response body are
                    # not lost (especially important for OpenAI 4xx responses).
                    $responseException = $endInvokeFailure.Exception
                    $responseObject = $null
                    $exceptionCursor = $responseException
                    while ($null -ne $exceptionCursor) {
                        if ($null -ne $exceptionCursor.Response) {
                            $responseObject = $exceptionCursor.Response
                            break
                        }
                        $exceptionCursor = $exceptionCursor.InnerException
                    }

                    if ($null -ne $responseObject) {
                        $failureStatus = 0
                        $failureBody = ''
                        try {
                            $failureStatus = [int]$responseObject.StatusCode
                            $failureStream = $responseObject.GetResponseStream()
                            if ($null -ne $failureStream) {
                                $failureReader = New-Object System.IO.StreamReader($failureStream)
                                $failureBody = $failureReader.ReadToEnd()
                                $failureReader.Dispose()
                                $failureStream.Dispose()
                            }
                        } catch {}
                        $requestProviderLabel = if ($usingAntigravityOAuth) { 'Antigravity' } elseif ($usingOpenAI) { 'OpenAI' } elseif ($usingGroq) { 'Groq' } else { 'Gemini API' }
                        if ($failureBody) {
                            Write-Host ("[{0} API Failure]: HTTP {1}" -f $requestProviderLabel,$failureStatus) -ForegroundColor Red
                            Write-Host $failureBody -ForegroundColor Gray
                        } else {
                            Write-Host ("[{0} API Failure]: HTTP {1} {2}" -f $requestProviderLabel,$failureStatus,$responseException.Message) -ForegroundColor Red
                        }
                        # Context window exceeded: drop the oldest turns and
                        # retry this round instead of failing the session.
                        $overflowRecord = [System.Management.Automation.ErrorRecord]::new(
                            [Exception]::new("HTTP $failureStatus $failureBody"), 'ContextOverflow',
                            [System.Management.Automation.ErrorCategory]::NotSpecified, $null)
                        if ((Test-GemmaContextOverflowError -ErrorRecord $overflowRecord -Status $failureStatus) -and
                            ($script:ContextOverflowRetriesUsed -lt 3)) {
                            $script:ContextOverflowRetriesUsed++
                            $imgDropped = Remove-GemmaConsumedImages -History $Contents -FromIndex $turnStartCount
                            $toolOffloaded = Remove-GemmaConsumedToolOutputs -History $Contents -UntilIndex $turnStartCount
                            $dropped = Limit-GemmaHistory -History $Contents -LimitTokens 4096 -Force
                            if ($dropped -gt 0 -or $imgDropped -gt 0 -or $toolOffloaded -gt 0) {
                                Write-Host ("[context] {0} reported a context-length error; dropped {1} oldest turn(s), {2} consumed image(s), offloaded {3} prior tool result(s); retrying the round." -f $requestProviderLabel, $dropped, $imgDropped, $toolOffloaded) -ForegroundColor Yellow
                                $toolRounds--
                                continue
                            }
                            Write-Host '[context] Context-length error reported but the transcript is already minimal; use .clear to start fresh.' -ForegroundColor Yellow
                        }
                        throw "$requestProviderLabel request failed with HTTP $failureStatus."
                    }

                    if (($usingOpenAICompatible -or $streamGoogle) -and $runspaceErrors.Count -gt 0) {
                        $workerError = [string]$runspaceErrors[$runspaceErrors.Count - 1].Exception.Message
                        if ($streamGoogle -and [int]$requestStats.HttpStatus -gt 0 -and
                            -not [string]::IsNullOrWhiteSpace([string]$requestStats.ErrorMessage)) {
                            $workerLabel = if ($usingAntigravityOAuth) { 'Antigravity' } else { 'Gemini' }
                            throw "$workerLabel streaming failure (HTTP $([int]$requestStats.HttpStatus)): $([string]$requestStats.ErrorMessage)"
                        }
                        if (-not [string]::IsNullOrWhiteSpace($workerError)) {
                            $workerLabel = if ($usingAntigravityOAuth) { 'Antigravity' } elseif ($usingOpenAI) { 'OpenAI' } elseif ($usingGroq) { 'Groq' } else { 'Gemini' }
                            throw "$workerLabel API Failure: $workerError"
                        }
                    }
                    if ($streamGoogle) {
                        $workerError = [string]$requestStats.ErrorMessage
                        if ([string]::IsNullOrWhiteSpace($workerError)) {
                            try { $workerError = [string]$responseException.GetBaseException().Message } catch {}
                        }
                        if ([string]::IsNullOrWhiteSpace($workerError)) { $workerError = [string]$responseException.Message }
                        $workerLabel = if ($usingAntigravityOAuth) { 'Antigravity' } else { 'Gemini' }
                        $httpStatus = [int]$requestStats.HttpStatus
                        if ($httpStatus -gt 0) {
                            throw "$workerLabel streaming failure (HTTP $httpStatus): $workerError"
                        }
                        throw "$workerLabel streaming failure: $workerError"
                    }
                    # Last resort: the EndInvoke chain carried no Response object.
                    # Walk the runspace error stream so the real HTTP status/body is
                    # surfaced instead of an opaque "EndInvoke with 1 argument(s)".
                    $fallbackStatus = 0
                    $fallbackBody = ''
                    $fallbackMessage = [string]$responseException.Message
                    foreach ($re in $runspaceErrors) {
                        $rc = $re.Exception
                        while ($null -ne $rc) {
                            try {
                                if ($null -ne $rc.Response) {
                                    $fallbackStatus = [int]$rc.Response.StatusCode
                                    try {
                                        $fs = $rc.Response.GetResponseStream()
                                        if ($null -ne $fs) {
                                            $fr = New-Object System.IO.StreamReader($fs)
                                            $fallbackBody = $fr.ReadToEnd()
                                            $fr.Dispose(); $fs.Dispose()
                                        }
                                    } catch {}
                                    break
                                }
                            } catch {}
                            $rc = $rc.InnerException
                        }
                        if ($fallbackStatus -gt 0) { break }
                        if ([string]::IsNullOrWhiteSpace($fallbackMessage)) { $fallbackMessage = [string]$re.Exception.Message }
                    }
                    $fbLabel = if ($usingAntigravityOAuth) { 'Antigravity' } else { 'Gemini API' }
                    if ($fallbackStatus -gt 0) {
                        if ($fallbackBody) {
                            Write-Host ("[{0} API Failure]: HTTP {1}" -f $fbLabel, $fallbackStatus) -ForegroundColor Red
                            Write-Host $fallbackBody -ForegroundColor Gray
                        } else {
                            Write-Host ("[{0} API Failure]: HTTP {1} {2}" -f $fbLabel, $fallbackStatus, $fallbackMessage) -ForegroundColor Red
                        }
                        # Context window exceeded: use the SAME detection and retry cap
                        # as the primary overflow handler (Test-GemmaContextOverflowError
                        # + $script:ContextOverflowRetriesUsed < 3) instead of an ad-hoc
                        # 400-only regex.
                        $healRecord = [System.Management.Automation.ErrorRecord]::new(
                            [Exception]::new("HTTP $fallbackStatus $fallbackBody $fallbackMessage"), 'ContextOverflow',
                            [System.Management.Automation.ErrorCategory]::NotSpecified, $null)
                        if ((Test-GemmaContextOverflowError -ErrorRecord $healRecord -Status $fallbackStatus) -and
                            ($script:ContextOverflowRetriesUsed -lt 3)) {
                            $script:ContextOverflowRetriesUsed++
                            $healImg = Remove-GemmaConsumedImages -History $Contents -FromIndex $turnStartCount
                            $healTools = Remove-GemmaConsumedToolOutputs -History $Contents -UntilIndex $turnStartCount
                            $healDrop = Limit-GemmaHistory -History $Contents -LimitTokens 4096 -Force
                            if ($healImg -gt 0 -or $healDrop -gt 0 -or $healTools -gt 0) {
                                Write-Host "[context] $fbLabel reported a context-length error; dropped $healImg consumed image(s), offloaded $healTools prior tool result(s), and dropped $healDrop oldest turn(s); retrying the round." -ForegroundColor DarkCyan
                                $toolRounds--
                                continue
                            }
                            Write-Host '[context] Context-length error reported but the transcript is already minimal; use .clear to start fresh.' -ForegroundColor Yellow
                        }
                        throw "$fbLabel request failed with HTTP $fallbackStatus."
                    }
                    throw "HTTP/REST Error: $fallbackMessage"
                }

                $err = $runspaceErrors[0]
                $webResp = $err.Exception.Response
                if ($null -ne $webResp) {
                    $status = [int]$webResp.StatusCode
                    $body = ""
                    try {
                        $stream = $webResp.GetResponseStream()
                        if ($stream) {
                            $reader = New-Object System.IO.StreamReader($stream)
                            $body = $reader.ReadToEnd()
                            $reader.Close(); $stream.Close()
                        }
                    } catch {}
                    Write-Host "`n[API Failure]: HTTP $status $($webResp.StatusDescription)" -ForegroundColor Red
                    if ($body) {
                        Write-Host "Google API response:" -ForegroundColor Yellow
                        Write-Host $body -ForegroundColor Gray
                        try {
                            $errorObject = $body | ConvertFrom-Json -ErrorAction Stop
                            $errorDetails = @($errorObject.error.details)
                            foreach ($detail in $errorDetails) {
                                if ($detail.reason) {
                                    Write-Host "[API error reason] $($detail.reason)" -ForegroundColor Yellow
                                }
                                if ($detail.metadata.model) {
                                    Write-Host "[API error model] $($detail.metadata.model)" -ForegroundColor Yellow
                                }
                                if ($detail.retryDelay) {
                                    Write-Host "[API retry delay] $($detail.retryDelay)" -ForegroundColor Yellow
                                }
                            }
                        } catch {
                            # Preserve the raw response above when it is not Google Error JSON.
                        }
                    } else {
                        Write-Host "Google API response: <empty>" -ForegroundColor Gray
                    }
                    try {
                        if ($webResp.Headers["Retry-After"]) {
                            Write-Host "Retry-After: $($webResp.Headers["Retry-After"])" -ForegroundColor Yellow
                        }
                    } catch {}
                } else {
                    throw "HTTP/REST Error: $($err.Exception.Message)"
                }

                throw "Gemini API request failed with HTTP $status."
            }

            if ($usingAntigravityOAuth) {
                if ($null -eq $response.response) { throw "Antigravity returned an invalid response envelope." }
                $response = $response.response
            } elseif ($usingOpenAI) {
                $usedKeyIndex = $requestKeyIndex
                if ($null -ne $response._gemmaKeyIndex) { $usedKeyIndex = [int]$response._gemmaKeyIndex }
                $script:MiraOpenAIApiKeyIndex = ($usedKeyIndex + 1) % $requestApiKeys.Count
                $requestStats.LastKeyIndex = $usedKeyIndex
                $requestStats.KeyCount = $requestApiKeys.Count
                if ($usingOpenAIResponses) {
                    $response = ConvertFrom-GemmaOpenAIResponsesResponse -OpenAIResponse $response
                } else {
                    $response = ConvertFrom-GemmaOpenAIResponse -OpenAIResponse $response
                }
            } elseif ($usingGroq) {
                $usedKeyIndex = $requestKeyIndex
                if ($null -ne $response._gemmaKeyIndex) { $usedKeyIndex = [int]$response._gemmaKeyIndex }
                $script:MiraGroqApiKeyIndex = ($usedKeyIndex + 1) % $requestApiKeys.Count
                $requestStats.LastKeyIndex = $usedKeyIndex
                $requestStats.KeyCount = $requestApiKeys.Count
                $response = ConvertFrom-GemmaOpenAIResponse -OpenAIResponse $response
            } elseif ($requestProviderName -eq 'gemini') {
                $usedKeyIndex = $requestKeyIndex
                if ($null -ne $response._gemmaKeyIndex) { $usedKeyIndex = [int]$response._gemmaKeyIndex }
                $script:MiraGeminiApiKeyIndex = ($usedKeyIndex + 1) % $requestApiKeys.Count
                $requestStats.LastKeyIndex = $usedKeyIndex
                $requestStats.KeyCount = $requestApiKeys.Count
            }

            if ($null -eq $response) {
                Add-GemmaUsageRecord -Provider $requestProviderName -Model ([string]$script:MODEL) -Succeeded $false -HttpAttempts ([int]$requestStats.HttpAttempts) -KeyIndex ([int]$requestStats.LastKeyIndex) -KeyCount ([int]$requestStats.KeyCount) -KeySlotsTried @($requestStats.KeySlotsTried.ToArray()) -RateLimitHeaders $requestStats.RateLimitHeaders -RequestId ([string]$requestStats.RequestId) -HttpStatus ([int]$requestStats.HttpStatus) -ErrorCode ([string]$requestStats.ErrorCode) -ErrorMessage ([string]$requestStats.ErrorMessage)
                throw "The API returned a null or empty response object."
            }

            # Accumulate provider-reported usage for each successful model/tool round.
            $roundPromptTokens = 0
            $roundCompletionTokens = 0
            if ($null -ne $response.usageMetadata) {
                if ($null -ne $response.usageMetadata.promptTokenCount) {
                    $roundPromptTokens = [int]$response.usageMetadata.promptTokenCount
                    $turnPromptTokens += $roundPromptTokens
                }
                if ($null -ne $response.usageMetadata.candidatesTokenCount) {
                    $roundCompletionTokens = [int]$response.usageMetadata.candidatesTokenCount
                    $turnCompletionTokens += $roundCompletionTokens
                }
            }
            if ([int]$requestStats.HttpStatus -le 0) { $requestStats.HttpStatus = 200 }

            if ($null -eq $response.candidates -or @($response.candidates).Count -eq 0) {
                $candidateFailureCode = 'NO_CANDIDATES'
                $candidateFailureMessage = 'Google returned no candidates and supplied no prompt-level block metadata. Check the request context and model response.'
                $blockDiagnostic = Get-GemmaGoogleBlockDiagnostic -Response $response
                if ($blockDiagnostic.Blocked) {
                    $candidateFailureCode = [string]$blockDiagnostic.Code
                    $candidateFailureMessage = [string]$blockDiagnostic.Message
                }
                if ($null -ne $response.error) {
                    $candidateFailureCode = if ($null -ne $response.error.code) { [string]$response.error.code } else { 'GOOGLE_API_ERROR' }
                    $candidateFailureMessage = [string]$response.error.message
                    if ([string]::IsNullOrWhiteSpace($candidateFailureMessage)) { $candidateFailureMessage = 'Google returned an error without a message.' }
                }
                Add-GemmaUsageRecord -Provider $requestProviderName -Model ([string]$script:MODEL) -Succeeded $false -InputTokens $roundPromptTokens -OutputTokens $roundCompletionTokens -HttpAttempts ([int]$requestStats.HttpAttempts) -KeyIndex ([int]$requestStats.LastKeyIndex) -KeyCount ([int]$requestStats.KeyCount) -KeySlotsTried @($requestStats.KeySlotsTried.ToArray()) -RateLimitHeaders $requestStats.RateLimitHeaders -RequestId ([string]$requestStats.RequestId) -HttpStatus ([int]$requestStats.HttpStatus) -ErrorCode $candidateFailureCode -ErrorMessage $candidateFailureMessage
                throw $candidateFailureMessage
            }

            $content = $response.candidates[0].content
            $hasContentParts = ($null -ne $content -and $null -ne $content.parts -and @($content.parts).Count -gt 0)
            if (-not $hasContentParts -and $streamGoogle -and $streamTextThisRequest -and
                -not [string]::IsNullOrWhiteSpace([string]$streamDisplayState.OutputText)) {
                # Some SSE responses deliver the visible text but omit content.parts
                # from the final assembled candidate. Preserve the actual stream.
                $recoveredContent = @{
                    role = 'model'
                    parts = @(@{ text = [string]$streamDisplayState.OutputText })
                }
                $streamCandidate = $response.candidates[0]
                if ($streamCandidate -is [System.Collections.IDictionary]) {
                    $streamCandidate['content'] = $recoveredContent
                } else {
                    [void]($streamCandidate | Add-Member -MemberType NoteProperty -Name content -Value $recoveredContent -Force -PassThru)
                }
                $content = $recoveredContent
                $hasContentParts = $true
            }
            if (-not $hasContentParts) {
                $blockDiagnostic = Get-GemmaGoogleBlockDiagnostic -Response $response
                if ($blockDiagnostic.Blocked) {
                    $candidateFailureCode = [string]$blockDiagnostic.Code
                    $candidateFailureMessage = [string]$blockDiagnostic.Message
                } else {
                    $reason = [string]$response.candidates[0].finishReason
                    $failureReason = if ([string]::IsNullOrWhiteSpace($reason)) { 'unspecified (Google omitted finishReason)' } else { $reason }
                    $candidateFailureCode = 'EMPTY_CANDIDATE_CONTENT'
                    $candidateFailureMessage = "Google returned no response text or function calls (finishReason: $failureReason)."
                }
                Add-GemmaUsageRecord -Provider $requestProviderName -Model ([string]$script:MODEL) -Succeeded $false -InputTokens $roundPromptTokens -OutputTokens $roundCompletionTokens -HttpAttempts ([int]$requestStats.HttpAttempts) -KeyIndex ([int]$requestStats.LastKeyIndex) -KeyCount ([int]$requestStats.KeyCount) -KeySlotsTried @($requestStats.KeySlotsTried.ToArray()) -RateLimitHeaders $requestStats.RateLimitHeaders -RequestId ([string]$requestStats.RequestId) -HttpStatus ([int]$requestStats.HttpStatus) -ErrorCode $candidateFailureCode -ErrorMessage $candidateFailureMessage
                throw $candidateFailureMessage
            }

            # Preserve every returned part exactly, including functionCall,
            # ids and any other fields required by Gemini's tool context.
            $modelParts = @($content.parts)
            Add-GemmaUsageRecord -Provider $requestProviderName -Model ([string]$script:MODEL) -Succeeded $true -InputTokens $roundPromptTokens -OutputTokens $roundCompletionTokens -HttpAttempts ([int]$requestStats.HttpAttempts) -KeyIndex ([int]$requestStats.LastKeyIndex) -KeyCount ([int]$requestStats.KeyCount) -KeySlotsTried @($requestStats.KeySlotsTried.ToArray()) -RateLimitHeaders $requestStats.RateLimitHeaders -RequestId ([string]$requestStats.RequestId) -HttpStatus ([int]$requestStats.HttpStatus) -ErrorCode ([string]$requestStats.ErrorCode) -ErrorMessage ([string]$requestStats.ErrorMessage)

            $functionCalls = @(
                $modelParts | Where-Object { $null -ne $_.functionCall } |
                    ForEach-Object { $_.functionCall }
            )

            if ($functionCalls.Count -gt 0) {
                if (-not $unlimitedTools -and $functionCalls.Count -gt $MIRA_MAX_TOOL_CALLS_PER_RESPONSE) {
                    throw "Model returned $($functionCalls.Count) tool calls in one response; limit is $MIRA_MAX_TOOL_CALLS_PER_RESPONSE. No command from this batch was executed."
                }
                if (-not $unlimitedTools -and (($turnToolCallCount + $functionCalls.Count) -gt $MIRA_MAX_TOOL_CALLS_PER_TURN)) {
                    throw "Tool-call limit for this turn ($MIRA_MAX_TOOL_CALLS_PER_TURN) would be exceeded. No command from this batch was executed."
                }
                $turnToolCallCount += $functionCalls.Count

                $modelToolTurn = @{
                    role  = "model"
                    parts = $modelParts
                }
                if ($usingOpenAIResponses -and $null -ne $response.openaiOutputItems) {
                    $modelToolTurn.openaiOutputItems = @($response.openaiOutputItems)
                }
                [void]$Contents.Add($modelToolTurn)

                $functionResponseObjects = New-Object 'System.Collections.Generic.List[object]'
                $toolBatchCancelled = $false
                $screenshotImageParts = @()
                foreach ($call in $functionCalls) {
                    $toolName = [string]$call.name
                    if ($toolBatchCancelled) {
                        $toolResult = @{
                            approved = $false
                            cancelled = $true
                            skipped = $true
                            output = 'Not run because the user denied or cancelled an earlier command in this response.'
                        }
                    } else {
                        if ($toolName -eq 'web_search') {
                            $searchQuery = ''
                            try { $searchQuery = [string]$call.args.query } catch {}
                            if ([string]::IsNullOrWhiteSpace($searchQuery)) {
                                Write-Host '[Web search]' -ForegroundColor DarkCyan
                            } else {
                                Write-Host ("[Web search] " + $searchQuery.Trim()) -ForegroundColor DarkCyan
                            }
                        }
                        $toolResult = Invoke-GemmaToolCall -Call $call
                        if (Test-GemmaToolCancelledByUser -ToolResult $toolResult) {
                            $toolBatchCancelled = $true
                        }
                    }

                    if ($unlimitedTools) {
                        $limitedToolResult = [pscustomobject]@{ Result = $toolResult; UsedChars = 0; Truncated = $false }
                    } else {
                        $remainingToolOutput = [Math]::Max(0,[int]$MIRA_MAX_TOOL_OUTPUT_CHARS_PER_TURN - $turnToolOutputChars)
                        $limitedToolResult = Limit-GemmaToolResultOutput -ToolResult $toolResult -RemainingChars $remainingToolOutput
                    }
                    $toolResult = $limitedToolResult.Result
                    $turnToolOutputChars += [int]$limitedToolResult.UsedChars
                    if ($toolName -eq 'web_search') {
                        $searchBody = ''
                        if ($toolResult -is [System.Collections.IDictionary]) {
                            foreach ($searchKey in @('research','output','error')) {
                                if ($toolResult.Contains($searchKey) -and -not [string]::IsNullOrWhiteSpace([string]$toolResult[$searchKey])) {
                                    $searchBody = [string]$toolResult[$searchKey]
                                    break
                                }
                            }
                        } elseif ($null -ne $toolResult) {
                            foreach ($searchKey in @('research','output','error')) {
                                $searchProp = $toolResult.PSObject.Properties[$searchKey]
                                if ($null -ne $searchProp -and -not [string]::IsNullOrWhiteSpace([string]$searchProp.Value)) {
                                    $searchBody = [string]$searchProp.Value
                                    break
                                }
                            }
                        }
                        if (-not [string]::IsNullOrWhiteSpace($searchBody)) {
                            if ([bool]$script:GemmaExpandToolOutput) {
                                Write-Host $searchBody -ForegroundColor Gray
                            }
                        }
                    }
                                        Write-Host ("[Tool result] " + (Get-GemmaToolResultStatusText -ToolName $toolName -ToolResult $toolResult)) -ForegroundColor DarkGray
                    if ([bool]$script:GemmaExpandToolOutput) {
                        $fullText = ''
                        if ($toolResult -is [System.Collections.IDictionary]) {
                            foreach ($k in @('output','result','error','stdout','stderr','content')) {
                                if ($toolResult.Contains($k) -and -not [string]::IsNullOrEmpty([string]$toolResult[$k])) {
                                    $fullText = [string]$toolResult[$k]
                                    break
                                }
                            }
                            if ([string]::IsNullOrEmpty($fullText)) {
                                $fullText = ($toolResult | Out-String).Trim()
                            }
                        } elseif ($null -ne $toolResult) {
                            $fullText = ($toolResult | Out-String).Trim()
                        }
                        if (-not [string]::IsNullOrEmpty($fullText)) {
                            Write-Host $fullText -ForegroundColor Gray
                        }
                    }

                    # Gemini function_response.response must be a JSON object
                    # (google.protobuf.Struct), never a bare string or scalar.
                    if ($null -eq $toolResult) {
                        $toolResponseValue = @{}
                    } elseif ($toolResult -is [System.Collections.IDictionary] -or
                              $toolResult -is [pscustomobject]) {
                        $toolResponseValue = $toolResult
                    } else {
                        $toolResponseValue = @{ result = $toolResult }
                    }

                    $functionResponse = @{
                        name     = $toolName
                        response = $toolResponseValue
                    }

                    if ($null -ne $call.id -and -not [string]::IsNullOrEmpty([string]$call.id)) {
                        $functionResponse.id = [string]$call.id
                    }
                    [void]$functionResponseObjects.Add($functionResponse)

                    # A screenshot tool result carries an image: attach it inline
                    # so the model sees the capture in this same tool round.
                    if ($toolName -eq 'screenshot' -and $null -ne $toolResult.image -and
                        -not [string]::IsNullOrWhiteSpace([string]$toolResult.image.data)) {
                        $screenshotImageParts += @{ inline_data = @{ mime_type = [string]$toolResult.image.mime_type; data = [string]$toolResult.image.data } }
                    }
                }

                if ($usingOpenAICompatible) {
                    # OpenAI-compatible histories retain one tool result message per call.
                    $firstOpenAI = $true
                    foreach ($functionResponse in $functionResponseObjects) {
                        $openAIParts = New-Object System.Collections.Generic.List[object]
                        [void]$openAIParts.Add(@{ functionResponse = $functionResponse })
                        # Attach any screenshot image(s) to the first response message.
                        if ($firstOpenAI) { foreach ($img in $screenshotImageParts) { [void]$openAIParts.Add($img) }; $firstOpenAI = $false }
                        [void]$Contents.Add(@{ role = 'user'; parts = @($openAIParts.ToArray()) })
                    }
                } else {
                    # Gemini requires every response in a parallel function-call batch
                    # together, in order, in one user Content object.
                    $responseTurn = New-GemmaFunctionResponseTurn -FunctionResponses $functionResponseObjects.ToArray()
                    if ($screenshotImageParts.Count -gt 0) {
                        $responseTurn.parts = @(@($responseTurn.parts) + $screenshotImageParts)
                    }
                    [void]$Contents.Add($responseTurn)
                }
                $toolExchangeCommitted = $true

                if ($toolBatchCancelled) {
                    # Return a complete function-response batch, then stop. This records
                    # completed commands and marks later calls as not run.
                    Add-GemmaRetainedTurnNote -History $Contents -Message 'GEMMA execution note: the user denied or cancelled a command in the previous tool batch. Earlier tool results are recorded above. Remaining commands in that batch were not run. Do not repeat the batch unless the user explicitly asks.'
                    Write-Host '[Request cancelled by user; completed tool results retained, remaining calls not run.]' -ForegroundColor Yellow
                    $toolLoop = $false
                    break
                }

                # Send the same turn context back to Gemini for the final answer.
                continue
            }

            # No tool call: this is the final natural-language response.
            $toolLoop = $false
            $webCitationText = ''
            if ($usingOpenAIResponses -and $null -ne $response.webCitations) {
                $webCitationText = Format-GemmaOpenAIWebCitations -Citations @($response.webCitations)
            }
            # Display text may include verbose thought summaries; the stored
            # assistant turn must never contain them. Build the display string
            # and the storage string separately.
            $displayTextParts = @(
                $modelParts | Where-Object { $null -ne $_.text -and ($script:VerboseOutput -or -not $_.thought) } |
                    ForEach-Object {
                        if ($_.thought) { "$([string]$_.text)" } else { [string]$_.text }
                    }
            )
            $answerTextParts = @(
                $modelParts | Where-Object { $null -ne $_.text -and -not $_.thought } |
                    ForEach-Object { [string]$_.text }
            )
            $streamedFinalResponse = ($streamTextThisRequest -and $streamingActive)
            # Prefer the runspace-accumulated answer-only text (excludes verbose
            # thought summaries). Fall back to non-thought parts, then display text.
            $runspaceAnswer = if ($null -ne $streamState) { [string]$streamState.AnswerText } else { '' }
            if ($streamedFinalResponse) {
                if (-not [string]::IsNullOrWhiteSpace($runspaceAnswer)) {
                    $reply = $runspaceAnswer.Trim()
                } else {
                    # No accumulated answer (e.g. thought-only stream): fall back to
                    # the non-thought parts so $Contents never stores reasoning text.
                    $reply = Normalize-MiraReply ($answerTextParts -join "`n")
                    if ([string]::IsNullOrWhiteSpace($reply)) {
                        $reply = ([string]$streamDisplayState.OutputText).Trim()
                    }
                }
            } else {
                $reply = Normalize-MiraReply ($answerTextParts -join "`n")
                if ([string]::IsNullOrWhiteSpace($reply)) {
                    $reply = Normalize-MiraReply ($displayTextParts -join "`n")
                }
            }
            if ($script:CommandMode -and -not $streamedFinalResponse) { $reply = [regex]::Replace($reply.Trim(),'(?s)^```[a-zA-Z0-9_-]*\s*|\s*```$','').Trim() }
            $script:LastAssistantReply = $reply

            if ($turnStopwatch.IsRunning) { $turnStopwatch.Stop() }
            $elapsedSeconds = ([Math]::Round($turnStopwatch.Elapsed.TotalSeconds,1)).ToString('0.0',[Globalization.CultureInfo]::InvariantCulture)
            if ($streamDisplayState.ShowStatus) {
                $script:GemmaPromptStatus = @{
                    ElapsedSeconds = $elapsedSeconds
                    PromptTokens = [int]$turnPromptTokens
                    CompletionTokens = [int]$turnCompletionTokens
                }
            }

            if ($streamedFinalResponse) {
                if (-not [string]::IsNullOrWhiteSpace($webCitationText)) {
                    Write-Host $webCitationText -ForegroundColor DarkCyan
                }
            } elseif ($script:CommandMode) {
                [Console]::Out.WriteLine($reply)
            } else {
                Write-Host $reply -ForegroundColor Cyan
                if (-not [string]::IsNullOrWhiteSpace($webCitationText)) {
                    Write-Host $webCitationText -ForegroundColor DarkCyan
                }
            }
            $modelTurn = @{ role = "model"; parts = @( @{ text = $reply } ) }
            if ($usingOpenAIResponses -and $null -ne $response.openaiOutputItems) {
                $modelTurn.openaiOutputItems = @($response.openaiOutputItems)
            }
            [void]$Contents.Add($modelTurn)
            # The model has now seen and answered about every image in this turn.
            # Drop the inline bytes from history so later turns stay cheap.
            [void](Remove-GemmaConsumedImages -History $Contents -FromIndex $turnStartCount)
            # The model has answered using these tool results. Drop the bodies
            # so the next user turn does not re-send them in the payload.
            [void](Remove-GemmaConsumedToolOutputs -History $Contents)
            if ($script:OneShot) { $script:OneShotCompleted = $true }
        }
        finally {
            if ($null -ne $oldTreatControlCAsInput) {
                try { [Console]::TreatControlCAsInput = $oldTreatControlCAsInput } catch {}
            }
            if ($null -ne $powershell) {
                try { $powershell.Dispose() } catch {}
            }
            if ($null -ne $runspace) {
                try { $runspace.Dispose() } catch {}
            }
        }
    }
    }
    catch {
        $errMsg = $_.Exception.Message
        if ($toolExchangeCommitted -or $turnSearchResultsAttached) {
            Add-GemmaRetainedTurnNote -History $Contents -Message 'GEMMA execution note: a request after the Search/tool exchange failed. Completed results above are retained in conversation history. Do not repeat completed local commands unless the user explicitly asks.'
            Write-Host '[Completed Search/tool results retained; no completed command was rerun.]' -ForegroundColor Yellow
        } else {
            Rollback-MiraTurn -History $Contents -StartCount $turnStartCount
        }
        Write-Host "`n[API Failure]: $errMsg" -ForegroundColor Red
        if ($script:OneShot) { $script:OneShotCompleted = $true }
        # Exit only this turn; the interactive CLI remains alive.
    }



