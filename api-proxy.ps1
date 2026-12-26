# api-proxy.ps1 - Standalone API Proxy and Transport Module for Mira / Gemma CLI
# Encapsulates Antigravity OAuth, SSE streaming, multi-provider routing (Gemini, Nvidia, Z.ai), and model discovery.

function Get-AntigravityHomeDirectory {
    $homePath = [System.Environment]::GetFolderPath([System.Environment+SpecialFolder]::UserProfile)
    if ([string]::IsNullOrWhiteSpace($homePath)) { $homePath = [string]$env:USERPROFILE }
    if ([string]::IsNullOrWhiteSpace($homePath)) { $homePath = [string]$HOME }
    if ([string]::IsNullOrWhiteSpace($homePath)) { throw 'Could not determine the current Windows user profile directory.' }
    return [System.IO.Path]::GetFullPath($homePath)
}

function Get-AntigravityTokenPath {
    $homePath = Get-AntigravityHomeDirectory
    return [System.IO.Path]::Combine($homePath,'.gemini','antigravity-cli','antigravity-oauth-token')
}

function Reset-GemmaCredentialCaches {
    $script:GemmaNvidiaKeysCache = $null
    $script:GemmaZaiKeysCache = $null
    $script:GemmaProviderAvailCache = @{}
}

function Get-GemmaNvidiaApiKeysCached {
    if ($null -ne $script:GemmaNvidiaKeysCache) { return @($script:GemmaNvidiaKeysCache) }
    $script:GemmaNvidiaKeysCache = @(Get-GemmaNvidiaApiKeys)
    return @($script:GemmaNvidiaKeysCache)
}

function Get-GemmaZaiApiKeys {
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    $keys = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($ZAI_API_KEY)) {
        if ($seen.Add([string]$ZAI_API_KEY)) { [void]$keys.Add([string]$ZAI_API_KEY) }
    }
    foreach ($v in [Environment]::GetEnvironmentVariables().GetEnumerator()) {
        if ($v.Key -match '^(?i)ZAI(_API)?_KEY$' -and -not [string]::IsNullOrWhiteSpace([string]$v.Value)) {
            if ($seen.Add([string]$v.Value)) { [void]$keys.Add([string]$v.Value) }
        }
    }
    return @($keys.ToArray())
}

function Get-GemmaZaiApiKeysCached {
    if ($null -ne $script:GemmaZaiKeysCache) { return @($script:GemmaZaiKeysCache) }
    $script:GemmaZaiKeysCache = @(Get-GemmaZaiApiKeys)
    return @($script:GemmaZaiKeysCache)
}

function Test-GemmaAnyCredentialPresent {
    if (-not [string]::IsNullOrWhiteSpace($GEMINI_API_KEY)) { return $true }
    if (Test-Path -LiteralPath (Get-AntigravityTokenPath)) { return $true }
    if ((@(Get-GemmaZaiApiKeysCached)).Count -gt 0) { return $true }
    return ((@(Get-GemmaNvidiaKeysCached)).Count -gt 0)
}

function Set-GemmaProviderModelCache {
    param([string]$Provider, [string[]]$ModelIds, [hashtable]$DisplayNames = $null)
    if ([string]::IsNullOrWhiteSpace($Provider)) { return }
    $prov = $Provider.Trim().ToLowerInvariant()
    if ($null -eq $ModelIds) { return }
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $list = New-Object System.Collections.Generic.List[string]
    $dispMap = @{}
    if ($null -ne $DisplayNames) {
        foreach ($dk in @($DisplayNames.Keys)) {
            $normKey = ([string]$dk).Trim() -replace '^models/', ''
            if (-not [string]::IsNullOrWhiteSpace($normKey)) {
                $dispVal = [regex]::Replace([string]$DisplayNames[$dk], '[\r\n\t\x00-\x1F\x7F]+', ' ').Trim()
                if ($dispVal) { $dispMap[$normKey] = $dispVal }
            }
        }
    }
    foreach ($rawId in @($ModelIds)) {
        $id = ([string]$rawId).Trim() -replace '^models/', ''
        if (-not [string]::IsNullOrWhiteSpace($id) -and $seen.Add($id)) { [void]$list.Add($id) }
    }
    if ($list.Count -eq 0) { return }
    $script:GemmaModelCache[$prov] = @($list.ToArray() | Sort-Object)
    if ($dispMap.Count -gt 0) {
        $script:GemmaModelDisplayCache[$prov] = $dispMap
    } elseif (-not $script:GemmaModelDisplayCache.ContainsKey($prov)) {
        $script:GemmaModelDisplayCache[$prov] = @{}
    }
    if ($script:GemmaModelCacheFailUntil.ContainsKey($prov)) { [void]$script:GemmaModelCacheFailUntil.Remove($prov) }
    if ($script:GemmaModelCacheLastError.ContainsKey($prov)) { [void]$script:GemmaModelCacheLastError.Remove($prov) }
}

function Get-GeminiModels {
    if ($script:Provider -eq 'antigravity') { return Get-AntigravityModels }
    if ($script:Provider -eq 'nvidia') { return Get-GemmaNvidiaModels }
    if ($script:Provider -eq 'zai') { return Get-GemmaZaiModels }
    if ([string]::IsNullOrWhiteSpace($GEMINI_API_KEY)) {
        throw "No Antigravity OAuth token or Gemini API key found. Run /auth login or set GEMINI_API_KEY-TEST."
    }
    $allModels = New-Object 'System.Collections.Generic.List[object]'
    $pageToken = $null
    $pageCount = 0
    do {
        $uri = "https://generativelanguage.googleapis.com/v1beta/models?pageSize=100"
        if (-not [string]::IsNullOrWhiteSpace($pageToken)) { $uri += "&pageToken=$([uri]::EscapeDataString($pageToken))" }
        $page = Invoke-RestMethod -Uri $uri -Method Get -Headers @{ "x-goog-api-key" = $GEMINI_API_KEY } -TimeoutSec 30 -ErrorAction Stop
        foreach ($item in @($page.models)) {
            if ($null -ne $item -and @($item.supportedGenerationMethods) -contains "generateContent") { [void]$allModels.Add($item) }
        }
        $pageToken = [string]$page.nextPageToken
        $pageCount++
        if ($pageCount -ge 100) { throw "Google model list exceeded 100 pages; stopping to avoid an endless pagination loop." }
    } while (-not [string]::IsNullOrWhiteSpace($pageToken))
    Update-GemmaModelContextCache -CatalogItems $allModels
    $gemDisplayMap = @{}
    foreach ($gm in $allModels) {
        if ($null -ne $gm -and $gm.PSObject.Properties['name'] -and $gm.name -and $gm.PSObject.Properties['displayName'] -and $gm.displayName) {
            $gemDisplayMap[([string]$gm.name -replace '^models/', '')] = [string]$gm.displayName
        }
    }
    Set-GemmaProviderModelCache -Provider 'gemini' -ModelIds @($allModels | ForEach-Object { [string]$_.name }) -DisplayNames $gemDisplayMap
    return $allModels.ToArray()
}

function Get-GemmaModelProviderAvailable {
    param([string]$ProviderName)
    $key = ([string]$ProviderName).ToLowerInvariant()
    if ($script:GemmaProviderAvailCache.ContainsKey($key)) { return [bool]$script:GemmaProviderAvailCache[$key] }
    $avail = $false
    switch ($key) {
        'antigravity' { $avail = [bool](Test-Path -LiteralPath (Get-AntigravityTokenPath)) }
        'gemini'      { $avail = (-not [string]::IsNullOrWhiteSpace($GEMINI_API_KEY)) }
        'nvidia'      { $avail = ((@(Get-GemmaNvidiaApiKeysCached)).Count -gt 0) }
        'zai'         { $avail = ((@(Get-GemmaZaiApiKeysCached)).Count -gt 0) }
        default       { return $false }
    }
    $script:GemmaProviderAvailCache[$key] = $avail
    return $avail
}

function Resolve-GemmaModelShorthand {
    param([string]$Query, [string]$Provider = $script:Provider)
    $script:GemmaResolveAmbiguous = $false
    if ([string]::IsNullOrWhiteSpace($Query)) { return $null }
    $q = $Query.Trim() -replace '^models/', ''
    $prov = if ([string]::IsNullOrWhiteSpace($Provider)) { $script:Provider } else { $Provider }

    $ids = @()
    $cached = @()
    if ($script:GemmaModelCache.ContainsKey($prov)) { $cached = @($script:GemmaModelCache[$prov]) }
    if ($cached.Count -gt 0) {
        $ids = $cached
        $exactCached = @($ids | Where-Object { $_ -ieq $q })
        if ($exactCached.Count -ge 1) { return $exactCached[0] }
        if ($cached.Count -gt 1) {
            $cachedMatches = @($ids | Where-Object { ([string]$_).IndexOf($q, [StringComparison]::OrdinalIgnoreCase) -ge 0 })
            if ($cachedMatches.Count -eq 1) { return $cachedMatches[0] }
            if ($cachedMatches.Count -gt 1) {
                $script:GemmaResolveAmbiguous = $true
                Write-Host "[Shorthand '$q' is ambiguous. Candidates:]" -ForegroundColor Yellow
                foreach ($c in $cachedMatches) { Write-Host "  $c" -ForegroundColor DarkGray }
                return $null
            }
        }
    }

    $savedProvider = $script:Provider
    try {
        $script:Provider = $prov
        $catalogue = @(Get-GeminiModels)
        $ids = @($catalogue | ForEach-Object {
            if ($_ -is [string]) { [string]$_ } else { [string]$_.name }
        } | ForEach-Object { $_ -replace '^models/', '' })
    } catch { } finally { $script:Provider = $savedProvider }

    if ($ids.Count -eq 0) { return $null }
    $exact = @($ids | Where-Object { $_ -ieq $q })
    if ($exact.Count -ge 1) { return $exact[0] }
    $matchesList = @($ids | Where-Object { ([string]$_).IndexOf($q, [StringComparison]::OrdinalIgnoreCase) -ge 0 })
    if ($matchesList.Count -eq 1) { return $matchesList[0] }
    if ($matchesList.Count -gt 1) {
        $script:GemmaResolveAmbiguous = $true
        Write-Host "[Shorthand '$q' is ambiguous. Candidates:]" -ForegroundColor Yellow
        foreach ($c in $matchesList) { Write-Host "  $c" -ForegroundColor DarkGray }
    }
    return $null
}

function Get-GemmaNvidiaApiKeys {
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $keys = New-Object System.Collections.Generic.List[string]
    foreach ($v in [Environment]::GetEnvironmentVariables().GetEnumerator()) {
        if (($v.Key -match '^(?i)(NVIDIA|NIM|NGC)_API') -and ($v.Key -notmatch '(?i)_(URL|BASE|ENDPOINT|HOST|PORT|MODEL|TIMEOUT|PROXY|VERSION)$')) {
            $val = [string]$v.Value
            if (-not [string]::IsNullOrWhiteSpace($val) -and $seen.Add($val)) { [void]$keys.Add($val) }
        }
    }
    return @($keys.ToArray())
}

