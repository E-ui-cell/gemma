    # Payload shape guard (gemma.ps1): strips foreign objects that the JSON
    # serializer would turn into source code / type dumps before the request.
    if (Get-Command Assert-GemmaPayloadShape -ErrorAction SilentlyContinue) {
        $payloadShape = Assert-GemmaPayloadShape -SystemInstruction $SystemInstruction -Contents $Contents
        if ($null -ne $payloadShape) {
            # Issues describe parts the guard had to drop or blank before the
            # request; they change what the model sees, so surface them loudly.
            foreach ($payloadIssue in @($payloadShape.Issues)) {
                Write-Host ([string]$payloadIssue) -ForegroundColor Yellow
            }
            # Notices are advisory (unexpected-but-harmless fields, e.g. a
            # provider added a new Part key). The guard dedupes them per
            # session; show them quietly once instead of spamming every turn.
            if ($null -ne $payloadShape.PSObject.Properties['Notices']) {
                foreach ($payloadNotice in @($payloadShape.Notices)) {
                    Write-Host ([string]$payloadNotice) -ForegroundColor DarkGray
                }
            }
        }
    }

    $toolConfiguration = Get-GemmaToolConfiguration -InputText $rawInput -History $Contents

    $GeminiTools = $toolConfiguration.Tools

    $GeminiToolConfig = $toolConfiguration.ToolConfig
    if ([string]$script:ToolHistoryMode -eq 'prune') {
        try { Invoke-GemmaPruneHistoryToolOutputs -History $Contents } catch {}
    }



    # Everything added for this user turn is rolled back on cancellation or

    # request failure. This prevents stale/empty context on the next loop.



    # A request can require one or more tool calls before Gemini produces the

    # final answer. Keep the tool exchange inside the same user turn.

    $toolLoop = $true

    $toolRounds = 0

    $unlimitedTools = [bool]$GEMMA_TOOL_LIMITS_UNLIMITED
    $maxToolRounds = if ($unlimitedTools) { 0 } else { [int]$GEMMA_MAX_TOOL_ROUNDS }

    # opencode parity: per-agent step allowance (agent.info.steps) for this
    # user turn. On the final allowed step the runner appends a last-step
    # message to the request and refuses tool execution, so the turn always
    # ends with a text answer instead of a repeating tool loop.
    $maxSteps = $GEMMA_AGENT_MAX_STEPS
    # Active agent frontmatter `steps` (build = 32). 0/null stays unlimited.
    # Stored in script scope by Set-GemmaActiveAgent; a function-local copy would not survive.
    if ($null -ne $script:GemmaActiveAgentSteps) {
        $agentStepText = ([string]$script:GemmaActiveAgentSteps).Trim()
        $agentStepNum = 0
        if ($agentStepText -match '^\d+$' -and [int]::TryParse($agentStepText, [ref]$agentStepNum) -and $agentStepNum -gt 0) {
            $maxSteps = $agentStepNum
        }
    }

    # opencode MAX_STEPS_PROMPT (llm.ts): sent on the last allowed step;
    # request-only, never written to the session history.
    $lastStepPrompt = 'This is your last step: tools won''t run. Reply with what you did, what''s left, and what to do next.'
    # One stopwatch and token accumulator cover the entire turn, including

    # function-call rounds, so the final header reports total request time.

    $turnStopwatch = [Diagnostics.Stopwatch]::StartNew()

    $turnPromptTokens = 0

    $turnCompletionTokens = 0
    $turnToolOutputChars = 0
    $turnToolCallCount = 0

    # Set when a provider reports a context-length error. The tool loop then

    # trims the oldest turns from $Contents and retries the round instead of

    # leaving the session permanently stuck.

    $contextOverflowRetriesUsed = 0



    try {

        # Search is model-driven: no keyword preflight. The model calls the

        # web_search tool when it needs current information. Antigravity grounds

        # natively on its own model; other providers delegate to the search model.



        while ($toolLoop) {

        $toolRounds++

        $lastStep = ($null -ne $maxSteps -and [int]$maxSteps -gt 0 -and $toolRounds -ge [int]$maxSteps)

        # 0 is the unlimited sentinel (GEMMA_TOOL_LIMITS_UNLIMITED sets maxToolRounds to 0).
        # toolRounds starts at 1, so `toolRounds -gt 0` stripped tools before the first request.
        if ($maxToolRounds -gt 0 -and $toolRounds -gt $maxToolRounds -and -not $lastStep) {

            # Hard backstop only; the step allowance above normally ends
            # long turns first. Stop granting tools and ask for a final
            # answer instead of dropping completed tool work.

            Write-Host "[Tool limit reached ($maxToolRounds rounds); requesting a final answer without tools...]" -ForegroundColor Yellow

            $GeminiTools = $null
            $GeminiToolConfig = $null

        }



        # Keep the transcript within the estimated context window before every

        # request. Oldest turns are dropped first; whole turns are removed so

        # functionCall/functionResponse pairing is never broken.

        [void](Invoke-GemmaHistoryCompaction -History $Contents)

        # Keep the live system prompt's <environment> block fresh (platform,
        # date, working directory, git branch/commit/dirty) so the model works
        # with current facts. Throttled internally; never breaks a turn.

        Sync-GemmaSystemPromptEnvironment



        $usingOpenAI = ($script:Provider -eq 'openai')

        $usingNvidia = ($script:Provider -eq 'nvidia')

        $usingOpenAIResponses = ($usingOpenAI -and [string]$script:MODEL -ieq 'gpt-6-luna')

        $providerLabel = if ($script:Provider -eq 'antigravity') { 'Antigravity' } elseif ($usingOpenAI) { 'OpenAI' } elseif ($usingNvidia) { 'NVIDIA NIM' } else { 'Gemini API' }

        # Provider builders share one request-time projection for tool/search
        # output and media. $Contents remains the full-fidelity session history.
        $requestContents = @($Contents)

        # opencode parity: on the last allowed step append the last-step
        # message to the REQUEST transcript only (llm.ts Message.assistant);
        # $Contents keeps full fidelity.

        if ($lastStep) {
            # Last allowed step: tools are disabled for this request so the
            # model must produce a final answer. Nulling $GeminiTools also
            # disables them in the payload builders; the Responses builder needs
            # the explicit flag because it hardcodes web_search.
            $GeminiTools = $null
            $GeminiToolConfig = $null
            $lastStepNoTools = $true
            $lastTurn = @($requestContents)[-1]
            if ([string]$lastTurn.role -eq 'model' -and @($lastTurn.parts | Where-Object { $null -ne $_.functionCall }).Count -gt 0) {
                # Never append a second user turn right after a functionResponse;
                # the transcript would become role-invalid.
            } else {
                $requestContents = @(@($requestContents) + @([pscustomobject]@{ role = 'user'; parts = @(@{ text = $lastStepPrompt }) }))
            }
        } else {
            $lastStepNoTools = $false
        }

        if ($usingOpenAIResponses) {

            $payloadObj = Build-GemmaOpenAIResponsesPayload -SystemInstruction $SystemInstruction -Contents $requestContents -CurrentTurnStart $turnStartCount -NoTools:$lastStepNoTools

        } elseif ($usingOpenAI) {

            $payloadObj = Build-GemmaOpenAIChatPayload -SystemInstruction $SystemInstruction -Contents $requestContents -CurrentTurnStart $turnStartCount

        } elseif ($usingNvidia) {

            $payloadObj = Build-GemmaNvidiaChatPayload -SystemInstruction $SystemInstruction -Contents $requestContents -CurrentTurnStart $turnStartCount

        } else {

            $payloadObj = Build-GeminiPayload -SystemInstruction $SystemInstruction -Contents $requestContents -CurrentTurnStart $turnStartCount

        }

        $streamMode = [string]$script:StreamingMode

        $streamOpenAIResponses = ($usingOpenAIResponses -and $streamMode -ne 'off')

        $streamNvidia = ($usingNvidia -and $streamMode -ne 'off')

        $streamGoogle = ((-not $usingOpenAI) -and (-not $usingNvidia) -and $streamMode -ne 'off')

        $streamingActive = ($streamOpenAIResponses -or $streamGoogle -or $streamNvidia)

        if ($streamOpenAIResponses -or $streamNvidia) {

            # SSE streaming (OpenAI Responses for Luna, OpenAI-compatible chat completions for NVIDIA).

            $payloadObj.stream = $true

            # OpenAI-compatible servers only emit a usage chunk in streaming when

            # explicitly requested; without it the statusline token counters stay 0.

            # The Responses API does not support stream_options (only

            # include_obfuscation); sending it yields a 400 Unknown parameter.

            # Only the OpenAI-compatible chat/completions servers (NVIDIA NIM)

            # accept the usage chunk flag.
            if (-not $usingOpenAIResponses) { $payloadObj.stream_options = @{ include_usage = $true } }

        }

        $usingAntigravityOAuth = ($script:Provider -eq 'antigravity')

        $requestApiKeys = @()

        $requestKeyIndex = 0

        $requestProviderName = 'gemini'



        if ($usingAntigravityOAuth) {

            $requestProviderName = 'antigravity'

            $accessToken = Get-AntigravityAccessToken

            $project = Get-AntigravityProject

            $payloadObj.systemInstruction.role = "user"

            if ($payloadObj.Contains("safetySettings")) { [void]$payloadObj.Remove("safetySettings") }

            $requestEnvelope = @{

                project = $project

                requestId = "agent-" + [guid]::NewGuid().ToString("N")

                request = $payloadObj

                model = $MODEL

                userAgent = "antigravity"

                requestType = "agent"

            }

            $jsonPayload = $requestEnvelope | ConvertTo-Json -Depth 30

            if ($streamGoogle) { $url = "https://daily-cloudcode-pa.googleapis.com/v1internal:streamGenerateContent?alt=sse" }

            else { $url = "https://daily-cloudcode-pa.googleapis.com/v1internal:generateContent" }

            $requestHeaders = Get-AntigravityHeaders -AccessToken $accessToken

        } elseif ($usingOpenAI) {

            $requestApiKeys = @(Get-GemmaOpenAIApiKeys)

            if ($requestApiKeys.Count -eq 0) { throw 'OpenAI API key is not configured in the OpenAI candidate list in Defaults.ps1.' }

            if ($null -ne $script:GemmaOpenAIApiKeyIndex) { $requestKeyIndex = [int]($script:GemmaOpenAIApiKeyIndex % $requestApiKeys.Count) }

            $jsonPayload = $payloadObj | ConvertTo-Json -Depth 30

            if ($usingOpenAIResponses) { $url = 'https://api.openai.com/v1/responses' }

            else { $url = 'https://api.openai.com/v1/chat/completions' }

            $requestHeaders = @{}

            $requestProviderName = 'openai'

        } elseif ($usingNvidia) {

            $requestApiKeys = @(Get-GemmaNvidiaApiKeys)

            if ($requestApiKeys.Count -eq 0) { throw 'NVIDIA NIM API key is not configured. Set NVIDIA_API_KEY (or NIM_API_KEY/NGC_API_KEY).' }

            if ($null -ne $script:GemmaNvidiaApiKeyIndex) { $requestKeyIndex = [int]($script:GemmaNvidiaApiKeyIndex % $requestApiKeys.Count) }

            $jsonPayload = $payloadObj | ConvertTo-Json -Depth 30

            $url = 'https://integrate.api.nvidia.com/v1/chat/completions'

            $requestHeaders = @{}

            $requestProviderName = 'nvidia'

        } else {

            $requestApiKeys = @(Get-GeminiApiKeys)

            if ($requestApiKeys.Count -eq 0) { throw 'Gemini API keys are not configured in the Gemini candidate list in Defaults.ps1.' }

            if ($null -ne $script:GemmaGeminiApiKeyIndex) { $requestKeyIndex = [int]($script:GemmaGeminiApiKeyIndex % $requestApiKeys.Count) }

            $jsonPayload = $payloadObj | ConvertTo-Json -Depth 30

            if ($streamGoogle) { $url = "https://generativelanguage.googleapis.com/v1beta/models/$($MODEL):streamGenerateContent?alt=sse" }

            else { $url = "https://generativelanguage.googleapis.com/v1beta/models/$($MODEL):generateContent" }

            $requestHeaders = @{ 'x-goog-api-key' = $requestApiKeys[$requestKeyIndex] }

        }



        $url = Resolve-GemmaRequestUrl -Url $url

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

            ContextOverflow = $false

        })



        $oldTreatControlCAsInput = $null

        $runspace = $null

        $powershell = $null



        try {

            $utf8Bytes = [System.Text.Encoding]::UTF8.GetBytes($jsonPayload)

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

                })

            }



            $canReadConsoleKeys = $false

            $canAnimateOutput = $false

            try {

                $canReadConsoleKeys = -not [Console]::IsInputRedirected

                $canAnimateOutput = -not [Console]::IsOutputRedirected

                if ($canReadConsoleKeys) {

                    $oldTreatControlCAsInput = [Console]::TreatControlCAsInput

                    [Console]::TreatControlCAsInput = $true

                }

            } catch {

                $canReadConsoleKeys = $false

                $canAnimateOutput = $false

                $oldTreatControlCAsInput = $null

            }



            # This runspace starts with an empty session state, so the main-session
            # gemma functions are invisible to the request script below. Capture the
            # source of the two helpers its catch blocks call (Conversation.ps1) and
            # inject them via $gemmaHelperDefs; without them the in-runspace error
            # handling died with CommandNotFoundException, which masked the real API
            # error as "HTTP/REST Error: The term '...' is not recognized".
            $gemmaHelperDefs = (@(
                'Resolve-GemmaRetryAfterSeconds',
                'Test-GemmaContextOverflowError'
            ) | ForEach-Object {
                $helperCommand = Get-Command $_ -ErrorAction SilentlyContinue
                if ($null -ne $helperCommand) {
                    $helperSource = [string]$helperCommand.Definition
                    # FunctionInfo.Definition carries only the body (no header or
                    # closing brace) on Windows PowerShell; wrap it into a full
                    # function declaration unless it already is one.
                    if ($helperSource -notmatch '(?i)^\s*function\s') {
                        $helperSource = "function $_ {$helperSource`n}"
                    }
                    $helperSource
                }
            }) -join "`r`n"

            $runspace = [Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()

            $runspace.Open()

            $powershell = [Management.Automation.PowerShell]::Create()

            $powershell.Runspace = $runspace

            [void]$powershell.AddScript({

                param($u, $b, $h, $keyPool, $keyStart, $providerName, $streamResponses, $streamQueue, $streamState, $streamGoogle, $includeThoughts, $requestStats, $keyRotationErrorCodes, $streamNvidiaChat, $gemmaHelperDefs)

                # Import the main-session helpers injected via $gemmaHelperDefs (see
                # the capture above). Output is neutralized because this script's
                # return value is the API response.
                if (-not [string]::IsNullOrWhiteSpace($gemmaHelperDefs)) {
                    . ([scriptblock]::Create($gemmaHelperDefs)) | Out-Null
                }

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

                if ($streamGoogle) {

                    $lastFailure = ''

                    $keyCount = if ($providerName -eq 'gemini') { [int]$keyPool.Count } else { 1 }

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

                        param([string]$Value, [int]$CurrentAttempt)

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

                            $streamQueue.Enqueue($Value)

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

                            throw "Google streaming API error: $eventMessage"

                        }



                        # Public Gemini sends candidates at the top level. Antigravity

                        # wraps the same GenerateContent response in { response: ... }.

                        if ($null -ne $eventObject.response -and $null -ne $eventObject.response.error) {

                            $eventMessage = [string]$eventObject.response.error.message

                            if ([string]::IsNullOrWhiteSpace($eventMessage)) { $eventMessage = $EventJson }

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



                            if (-not [string]::IsNullOrEmpty([string]$incomingPart.text)) {
                                if ($isThought) {
                                    $streamQueue.Enqueue([pscustomobject]@{ Type = 'thought'; Text = [string]$incomingPart.text })
                                } else {
                                    & $EmitText ([string]$incomingPart.text) $CurrentAttempt
                                }
                            }

                            $ParseState.LastPartWasThought = $isThought

                        }

                    }



                    for ($keyOffset = 0; $keyOffset -lt $keyCount; $keyOffset++) {

                        $keyIndex = if ($providerName -eq 'gemini') { ($keyStart + $keyOffset) % $keyCount } else { -1 }

                        for ($attempt = 0; $attempt -lt 4; $attempt++) {

                            $requestStats.HttpAttempts = [int]$requestStats.HttpAttempts + 1

                            $requestStats.LastKeyIndex = $keyIndex

                            $requestStats.KeyCount = $keyCount

                            if ($keyIndex -ge 0 -and -not $requestStats.KeySlotsTried.Contains($keyIndex + 1)) {

                                [void]$requestStats.KeySlotsTried.Add($keyIndex + 1)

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

                                    HasToolCall = $false

                                    HasThoughts = $false

                                    HasResponseText = $false

                                    LastPartWasThought = $false

                                }



                                $httpRequest = [System.Net.HttpWebRequest]::Create($u)

                                $httpRequest.Method = 'POST'

                                $httpRequest.ContentType = 'application/json; charset=utf-8'

                                $httpRequest.Accept = 'text/event-stream'

                                $httpRequest.Timeout = 180000

                                $httpRequest.ReadWriteTimeout = 180000

                                $httpRequest.ContentLength = [long]$b.Length

                                $httpRequest.AllowReadStreamBuffering = $false



                                if ($providerName -eq 'gemini') {

                                    $httpRequest.Headers['x-goog-api-key'] = [string]$keyPool[$keyIndex]

                                } else {

                                    foreach ($headerName in $h.Keys) {

                                        if ([string]$headerName -ieq 'User-Agent') {

                                            $httpRequest.UserAgent = [string]$h[$headerName]

                                        } elseif ([string]$headerName -ieq 'Authorization') {

                                            $httpRequest.Headers['Authorization'] = [string]$h[$headerName]

                                        } elseif ([string]$headerName -ieq 'Accept' -or [string]$headerName -ieq 'Content-Type') {

                                            continue

                                        } else {

                                            $httpRequest.Headers[[string]$headerName] = [string]$h[$headerName]

                                        }

                                    }

                                }

                                $streamState.Request = $httpRequest



                                $requestStream = $httpRequest.GetRequestStream()

                                try { $requestStream.Write($b, 0, $b.Length) }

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

                                if ($streamParts.Count -eq 0) {

                                    throw 'Google streaming response ended without candidate content.'

                                }

                                if (-not $parseState.HasToolCall -and -not $parseState.HasResponseText) {

                                    if ([string]$parseState.Candidate.finishReason -match '(?i)MAX_TOKENS') {

                                        $finishMessage = [string]$parseState.Candidate.finishMessage

                                        $finishDetail = if ([string]::IsNullOrWhiteSpace($finishMessage)) { '' } else { " ($finishMessage)" }

                                        throw "Google streaming response reached MAX_TOKENS without response text$finishDetail."

                                    }

                                    if ($parseState.HasThoughts) {
                                        # Robust fallback: treat thought-only response as valid response text.
                                        $parseState.HasResponseText = $true
                                    } else {
                                    throw 'Google streaming response finished without response text or function calls.'
                                    }

                                }



                                $requestStats.ErrorMessage = ''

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

                                if ($status -eq 0 -and $failureMessage -match '(?i)\((?<httpStatus>408|429|499|500|502|503|504)\)\s') {

                                    $status = [int]$Matches['httpStatus']

                                }

                                $capacityExhausted = ($errorReason -match '(?i)MODEL_CAPACITY_EXHAUSTED') -or

                                    ($errorBody -match '(?i)MODEL_CAPACITY_EXHAUSTED|error_number["\s:]+2010')

                                $requestStats.ErrorCode = $errorReason

                                $diagnosticMessage = $apiErrorMessage

                                if ([string]::IsNullOrWhiteSpace($diagnosticMessage)) {

                                    $diagnosticMessage = if (-not [string]::IsNullOrWhiteSpace($errorBody)) { $errorBody } else { $failureMessage }

                                }

                                $requestStats.ErrorMessage = $diagnosticMessage

# Preserve the raw error body so the outer handler can display and

# classify it; the response stream is disposed here and cannot be

# re-read after the runspace ends.

if ([string]::IsNullOrWhiteSpace($requestStats.ErrorBody)) { $requestStats.ErrorBody = $errorBody }

if ($status -gt 0 -and -not [string]::IsNullOrWhiteSpace($errorBody) -and (Test-GemmaContextOverflowError -ErrorText ("HTTP "+$status+" "+$errorBody))) {

    $requestStats.ContextOverflow = $true

}

                                $lastFailure = if ($status -gt 0) {

                                    "HTTP $status $errorReason $diagnosticMessage"

                                } else {

                                    $diagnosticMessage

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

                                if (Test-GemmaContextOverflowError -ErrorRecord $failure -Status $status) {

                                    $requestStats.ContextOverflow = $true

                                }

                                if ($status -eq 403) { throw $lastFailure }



                                $thoughtOnlyResponse = ($failureMessage -match '(?i)thought summaries but no final response text')

                                if ($thoughtOnlyResponse -and $attempt -gt 0) { throw $lastFailure }

                                # A capacity error is retried once, using Google's RetryInfo delay.

                                if ($capacityExhausted -and $attempt -gt 0) { throw $lastFailure }

                                $transient = ($thoughtOnlyResponse -and $attempt -eq 0) -or $capacityExhausted -or

                                    ($status -in @(408,409,429,499,500,502,503,504)) -or $status -eq 425 -or

                                    ($status -eq 0 -and $failureMessage -match '(?i)timeout|connection reset|connection aborted|connection closed|underlying connection was closed|unable to read data from the transport connection|unexpected end|unexpected eof|unexpected error occurred on a receive|broken pipe|name resolution|forcibly closed|stream reset|goaway')

                                if (-not $transient) { throw $lastFailure }

                                if ($attempt -ge 3) {

                                    if ($keyOffset -lt ($keyCount - 1)) { break }

                                    throw $lastFailure

                                }

                                if ($retryAfter -gt 0) {

                                    if ($retryAfter -gt 60) { throw "Google requested a retry delay of $retryAfter seconds; GEMMA will not block longer than 60 seconds. $lastFailure" }

                                    $delay = $retryAfter

                                } else {

                                    $delay = [Math]::Min(8,[Math]::Pow(2,$attempt))

                                }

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

                if ($providerName -eq 'gemini') {

                    $lastFailure = ''

                    for ($keyOffset = 0; $keyOffset -lt $keyPool.Count; $keyOffset++) {

                        $keyIndex = ($keyStart + $keyOffset) % $keyPool.Count

                        $keyHeaders = @{ 'x-goog-api-key' = [string]$keyPool[$keyIndex] }

                        for ($attempt = 0; $attempt -lt 3; $attempt++) {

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

                                if ($status -eq 401 -or ($status -eq 403 -and ($reason -match '(?i)PERMISSION_DENIED|API_KEY_INVALID|API_KEY_SERVICE_BLOCKED' -or $bodyText -match '(?i)api.?key|permission denied'))) {

                                    if ($keyOffset -lt ($keyPool.Count - 1)) { break }

                                    throw $lastFailure

                                }

                                if (Test-GemmaContextOverflowError -ErrorRecord $failure -Status $status) {

                                    $requestStats.ContextOverflow = $true

                                }

                                if ($status -eq 403) { throw $lastFailure }

                                if ($status -eq 429 -and $reason -match '(?i)BILLING_DISABLED|QUOTA_EXCEEDED|RESOURCE_EXHAUSTED') {

                                    if ($reason -match '(?i)BILLING_DISABLED') { throw $lastFailure }

                                }

                                $transient = ($status -in @(0,408,429,500,502,503,504)) -or ([string]$failure.Exception.Message -match '(?i)timeout|connection reset|connection closed|name resolution')

                                if (-not $transient) { throw $lastFailure }

                                if ($attempt -ge 2) {

                                    if ($keyOffset -lt ($keyPool.Count - 1)) { break }

                                    throw $lastFailure

                                }

                                if ($retryAfter -gt 0) { if ($retryAfter -gt 60) { throw "Gemini Retry-After is $retryAfter seconds; deferring request. $lastFailure" }; $delay = $retryAfter }

                                else { $delay = [Math]::Min(8,[Math]::Pow(2,$attempt)) }

                                Start-Sleep -Seconds ([int]$delay)

                            }

                        }

                    }

                    throw "Gemini request failed with all configured API keys. $lastFailure"

                }

                if ($providerName -eq 'nvidia') {

                    $lastFailure = ''

                    $nvidiaReplayState = @{ Text = ''; ReplayLimit = 0; ReplayOffset = 0 }

                    $emitNvidiaText = {

                        param([string]$Value)

                        if ([string]::IsNullOrEmpty($Value)) { return }

                        if ($nvidiaReplayState.ReplayLimit -gt 0 -and $nvidiaReplayState.ReplayOffset -lt $nvidiaReplayState.ReplayLimit) {

                            $matched = 0

                            while ($matched -lt $Value.Length -and

                                   $nvidiaReplayState.ReplayOffset -lt $nvidiaReplayState.ReplayLimit -and

                                   $Value[$matched] -ceq $nvidiaReplayState.Text[$nvidiaReplayState.ReplayOffset]) {

                                $matched++

                                $nvidiaReplayState.ReplayOffset++

                            }

                            if ($matched -gt 0) { $Value = $Value.Substring($matched) }

                            if ($Value.Length -gt 0 -and $nvidiaReplayState.ReplayOffset -lt $nvidiaReplayState.ReplayLimit) {

                                $nvidiaReplayState.ReplayOffset = $nvidiaReplayState.ReplayLimit

                            }

                        }

                        if (-not [string]::IsNullOrEmpty($Value)) {

                            $nvidiaReplayState.Text += $Value

                            $streamState.TextStarted = $true

                            $streamQueue.Enqueue($Value)

                        }

                    }

                    for ($keyOffset = 0; $keyOffset -lt $keyPool.Count; $keyOffset++) {

                        $keyIndex = ($keyStart + $keyOffset) % $keyPool.Count

                        for ($attempt = 0; $attempt -lt 3; $attempt++) {

                            $requestStats.ErrorCode = ''

                            $requestStats.ErrorType = ''

                            $requestStats.ErrorMessage = ''

                            $requestStats.StreamEventType = ''

                            if ($nvidiaReplayState.Text.Length -gt 0) {

                                $nvidiaReplayState.ReplayLimit = $nvidiaReplayState.Text.Length

                                $nvidiaReplayState.ReplayOffset = 0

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

                                $httpRequest = [System.Net.HttpWebRequest]::Create($u)

                                $httpRequest.Method = 'POST'

                                $httpRequest.ContentType = 'application/json; charset=utf-8'

                                $httpRequest.Accept = if ($streamNvidiaChat) { 'text/event-stream' } else { 'application/json' }

                                $httpRequest.Headers['Authorization'] = ('Bearer ' + [string]$keyPool[$keyIndex])

                                $httpRequest.Timeout = 180000

                                $httpRequest.ReadWriteTimeout = 180000

                                $httpRequest.ContentLength = [long]$b.Length

                                $httpRequest.AllowReadStreamBuffering = $false

                                $streamState.Request = $httpRequest

                                $requestStream = $httpRequest.GetRequestStream()

                                try { $requestStream.Write($b,0,$b.Length) }

                                finally { $requestStream.Dispose() }

                                $httpResponse = $httpRequest.GetResponse()

                                & $captureProviderResponse $httpResponse

                                $responseStream = $httpResponse.GetResponseStream()



                                if (-not $streamNvidiaChat) {

                                    $responseReader = New-Object System.IO.StreamReader($responseStream,[System.Text.Encoding]::UTF8,$true)

                                    $responseText = $responseReader.ReadToEnd()

                                    $responseReader.Dispose()

                                    $successResponse = $responseText | ConvertFrom-Json -ErrorAction Stop

                                    return ($successResponse | Add-Member -NotePropertyName _gemmaKeyIndex -NotePropertyValue $keyIndex -Force -PassThru)

                                }



                                # OpenAI-compatible SSE chat completions (NVIDIA NIM).

                                $sseReader = New-Object System.IO.StreamReader($responseStream,[System.Text.Encoding]::UTF8,$true)

                                $eventData = New-Object 'System.Collections.Generic.List[string]'

                                $contentText = ''

                                $reasoningText = ''

                                $finishReason = ''

                                $modelName = ''

                                $usageObj = $null

                                $toolCallMap = @{}

                                $toolCallOrder = New-Object 'System.Collections.Generic.List[string]'



                                $flushEvent = {

                                    param([string]$EventJson)

                                    if ([string]::IsNullOrWhiteSpace($EventJson)) { return $null }

                                    if ($EventJson -eq '[DONE]') { return '[DONE]' }

                                    try { $evt = $EventJson | ConvertFrom-Json -ErrorAction Stop }

                                    catch { throw "NVIDIA returned malformed SSE data: $($_.Exception.Message)" }

                                    if ($null -ne $evt.error) {

                                        $msg = [string]$evt.error.message

                                        if ([string]::IsNullOrWhiteSpace($msg)) { $msg = $EventJson }

                                        $requestStats.ErrorCode = [string]$evt.error.code

                                        $requestStats.ErrorType = [string]$evt.error.type

                                        $requestStats.ErrorMessage = $msg

                                        throw "NVIDIA stream failed: $msg"

                                    }

                                    if ($null -ne $evt.model) { $script:_nvidiaModelName = [string]$evt.model }

                                    if ($null -ne $evt.usage) { $script:_nvidiaUsage = $evt.usage }

                                    $choice = $null

                                    if ($null -ne $evt.choices -and @($evt.choices).Count -gt 0) { $choice = @($evt.choices)[0] }

                                    if ($null -eq $choice) { return $null }

                                    if ($null -ne $choice.finish_reason -and -not [string]::IsNullOrWhiteSpace([string]$choice.finish_reason)) {

                                        $script:_nvidiaFinishReason = [string]$choice.finish_reason

                                    }

                                    $delta = $choice.delta

                                    if ($null -eq $delta) { return $null }



                                    # Reasoning/thought deltas (do not stream to visible output; keep collapsed).

                                    $rDelta = $null

                                    if ($null -ne $delta.reasoning_content) { $rDelta = $delta.reasoning_content }

                                    elseif ($null -ne $delta.reasoning) { $rDelta = $delta.reasoning }

                                    if ($null -ne $rDelta) {

                                        $thoughtChunk = ''

                                        if ($rDelta -is [string]) { $thoughtChunk = [string]$rDelta; $script:_nvidiaReasoning += $rDelta }

                                        elseif ($rDelta -is [array]) {

                                            foreach ($rItem in $rDelta) {

                                                if ($rItem -is [string]) { $thoughtChunk += [string]$rItem; $script:_nvidiaReasoning += $rItem }

                                                elseif ($null -ne $rItem.text) { $thoughtChunk += [string]$rItem.text; $script:_nvidiaReasoning += [string]$rItem.text }

                                            }

                                        }

                                        if (-not [string]::IsNullOrEmpty($thoughtChunk)) {
                                            $streamQueue.Enqueue([pscustomobject]@{ Type = 'thought'; Text = $thoughtChunk })
                                        }

                                    }



                                    # Visible content deltas.

                                    if ($null -ne $delta.content) {

                                        if ($delta.content -is [string]) {

                                            $script:_nvidiaContent += $delta.content

                                            & $emitNvidiaText ([string]$delta.content)

                                        } elseif ($delta.content -is [array]) {

                                            foreach ($cItem in $delta.content) {

                                                $cText = $null

                                                if ($cItem -is [string]) { $cText = [string]$cItem }

                                                elseif ($null -ne $cItem.text) { $cText = [string]$cItem.text }

                                                if (-not [string]::IsNullOrEmpty($cText)) {

                                                    $script:_nvidiaContent += $cText

                                                    & $emitNvidiaText $cText

                                                }

                                            }

                                        }

                                    }



                                    # Tool call deltas (accumulate by index/id).

                                    if ($null -ne $delta.tool_calls) {

                                        foreach ($tc in @($delta.tool_calls)) {

                                            if ($null -eq $tc) { continue }

                                            $tcIndex = ''

                                            try { $tcIndex = [string]$tc.index } catch {}

                                            $tcId = ''

                                            try { $tcId = [string]$tc.id } catch {}

                                            $key = if (-not [string]::IsNullOrWhiteSpace($tcIndex)) { 'idx:' + $tcIndex } elseif (-not [string]::IsNullOrWhiteSpace($tcId)) { 'id:' + $tcId } else { 'idx:' + [string]$script:_nvidiaToolOrder.Count }

                                            if (-not $script:_nvidiaToolMap.ContainsKey($key)) {

                                                $script:_nvidiaToolMap[$key] = @{ id = $tcId; type = 'function'; function = @{ name = ''; arguments = '' } }

                                                [void]$script:_nvidiaToolOrder.Add($key)

                                            }

                                            $entry = $script:_nvidiaToolMap[$key]

                                            if (-not [string]::IsNullOrWhiteSpace($tcId)) { $entry.id = $tcId }

                                            if ($null -ne $tc.type -and -not [string]::IsNullOrWhiteSpace([string]$tc.type)) { $entry.type = [string]$tc.type }

                                            if ($null -ne $tc.function) {

                                                if ($null -ne $tc.function.name -and -not [string]::IsNullOrWhiteSpace([string]$tc.function.name)) { $entry.function.name = [string]$tc.function.name }

                                                if ($null -ne $tc.function.arguments) {

                                                    # arguments usually stream as string fragments

                                                    if ($tc.function.arguments -is [string]) { $entry.function.arguments = [string]$entry.function.arguments + [string]$tc.function.arguments }

                                                    else { $entry.function.arguments = [string]$entry.function.arguments + ([string]($tc.function.arguments | ConvertTo-Json -Compress -Depth 20)) }

                                                }

                                            }

                                        }

                                    }

                                    return $null

                                }



                                # Use script-scoped accumulators so the flushEvent scriptblock can mutate them.

                                $script:_nvidiaContent = ''

                                $script:_nvidiaReasoning = ''

                                $script:_nvidiaFinishReason = ''

                                $script:_nvidiaModelName = ''

                                $script:_nvidiaUsage = $null

                                $script:_nvidiaToolMap = @{}

                                $script:_nvidiaToolOrder = New-Object 'System.Collections.Generic.List[string]'



                                $done = $false

                                while (($sseLine = $sseReader.ReadLine()) -ne $null) {

                                    if ($sseLine.Length -eq 0) {

                                        if ($eventData.Count -eq 0) { continue }

                                        $eventJson = [string]::Join("`n", $eventData.ToArray())

                                        $eventData.Clear()

                                        $r = & $flushEvent $eventJson

                                        if ($r -eq '[DONE]') { $done = $true; break }

                                        continue

                                    }

                                    if ($sseLine.StartsWith('data:')) {

                                        [void]$eventData.Add($sseLine.Substring(5).TrimStart())

                                    }

                                }

                                if (-not $done -and $eventData.Count -gt 0) {

                                    $eventJson = [string]::Join("`n", $eventData.ToArray())

                                    $eventData.Clear()

                                    [void](& $flushEvent $eventJson)

                                }

                                # Accept the stream end only when the server signalled

                                # completion: an explicit [DONE] sentinel or a finish_reason.

                                # A truncated stream must surface as an error instead of being

                                # committed as a complete answer.

                                if (-not $done -and [string]::IsNullOrWhiteSpace([string]$script:_nvidiaFinishReason)) {

                                    throw 'NVIDIA SSE stream ended without [DONE] or finish_reason; the response may be truncated.'

                                }



                                $toolCallsOut = @()

                                foreach ($k in $script:_nvidiaToolOrder) {

                                    $e = $script:_nvidiaToolMap[$k]

                                    $toolCallsOut += @{ id = [string]$e.id; type = [string]$e.type; function = @{ name = [string]$e.function.name; arguments = [string]$e.function.arguments } }

                                }



                                $messageObj = [ordered]@{ role = 'assistant'; content = [string]$script:_nvidiaContent }

                                if (-not [string]::IsNullOrWhiteSpace([string]$script:_nvidiaReasoning)) { $messageObj.reasoning_content = [string]$script:_nvidiaReasoning }

                                if ($toolCallsOut.Count -gt 0) { $messageObj.tool_calls = @($toolCallsOut) }



                                $successResponse = [pscustomobject]@{

                                    model = [string]$script:_nvidiaModelName

                                    choices = @([pscustomobject]@{

                                        finish_reason = [string]$script:_nvidiaFinishReason

                                        message = [pscustomobject]$messageObj

                                    })

                                    usage = $script:_nvidiaUsage

                                }

                                return ($successResponse | Add-Member -NotePropertyName _gemmaKeyIndex -NotePropertyValue $keyIndex -Force -PassThru)

                            } catch {

                                $errorBody = ''

                                $status = 0

                                $retryAfter = 0

                                # Walk the full exception chain: GetResponse failures surface as

                                # MethodInvocationException wrapping the WebException, so .Response

                                # may live several InnerException levels deep.

                                $httpResponse = $null

                                $excCursor = $_.Exception

                                while ($null -ne $excCursor) {

                                    try { if ($null -ne $excCursor.Response) { $httpResponse = $excCursor.Response; break } } catch {}

                                    $excCursor = $excCursor.InnerException

                                }

                                if ($null -ne $httpResponse) {

                                    & $captureProviderResponse $httpResponse

                                    try { $status = [int]$httpResponse.StatusCode } catch {}

                                    $retryAfterHeader = ''

                                    try { $retryAfterHeader = [string]$httpResponse.Headers['Retry-After'] } catch {}

                                    $retryAfter = 0

                                    try { $retryAfter = Resolve-GemmaRetryAfterSeconds ([string]$retryAfterHeader) } catch {}

                                    try {

                                        $stream = $httpResponse.GetResponseStream()

                                        $reader = New-Object System.IO.StreamReader($stream)

                                        $errorBody = $reader.ReadToEnd()

                                        $reader.Close()

                                    } catch { $errorBody = '' }

                                }

                                if ([string]::IsNullOrWhiteSpace($errorBody)) {

                                    # No body readable: fall back to the deepest exception message.

                                    $deepMsg = ''

                                    $mc = $_.Exception

                                    while ($null -ne $mc) { if (-not [string]::IsNullOrWhiteSpace($mc.Message)) { $deepMsg = $mc.Message }; $mc = $mc.InnerException }

                                    if (-not [string]::IsNullOrWhiteSpace($deepMsg)) { $errorBody = $deepMsg }

                                }

                                $errorCode = ''

                                $errorMessage = ''

                                $errorType = ''

                                if (-not [string]::IsNullOrWhiteSpace($errorBody)) {

                                    try {

                                        $parsedError = $errorBody | ConvertFrom-Json -ErrorAction Stop

                                        if ($null -ne $parsedError.error) {

                                            $errorCode = [string]$parsedError.error.code

                                            $errorMessage = [string]$parsedError.error.message

                                            $errorType = [string]$parsedError.error.type

                                        }

                                    } catch {}

                                }

                                $requestStats.ErrorCode = $errorCode

                                $requestStats.ErrorType = $errorType

                                $requestStats.ErrorMessage = if (-not [string]::IsNullOrWhiteSpace($errorMessage)) { $errorMessage } else { [string]$_.Exception.Message }

                                $detail = if (-not [string]::IsNullOrWhiteSpace($errorBody)) { $errorBody } else { $_.Exception.Message }

                                $lastFailure = "NVIDIA API request failed (HTTP $status, key slot $($keyIndex + 1)/$($keyPool.Count)): $detail"

                                # Some NIM endpoints reject reasoning controls they do not actually

                                # support (400). Degrade: strip reasoning_effort / chat_template_kwargs

                                # from the payload and retry once before giving up.

                                $reasoningRejected = ($status -eq 400) -and (($detail -match 'reasoning_effort') -or ($detail -match 'chat_template_kwargs') -or ($detail -match 'enable_thinking'))

                                if ($reasoningRejected -and -not $requestStats.NvidiaReasoningStripped) {
                                    # ConvertFrom-Json must receive the decoded string: piping the raw
                                    # byte[] silently "parses" the array metadata (Count/Length/...) and
                                    # would replace the retry body with garbage. Only retry when the
                                    # strip actually changed the payload; otherwise fall through to the
                                    # normal handling below (no infinite 400 loop).
                                    $stripped = $null
                                    try {
                                        $stripped = [System.Text.Encoding]::UTF8.GetString($b) | ConvertFrom-Json
                                    } catch { $stripped = $null }
                                    $didStrip = $false
                                    if ($null -ne $stripped) {
                                        if ($stripped.PSObject.Properties['reasoning_effort']) { $stripped.PSObject.Properties.Remove('reasoning_effort'); $didStrip = $true }
                                        if ($stripped.PSObject.Properties['chat_template_kwargs']) { $stripped.PSObject.Properties.Remove('chat_template_kwargs'); $didStrip = $true }
                                        if ($didStrip) {
                                            try {
                                                $json = $stripped | ConvertTo-Json -Depth 40
                                                $b = [System.Text.Encoding]::UTF8.GetBytes($json)
                                                $requestStats.NvidiaReasoningStripped = $true
                                            } catch { $requestStats.NvidiaReasoningStripped = $false; $didStrip = $false }
                                        }
                                    }
                                    if ($didStrip) {
                                        # Write-Host output is discarded inside the hostless runspace;
                                        # record the diagnostic through the shared stats hashtable.
                                        $requestStats.ErrorMessage = "[nvidia] endpoint rejected reasoning controls (HTTP 400); retrying without reasoning_effort/chat_template_kwargs."
                                        $attempt--
                                        continue
                                    }
                                }

                                if (Test-GemmaContextOverflowError -ErrorRecord $_ -Status $status) {

                                    $requestStats.ContextOverflow = $true

                                }

                                $transient = ($status -in @(408,409,429,500,502,503,504)) -or ([string]$_.Exception.Message -match '(?i)timeout|connection reset|connection closed|name resolution|unexpected end|unexpected eof|stream ended')

                                # NVIDIA's bare 429 body ({"status":429,"title":"Too Many
                                # Requests"}) carries no structured error code, so a rate-limited
                                # request used to retry the same key until it gave up. Rotate the
                                # pool on any 429 without a usable Retry-After; with Retry-After
                                # present, the sleep + same-key retry below is the right move.
                                $keyFailure = ($status -in @(401,403)) -or

                                    ($status -eq 429 -and $retryAfter -le 0) -or

                                    ($errorCode -in @('invalid_api_key','incorrect_api_key','authentication_error','insufficient_permissions','permission_denied','rate_limit_exceeded','insufficient_quota'))

                                $shouldRotateKey = ($keyFailure -and ($keyOffset + 1) -lt $keyPool.Count)

                                if ($shouldRotateKey) { break }

                                $isLastAttempt = ($attempt -ge 2)

                                if (-not $transient -or $isLastAttempt) { throw $lastFailure }

                                $delay = [Math]::Min(8,[Math]::Pow(2,$attempt))

                                if ($retryAfter -gt 0) {

                                    if ($retryAfter -gt 60) { throw "NVIDIA Retry-After is $retryAfter seconds; deferring request. $lastFailure" }

                                    $delay = $retryAfter

                                }

                                Start-Sleep -Seconds ([int]$delay)

                            } finally {

                                if ($null -ne $sseReader) { try { $sseReader.Dispose() } catch {} }

                                if ($null -ne $httpResponse) { try { $httpResponse.Close() } catch {} }

                                if ($null -ne $httpRequest) { try { $httpRequest.Abort() } catch {} }

                                if ($null -ne $streamState) { $streamState.Request = $null }

                            }

                        }

                    }

                    throw "NVIDIA request failed with all configured API keys. $lastFailure"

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

                            $streamQueue.Enqueue($Value)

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

                                        if ($eventType -eq 'response.output_text.delta' -or $eventType -eq 'response.refusal.delta') {

                                            $deltaText = [string]$sseEvent.delta

                                            if (-not [string]::IsNullOrEmpty($deltaText)) {

                                                & $emitOpenAIText $deltaText
                                            }
                                        } elseif ($eventType -eq 'response.reasoning_summary_text.delta') {
                                            $deltaText = [string]$sseEvent.delta
                                            if (-not [string]::IsNullOrEmpty($deltaText)) {
                                                $streamQueue.Enqueue([pscustomobject]@{ Type = 'thought'; Text = $deltaText })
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

                                        if ($null -ne $failure.Exception.Response) {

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

                                if (Test-GemmaContextOverflowError -ErrorRecord $failure -Status $status) {

                                    $requestStats.ContextOverflow = $true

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

                $sendPlainRequest = {

                    param($uri, $bodyBytes, $headers, $name)

                    return Invoke-RestMethod -Uri $uri -Method Post -Headers $headers -ContentType 'application/json; charset=utf-8' -Body $bodyBytes -TimeoutSec 180 -ErrorAction Stop

                }

                for ($attempt = 0; $attempt -lt 4; $attempt++) {

                    $requestStats.HttpAttempts = [int]$requestStats.HttpAttempts + 1

                    try { return (& $sendPlainRequest $u $b $h $providerName) }

                    catch {

                        $failure = $_; $response = $failure.Exception.Response; $status = 0; $retryAfter = 0

                        if ($null -ne $response) {

                            & $captureProviderResponse $response

                            try { $status = [int]$response.StatusCode } catch {}

                            try { $retryAfter = Resolve-GemmaRetryAfterSeconds ([string]$response.Headers['Retry-After']) } catch {}

                        }

                        $message = [string]$failure.Exception.Message

                        if (Test-GemmaContextOverflowError -ErrorRecord $failure -Status $status) {

                            $requestStats.ContextOverflow = $true

                        }

                        $transient = ($status -in @(408,429,500,502,503,504)) -or ($message -match '(?i)timeout|temporarily unavailable|connection reset|connection closed|name resolution')

                        if (-not $transient -or $attempt -ge 3) { throw }

                        if ($retryAfter -gt 0) { $delay = [Math]::Min(30,$retryAfter) } else { $delay = [Math]::Min(12,2 * [Math]::Pow(2,$attempt)) }

                        Start-Sleep -Seconds ([int]$delay)

                    }

                }

            }).AddArgument($url).AddArgument($utf8Bytes).AddArgument($requestHeaders).AddArgument($requestApiKeys).AddArgument($requestKeyIndex).AddArgument($requestProviderName).AddArgument([bool]$streamOpenAIResponses).AddArgument($streamQueue).AddArgument($streamState).AddArgument([bool]$streamGoogle).AddArgument([bool]$script:VerboseOutput).AddArgument($requestStats).AddArgument(@($script:OpenAIKeyRotationErrorCodes)).AddArgument([bool]$streamNvidia).AddArgument($gemmaHelperDefs)

            $asyncResult = $powershell.BeginInvoke()



            $cancelled = $false

            $streamTextThisRequest = $false

            $streamDelta = ''

            $streamDisplayState = @{

                Mode = $streamMode

                LineBuffer = ''

                OutputText = ''

                HasOutput = $false

                LastChar = [char]0

                CommandMode = [bool]$script:CommandMode

                ShowFrame = $false

                HeaderDrawn = $false

                HeaderLeft = 0

                HeaderTop = -1

            }

            $thoughtDisplayState = @{
                Text = ''
                VisibleText = ''
                Active = $false
                Width = 0
            }

            $writeThoughtChunk = {

                param([string]$Chunk)

                if ([string]::IsNullOrEmpty($Chunk)) { return }
                $thoughtDisplayState.Text += $Chunk
                if ($streamDisplayState.CommandMode) { return }

                $canOutput = $false
                try { $canOutput = -not [Console]::IsOutputRedirected } catch {}
                if (-not $canOutput) { return }

                $plainText = [regex]::Replace($thoughtDisplayState.Text, '[\r\n\t\x00-\x1F\x7F]+', ' ')
                $plainText = [regex]::Replace($plainText, ' {2,}', ' ').Trim()
                try { $width = [Math]::Max(20, [Console]::WindowWidth - 1) } catch { $width = 71 }
                $label = '[thinking '
                $maxText = [Math]::Max(1, $width - $label.Length - 1)
                if ($plainText.Length -gt $maxText) { $plainText = $plainText.Substring($plainText.Length - $maxText) }
                $line = ($label + $plainText + ']')
                if ($line.Length -gt $width) { $line = $line.Substring(0, $width) }
                $thoughtDisplayState.VisibleText = $line
                $thoughtDisplayState.Width = $width
                $thoughtDisplayState.Active = $true
                try {
                    [Console]::ForegroundColor = $script:GemmaTheme.Muted
                    [Console]::Write("`r" + $line + (' ' * [Math]::Max(0, $width - $line.Length)))
                    [Console]::ResetColor()
                } catch {}

            }

            $finishThoughtTicker = {

                if (-not $thoughtDisplayState.Active) { return }

                try {
                    [Console]::ResetColor()
                    [Console]::WriteLine()
                } catch {}
                $thoughtDisplayState.Active = $false

            }

            $writeStreamFrameHeader = {

                if (-not $streamDisplayState.ShowFrame -or $streamDisplayState.HeaderDrawn) { return }



                # Clear the request spinner, then put the frame header above

                # the first visible streamed text (the old non-streaming layout).

                Write-Host (" " * 60) -NoNewline

                Write-Host ([string][char]13) -NoNewline



                try { $frameWidth = [Console]::WindowWidth }

                catch { $frameWidth = $Host.UI.RawUI.WindowWidth }

                if ($frameWidth -le 10) { $frameWidth = 80 }

                $headerWidth = [Math]::Max(1,$frameWidth - 1)

                $headerElapsed = ([Math]::Round($turnStopwatch.Elapsed.TotalSeconds,1)).ToString('0.0',[Globalization.CultureInfo]::InvariantCulture)

                $headerLeft = ([string][char]0x25CF) + ' gemma  ' + $headerElapsed + 's'

                $headerModel = [string]$script:MODEL

                $headerRight = 'streaming'

                $headerFixed = $headerLeft.Length + $headerRight.Length + 2

                $headerMaxModel = [Math]::Max(1,$headerWidth - $headerFixed - 2)

                if ($headerModel.Length -gt $headerMaxModel) {

                    if ($headerMaxModel -gt 3) { $headerModel = $headerModel.Substring(0,$headerMaxModel - 3) + '...' }

                    else { $headerModel = $headerModel.Substring(0,$headerMaxModel) }

                }

                $headerGap = $headerWidth - $headerLeft.Length - $headerModel.Length - $headerRight.Length - 2

                if ($headerGap -lt 1) { $headerGap = 1 }

                $headerLine = $headerLeft + (' ' * $headerGap) + $headerModel + '  ' + $headerRight

                if ($headerLine.Length -gt $headerWidth) { $headerLine = $headerLine.Substring(0,$headerWidth) }



                try {

                    $streamDisplayState.HeaderLeft = [Console]::CursorLeft

                    $streamDisplayState.HeaderTop = [Console]::CursorTop

                } catch {

                    $streamDisplayState.HeaderTop = -1

                }

                Write-Host $headerLine -ForegroundColor $script:GemmaTheme.Muted

                $streamDisplayState.HeaderDrawn = $true

            }

            $writeStreamChunk = {

                param([string]$Chunk)

                if ([string]::IsNullOrEmpty($Chunk)) { return }

                & $finishThoughtTicker

                $Chunk = $Chunk.Replace(([string][char]9),'    ')

                $streamDisplayState.OutputText += $Chunk

                if ($streamDisplayState.Mode -eq 'delta') {

                    if (-not $streamDisplayState.HasOutput) {

                        & $writeStreamFrameHeader

                        $streamDisplayState.HasOutput = $true

                    }

                    if ($streamDisplayState.CommandMode) {

                        [Console]::Out.Write($Chunk)

                        [Console]::Out.Flush()

                    } else {

                        Write-Host $Chunk -NoNewline -ForegroundColor $script:GemmaTheme.Assistant

                    }

                    $streamDisplayState.LastChar = $Chunk[$Chunk.Length - 1]

                    return

                }



                $streamDisplayState.LineBuffer += $Chunk

                while (($newlineIndex = $streamDisplayState.LineBuffer.IndexOf([char]10)) -ge 0) {

                    $completeLine = $streamDisplayState.LineBuffer.Substring(0,$newlineIndex + 1)

                    $streamDisplayState.LineBuffer = $streamDisplayState.LineBuffer.Substring($newlineIndex + 1)

                    if (-not $streamDisplayState.HasOutput) {

                        & $writeStreamFrameHeader

                        $streamDisplayState.HasOutput = $true

                    }

                    if ($streamDisplayState.CommandMode) {

                        [Console]::Out.Write($completeLine)

                        [Console]::Out.Flush()

                    } else {

                        Write-Host $completeLine.TrimEnd([char]13,[char]10) -ForegroundColor $script:GemmaTheme.Assistant

                    }

                    $streamDisplayState.LastChar = [char]10

                }

            }

            while (-not $asyncResult.IsCompleted) {

                if ($streamingActive -and $null -ne $streamQueue) {

                    $streamItem = $null
                    while ($streamQueue.TryDequeue([ref]$streamItem)) {

                        if ($null -ne $streamItem -and $null -ne $streamItem.PSObject.Properties['Type'] -and [string]$streamItem.Type -eq 'thought') {
                            & $writeThoughtChunk ([string]$streamItem.Text)
                        } else {
                            & $writeStreamChunk ([string]$streamItem)
                        }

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



                if (-not $streamDisplayState.HasOutput -and -not $thoughtDisplayState.Active -and $canAnimateOutput) {

                    $frame = $frames[$i % $frames.Length]

                    $elapsed = [int]$sw.ElapsedMilliseconds

                    Write-Host "`r$frame  $([math]::Round($elapsed/1000, 1))s " -NoNewline -ForegroundColor DarkGray

                    $i++

                }

                if ($streamDisplayState.HasOutput) { Start-Sleep -Milliseconds 25 }

                else { Start-Sleep -Milliseconds $GEMMA_SPINNER_INTERVAL_MS }

            }



            # Drain the final chunks queued immediately before worker completion.

            if (-not $cancelled -and $streamingActive -and $null -ne $streamQueue) {

                $streamItem = $null
                while ($streamQueue.TryDequeue([ref]$streamItem)) {

                    if ($null -ne $streamItem -and $null -ne $streamItem.PSObject.Properties['Type'] -and [string]$streamItem.Type -eq 'thought') {
                        & $writeThoughtChunk ([string]$streamItem.Text)
                    } else {
                        & $writeStreamChunk ([string]$streamItem)
                    }

                }

            }
            & $finishThoughtTicker

            if (-not $cancelled -and $streamingActive -and

                $streamDisplayState.Mode -eq 'line' -and

                $streamDisplayState.LineBuffer.Length -gt 0) {

                if (-not $streamDisplayState.HasOutput) {

                    & $writeStreamFrameHeader

                    $streamDisplayState.HasOutput = $true

                }

                $remainingLine = $streamDisplayState.LineBuffer

                $streamDisplayState.LineBuffer = ''

                if ($streamDisplayState.CommandMode) {

                    [Console]::Out.Write($remainingLine)

                    [Console]::Out.WriteLine()

                    [Console]::Out.Flush()

                } else {

                    Write-Host $remainingLine -ForegroundColor $script:GemmaTheme.Assistant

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

                if ($requestApiKeys.Count -gt 1 -and $requestStats.LastKeyIndex -ge 0) {
                    $nextKeyIndex = ($requestStats.LastKeyIndex + 1) % $requestApiKeys.Count
                    if ($usingOpenAI) {
                        Set-GemmaApiKeyRotationIndex -Provider 'openai' -NextIndex $nextKeyIndex
                    } elseif ($usingNvidia) {
                        Set-GemmaApiKeyRotationIndex -Provider 'nvidia' -NextIndex $nextKeyIndex
                    } elseif ($requestProviderName -eq 'gemini') {
                        Set-GemmaApiKeyRotationIndex -Provider 'gemini' -NextIndex $nextKeyIndex
                    }
                }

                Rollback-GemmaTurn -History $Contents -StartCount $turnStartCount



                Write-Host "`r" -NoNewline

                Write-Host (" " * 60) -NoNewline

                Write-Host "`r[Request cancelled]" -ForegroundColor Yellow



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



            # Context window exceeded: the request worker flagged it through the

            # shared stats hashtable. Trim the oldest turns and retry this round

            # instead of failing the session permanently. Bounded to a few retries.

            if ($requestStats.ContextOverflow -and $contextOverflowRetriesUsed -lt 3) {

                $contextOverflowRetriesUsed++

                $imgDropped = Remove-GemmaConsumedImages -History $Contents -FromIndex 0 -ToIndex $turnStartCount

                $dropped = Limit-GemmaHistory -History $Contents -LimitTokens 4096 -Force

                if ($dropped -gt 0 -or $imgDropped -gt 0) {

                    Write-Host ("[context] {0} reported a context-length error; dropped {1} oldest turn(s) and {2} consumed image(s); retrying the round." -f $requestProviderName, $dropped, $imgDropped) -ForegroundColor Yellow

                    $toolRounds--

                    continue

                }

                Write-Host '[context] Context-length error reported but the transcript is already minimal; use .clear to start fresh.' -ForegroundColor Yellow

            }



            if ($hasRunspaceError) {

                if ($requestApiKeys.Count -gt 1 -and $requestStats.LastKeyIndex -ge 0) {
                    $nextKeyIndex = ($requestStats.LastKeyIndex + 1) % $requestApiKeys.Count
                    if ($usingOpenAI) {
                        Set-GemmaApiKeyRotationIndex -Provider 'openai' -NextIndex $nextKeyIndex
                    } elseif ($usingNvidia) {
                        Set-GemmaApiKeyRotationIndex -Provider 'nvidia' -NextIndex $nextKeyIndex
                    } elseif ($requestProviderName -eq 'gemini') {
                        Set-GemmaApiKeyRotationIndex -Provider 'gemini' -NextIndex $nextKeyIndex
                    }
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

# The worker already read and disposed the response stream inside

# the runspace; prefer the body it captured over re-reading the

# disposed response object here.

                        $failureBody = [string]$requestStats.ErrorBody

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

                        if ([string]::IsNullOrWhiteSpace($failureBody)) { $failureBody = [string]$requestStats.ErrorBody }

                        if ($failureStatus -gt 0 -and -not [string]::IsNullOrWhiteSpace($failureBody) -and (Test-GemmaContextOverflowError -ErrorText ("HTTP "+$failureStatus+" "+$failureBody))) {

                            $requestStats.ContextOverflow = $true

                        }

                        $requestProviderLabel = if ($usingAntigravityOAuth) { 'Antigravity' } elseif ($usingOpenAI) { 'OpenAI' } elseif ($usingNvidia) { 'NVIDIA NIM' } else { 'Gemini API' }

                        if ($failureBody) {

                            Write-Host ("[{0} API Failure]: HTTP {1}" -f $requestProviderLabel,$failureStatus) -ForegroundColor Red

                            Write-Host $failureBody -ForegroundColor Gray

                        } else {

                            Write-Host ("[{0} API Failure]: HTTP {1} {2}" -f $requestProviderLabel,$failureStatus,$responseException.Message) -ForegroundColor Red

                        }

                        # Token/context-limit 400: drop consumed images + trim old

                        # turns and retry instead of killing the turn.

                        if ($failureStatus -eq 400 -and $failureBody -match '(?i)(token|context).{0,80}(exceed|limit|length|overflow)|too many tokens|too large|exceeds the maximum|request too large') {

                            $imgDropped2 = Remove-GemmaConsumedImages -History $Contents -FromIndex 0 -ToIndex $turnStartCount

                            $dropped2 = Limit-GemmaHistory -History $Contents -LimitTokens 4096 -Force

                            if ($dropped2 -gt 0 -or $imgDropped2 -gt 0) {

                                Write-Host ("[context] {0} rejected the request (token limit); dropped {1} oldest turn(s) and {2} consumed image(s); retrying." -f $requestProviderLabel, $dropped2, $imgDropped2) -ForegroundColor DarkCyan

                                $toolRounds--

                                continue

                            }

                        }

                        throw "$requestProviderLabel request failed with HTTP $failureStatus."

                    }



                    if (($usingOpenAI -or $streamGoogle) -and $runspaceErrors.Count -gt 0) {

                        $workerError = [string]$runspaceErrors[$runspaceErrors.Count - 1].Exception.Message

                        if ($streamGoogle -and [int]$requestStats.HttpStatus -gt 0 -and

                            -not [string]::IsNullOrWhiteSpace([string]$requestStats.ErrorMessage)) {

                            $workerLabel = if ($usingAntigravityOAuth) { 'Antigravity' } else { 'Gemini' }

                            throw "$workerLabel streaming failure (HTTP $([int]$requestStats.HttpStatus)): $([string]$requestStats.ErrorMessage)"

                        }

                        if (-not [string]::IsNullOrWhiteSpace($workerError)) {

                            $workerLabel = if ($usingAntigravityOAuth) { 'Antigravity' } elseif ($usingOpenAI) { 'OpenAI' } else { 'Gemini' }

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

                    # The async host wraps script throws in "Exception calling
                    # EndInvoke with 1 argument(s)". When that wrapper is present,
                    # prefer the deepest (real) message so the user sees the
                    # provider error instead of the wrapper.
                    if ($fallbackMessage -match '(?i)EndInvoke') {

                        try {

                            $baseMessage = [string]$responseException.GetBaseException().Message

                            if (-not [string]::IsNullOrWhiteSpace($baseMessage)) { $fallbackMessage = $baseMessage }

                        } catch {}

                    }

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

                    $fbLabel = if ($usingAntigravityOAuth) { 'Antigravity' } elseif ($usingOpenAI) { 'OpenAI' } elseif ($usingNvidia) { 'NVIDIA NIM' } else { 'Gemini API' }

                    if ($fallbackStatus -gt 0) {

                        if ($fallbackBody) {

                            Write-Host ("[{0} API Failure]: HTTP {1}" -f $fbLabel, $fallbackStatus) -ForegroundColor Red

                            Write-Host $fallbackBody -ForegroundColor Gray

                        } else {

                            Write-Host ("[{0} API Failure]: HTTP {1} {2}" -f $fbLabel, $fallbackStatus, $fallbackMessage) -ForegroundColor Red

                        }

                        # Self-heal token-limit 400s: drop consumed images and old

                        # tool output, then retry this round instead of dying.

                        if ($fallbackStatus -eq 400 -and $fallbackBody -match '(?i)(token|context).{0,80}(exceed|limit|length|overflow)|too many tokens|too large') {

                            $healImg = Remove-GemmaConsumedImages -History $Contents -FromIndex 0 -ToIndex $turnStartCount

                            $healPrune = Invoke-GemmaHistoryCompaction -History $Contents

                            if ($healImg -gt 0 -or $healPrune) {

                                Write-Host "[context] API rejected the request (token limit). Dropped $healImg consumed image(s); retrying." -ForegroundColor DarkCyan

                                $toolRounds--

                                continue

                            }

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

                Set-GemmaApiKeyRotationIndex -Provider 'openai' -NextIndex (($usedKeyIndex + 1) % $requestApiKeys.Count)

                $requestStats.LastKeyIndex = $usedKeyIndex

                $requestStats.KeyCount = $requestApiKeys.Count

                if ($usingOpenAIResponses) {

                    $response = ConvertFrom-GemmaOpenAIResponsesResponse -OpenAIResponse $response

                } else {

                    $response = ConvertFrom-GemmaOpenAIResponse -OpenAIResponse $response

                }

            } elseif ($usingNvidia) {

                $usedKeyIndex = $requestKeyIndex

                if ($null -ne $response._gemmaKeyIndex) { $usedKeyIndex = [int]$response._gemmaKeyIndex }

                Set-GemmaApiKeyRotationIndex -Provider 'nvidia' -NextIndex (($usedKeyIndex + 1) % $requestApiKeys.Count)

                $requestStats.LastKeyIndex = $usedKeyIndex

                $requestStats.KeyCount = $requestApiKeys.Count

                $response = ConvertFrom-GemmaNvidiaChatResponse -Response $response

            } elseif ($requestProviderName -eq 'gemini') {

                $usedKeyIndex = $requestKeyIndex

                if ($null -ne $response._gemmaKeyIndex) { $usedKeyIndex = [int]$response._gemmaKeyIndex }

                Set-GemmaApiKeyRotationIndex -Provider 'gemini' -NextIndex (($usedKeyIndex + 1) % $requestApiKeys.Count)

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

                $candidateFailureMessage = ('{0} returned no candidates. Possible safety filter block or malformed request context.' -f $providerLabel)

                if ($null -ne $response.error) {

                    $candidateFailureCode = if ($null -ne $response.error.code) { [string]$response.error.code } else { 'GOOGLE_API_ERROR' }

                    $candidateFailureMessage = [string]$response.error.message

                    if ([string]::IsNullOrWhiteSpace($candidateFailureMessage)) { $candidateFailureMessage = ('{0} returned an error without a message.' -f $providerLabel) }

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

                $reason = [string]$response.candidates[0].finishReason

                $failureReason = if ([string]::IsNullOrWhiteSpace($reason)) { 'unspecified (provider omitted finishReason)' } else { $reason }

                if ($failureReason -match '(?i)^(length|max_tokens)$') {

                    # The model spent its whole completion budget (often on hidden

                    # reasoning) without emitting any final text or tool call.

                    $candidateFailureMessage = ("{0} used its entire output-token budget on reasoning without producing a final answer (finishReason: {1}). Raise the max output tokens or lower the reasoning effort." -f $providerLabel, $failureReason)

                } else {

                    $candidateFailureMessage = ("{0} returned no response text or function calls (finishReason: {1})." -f $providerLabel, $failureReason)

                }

                Add-GemmaUsageRecord -Provider $requestProviderName -Model ([string]$script:MODEL) -Succeeded $false -InputTokens $roundPromptTokens -OutputTokens $roundCompletionTokens -HttpAttempts ([int]$requestStats.HttpAttempts) -KeyIndex ([int]$requestStats.LastKeyIndex) -KeyCount ([int]$requestStats.KeyCount) -KeySlotsTried @($requestStats.KeySlotsTried.ToArray()) -RateLimitHeaders $requestStats.RateLimitHeaders -RequestId ([string]$requestStats.RequestId) -HttpStatus ([int]$requestStats.HttpStatus) -ErrorCode 'EMPTY_CANDIDATE_CONTENT' -ErrorMessage $candidateFailureMessage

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

            if (-not $unlimitedTools -and $functionCalls.Count -gt $GEMMA_MAX_TOOL_CALLS_PER_RESPONSE) {
                throw "Model returned $($functionCalls.Count) tool calls in one response; limit is $GEMMA_MAX_TOOL_CALLS_PER_RESPONSE. No command from this batch was executed."
            }
            if (-not $unlimitedTools -and (($turnToolCallCount + $functionCalls.Count) -gt $GEMMA_MAX_TOOL_CALLS_PER_TURN)) {
                throw "Tool-call limit for this turn ($GEMMA_MAX_TOOL_CALLS_PER_TURN) would be exceeded. No command from this batch was executed."
            }
            $turnToolCallCount += $functionCalls.Count



            if ($functionCalls.Count -gt 0) {

                $modelToolTurn = @{

                    role  = "model"

                    parts = $modelParts

                }

                if ($usingOpenAIResponses -and $null -ne $response.openaiOutputItems) {

                    $modelToolTurn.openaiOutputItems = @($response.openaiOutputItems)

                }

                [void]$Contents.Add($modelToolTurn)



                $functionResponseObjects = New-Object 'System.Collections.Generic.List[object]'

                $screenshotImageParts = @()

                $toolBatchCancelled = $false

                foreach ($call in $functionCalls) {

                    $toolName = [string]$call.name



                    # opencode parity (step.ts executeTool): tools are refused
                    # on the last step, forcing a text answer.
                    if ($toolBatchCancelled) {
                        $toolResult = @{
                            approved  = $false
                            cancelled = $true
                            skipped   = $true
                            output    = 'Not run because the user denied or cancelled an earlier command in this response.'
                        }
                    } elseif ($lastStep) {
                        $toolResult = @{ error = 'Tools are disabled on the last step. Reply with your final answer.' }
                    } else {
                        $toolResult = Invoke-GemmaToolCall -Call $call
                        if (Test-GemmaToolCancelledByUser -ToolResult $toolResult) {
                            $toolBatchCancelled = $true
                        }
                    }




                    # J6 (from gemma-thin/hydro): bound tool output per turn and
                    # spill large bodies to disk instead of flooding the context.
                    if ($unlimitedTools) {
                        $limitedToolResult = [pscustomobject]@{ Result = $toolResult; UsedChars = 0; Truncated = $false }
                    } else {
                        $remainingToolOutput = [Math]::Max(0,[int]$GEMMA_MAX_TOOL_OUTPUT_CHARS_PER_TURN - $turnToolOutputChars)
                        $limitedToolResult = Limit-GemmaToolResultOutput -ToolResult $toolResult -RemainingChars $remainingToolOutput
                    }
                    $toolResult = $limitedToolResult.Result
                    $turnToolOutputChars += [int]$limitedToolResult.UsedChars
                    try {
                        if ($toolResult -is [System.Collections.IDictionary]) {
                            foreach ($spillField in @('output', 'error')) {
                                if ($toolResult.Contains($spillField) -and [string]$toolResult[$spillField]) {
                                    $spillResult = Save-GemmaToolOutputSpill -Text ([string]$toolResult[$spillField]) -ToolName $toolName
                                    if ($spillResult.Spilled) { $toolResult[$spillField] = $spillResult.Text }
                                }
                            }
                        }
                    } catch {}
                    Write-Host ("[Tool result] " + (Get-GemmaToolResultStatusText -ToolName $toolName -ToolResult $toolResult)) -ForegroundColor DarkGray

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



                if ($usingOpenAI -or $usingNvidia) {

                    # OpenAI-compatible histories keep one tool result message per call.

                    $firstOpenAI = $true

                    foreach ($functionResponse in $functionResponseObjects) {

                        $openAIParts = New-Object System.Collections.Generic.List[object]

                        [void]$openAIParts.Add(@{ functionResponse = $functionResponse })

                        if ($firstOpenAI) { foreach ($img in $screenshotImageParts) { [void]$openAIParts.Add($img) }; $firstOpenAI = $false }

                        [void]$Contents.Add(@{ role  = "user"; parts = @($openAIParts.ToArray()) })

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



                if ($lastStep) {

                    # Tools were disabled for this request, yet the model still

                    # emitted function calls. Looping back would hit the same

                    # wall forever, so terminate the turn after recording them.

                    $toolLoop = $false

                } else {

                    # Send the same turn context back to Gemini for the final answer.

                    continue

                }

            }



            # No tool call: this is the final natural-language response.

            $toolLoop = $false

            $webCitationText = ''

            if ($usingOpenAIResponses -and $null -ne $response.webCitations) {

                $webCitationText = Format-GemmaOpenAIWebCitations -Citations @($response.webCitations)

            }

            $thoughtTextParts = @(

                $modelParts | Where-Object { $null -ne $_.text -and $_.thought } | ForEach-Object { [string]$_.text }

            )

            $replyTextParts = @(

                $modelParts | Where-Object { $null -ne $_.text -and -not $_.thought } |

                    ForEach-Object {

                        [string]$_.text

                    }

            )

            $streamedFinalResponse = ($streamTextThisRequest -and $streamingActive)

            if ($streamedFinalResponse) {

                # Store exactly the text emitted by the active stream, including

                # retry-prefix suppression and the selected display mode.

                $reply = ([string]$streamDisplayState.OutputText).Trim()

            } else {

                $reply = Normalize-GemmaReply ($replyTextParts -join "`n")

            }

            # NVIDIA (and other providers) may return reasoning/thought parts.

            # Per UX: always show thoughts, but collapsed (expand with Ctrl+O / .output).

            $thoughtText = (($thoughtTextParts -join "`n").Trim())

            if ([string]::IsNullOrWhiteSpace($thoughtText)) { $thoughtText = [string]$thoughtDisplayState.Text }
            if (-not [string]::IsNullOrWhiteSpace($thoughtText)) {
                $script:LastToolOutput = $thoughtText.TrimEnd()
                $script:LastToolOutputLabel = 'thoughts'
                $script:LastToolOutputExpanded = $false
                if (-not $streamedFinalResponse -and -not $script:CommandMode) {
                    Write-GemmaCollapsedBlock -Text $thoughtText -Label 'thoughts'
                }
            }

            if ($script:CommandMode -and -not $streamedFinalResponse) { $reply = [regex]::Replace($reply.Trim(),'(?s)^```[a-zA-Z0-9_-]*\s*|\s*```$','').Trim() }

            $script:LastAssistantReply = $reply



            try {

                $width = [Console]::WindowWidth

            } catch {

                $width = $Host.UI.RawUI.WindowWidth

            }

            if ($width -le 10) { $width = 80 }



            if ($turnStopwatch.IsRunning) { $turnStopwatch.Stop() }

            $elapsedSeconds = ([Math]::Round($turnStopwatch.Elapsed.TotalSeconds,1)).ToString('0.0',[Globalization.CultureInfo]::InvariantCulture)

            $script:GemmaPromptStatus = @{

                ElapsedSeconds = $elapsedSeconds

                PromptTokens = [int]$turnPromptTokens

                CompletionTokens = [int]$turnCompletionTokens

            }

            $frameBullet = [string][char]0x25CF

            $leftStatus = $frameBullet + ' gemma'

            $modelStatus = [string]$script:MODEL

            $upArrow = [string][char]0x2191

            $downArrow = [string][char]0x2193

            $rightStatus = ('{0}s  {1} {2}  {3} {4}' -f $elapsedSeconds,$upArrow,[string]$turnPromptTokens,$downArrow,[string]$turnCompletionTokens)

            $statusWidth = [Math]::Max(1,$width - 1)

            $fixedWidth = $leftStatus.Length + $rightStatus.Length + 2

            $maxModelWidth = [Math]::Max(1,$statusWidth - $fixedWidth - 2)

            if ($modelStatus.Length -gt $maxModelWidth) {

                if ($maxModelWidth -gt 3) { $modelStatus = $modelStatus.Substring(0,$maxModelWidth - 3) + '...' }

                else { $modelStatus = $modelStatus.Substring(0,$maxModelWidth) }

            }

            $statusGap = $statusWidth - $leftStatus.Length - $modelStatus.Length - $rightStatus.Length - 2

            if ($statusGap -lt 1) { $statusGap = 1 }

            $topBoxLine = $leftStatus + (' ' * $statusGap) + $modelStatus + '  ' + $rightStatus

            if ($topBoxLine.Length -gt $statusWidth) { $topBoxLine = $topBoxLine.Substring(0,$statusWidth) }

            $bottomBoxLine = ''



            if ($streamedFinalResponse) {

                # The provisional header was drawn before the first response

                # chunk. Replace it with final elapsed/token stats when it is

                # still visible, then close the frame below the streamed body.

                if (-not [string]::IsNullOrWhiteSpace($webCitationText)) {

                    Write-Host $webCitationText -ForegroundColor $script:GemmaTheme.AccentMuted

                }

                if ($streamDisplayState.ShowFrame) {

                    if ($streamDisplayState.HeaderDrawn -and $streamDisplayState.HeaderTop -ge 0) {

                        try {

                            $restoreLeft = [Console]::CursorLeft

                            $restoreTop = [Console]::CursorTop

                            $headerVisible = ($streamDisplayState.HeaderTop -ge [Console]::WindowTop -and

                                $streamDisplayState.HeaderTop -lt ([Console]::WindowTop + [Console]::WindowHeight))

                            if ($headerVisible) {

                                try {

                                    [Console]::SetCursorPosition([int]$streamDisplayState.HeaderLeft,[int]$streamDisplayState.HeaderTop)

                                    Write-Host $topBoxLine.PadRight($statusWidth) -NoNewline -ForegroundColor $script:GemmaTheme.Muted

                                } finally {

                                    try { [Console]::SetCursorPosition($restoreLeft,$restoreTop) } catch {}

                                }

                            }

                        } catch {

                            # Keep the already-drawn streaming header if cursor

                            # positioning is unsupported by the active host.

                        }

                    }

                    Write-Host $bottomBoxLine -ForegroundColor $script:GemmaTheme.Muted

                }

            } elseif ($script:CommandMode) { [Console]::Out.WriteLine($reply) }

            elseif ($script:OneShot) {

                Write-Host $reply -ForegroundColor $script:GemmaTheme.Assistant

                if (-not [string]::IsNullOrWhiteSpace($webCitationText)) {

                    Write-Host $webCitationText -ForegroundColor $script:GemmaTheme.AccentMuted

                }

            } else {

                Write-Host $reply -ForegroundColor $script:GemmaTheme.Assistant

                if (-not [string]::IsNullOrWhiteSpace($webCitationText)) {

                    Write-Host $webCitationText -ForegroundColor $script:GemmaTheme.AccentMuted

                }

            }

            $modelTurn = @{ role = "model"; parts = @( @{ text = $reply } ) }

            if ($usingOpenAIResponses -and $null -ne $response.openaiOutputItems) {

                $modelTurn.openaiOutputItems = @($response.openaiOutputItems)

            }

            [void]$Contents.Add($modelTurn)

            # The model has now seen and answered about every image in this turn.
            # Drop consumed images and spill large text attachments so later
            # requests and autosaved sessions keep only a retrievable preview.
            [void](Offload-GemmaCompletedTextAttachments -History $Contents -FromIndex $turnStartCount)
            [void](Remove-GemmaConsumedImages -History $Contents -FromIndex $turnStartCount)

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

        Rollback-GemmaTurn -History $Contents -StartCount $turnStartCount

        $errMsg = $_.Exception.Message

        Write-Host "`n[API Failure]: $errMsg" -ForegroundColor Red

        if ($script:OneShot) { $script:OneShotCompleted = $true }

        # Exit only this turn; the interactive CLI remains alive.

    }