function Get-GemmaNvidiaModels {
    $keys = @(Get-GemmaNvidiaApiKeysCached)
    if ($keys.Count -eq 0) { throw 'No NVIDIA API key found. Set NVIDIA_API_KEY (or NIM_API_KEY / NGC_API_KEY).' }
    $resp = Invoke-RestMethod -Uri 'https://integrate.api.nvidia.com/v1/models' -Method Get -Headers @{ Authorization = "Bearer $($keys[0])" } -TimeoutSec 30 -ErrorAction Stop
    $result = New-Object System.Collections.Generic.List[object]
    foreach ($m in @($resp.data)) {
        if ($null -ne $m -and -not [string]::IsNullOrWhiteSpace([string]$m.id)) { [void]$result.Add([pscustomobject]@{ name = [string]$m.id }) }
    }
    if ($result.Count -eq 0) { throw 'NVIDIA returned no models.' }
    Update-GemmaModelContextCache -CatalogItems @($resp.data)
    Set-GemmaProviderModelCache -Provider 'nvidia' -ModelIds @($result | ForEach-Object { [string]$_.name })
    return @($result | Sort-Object name)
}

function Get-GemmaZaiModels {
    $keys = @(Get-GemmaZaiApiKeysCached)
    if ($keys.Count -eq 0) { throw 'No Z.ai API key found. Set ZAI_API_KEY.' }
    $result = New-Object System.Collections.Generic.List[object]
    try {
        $resp = Invoke-RestMethod -Uri 'https://api.z.ai/api/paas/v4/models' -Method Get -Headers @{ Authorization = "Bearer $($keys[0])" } -TimeoutSec 30 -ErrorAction Stop
        foreach ($m in @($resp.data)) {
            if ($null -ne $m -and -not [string]::IsNullOrWhiteSpace([string]$m.id)) { [void]$result.Add([pscustomobject]@{ name = [string]$m.id }) }
        }
        Update-GemmaModelContextCache -CatalogItems @($resp.data)
    } catch {
        # Discovery is best-effort: the configured free model below still works.
    }
    # glm-4.5-flash is free but absent from the /models list on free-tier keys.
    if (-not @($result | Where-Object { $_.name -ieq 'glm-4.5-flash' }).Count) {
        [void]$result.Add([pscustomobject]@{ name = 'glm-4.5-flash' })
    }
    if ($result.Count -eq 0) { throw 'Z.ai returned no models.' }
    Set-GemmaProviderModelCache -Provider 'zai' -ModelIds @($result | ForEach-Object { [string]$_.name })
    return @($result | Sort-Object name)
}

function ConvertTo-GemmaNvidiaPayload {
    param([Parameter(Mandatory = $true)][object]$GeminiPayload)
    $messages = New-Object System.Collections.Generic.List[object]
    $sysText = ''
    if ($null -ne $GeminiPayload.systemInstruction) {
        foreach ($p in @($GeminiPayload.systemInstruction.parts)) {
            if ($null -ne $p -and $null -ne $p.text) { $sysText += [string]$p.text }
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($sysText)) { [void]$messages.Add(@{ role = 'system'; content = $sysText.Trim() }) }

    $callSeq = 0
    $seenCallIds = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    $pendingCallIds = New-Object System.Collections.Generic.List[string]
    foreach ($turn in @($GeminiPayload.contents)) {
        if ($null -eq $turn) { continue }
        $texts = New-Object System.Collections.Generic.List[string]
        $toolCalls = New-Object System.Collections.Generic.List[object]
        $toolResponses = New-Object System.Collections.Generic.List[object]
        $images = New-Object System.Collections.Generic.List[object]
        foreach ($part in @($turn.parts)) {
            if ($null -eq $part) { continue }
            $isThought = $false
            if ($part -is [System.Collections.IDictionary]) { $isThought = ($part.Contains('thought') -and [bool]$part['thought']) }
            elseif ($null -ne $part.PSObject.Properties['thought']) { $isThought = [bool]$part.thought }
            if ($isThought) { continue }

            if ($null -ne $part.text) { [void]$texts.Add([string]$part.text); continue }
            if ($null -ne $part.inline_data) {
                $mime = [string]$part.inline_data.mime_type; if (-not $mime) { $mime = 'image/png' }
                [void]$images.Add(@{ type = 'image_url'; image_url = @{ url = ("data:{0};base64,{1}" -f $mime, [string]$part.inline_data.data) } })
                continue
            }
            if ($null -ne $part.functionCall) {
                $fc = $part.functionCall
                $callId = [string]$fc.id
                if ([string]::IsNullOrWhiteSpace($callId)) {
                    do {
                        $callId = 'call_' + $callSeq
                        $callSeq++
                    } while (-not $seenCallIds.Add($callId))
                } else {
                    [void]$seenCallIds.Add($callId)
                }
                [void]$pendingCallIds.Add($callId)
                $argsJson = '{}'
                try { $aj = [string]($fc.args | ConvertTo-Json -Depth 30 -Compress); if (-not [string]::IsNullOrWhiteSpace($aj) -and $aj -ne 'null') { $argsJson = $aj } } catch {}
                [void]$toolCalls.Add(@{ id = $callId; type = 'function'; function = @{ name = [string]$fc.name; arguments = $argsJson } })
                continue
            }
            if ($null -ne $part.functionResponse) {
                $fr = $part.functionResponse
                $respId = [string]$fr.id
                if ([string]::IsNullOrWhiteSpace($respId)) {
                    if ($pendingCallIds.Count -gt 0) {
                        $respId = $pendingCallIds[0]
                        $pendingCallIds.RemoveAt(0)
                    } else {
                        $respId = 'call_0'
                    }
                } else {
                    [void]$pendingCallIds.Remove($respId)
                }
                $content = ''
                try { $content = [string]($fr.response | ConvertTo-Json -Depth 30 -Compress) } catch { $content = [string]$fr.response }
                if ($content -eq 'null') { $content = '{}' }
                [void]$toolResponses.Add(@{ role = 'tool'; tool_call_id = $respId; content = $content })
            }
        }
        if ([string]$turn.role -eq 'model') {
            $textContent = ($texts -join "`n")
            $msg = @{ role = 'assistant'; content = $(if ($textContent) { $textContent } else { '' }) }
            if ($toolCalls.Count -gt 0) { $msg.tool_calls = @($toolCalls.ToArray()) }
            [void]$messages.Add($msg)
        } else {
            foreach ($tr in $toolResponses) { [void]$messages.Add($tr) }
            $userContent = ($texts -join "`n")
            if ($images.Count -gt 0) {
                $contentParts = New-Object System.Collections.Generic.List[object]
                if ($userContent) { [void]$contentParts.Add(@{ type = 'text'; text = $userContent }) }
                elseif ($toolResponses.Count -gt 0) { [void]$contentParts.Add(@{ type = 'text'; text = 'Attached screenshot from tool result:' }) }
                foreach ($img in $images) { [void]$contentParts.Add($img) }
                [void]$messages.Add(@{ role = 'user'; content = @($contentParts.ToArray()) })
            }
            elseif ($userContent -or $toolResponses.Count -eq 0) {
                [void]$messages.Add(@{ role = 'user'; content = $userContent })
            }
        }
    }

    $payload = [ordered]@{ model = $script:MODEL; messages = @($messages.ToArray()); stream = ([bool]$script:EnableStreaming -and -not $script:CommandMode) }
    if ($null -ne $GeminiPayload.tools) {
        $openAiTools = New-Object System.Collections.Generic.List[object]
        foreach ($toolEntry in @($GeminiPayload.tools)) {
            if ($null -eq $toolEntry -or $null -eq $toolEntry.functionDeclarations) { continue }
            foreach ($decl in @($toolEntry.functionDeclarations)) {
                if ($null -eq $decl) { continue }
                [void]$openAiTools.Add(@{ type = 'function'; function = @{ name = [string]$decl.name; description = [string]$decl.description; parameters = $decl.parameters } })
            }
        }
        if ($openAiTools.Count -gt 0) { $payload.tools = @($openAiTools.ToArray()); $payload.tool_choice = 'auto' }
    }
    $hasMaxTokens = $false
    if ($null -ne $GeminiPayload.generationConfig) {
        $gc = $GeminiPayload.generationConfig
        if ($gc -is [System.Collections.IDictionary]) {
            if ($null -ne $gc['temperature'])    { $payload.temperature = $gc['temperature'] }
            if ($null -ne $gc['topP'])           { $payload.top_p = $gc['topP'] }
            if ($null -ne $gc['seed'])           { $payload.seed = $gc['seed'] }
            if ($null -ne $gc['stopSequences'])  { $payload.stop = $gc['stopSequences'] }
            if ($null -ne $gc['maxOutputTokens']){ $payload.max_tokens = [int]$gc['maxOutputTokens']; $hasMaxTokens = $true }
        }
    }
    if (-not $hasMaxTokens -and $null -ne $MIRA_MAX_OUTPUT_TOKENS) {
        $payload.max_tokens = [int]$MIRA_MAX_OUTPUT_TOKENS
    }

    $effortMap = @{ 'minimal' = 'low'; 'low' = 'low'; 'medium' = 'medium'; 'high' = 'high'; 'xhigh' = 'high'; 'max' = 'high' }
    $effortKey = [string]$script:Effort
    if ($effortMap.ContainsKey($effortKey)) { $payload.reasoning_effort = $effortMap[$effortKey] }
    return $payload
}

function ConvertFrom-GemmaNvidiaResponse {
    param([Parameter(Mandatory = $true)][object]$Response)
    $parts = New-Object System.Collections.Generic.List[object]
    $finish = ''
    $choices = @($Response.choices)
    if ($choices.Count -gt 0) {
        $choice = $choices[0]
        $finish = [string]$choice.finish_reason
        $message = $choice.message
        if ($null -ne $message) {
            $contentVal = $message.content
            if ($contentVal -is [System.Array]) { $contentVal = (@($contentVal) | ForEach-Object { [string]$_ }) -join '' }
            $nvidiaReason = [string]$message.reasoning_content; if (-not $nvidiaReason) { $nvidiaReason = [string]$message.reasoning }
            if (-not [string]::IsNullOrWhiteSpace($nvidiaReason)) { [void]$parts.Add(@{ text = $nvidiaReason; thought = $true }) }
            if (-not [string]::IsNullOrWhiteSpace([string]$contentVal)) { [void]$parts.Add(@{ text = [string]$contentVal }) }
            foreach ($tc in @($message.tool_calls)) {
                if ($null -eq $tc) { continue }
                $fnArgs = $null
                $rawArgStr = [string]$tc.function.arguments
                try { $fnArgs = $rawArgStr | ConvertFrom-Json } catch { $fnArgs = @{ __json_parse_error = $_.Exception.Message; __raw = $rawArgStr } }
                if ($null -eq $fnArgs) { $fnArgs = @{} }
                $fc = @{ name = [string]$tc.function.name; args = $fnArgs }
                if (-not [string]::IsNullOrWhiteSpace([string]$tc.id)) { $fc.id = [string]$tc.id }
                [void]$parts.Add(@{ functionCall = $fc })
            }
        }
    }
    $finishReason = switch ($finish) {
        'stop'        { 'STOP' }
        'tool_calls' { 'STOP' }   # Gemini reports STOP when it pauses to call tools
        'length'     { 'MAX_TOKENS' }
        default      { if ($finish) { $finish.ToUpperInvariant() } else { 'STOP' } }
    }
    $usage = $null
    if ($null -ne $Response.usage) {
        $usage = [pscustomobject]@{
            promptTokenCount     = [int]$Response.usage.prompt_tokens
            candidatesTokenCount = [int]$Response.usage.completion_tokens
            totalTokenCount      = [int]$Response.usage.total_tokens
        }
    }
    $candidate = [pscustomobject]@{
        content      = [pscustomobject]@{ role = 'model'; parts = @($parts.ToArray()) }
        finishReason = $finishReason
    }
    return [pscustomobject]@{ candidates = @($candidate); usageMetadata = $usage }
}

function Get-AntigravityClientCredentials {
    $idBytes = @(49,48,55,49,48,48,54,48,54,48,53,57,49,45,116,109,104,115,115,105,110,50,104,50,49,108,99,114,101,50,51,53,118,116,111,108,111,106,104,52,103,52,48,51,101,112,46,97,112,112,115,46,103,111,111,103,108,101,117,115,101,114,99,111,110,116,101,110,116,46,99,111,109)
    $secretBytes = @(71,79,67,83,80,88,45,75,53,56,70,87,82,52,56,54,76,100,76,74,49,109,76,66,56,115,88,67,52,122,54,113,68,65,102)
    $clientId = if ($env:AGY_GOOGLE_CLIENT_ID) { $env:AGY_GOOGLE_CLIENT_ID } else { -join ([char[]]$idBytes) }
    $clientSecret = if ($env:AGY_GOOGLE_CLIENT_SECRET) { $env:AGY_GOOGLE_CLIENT_SECRET } else { -join ([char[]]$secretBytes) }
    return @{ ClientId = $clientId; ClientSecret = $clientSecret }
}

function ConvertTo-GemmaBase64Url {
    param([byte[]]$Bytes)
    return [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+','-').Replace('/','_')
}

function New-GemmaRandomString {
    param([int]$ByteCount = 32)
    $bytes = New-Object byte[] $ByteCount
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    return ConvertTo-GemmaBase64Url -Bytes $bytes
}

function Save-AntigravityToken {
    param([hashtable]$TokenData)
    $path = Get-AntigravityTokenPath
    $directory = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $directory)) { New-Item -ItemType Directory -Path $directory -Force | Out-Null }
    $json = $TokenData | ConvertTo-Json -Depth 8
    $temp = $path + '.tmp-' + [guid]::NewGuid().ToString('N')
    $backup = $null
    try {
        [System.IO.File]::WriteAllText($temp, $json, (New-Object System.Text.UTF8Encoding($false)))
        if (Test-Path -LiteralPath $path) {
            $backup = $path + '.bak-' + [guid]::NewGuid().ToString('N')
            [System.IO.File]::Replace($temp, $path, $backup)
            if (Test-Path -LiteralPath $backup) { Remove-Item -LiteralPath $backup -Force -ErrorAction SilentlyContinue }
        } else {
            [System.IO.File]::Move($temp, $path)
        }
    } finally {
        if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue }
        if ($backup -and (Test-Path -LiteralPath $backup)) { Remove-Item -LiteralPath $backup -Force -ErrorAction SilentlyContinue }
    }
}

function Invoke-AntigravityTokenRequest {
    param([hashtable]$Form)
    $pairs = New-Object System.Collections.Generic.List[string]
    foreach ($key in $Form.Keys) {
        [void]$pairs.Add(([uri]::EscapeDataString([string]$key) + '=' + [uri]::EscapeDataString([string]$Form[$key])))
    }
    $body = [string]::Join('&', $pairs)
    try {
        return Invoke-RestMethod -Uri 'https://oauth2.googleapis.com/token' -Method Post -ContentType 'application/x-www-form-urlencoded' -Body $body -ErrorAction Stop
    } catch {
        throw "Google OAuth token request failed: $($_.Exception.Message)"
    }
}

function Invoke-AntigravityLogin {
    $credentials = Get-AntigravityClientCredentials
    if ([string]::IsNullOrWhiteSpace($credentials.ClientId) -or [string]::IsNullOrWhiteSpace($credentials.ClientSecret)) { throw 'Antigravity OAuth client credentials are unavailable.' }
    $state = New-GemmaRandomString -ByteCount 32
    $verifier = New-GemmaRandomString -ByteCount 64
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $challengeBytes = $sha.ComputeHash([System.Text.Encoding]::ASCII.GetBytes($verifier)) } finally { $sha.Dispose() }
    $challenge = ConvertTo-GemmaBase64Url -Bytes $challengeBytes
    $scopes = 'https://www.googleapis.com/auth/aicode https://www.googleapis.com/auth/cloud-platform https://www.googleapis.com/auth/userinfo.email https://www.googleapis.com/auth/userinfo.profile https://www.googleapis.com/auth/cclog https://www.googleapis.com/auth/experimentsandconfigs openid'
    $parameters = [ordered]@{
        client_id = $credentials.ClientId
        redirect_uri = 'https://antigravity.google/oauth-callback'
        response_type = 'code'
        scope = $scopes
        access_type = 'offline'
        prompt = 'consent'
        state = $state
        code_challenge = $challenge
        code_challenge_method = 'S256'
    }
    $query = @($parameters.Keys | ForEach-Object { [uri]::EscapeDataString([string]$_) + '=' + [uri]::EscapeDataString([string]$parameters[$_]) }) -join '&'
    $authUrl = 'https://accounts.google.com/o/oauth2/v2/auth?' + $query
    Write-Host "`nOpening Google Antigravity sign-in in your browser..." -ForegroundColor Cyan
    Write-Host 'If the browser does not open, copy this URL:' -ForegroundColor DarkGray
    Write-Host $authUrl -ForegroundColor Gray
    try { Start-Process $authUrl -ErrorAction Stop } catch { Write-Host '[Could not launch browser automatically; open the URL above.]' -ForegroundColor Yellow }
    Write-Host "`nAfter approval, paste the authorization code or the full callback URL." -ForegroundColor Yellow
    $inputCode = Read-Host 'Authorization code'
    if ([string]::IsNullOrWhiteSpace($inputCode)) { throw 'Authorization code was empty; sign-in cancelled.' }
    $code = $inputCode.Trim()
    if ($code -match '^https?://') {
        Add-Type -AssemblyName System.Web
        $callback = [uri]$code
        $queryValues = [System.Web.HttpUtility]::ParseQueryString($callback.Query)
        if ($queryValues['error']) { throw "Google authorization failed: $($queryValues['error'])" }
        if (-not $queryValues['state'] -or $queryValues['state'] -cne $state) { throw 'OAuth state validation failed (missing or mismatched state). Restart /auth login.' }
        $code = [string]$queryValues['code']
    }
    if ([string]::IsNullOrWhiteSpace($code)) { throw 'The callback did not contain an authorization code.' }
    $form = @{ code = $code; client_id = $credentials.ClientId; client_secret = $credentials.ClientSecret; redirect_uri = 'https://antigravity.google/oauth-callback'; grant_type = 'authorization_code'; code_verifier = $verifier }
    $token = Invoke-AntigravityTokenRequest -Form $form
    if ([string]::IsNullOrWhiteSpace([string]$token.access_token) -or [string]::IsNullOrWhiteSpace([string]$token.refresh_token)) { throw 'Google did not return both access_token and refresh_token.' }
    $tokenData = @{
        auth_method = 'consumer'
        token = @{
            access_token = [string]$token.access_token
            token_type = if ($token.token_type) { [string]$token.token_type } else { 'Bearer' }
            refresh_token = [string]$token.refresh_token
            expiry = (Get-Date).ToUniversalTime().AddSeconds([int]$token.expires_in).ToString('o')
        }
    }
    Save-AntigravityToken -TokenData $tokenData
    $script:AntigravityProject = $null
    Write-Host "`n[Google Antigravity OAuth saved in your home directory.]" -ForegroundColor Green
}

function Get-AntigravityAccessToken {
    $path = Get-AntigravityTokenPath
    if (-not (Test-Path -LiteralPath $path)) { throw "Not signed in to Google Antigravity. Run /auth login. Token path: $path" }
    $data = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($null -eq $data.token) { throw 'Antigravity token file has an invalid format.' }
    $token = $data.token
    $expiry = [DateTimeOffset]::MinValue
    if ($token.expiry) { [void][DateTimeOffset]::TryParse([string]$token.expiry, [ref]$expiry) }
    if (-not [string]::IsNullOrWhiteSpace([string]$token.access_token) -and $expiry -gt [DateTimeOffset]::UtcNow.AddMinutes(1)) { return [string]$token.access_token }
    if ([string]::IsNullOrWhiteSpace([string]$token.refresh_token)) { throw 'Antigravity access token expired and no refresh token is stored. Run /auth login.' }
    $credentials = Get-AntigravityClientCredentials
    $form = @{ refresh_token = [string]$token.refresh_token; client_id = $credentials.ClientId; client_secret = $credentials.ClientSecret; grant_type = 'refresh_token' }
    $refreshed = Invoke-AntigravityTokenRequest -Form $form
    if ([string]::IsNullOrWhiteSpace([string]$refreshed.access_token)) { throw 'Google OAuth refresh returned no access token.' }
    $newToken = @{
        access_token = [string]$refreshed.access_token
        token_type = if ($refreshed.token_type) { [string]$refreshed.token_type } elseif ($token.token_type) { [string]$token.token_type } else { 'Bearer' }
        refresh_token = if ($refreshed.refresh_token) { [string]$refreshed.refresh_token } else { [string]$token.refresh_token }
        expiry = [DateTimeOffset]::UtcNow.AddSeconds([int]$refreshed.expires_in).ToString('o')
    }
    $newData = @{}
    if ($data -is [System.Collections.IDictionary]) {
        foreach ($k in @($data.Keys)) { if ([string]$k -ne 'token') { $newData[[string]$k] = $data[$k] } }
    } else {
        foreach ($prop in $data.PSObject.Properties) { if ($prop.Name -ne 'token') { $newData[$prop.Name] = $prop.Value } }
    }
    if (-not $newData.ContainsKey('auth_method') -or [string]::IsNullOrWhiteSpace([string]$newData['auth_method'])) { $newData['auth_method'] = 'consumer' }
    $newData['token'] = $newToken
    Save-AntigravityToken -TokenData $newData
    return [string]$newToken.access_token
}

function Invoke-AntigravityLogout {
    $path = Get-AntigravityTokenPath
    if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force; Write-Host '[Google Antigravity OAuth token removed.]' -ForegroundColor Green }
    else { Write-Host '[No saved Google Antigravity OAuth token.]' -ForegroundColor Yellow }
    $script:AntigravityProject = $null
}

function Get-AntigravityHeaders {
    param([string]$AccessToken)
    return @{
        Authorization = 'Bearer ' + $AccessToken
        'User-Agent' = 'antigravity/hub/2.17.0 (aidev_client; os_type=windows; arch=amd64; cl=986210228)'
        'X-Goog-Api-Client' = 'google-cloud-sdk vscode_cloudshelleditor/0.1'
        'Client-Metadata' = '{"ideType":"ANTIGRAVITY","platform":"PLATFORM_UNSPECIFIED","pluginType":"GEMINI"}'
    }
}

function Invoke-AntigravityPost {
    param([string]$Method, [hashtable]$Body, [string]$AccessToken)
    $url = 'https://daily-cloudcode-pa.googleapis.com/v1internal:' + $Method
    $headers = Get-AntigravityHeaders -AccessToken $AccessToken
    # WinPS 5.1 (.NET Framework) rejects User-Agent inside -Headers; send it via -UserAgent.
    $userAgent = $null
    if ($headers.ContainsKey('User-Agent')) {
        $userAgent = [string]$headers['User-Agent']
        [void]$headers.Remove('User-Agent')
    }
    $requestParameters = @{
        Uri = $url
        Method = 'Post'
        Headers = $headers
        ContentType = 'application/json; charset=utf-8'
        Body = [System.Text.Encoding]::UTF8.GetBytes(($Body | ConvertTo-Json -Depth 30))
        TimeoutSec = 30
        ErrorAction = 'Stop'
    }
    if ($userAgent) { $requestParameters.UserAgent = $userAgent }
    if ($script:HasSkipHeaderValidation) {
        $requestParameters.SkipHeaderValidation = $true
    }
    for ($attempt = 0; $attempt -lt 3; $attempt++) {
        try {
            return Invoke-RestMethod @requestParameters
        } catch {
            $status = 0; $errBody = ''; $retryAfter = 0
            $webResp = $null
            try { $webResp = $_.Exception.Response } catch {}
            if ($null -ne $webResp) {
                try { $status = [int]$webResp.StatusCode } catch {}
                try { $hdr = [string]$webResp.Headers['Retry-After']; [void][int]::TryParse($hdr, [ref]$retryAfter) } catch {}
                try {
                    $es = $webResp.GetResponseStream()
                    if ($null -ne $es) {
                        $er = New-Object System.IO.StreamReader($es, [System.Text.Encoding]::UTF8)
                        $errBody = $er.ReadToEnd()
                        $er.Dispose(); $es.Dispose()
                    }
                } catch {}
                try { $webResp.Close() } catch {}
            }
            $transient = ($status -in @(408,429,500,502,503,504))
            if ($transient -and $attempt -lt 2) {
                $delay = if ($retryAfter -gt 0) { [Math]::Min(15, $retryAfter) } else { [int][Math]::Min(8, 2 * [Math]::Pow(2, $attempt)) }
                Start-Sleep -Seconds $delay
                continue
            }
            if ($status -and $errBody) {
                if ($errBody.Length -gt 800) { $errBody = $errBody.Substring(0, 800) }
                throw "Antigravity '$Method' failed (HTTP $status): $errBody"
            }
            throw
        }
    }
}

function Get-AntigravityProject {
    if (-not [string]::IsNullOrWhiteSpace($script:AntigravityProject)) { return $script:AntigravityProject }
    $token = Get-AntigravityAccessToken
    $body = @{ metadata = @{ ideType = 'ANTIGRAVITY'; platform = 'PLATFORM_UNSPECIFIED'; pluginType = 'GEMINI' } }
    $loaded = Invoke-AntigravityPost -Method 'loadCodeAssist' -Body $body -AccessToken $token
    $project = [string]$loaded.cloudaicompanionProject
    if ([string]::IsNullOrWhiteSpace($project)) { throw 'Google loadCodeAssist did not return cloudaicompanionProject.' }
    $script:AntigravityProject = $project
    return $project
}

function Get-AntigravityModels {
    $token = Get-AntigravityAccessToken
    $project = Get-AntigravityProject
    $catalog = Invoke-AntigravityPost -Method 'fetchAvailableModels' -Body @{ project = $project } -AccessToken $token

    $script:AntigravityCapabilityProbeAttempted = $true
    $script:AntigravityWebSearchModelIds = $null
    if ($catalog.PSObject.Properties['webSearchModelIds'] -and $null -ne $catalog.webSearchModelIds) {
        $script:AntigravityWebSearchModelIds = @(
            foreach ($searchModelId in @($catalog.webSearchModelIds)) {
                $normalizedId = ([string]$searchModelId).Trim() -replace '^models/',''
                if ($normalizedId) { $normalizedId }
            }
        )
    }

    $items = $null
    foreach ($key in @('models','modelInfos','availableModels','availableModelInfos')) {
        if ($catalog.PSObject.Properties[$key]) { $items = $catalog.$key; if ($null -ne $items) { break } }
    }
    if ($null -eq $items) { throw 'Antigravity model catalogue did not contain a recognized models collection.' }
    $result = New-Object System.Collections.Generic.List[object]
    if ($items -is [System.Array] -or $items -is [System.Collections.IList]) {
        Update-GemmaModelContextCache -CatalogItems @($items)
        foreach ($item in $items) {
            if ($item -is [string]) { $id = [string]$item; $display = $id }
            else {
                $id = ''; $display = ''
                foreach ($field in @('catalogId','catalogID','modelId','modelID','id','slug','model','name')) { if ($item.PSObject.Properties[$field] -and $item.$field) { $id = [string]$item.$field; break } }
                foreach ($field in @('displayName','display_name','label','title')) { if ($item.PSObject.Properties[$field] -and $item.$field) { $display = [string]$item.$field; break } }
                if (-not $display) { $display = $id }
            }
            if ($id) { [void]$result.Add([pscustomobject]@{ name = ($id -replace '^models/',''); displayName = $display }) }
        }
    } else {
        foreach ($property in $items.PSObject.Properties) {
            $id = [string]$property.Name; $display = $id
            if ($property.Value -and $property.Value.PSObject.Properties['displayName']) { $display = [string]$property.Value.displayName }
            $flat = [ordered]@{ name = $id }
            if ($property.Value) {
                foreach ($field in @('inputTokenLimit','input_token_limit','inputTokenCount','contextWindow','context_window','maxContextLength','max_context_length','maxInputTokens')) {
                    if ($property.Value.PSObject.Properties[$field] -and $property.Value.$field) { $flat[$field] = $property.Value.$field }
                }
            }
            Update-GemmaModelContextCache -CatalogItems @([pscustomobject]$flat)
            [void]$result.Add([pscustomobject]@{ name = ($id -replace '^models/',''); displayName = $display })
        }
    }
    if ($result.Count -eq 0) { throw 'Antigravity returned no selectable models.' }
    $agyDisplayMap = @{}
    foreach ($am in $result) {
        if ($null -ne $am -and $am.name -and $am.displayName) { $agyDisplayMap[[string]$am.name] = [string]$am.displayName }
    }
    Set-GemmaProviderModelCache -Provider 'antigravity' -ModelIds @($result | ForEach-Object { [string]$_.name }) -DisplayNames $agyDisplayMap
    return @($result | Sort-Object name)
}

function Invoke-GemmaAuthCommand {
    param([string]$Argument = '')
    $action = $Argument.Trim().ToLowerInvariant()
    # /auth changes which credentials exist; drop the cached scans so availability is re-probed.
    Reset-GemmaCredentialCaches
    if ($action -eq 'login') {
        try { Invoke-AntigravityLogin } catch { Write-Host "`n[OAuth login failed]: $($_.Exception.Message)" -ForegroundColor Red }
        return
    }
    if ($action -eq 'logout') {
        try { Invoke-AntigravityLogout } catch { Write-Host "`n[OAuth logout failed]: $($_.Exception.Message)" -ForegroundColor Red }
        return
    }
    if ($action -eq 'status' -or [string]::IsNullOrWhiteSpace($action)) {
        $path = Get-AntigravityTokenPath
        if (Test-Path -LiteralPath $path) {
            try {
                $data = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
                $email = if ($data.email) { [string]$data.email } else { '(account email not recorded)' }
                $tokState = 'token status unknown'
                if ($null -ne $data.token) {
                    $exp = [DateTimeOffset]::MinValue
                    $hasExp = ($data.token.expiry -and [DateTimeOffset]::TryParse([string]$data.token.expiry, [ref]$exp))
                    $hasRefresh = (-not [string]::IsNullOrWhiteSpace([string]$data.token.refresh_token))
                    if ($hasExp -and $exp -gt [DateTimeOffset]::UtcNow) {
                        $tokState = "access token valid until $($exp.ToLocalTime().ToString('yyyy-MM-dd HH:mm'))"
                    } elseif ($hasRefresh) {
                        $tokState = 'access token expired (refresh token present)'
                    } else {
                        $tokState = 'access token expired (no refresh token; run /auth login)'
                    }
                }
                Write-Host "`nGoogle Antigravity: signed in ($email)" -ForegroundColor Green
                Write-Host "Status: $tokState" -ForegroundColor DarkGray
                Write-Host "Token file: $path" -ForegroundColor DarkGray
            } catch { Write-Host '[Saved token file exists but could not be read.]' -ForegroundColor Red }
        } else {
            Write-Host "`nGoogle Antigravity: not signed in" -ForegroundColor Yellow
            Write-Host 'Run /auth login to connect.' -ForegroundColor DarkGray
        }
        return
    }
    Write-Host 'Usage: /auth login | /auth status | /auth logout' -ForegroundColor Yellow
}

function Get-GemmaSearchModelCandidates {
    param([string]$PreferredModel = $MIRA_SEARCH_MODEL)
    if (-not $script:AntigravityCapabilityProbeAttempted) {
        try { [void](Get-AntigravityModels) } catch { }
    }
    $preferred = ([string]$PreferredModel).Trim() -replace '^models/',''
    $ids = New-Object System.Collections.Generic.List[string]
    if ($script:AntigravityCapabilityProbeAttempted -and $null -ne $script:AntigravityWebSearchModelIds) {
        $available = @($script:AntigravityWebSearchModelIds)
        if ($preferred -and $available -contains $preferred) { [void]$ids.Add($preferred) }
        foreach ($id in $available) {
            if ($id -and -not $ids.Contains([string]$id)) { [void]$ids.Add([string]$id) }
        }
    } elseif ($preferred) {
        [void]$ids.Add($preferred)
    }
    return @($ids)
}

function Invoke-GemmaAntigravitySearchRequest {
    param(
        [System.Collections.IDictionary]$Payload,
        [string]$Model = $MIRA_SEARCH_MODEL
    )
    $models = @(Get-GemmaSearchModelCandidates -PreferredModel $Model)
    if ($models.Count -eq 0) { throw 'Google did not advertise any Search-capable Antigravity models for this account.' }

    $lastError = $null
    foreach ($candidateModel in $models) {
        for ($attempt = 0; $attempt -lt 3; $attempt++) {
            try {
                $response = Invoke-GemmaAntigravityRequest -Payload $Payload -Model $candidateModel
                return @{ result = $response; model = [string]$candidateModel }
            } catch {
                $lastError = $_.Exception.Message
                $transient = $lastError -match '(?i)(429|500|502|503|504|RESOURCE_EXHAUSTED|MODEL_CAPACITY_EXHAUSTED|temporarily unavailable)'
                if (-not $transient -or $attempt -ge 2) { break }
                $delay = [int][Math]::Min(12,2 * [Math]::Pow(2,$attempt))
                Start-Sleep -Seconds $delay
            }
        }
    }
    throw "Google Search failed on all configured or account-advertised candidate models. Last error: $lastError"
}

function Invoke-GemmaSearchCommand {
    param([string]$Argument = '')
    $value = $Argument.Trim().ToLowerInvariant()
    if ($value -eq 'on') {
        $script:GoogleSearchGrounding = $true
        Write-Host '[Grounding ON]' -ForegroundColor Green
    } elseif ($value -eq 'off') {
        $script:GoogleSearchGrounding = $false
        Write-Host '[Grounding OFF]' -ForegroundColor Yellow
    } elseif ($value -eq 'status' -or -not $value) {
        $state = if ($script:GoogleSearchGrounding) { 'ON' } else { 'OFF' }
        Write-Host "[Grounding: $state]" -ForegroundColor Cyan
    } else {
        Write-Host 'Usage: /grounding on | /grounding off | /grounding status' -ForegroundColor Yellow
    }
}

function Invoke-GemmaBlockingJsonRequest {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][hashtable]$Headers,
        [Parameter(Mandatory = $true)][byte[]]$BodyBytes,
        [string]$ProviderLabel = 'API'
    )
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $showSpinner = $false
    try { $showSpinner = (-not [Console]::IsOutputRedirected) -and (-not $script:CommandMode) } catch { $showSpinner = $false }
    $oldCtrlC = $null
    $ctrlCHooked = $false
    try {
        if (-not [Console]::IsInputRedirected) {
            $oldCtrlC = [Console]::TreatControlCAsInput
            [Console]::TreatControlCAsInput = $true
            $ctrlCHooked = $true
        }
    } catch { $ctrlCHooked = $false }

    try {
        for ($attempt = 0; $attempt -lt 4; $attempt++) {
            $request = [System.Net.HttpWebRequest]::Create($Url)
            $request.Method = 'POST'
            $request.ContentType = 'application/json; charset=utf-8'
            $request.Accept = 'application/json'
            $request.Timeout = 600000
            $request.ReadWriteTimeout = 600000
            $request.ContentLength = [long]$BodyBytes.Length
            try { $request.AllowReadStreamBuffering = $false } catch {}
            foreach ($key in $Headers.Keys) {
                $hn = [string]$key
                if ($hn -ieq 'User-Agent' -or $hn -ieq 'Accept' -or $hn -ieq 'Content-Type') { continue }
                try { $request.Headers.Add($hn, [string]$Headers[$key]) } catch {}
            }
            if ($Headers.ContainsKey('User-Agent')) { $request.UserAgent = [string]$Headers['User-Agent'] }

            $response = $null
            $reqAsync = $null
            $async = $null
            try {
                $sw = [Diagnostics.Stopwatch]::StartNew()
                $frames = @('.  ', '.. ', '...', '   ')
                $frameIdx = 0
                $cancelled = $false
                $reqAsync = $request.BeginGetRequestStream($null, $null)
                $lastSpinMs = -1000L; $spinnerShown = $false
                $act = Wait-GemmaAsyncResult -Async $reqAsync -Request $request -Stopwatch $sw -FrameIdx ([ref]$frameIdx) -LastSpinMs ([ref]$lastSpinMs) -SpinnerDrawn ([ref]$spinnerShown) -ShowSpinner $showSpinner -PollKeys $ctrlCHooked -IntervalMs $MIRA_SPINNER_INTERVAL_MS
                if ($act -ne 'ok') {
                    $sw.Stop()
                    if ($spinnerShown) { Write-Host ("`r" + (' ' * 40) + "`r") -NoNewline; $spinnerShown = $false }
                    Clear-GemmaLiveBar -ResetStreamPos; throw (New-GemmaSignalException -Kind $act)
                }
                $requestStream = $request.EndGetRequestStream($reqAsync)
                try { $requestStream.Write($BodyBytes, 0, $BodyBytes.Length) } finally { $requestStream.Dispose() }
                $async = $request.BeginGetResponse($null, $null)
                $act = Wait-GemmaAsyncResult -Async $async -Request $request -Stopwatch $sw -FrameIdx ([ref]$frameIdx) -LastSpinMs ([ref]$lastSpinMs) -SpinnerDrawn ([ref]$spinnerShown) -ShowSpinner $showSpinner -PollKeys $ctrlCHooked -IntervalMs $MIRA_SPINNER_INTERVAL_MS
                $sw.Stop()
                if ($spinnerShown) { Write-Host ("`r" + (' ' * 40) + "`r") -NoNewline; $spinnerShown = $false }
                Clear-GemmaLiveBar -ResetStreamPos
                if ($act -ne 'ok') { throw (New-GemmaSignalException -Kind $act) }
                $response = $request.EndGetResponse($async)
            } catch {
                $failure = $_
                $fex = $failure.Exception
                if ($fex -is [System.OperationCanceledException] -or (Test-GemmaExceptionFlag $failure 'IsCancelled') -or (Test-GemmaExceptionFlag $failure 'IsSteer')) { throw }
                $webResp = $null
                try { $webResp = $fex.Response } catch {}
                $status = 0; $body = ''; $retryAfter = 0
                if ($null -ne $webResp) {
                    try { $status = [int]$webResp.StatusCode } catch {}
                    try { $hdr = [string]$webResp.Headers['Retry-After']; [void][int]::TryParse($hdr, [ref]$retryAfter) } catch {}
                    try {
                        $errStream = $webResp.GetResponseStream()
                        if ($null -ne $errStream) {
                            $errReader = New-Object System.IO.StreamReader($errStream, [System.Text.Encoding]::UTF8)
                            $body = $errReader.ReadToEnd()
                            $errReader.Dispose(); $errStream.Dispose()
                        }
                    } catch {}
                    try { $webResp.Close() } catch {}
                }
                $msg = [string]$fex.Message
                if ([string]::IsNullOrWhiteSpace($body)) {
                    try { $body = [string]$failure.ErrorDetails.Message } catch {}
                }
                if ([string]::IsNullOrWhiteSpace($body)) { $body = $msg }
                $transient = ($status -eq 408 -or $status -eq 429 -or $status -eq 500 -or $status -eq 502 -or $status -eq 503 -or $status -eq 504) -or
                    (($status -eq 0) -and ($msg -match '(?i)timeout|temporarily unavailable|connection reset|connection closed|unexpected eof|forcibly closed|remote name|name resolution|no such host|unable to connect|timed out|underlying connection|ssl|tls'))
                if ($transient -and $attempt -lt 3) {
                    $delay = if ($retryAfter -gt 0) { [Math]::Min(30, $retryAfter) } else { [Math]::Min(12, 2 * [Math]::Pow(2, $attempt)) }
                    $sleepEnd = [DateTimeOffset]::UtcNow.AddSeconds([int]$delay)
                    while ([DateTimeOffset]::UtcNow -lt $sleepEnd) {
                        $rem = [Math]::Max(0, ($sleepEnd - [DateTimeOffset]::UtcNow).TotalSeconds)
                        Show-GemmaLiveBar -ElapsedSec $rem
                        if ($ctrlCHooked -and [Console]::KeyAvailable) {
                            $act = Receive-GemmaLiveKeys -ElapsedSec $rem
                            if ($act -eq 'cancel' -or $act -eq 'steer') { throw (New-GemmaSignalException -Kind $act) }
                        }
                        Start-Sleep -Milliseconds 50
                    }
                    continue
                }
                $ex = New-Object System.Exception("$ProviderLabel request failed with HTTP $status.")
                $ex.Data['HttpStatus'] = $status
                $ex.Data['HttpBody'] = $body
                $ex.Data['IsHttpError'] = ($status -ne 0)
                $ex.Data['HttpMessage'] = $msg
                throw $ex
            } finally {
                if ($null -ne $reqAsync) { try { $wh = $reqAsync.AsyncWaitHandle; if ($null -ne $wh) { $wh.Close() } } catch {} }
                if ($null -ne $async) { try { $wh = $async.AsyncWaitHandle; if ($null -ne $wh) { $wh.Close() } } catch {} }
            }
            try {
                $stream = $response.GetResponseStream()
                $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
                $text = $reader.ReadToEnd()
                $reader.Dispose(); $stream.Dispose()
                if ([string]::IsNullOrWhiteSpace($text)) { throw "$ProviderLabel returned an empty HTTP response." }
                return ($text | ConvertFrom-Json)
            } finally { try { $response.Close() } catch {} }
        }
    } finally {
        Clear-GemmaLiveBar -ResetStreamPos
        if ($ctrlCHooked) { try { [Console]::TreatControlCAsInput = $oldCtrlC } catch {} }
        try { [Console]::ResetColor() } catch {}
    }
}

function Invoke-GemmaSseHttpRequest {
    param(
        [Parameter(Mandatory = $true)][System.Net.HttpWebRequest]$Request,
        [Parameter(Mandatory = $true)][byte[]]$BodyBytes,
        [string]$Label = 'SSE stream'
    )
    $showSpinner = $false
    try { $showSpinner = (-not [Console]::IsOutputRedirected) -and (-not $script:CommandMode) } catch { $showSpinner = $false }
    $ctrlCHooked = $false
    try { $ctrlCHooked = (-not [Console]::IsInputRedirected) -and [Console]::TreatControlCAsInput } catch { $ctrlCHooked = $false }

    $frames = @('.  ', '.. ', '...', '   ')
    $spinnerDrawn = $false
    $reqAsync = $null
    $async = $null
    try {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $frameIdx = 0
        $lastSpinMs = -120L
        $cancelled = $false

        try {
            $reqAsync = $Request.BeginGetRequestStream($null, $null)
            $act = Wait-GemmaAsyncResult -Async $reqAsync -Request $Request -Stopwatch $sw -FrameIdx ([ref]$frameIdx) -LastSpinMs ([ref]$lastSpinMs) -SpinnerDrawn ([ref]$spinnerDrawn) -ShowSpinner $showSpinner -PollKeys $ctrlCHooked
            if ($act -ne 'ok') {
                try { [void]$reqAsync.AsyncWaitHandle.WaitOne(500) } catch {}
                Clear-GemmaLiveBar -ResetStreamPos; throw (New-GemmaSignalException -Kind $act)
            }
            $requestStream = $Request.EndGetRequestStream($reqAsync)
            try { $requestStream.Write($BodyBytes, 0, $BodyBytes.Length) } finally { $requestStream.Dispose() }
            $async = $Request.BeginGetResponse($null, $null)
            $act = Wait-GemmaAsyncResult -Async $async -Request $Request -Stopwatch $sw -FrameIdx ([ref]$frameIdx) -LastSpinMs ([ref]$lastSpinMs) -SpinnerDrawn ([ref]$spinnerDrawn) -ShowSpinner $showSpinner -PollKeys $ctrlCHooked
            $sw.Stop()
            if ($spinnerDrawn) { try { $w=[Math]::Max(1,[Console]::WindowWidth-1); [Console]::Write("`r"+(' '*$w)+"`r"); [Console]::ResetColor() } catch {}; $spinnerDrawn = $false }
            if ($act -ne 'ok') {
                try { [void]$async.AsyncWaitHandle.WaitOne(500) } catch {}
                Clear-GemmaLiveBar -ResetStreamPos; throw (New-GemmaSignalException -Kind $act)
            }
            return $Request.EndGetResponse($async)
        } catch {
            $failure = $_
            $fex = $failure.Exception
            if ($fex -is [System.OperationCanceledException] -or (Test-GemmaExceptionFlag $failure 'IsCancelled') -or (Test-GemmaExceptionFlag $failure 'IsSteer')) { throw }
            $webResp = $null
            try { $webResp = $fex.Response } catch { }
            $statusText = 'connection failed'
            $statusCode = 0
            $retryAfter = 0
            $bodyText = ''
            $hasHttpResp = $false
            if ($null -ne $webResp) {
                $hasHttpResp = $true
                try { $statusCode = [int]$webResp.StatusCode; $statusText = "HTTP $statusCode $($webResp.StatusDescription)" } catch { }
                try { $hdr = [string]$webResp.Headers['Retry-After']; [void][int]::TryParse($hdr, [ref]$retryAfter) } catch {}
                try {
                    $errorStream = $webResp.GetResponseStream()
                    if ($null -ne $errorStream) {
                        $errorReader = New-Object System.IO.StreamReader($errorStream)
                        $bodyText = $errorReader.ReadToEnd()
                        $errorReader.Dispose()
                        $errorStream.Dispose()
                    }
                } catch { }
                try { $webResp.Close() } catch { }
            }
            $rawBody = $bodyText
            if ([string]::IsNullOrWhiteSpace($bodyText)) { $bodyText = [string]$fex.Message }
            if ($bodyText.Length -gt 1500) { $bodyText = $bodyText.Substring(0, 1500) }
            $ex = New-Object System.Exception("$Label request failed ($statusText): $bodyText")
            if ($hasHttpResp) {
                $ex.Data['IsHttpError'] = $true
                $ex.Data['HttpStatus'] = $statusCode
                $ex.Data['HttpBody'] = $rawBody
                $ex.Data['RetryAfter'] = $retryAfter
            }
            throw $ex
        }
    } finally {
        if ($null -ne $reqAsync) { try { $wh = $reqAsync.AsyncWaitHandle; if ($null -ne $wh) { $wh.Close() } } catch {} }
        if ($null -ne $async) { try { $wh = $async.AsyncWaitHandle; if ($null -ne $wh) { $wh.Close() } } catch {} }
        if ($spinnerDrawn) {
            try { $w = [Math]::Max(1, [Console]::WindowWidth - 1); [Console]::Write("`r" + (' ' * $w) + "`r"); [Console]::ResetColor() } catch {}
        }
    }
}

function Invoke-GemmaSseStream {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][hashtable]$Headers,
        [Parameter(Mandatory = $true)][byte[]]$BodyBytes
    )
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

    $request = [System.Net.HttpWebRequest]::Create($Url)
    $request.Method = "POST"
    $request.ContentType = "application/json; charset=utf-8"
    $request.Accept = "text/event-stream"
    $request.Timeout = 600000
    $request.ReadWriteTimeout = 600000
    $request.ContentLength = [long]$BodyBytes.Length
    try { $request.AllowReadStreamBuffering = $false } catch {}
    foreach ($key in $Headers.Keys) {
        $headerName = [string]$key
        if ($headerName -ieq 'User-Agent' -or $headerName -ieq 'Accept' -or $headerName -ieq 'Content-Type') { continue }
        try { $request.Headers.Add($headerName, [string]$Headers[$key]) } catch { }
    }
    if ($Headers.ContainsKey('User-Agent')) { $request.UserAgent = [string]$Headers['User-Agent'] }
    $oldCtrlC = $false
    $ctrlCHooked = $false
    try {
        if (-not [Console]::IsInputRedirected) {
            $oldCtrlC = [Console]::TreatControlCAsInput
            [Console]::TreatControlCAsInput = $true
            $ctrlCHooked = $true
        }
    } catch { $ctrlCHooked = $false }

    try {
        $response = Invoke-GemmaSseHttpRequest -Request $request -BodyBytes $BodyBytes -Label 'SSE stream'
    } catch {
        if ($ctrlCHooked) { try { [Console]::TreatControlCAsInput = $oldCtrlC } catch {}; $ctrlCHooked = $false }
        throw
    }

    $answerBuilder = New-Object System.Text.StringBuilder
    $reasonBuilder = New-Object System.Text.StringBuilder
    $toolCalls = @{}
    $lastToolCallKey = $null
    $finishReason = ""
    $usage = $null
    $gotLine = $false
    $spinIdx = 0
    $spinSw = [Diagnostics.Stopwatch]::StartNew()
    $reader = $null

    try {
        $script:GemmaLiveComposer.InThink = $false
        $script:GemmaLiveComposer.ThinkCarry = ''
        $responseStream = $response.GetResponseStream()
        $reader = New-Object System.IO.StreamReader($responseStream, [System.Text.Encoding]::UTF8)
        while ($true) {
            $line = Read-GemmaStreamLineWithSpinner -Reader $reader -Request $request -GotFirstLine ([ref]$gotLine) -Stopwatch $spinSw -SpinnerIndex ([ref]$spinIdx)
            if ($null -eq $line) { break }
            if (-not $line.StartsWith("data:")) { continue }
            $data = $line.Substring(5).Trim()
            if ($data -eq "") { continue }
            if ($data -eq "[DONE]") { break }
            try { $chunk = $data | ConvertFrom-Json } catch { continue }

            if ($null -ne $chunk.usage) { $usage = $chunk.usage }
            if ($null -eq $chunk.choices -or @($chunk.choices).Count -eq 0) { continue }
            $choice = @($chunk.choices)[0]
            if ($choice.finish_reason) { $finishReason = [string]$choice.finish_reason }
            $delta = $choice.delta
            if ($null -eq $delta) { continue }

            $reasonDelta = ""
            if ($null -ne $delta.reasoning_content) { $reasonDelta = [string]$delta.reasoning_content }
            if (-not $reasonDelta -and $null -ne $delta.reasoning) { $reasonDelta = [string]$delta.reasoning }
            if ($reasonDelta) {
                if ([bool]$script:VerboseOutput) { Show-GemmaThoughtTicker -Text $reasonDelta }
                [void]$reasonBuilder.Append($reasonDelta)
            }

            $contentDelta = $null
            if ($null -ne $delta.content) {
                if ($delta.content -is [System.Array]) { $contentDelta = (@($delta.content) | ForEach-Object { [string]$_ }) -join "" }
                else { $contentDelta = [string]$delta.content }
            }
            if ($contentDelta) {
                $split = Split-GemmaStreamThinkDelta -Chunk $contentDelta
                if ($split.Thought) {
                    if ([bool]$script:VerboseOutput) { Show-GemmaThoughtTicker -Text $split.Thought }
                    [void]$reasonBuilder.Append($split.Thought)
                }
                if ($split.Answer) {
                    if ($script:GemmaTickerActive) { Show-GemmaThoughtTicker -Finalize -NewLine }
                    Write-GemmaStreamText -Text $split.Answer -Color 'Cyan'
                    $script:GemmaStreamPrinted = $true
                    [void]$answerBuilder.Append($split.Answer)
                }
            }

            if ($null -ne $delta.tool_calls) {
                # Tool-only streams have no content delta: finalize the ticker now so the bar row is clean.
                if ($script:GemmaTickerActive) { Show-GemmaThoughtTicker -Finalize -NewLine }
                $script:GemmaStreamPrinted = $true
                foreach ($tcDelta in @($delta.tool_calls)) {
                    if ($null -eq $tcDelta) { continue }
                    $idxKey = $null
                    if ($null -ne $tcDelta.index) { $idxKey = [string]$tcDelta.index }
                    elseif ($null -ne $tcDelta.id -and -not [string]::IsNullOrWhiteSpace([string]$tcDelta.id)) { $idxKey = [string]$tcDelta.id }
                    elseif ($null -ne $lastToolCallKey) { $idxKey = [string]$lastToolCallKey }
                    else { $idxKey = 'default' }
                    $lastToolCallKey = $idxKey
                    if (-not $toolCalls.ContainsKey($idxKey)) {
                        $toolCalls[$idxKey] = [pscustomobject]@{ id = ""; type = "function"; name = (New-Object System.Text.StringBuilder); args = (New-Object System.Text.StringBuilder) }
                    }
                    $entry = $toolCalls[$idxKey]
                    if ($tcDelta.id) { $entry.id = [string]$tcDelta.id }
                    if ($tcDelta.type) { $entry.type = [string]$tcDelta.type }
                    if ($null -ne $tcDelta.function) {
                        if ($tcDelta.function.name) { [void]$entry.name.Append([string]$tcDelta.function.name) }
                        if ($null -ne $tcDelta.function.arguments) { [void]$entry.args.Append([string]$tcDelta.function.arguments) }
                    }
                }
            }
        }
    } catch {
        $sx = Get-GemmaExceptionWithFlag $_ 'IsSteer'
        if ($null -ne $sx) { try { $sx.Data['PartialAnswer'] = $answerBuilder.ToString() } catch {} }
        throw
    } finally {
        if (-not [string]::IsNullOrEmpty($script:GemmaLiveComposer.ThinkCarry) -and -not $script:GemmaLiveComposer.InThink) {
            $tailCarry = [string]$script:GemmaLiveComposer.ThinkCarry
            if ($script:GemmaTickerActive) { Show-GemmaThoughtTicker -Finalize -NewLine }
            Write-GemmaStreamText -Text $tailCarry -Color 'Cyan'
            [void]$answerBuilder.Append($tailCarry)
        }
        $script:GemmaLiveComposer.InThink = $false
        $script:GemmaLiveComposer.ThinkCarry = ''
        if ($script:GemmaTickerActive) { Show-GemmaThoughtTicker -Finalize -NewLine }
        if ($ctrlCHooked) { try { [Console]::TreatControlCAsInput = $oldCtrlC } catch {} }
        try { [Console]::ResetColor() } catch {}
        if ($null -ne $reader) { try { $reader.Dispose() } catch {} }
        try { $response.Close() } catch {}
    }

    $message = [pscustomobject]@{ role = "assistant"; content = $answerBuilder.ToString() }
    $reasonText = $reasonBuilder.ToString()
    if ($reasonText) {
        $reasonText = Remove-GemmaThinkWrapper $reasonText
        $message | Add-Member -NotePropertyName reasoning_content -NotePropertyValue $reasonText -Force
    }
    $assembledCount = 0
    if ($toolCalls.Count -gt 0) {
        $assembledCalls = New-Object System.Collections.Generic.List[object]
        $sortedKeys = @($toolCalls.Keys | Sort-Object { if ($_ -match '^\d+$') { [int]$_ } else { [int]::MaxValue } }, { $_ })
        foreach ($key in $sortedKeys) {
            $entry = $toolCalls[$key]
            $entryName = $entry.name.ToString()
            $entryArgs = $entry.args.ToString()
            if ([string]::IsNullOrWhiteSpace($entryName)) { continue }
            if ([string]::IsNullOrWhiteSpace($entry.id)) { $entry.id = "call_" + [guid]::NewGuid().ToString("N").Substring(0, 12) }
            $assembledCalls.Add([pscustomobject]@{
                id = $entry.id
                type = "function"
                function = [pscustomobject]@{ name = $entryName; arguments = $entryArgs }
            })
        }
        $assembledCount = $assembledCalls.Count
        if ($assembledCount -gt 0) {
            $message | Add-Member -NotePropertyName tool_calls -NotePropertyValue @($assembledCalls.ToArray()) -Force
        }
    }

    $choiceObj = [pscustomobject]@{ index = 0; message = $message; finish_reason = $finishReason }
    return [pscustomobject]@{
        choices = @($choiceObj)
        usage = $usage
        model = $script:MODEL
        streamed = $true
        thoughtText = $reasonText
        answerText = $answerBuilder.ToString()
        toolCallCount = $assembledCount
    }
}

function Invoke-GemmaGeminiStream {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][hashtable]$Headers,
        [Parameter(Mandatory = $true)][byte[]]$BodyBytes
    )
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

    $request = [System.Net.HttpWebRequest]::Create($Url)
    $request.Method = "POST"
    $request.ContentType = "application/json; charset=utf-8"
    $request.Accept = "text/event-stream"
    $request.Timeout = 600000
    $request.ReadWriteTimeout = 600000
    $request.ContentLength = [long]$BodyBytes.Length
    try { $request.AllowReadStreamBuffering = $false } catch {}
    foreach ($key in $Headers.Keys) {
        $headerName = [string]$key
        if ($headerName -ieq 'User-Agent' -or $headerName -ieq 'Accept' -or $headerName -ieq 'Content-Type') { continue }
        try { $request.Headers.Add($headerName, [string]$Headers[$key]) } catch { }
    }
    if ($Headers.ContainsKey('User-Agent')) { $request.UserAgent = [string]$Headers['User-Agent'] }
    $oldCtrlC = $false
    $ctrlCHooked = $false
    try {
        if (-not [Console]::IsInputRedirected) {
            $oldCtrlC = [Console]::TreatControlCAsInput
            [Console]::TreatControlCAsInput = $true
            $ctrlCHooked = $true
        }
    } catch { $ctrlCHooked = $false }

    try {
        $response = Invoke-GemmaSseHttpRequest -Request $request -BodyBytes $BodyBytes -Label 'Gemini stream'
    } catch {
        if ($ctrlCHooked) { try { [Console]::TreatControlCAsInput = $oldCtrlC } catch {}; $ctrlCHooked = $false }
        throw
    }

    $script:_agyReason = New-Object System.Text.StringBuilder
    $script:_agyAnswer = New-Object System.Text.StringBuilder
    $script:_agyCalls = New-Object System.Collections.Generic.List[object]
    $script:_agyUsage = $null
    $script:_agyFinish = ''
    $script:_agyGrounding = $null
    $script:_agyTrailingSig = $null

    $buffer = New-Object System.Text.StringBuilder
    $depth = 0
    $inString = $false
    $escaped = $false
    $eventData = New-Object 'System.Collections.Generic.List[string]'

    $processChunk = {
        param([string]$ChunkJson)
        if ([string]::IsNullOrWhiteSpace($ChunkJson)) { return }
        $ChunkJson = $ChunkJson.Trim()
        if ($ChunkJson -eq '[DONE]') { return }
        try { $chunkObj = $ChunkJson | ConvertFrom-Json } catch { return }
        if ($null -eq $chunkObj) { return }

        $errObj = $null
        if ($null -ne $chunkObj.PSObject.Properties['error'] -and $null -ne $chunkObj.error) { $errObj = $chunkObj.error }
        elseif ($null -ne $chunkObj.PSObject.Properties['response'] -and $null -ne $chunkObj.response -and $null -ne $chunkObj.response.PSObject.Properties['error'] -and $null -ne $chunkObj.response.error) { $errObj = $chunkObj.response.error }
        if ($null -ne $errObj) {
            $errMessage = [string]$errObj.message
            if ([string]::IsNullOrWhiteSpace($errMessage)) { $errMessage = $ChunkJson }
            if ($errMessage.Length -gt 500) { $errMessage = $errMessage.Substring(0, 500) }
            $apiEx = New-Object System.Exception("Gemini streaming API error: $errMessage")
            $apiEx.Data['IsHttpError'] = $true
            throw $apiEx
        }

        $genResponse = $chunkObj
        if ($null -ne $chunkObj.PSObject.Properties['response'] -and $null -ne $chunkObj.response) { $genResponse = $chunkObj.response }
        if ($null -ne $genResponse.PSObject.Properties['usageMetadata'] -and $null -ne $genResponse.usageMetadata) { $script:_agyUsage = $genResponse.usageMetadata }
        if ($null -eq $genResponse.candidates -or @($genResponse.candidates).Count -eq 0) { return }
        $candidate = @($genResponse.candidates)[0]
        if ($candidate.PSObject.Properties['finishReason'] -and -not [string]::IsNullOrWhiteSpace([string]$candidate.finishReason)) { $script:_agyFinish = [string]$candidate.finishReason }
        if ($null -ne $candidate.groundingMetadata) { $script:_agyGrounding = $candidate.groundingMetadata }
        if ($null -eq $candidate.content -or $null -eq $candidate.content.parts) { return }

        foreach ($part in @($candidate.content.parts)) {
            if ($null -eq $part) { continue }
            $isThought = $false
            if ($part -is [System.Collections.IDictionary]) { $isThought = ($part.Contains('thought') -and [bool]$part['thought']) }
            elseif ($null -ne $part.PSObject.Properties['thought']) { $isThought = [bool]$part.thought }

            $partSig = $null
            if ($part -is [System.Collections.IDictionary] -and $part.Contains('thoughtSignature')) { $partSig = [string]$part['thoughtSignature'] }
            elseif ($null -ne $part.PSObject.Properties['thoughtSignature']) { $partSig = [string]$part.thoughtSignature }

            $partText = if ($null -ne $part.text) { [string]$part.text } else { '' }
            $fcVal = $null
            if ($part -is [System.Collections.IDictionary]) {
                if ($part.Contains('functionCall')) { $fcVal = $part['functionCall'] }
            } elseif ($null -ne $part.PSObject.Properties['functionCall']) {
                $fcVal = $part.functionCall
            }
            if ($isThought) {
                if ($partText.Length -gt 0) {
                    if ([bool]$script:VerboseOutput) { Show-GemmaThoughtTicker -Text $partText }
                    [void]$script:_agyReason.Append($partText)
                }
            }
            elseif ($partText.Length -gt 0) {
                if ($script:GemmaTickerActive) { Show-GemmaThoughtTicker -Finalize -NewLine }
                Write-GemmaStreamText -Text $partText -Color 'Cyan'
                $script:GemmaStreamPrinted = $true
                [void]$script:_agyAnswer.Append($partText)
            }

            # Preserve thoughtSignature even when the part also carries text; only
            # standalone signature-only parts trail the following functionCall.
            if (-not [string]::IsNullOrWhiteSpace($partSig) -and $null -eq $fcVal) {
                $script:_agyTrailingSig = $partSig
            }

            if ($null -ne $fcVal) {
                if ($script:GemmaTickerActive) { Show-GemmaThoughtTicker -Finalize -NewLine }
                $script:GemmaStreamPrinted = $true
                $fcIn = $part.functionCall
                $sigIn = if (-not [string]::IsNullOrWhiteSpace($partSig)) { $partSig } else { $null }
                if ([string]::IsNullOrWhiteSpace($sigIn) -and -not [string]::IsNullOrWhiteSpace($script:_agyTrailingSig)) {
                    $sigIn = $script:_agyTrailingSig
                    $script:_agyTrailingSig = $null
                }
                $fcRec = @{ id = $null; name = $null; args = $null; signature = $sigIn }
                if ($fcIn -is [System.Collections.IDictionary]) {
                    if ($fcIn.Contains('id')) { $fcRec.id = [string]$fcIn['id'] }
                    if ($fcIn.Contains('name')) { $fcRec.name = [string]$fcIn['name'] }
                    if ($fcIn.Contains('args')) { $fcRec.args = $fcIn['args'] }
                } else {
                    if ($null -ne $fcIn.PSObject.Properties['id']) { $fcRec.id = [string]$fcIn.id }
                    if ($null -ne $fcIn.PSObject.Properties['name']) { $fcRec.name = [string]$fcIn.name }
                    if ($null -ne $fcIn.PSObject.Properties['args']) { $fcRec.args = $fcIn.args }
                }
                [void]$script:_agyCalls.Add($fcRec)
            }
        }
    }

    $gotLine = $false
    $spinIdx = 0
    $spinSw = [Diagnostics.Stopwatch]::StartNew()
    $reader = $null
    try {
        $responseStream = $response.GetResponseStream()
        $reader = New-Object System.IO.StreamReader($responseStream, [System.Text.Encoding]::UTF8)
        $isSseMode = $false
        try { $isSseMode = ($response.ContentType -like 'text/event-stream*') } catch { }

        while ($true) {
            $line = Read-GemmaStreamLineWithSpinner -Reader $reader -Request $request -GotFirstLine ([ref]$gotLine) -Stopwatch $spinSw -SpinnerIndex ([ref]$spinIdx)
            if ($null -eq $line) { break }

            if ($isSseMode) {
                if ($line.Length -eq 0) {
                    if ($eventData.Count -eq 0) { continue }
                    $eventJson = [string]::Join("`n", $eventData.ToArray())
                    $eventData.Clear()
                    & $processChunk $eventJson
                    continue
                }
                if ($line.StartsWith(':')) { continue }
                if ($line.StartsWith('data:')) { [void]$eventData.Add($line.Substring(5).TrimStart()); continue }
                continue
            }

            for ($ci = 0; $ci -lt $line.Length; $ci++) {
                $ch = $line[$ci]
                if ($depth -eq 0) {
                    if ($ch -eq '[' -or $ch -eq ']' -or $ch -eq ',') { continue }
                    if ([int]$ch -eq 0x7B) {
                        $depth = 1
                        $inString = $false
                        $escaped = $false
                        [void]$buffer.Clear()
                        [void]$buffer.Append($ch)
                    }
                    continue
                }
                [void]$buffer.Append($ch)
                if ($escaped) { $escaped = $false; continue }
                if ($ch -eq '\') { if ($inString) { $escaped = $true }; continue }
                if ($ch -eq '"') { $inString = -not $inString; continue }
                if ($inString) { continue }
                if ([int]$ch -eq 0x7B) { $depth++ }
                elseif ([int]$ch -eq 0x7D) {
                    $depth--
                    if ($depth -eq 0) {
                        $chunkJson = $buffer.ToString()
                        [void]$buffer.Clear()
                        & $processChunk $chunkJson
                    }
                }
            }
            if ($depth -gt 0) { [void]$buffer.Append("`n") }
        }
        if ($isSseMode -and $eventData.Count -gt 0) {
            $eventJson = [string]::Join("`n", $eventData.ToArray())
            $eventData.Clear()
            & $processChunk $eventJson
        }

        $finalReasonText = Remove-GemmaThinkWrapper $script:_agyReason.ToString()
        $finalAnswerText = $script:_agyAnswer.ToString()
        $finalParts = New-Object System.Collections.Generic.List[object]
        if ($finalReasonText) { [void]$finalParts.Add(@{ text = $finalReasonText; thought = $true }) }
        if ($finalAnswerText) { [void]$finalParts.Add(@{ text = $finalAnswerText }) }
        foreach ($fcRec in $script:_agyCalls) {
            $fcOut = @{}
            if (-not [string]::IsNullOrWhiteSpace([string]$fcRec.id)) { $fcOut.id = [string]$fcRec.id }
            if (-not [string]::IsNullOrWhiteSpace([string]$fcRec.name)) { $fcOut.name = [string]$fcRec.name }
            $fcOut.args = if ($null -ne $fcRec.args) { $fcRec.args } else { @{} }
            $fcPart = @{ functionCall = $fcOut }
            if (-not [string]::IsNullOrWhiteSpace([string]$fcRec.signature)) { $fcPart.thoughtSignature = [string]$fcRec.signature }
            [void]$finalParts.Add($fcPart)
        }
        $finalFinish = $script:_agyFinish
        $finalGrounding = $script:_agyGrounding
        $finalUsage = $script:_agyUsage
        $finalToolCallCount = $script:_agyCalls.Count
    } catch {
        $sx = Get-GemmaExceptionWithFlag $_ 'IsSteer'
        if ($null -ne $sx) { try { $sx.Data['PartialAnswer'] = $script:_agyAnswer.ToString() } catch {} }
        throw
    } finally {
        if ($script:GemmaTickerActive) { Show-GemmaThoughtTicker -Finalize -NewLine }
        if ($ctrlCHooked) { try { [Console]::TreatControlCAsInput = $oldCtrlC } catch {} }
        try { [Console]::ResetColor() } catch {}
        if ($null -ne $reader) { try { $reader.Dispose() } catch {} }
        try { $response.Close() } catch {}
        $script:_agyReason = $null
        $script:_agyAnswer = $null
        $script:_agyCalls = $null
        $script:_agyUsage = $null
        $script:_agyFinish = $null
        $script:_agyGrounding = $null
        $script:_agyTrailingSig = $null
    }

    $candidateOut = [pscustomobject]@{
        content      = [pscustomobject]@{ role = 'model'; parts = @($finalParts.ToArray()) }
        finishReason = $(if ($finalFinish) { $finalFinish.ToUpperInvariant() } else { 'STOP' })
    }
    if ($finalGrounding) { $candidateOut | Add-Member -NotePropertyName groundingMetadata -NotePropertyValue $finalGrounding }

    return [pscustomobject]@{
        candidates    = @($candidateOut)
        usageMetadata = $finalUsage
        streamed      = $true
        thoughtText   = $finalReasonText
        answerText    = $finalAnswerText
        toolCallCount = $finalToolCallCount
    }
}

function Invoke-GemmaAntigravityRequest {
    param([System.Collections.IDictionary]$Payload, [string]$Model = $script:MODEL)
    $token = Get-AntigravityAccessToken
    $project = Get-AntigravityProject
    $Payload.systemInstruction = @{ role = 'user'; parts = @($Payload.systemInstruction.parts) }
    if ($Payload.Contains('safetySettings')) { [void]$Payload.Remove('safetySettings') }
    $requestId = 'agent-' + [guid]::NewGuid().ToString('N')
    $envelope = @{ project = $project; requestId = $requestId; request = $Payload; model = $Model; userAgent = 'antigravity'; requestType = 'agent' }
    return Invoke-AntigravityPost -Method 'generateContent' -Body $envelope -AccessToken $token
}

function Invoke-GemmaWebSearch {
    param([string]$Query)
    if (-not (Test-Path -LiteralPath (Get-AntigravityTokenPath))) { throw 'Web search requires Antigravity OAuth. Run /auth login.' }
    if ([string]::IsNullOrWhiteSpace($Query)) { throw 'web_search requires a non-empty query.' }

    $searchModel = if ($script:Provider -eq 'antigravity') { $script:MODEL } else { $MIRA_SEARCH_MODEL }
    $payload = @{
        systemInstruction = @{ role = 'user'; parts = @(@{ text = 'You are a web research tool. Use Google Search to investigate the supplied query. Return a concise factual research brief, preserve uncertainty and dates, and include source-specific details. Do not invent sources or claim to have searched unless grounding metadata is returned.' }) }
        contents = @(@{ role = 'user'; parts = @(@{ text = "Search the web for this exact request. Return a concise factual research brief grounded in the search results. Request: $Query" }) })
        tools = @(@{ googleSearch = @{} })
        toolConfig = @{ includeServerSideToolInvocations = $true }
    }
    $searchCall = Invoke-GemmaAntigravitySearchRequest -Payload $payload -Model $searchModel
    $result = $searchCall.result
    $searchModel = [string]$searchCall.model
    if ($null -eq $result.response -or $null -eq $result.response.candidates -or $result.response.candidates.Count -eq 0) { throw "Google Search returned no candidates from model '$searchModel'." }
    $candidate = $result.response.candidates[0]
    $metadata = $candidate.groundingMetadata
    if ($null -eq $metadata -or (@($metadata.webSearchQueries).Count -eq 0 -and @($metadata.groundingChunks).Count -eq 0)) {
        throw "Model '$searchModel' returned no Google Search grounding metadata. No ungrounded text will be presented as search results."
    }

    $parts = @($candidate.content.parts | Where-Object { $_.text -and -not $_.thought } | ForEach-Object { [string]$_.text.Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $sources = New-Object System.Collections.Generic.List[string]
    $sourceUris = @{}
    foreach ($chunk in @($metadata.groundingChunks)) {
        if ($chunk.web -and $chunk.web.uri) {
            $uri = [string]$chunk.web.uri
            if (-not $sourceUris.ContainsKey($uri)) {
                $sourceUris[$uri] = $true
                $title = if ($chunk.web.title) { [string]$chunk.web.title } else { $uri }
                [void]$sources.Add(('- ' + $title + ' -- ' + $uri))
            }
        }
    }
    $queries = @($metadata.webSearchQueries | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { '- ' + [string]$_ })
    $research = [string]::Join("`n`n",$parts)
    if ($queries.Count -gt 0) { if ($research) { $research += "`n`n" }; $research += "Google Search queries:`n" + [string]::Join("`n",$queries) }
    if ($sources.Count -gt 0) { if ($research) { $research += "`n`n" }; $research += "Google Search sources:`n" + [string]::Join("`n",$sources) }
    if ([string]::IsNullOrWhiteSpace($research)) { throw "Model '$searchModel' returned grounding metadata but no readable research or sources." }
    if ($research.Length -gt $MIRA_MAX_SEARCH_OUTPUT_CHARS) { $research = $research.Substring(0,$MIRA_MAX_SEARCH_OUTPUT_CHARS) + "`n[Search results truncated]" }
    return @{ query=$Query; research=$research; sources=@($sources); search_queries=@($metadata.webSearchQueries); search_model=$searchModel }
}

function Invoke-GemmaFallbackWebSearch {
    param([string]$Query)
    if ([string]::IsNullOrWhiteSpace($Query)) { throw 'web_search requires a non-empty query.' }
    $encoded = [uri]::EscapeDataString($Query)
    $url = "https://www.bing.com/search?q=$encoded&count=10"
    $resp = Invoke-RestMethod -Uri $url -Method Get -UserAgent 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36' -TimeoutSec 30
    $html = [string]$resp
    $results = New-Object System.Collections.Generic.List[string]
    foreach ($b in [regex]::Matches($html, '(?s)<li class="b_algo".*?</li>')) {
        $a = [regex]::Match($b.Value, '<a[^>]+href="(http[^"]+)"[^>]*>(.*?)</a>')
        if (-not $a.Success) { continue }
        $href = [net.WebUtility]::HtmlDecode($a.Groups[1].Value)
        if ($href -match '[?&]u=a1([^&]+)') {
            $b64 = $matches[1].Replace('-','+').Replace('_','/')
            switch ($b64.Length % 4) { 2 { $b64 += '==' } 3 { $b64 += '=' } }
            try { $href = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b64)) } catch {}
        }
        $title = [net.WebUtility]::HtmlDecode(([regex]::Replace($a.Groups[2].Value,'<[^>]+>','')).Trim())
        $title = [regex]::Replace($title,'\s+',' ')
        if ($title -and $href -match '^https?://' -and $results.Count -lt 8) {
            [void]$results.Add("- $title`n  $href")
        }
    }
    if ($results.Count -eq 0) { throw 'Fallback search engine returned no parseable results (possibly blocked or rate-limited).' }
    $research = "Web search results (fallback engine):`n" + [string]::Join("`n",$results)
    if ($research.Length -gt $MIRA_MAX_SEARCH_OUTPUT_CHARS) { $research = $research.Substring(0,$MIRA_MAX_SEARCH_OUTPUT_CHARS) + "`n[Search results truncated]" }
    return @{ query=$Query; research=$research; sources=@(); search_queries=@($Query); search_model='bing-fallback' }
}

function Ensure-GemmaProviderModelsCached {
    param([string]$Provider, [switch]$Force)
    $prov = ([string]$Provider).Trim().ToLowerInvariant()
    if ($prov -notin @('antigravity','gemini','nvidia','zai')) { return $false }
    $existing = @()
    if (-not $Force -and $script:GemmaModelCache.ContainsKey($prov)) { $existing = @($script:GemmaModelCache[$prov]) }
    if ($existing.Count -gt 0) { return $true }
    if (-not $Force -and $script:GemmaModelCacheFailUntil.ContainsKey($prov)) {
        if ([DateTimeOffset]::UtcNow -lt $script:GemmaModelCacheFailUntil[$prov]) { return $false }
    }
    $available = $false
    try { $available = [bool](Get-GemmaModelProviderAvailable $prov) } catch { $available = $false }
    if (-not $available) { return $false }
    $savedProvider = $script:Provider
    try {
        $script:Provider = $prov
        [void]@(Get-GeminiModels)
    } catch {
        # Cache failure for 60s so subsequent Tab presses never stall repeatedly.
        $script:GemmaModelCacheLastError[$prov] = [string]$_.Exception.Message
        $script:GemmaModelCacheFailUntil[$prov] = [DateTimeOffset]::UtcNow.AddSeconds(60)
    } finally {
        $script:Provider = $savedProvider
    }
    $after = @()
    if ($script:GemmaModelCache.ContainsKey($prov)) { $after = @($script:GemmaModelCache[$prov]) }
    return ($after.Count -gt 0)
}


