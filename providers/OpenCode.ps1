# WINDOWS POWERSHELL 5.1 / POWERSHELL 7+
# OpenCode provider (hydrogen-rev step 6, 3-review Step 11). Local discovery:
#   1. $env:MIRA_OPENCODE_SERVER_URL / $GEMMA_OPENCODE_SERVER_URL (default $null)
#   2. ~/.gemma/opencode-service.json  { "url": "http://127.0.0.1:4096" } or { "port": 4096 }
#   3. Probe 127.0.0.1:4096 /global/health (V1) and /health (legacy) (2s each)
#   4. Windows netstat fallback: LISTENING pid whose process name is opencode*
# Generation prefers the standard V1 API (POST /session + /session/{id}/message,
# cached session for multi-turn context) and falls back to the legacy
# /api/session/{id}/generate bridge. Basic auth via OPENCODE_SERVER_PASSWORD.

function Get-GemmaOpenCodeServerUrl {
    if ($env:MIRA_OPENCODE_SERVER_URL) { return ([string]$env:MIRA_OPENCODE_SERVER_URL).TrimEnd('/') }
    if ($GEMMA_OPENCODE_SERVER_URL) { return ([string]$GEMMA_OPENCODE_SERVER_URL).TrimEnd('/') }
    $servicePath = Join-Path (Join-Path $HOME '.gemma') 'opencode-service.json'
    if (Test-Path -LiteralPath $servicePath -PathType Leaf) {
        try {
            $svc = Get-Content -LiteralPath $servicePath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($svc.url) { return ([string]$svc.url).TrimEnd('/') }
            if ($svc.port) { return ('http://127.0.0.1:' + [int]$svc.port) }
        } catch {}
    }
    foreach ($candidate in @('http://127.0.0.1:4096')) {
        foreach ($healthPath in @('/global/health', '/health')) {
            try {
                $probeHeaders = @{}
                if ($env:OPENCODE_SERVER_PASSWORD) {
                    $probeUser = if ($env:OPENCODE_SERVER_USERNAME) { [string]$env:OPENCODE_SERVER_USERNAME } else { 'opencode' }
                    $probeHeaders['Authorization'] = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($probeUser + ':' + [string]$env:OPENCODE_SERVER_PASSWORD))
                }
                $null = Invoke-RestMethod -Uri ($candidate + $healthPath) -Method Get -Headers $probeHeaders -TimeoutSec 2 -ErrorAction Stop
                return $candidate
            } catch {}
        }
    }
    try {
        $netstat = Join-Path $env:SystemRoot 'System32\netstat.exe'
        if (Test-Path -LiteralPath $netstat -PathType Leaf) {
            foreach ($line in (& $netstat -ano -p TCP 2>$null)) {
                if ($line -notmatch 'LISTENING\s+(\d+)\s*$') { continue }
                if ($line -notmatch '127\.0\.0\.1:(\d+)') { continue }
                $pidValue = [int]$matches[1]
                $port = $matches[0] -replace '.*:', ''
                $proc = Get-Process -Id $pidValue -ErrorAction SilentlyContinue
                if ($null -ne $proc -and $proc.ProcessName -match '(?i)opencode') {
                    return ('http://127.0.0.1:' + $port)
                }
            }
        }
    } catch {}
    return $null
}

function Get-GemmaOpenCodeHeaders {
    $headers = @{}
    if ($env:OPENCODE_SERVER_PASSWORD) {
        $authUser = if ($env:OPENCODE_SERVER_USERNAME) { [string]$env:OPENCODE_SERVER_USERNAME } else { 'opencode' }
        $headers['Authorization'] = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($authUser + ':' + [string]$env:OPENCODE_SERVER_PASSWORD))
    }
    return $headers
}

function Get-OpenCodeModels {
    $baseUrl = Get-GemmaOpenCodeServerUrl
    if (-not $baseUrl) { return @() }
    $openCodeHeaders = Get-GemmaOpenCodeHeaders
    $response = $null
    try {
        $response = Invoke-RestMethod -Uri ($baseUrl + '/api/model') -Method Get -Headers $openCodeHeaders -TimeoutSec 15 -ErrorAction Stop
    } catch {
        $response = $null
    }
    if ($null -eq $response) {
        # Standard V1 catalog: GET /provider -> { all: [{ id, models: { modelId: {...} } }] }
        $providerResponse = Invoke-RestMethod -Uri ($baseUrl + '/provider') -Method Get -Headers $openCodeHeaders -TimeoutSec 15 -ErrorAction Stop
        $providerItems = @()
        if ($null -ne $providerResponse.all) { $providerItems = @($providerResponse.all) }
        elseif ($null -ne $providerResponse.providers) { $providerItems = @($providerResponse.providers) }
        elseif ($providerResponse -is [System.Collections.IList]) { $providerItems = @($providerResponse) }
        $providerModels = New-Object 'System.Collections.Generic.List[object]'
        foreach ($providerItem in $providerItems) {
            if ($null -eq $providerItem -or -not $providerItem.id) { continue }
            $providerId = [string]$providerItem.id
            if ($null -ne $providerItem.models) {
                if ($providerItem.models -is [System.Collections.IDictionary]) {
                    foreach ($modelKey in @($providerItem.models.Keys)) {
                        $modelId = [string]$modelKey
                        [void]$providerModels.Add([pscustomobject]@{ name = ($providerId + '/' + $modelId); displayName = ($providerId + '/' + $modelId); free = $true })
                    }
                } elseif ($providerItem.models -is [System.Collections.IList]) {
                    foreach ($modelEntry in @($providerItem.models)) {
                        $modelId = ''
                        if ($modelEntry -is [string]) { $modelId = [string]$modelEntry }
                        elseif ($modelEntry.id) { $modelId = [string]$modelEntry.id }
                        elseif ($modelEntry.modelID) { $modelId = [string]$modelEntry.modelID }
                        if ($modelId) { [void]$providerModels.Add([pscustomobject]@{ name = ($providerId + '/' + $modelId); displayName = ($providerId + '/' + $modelId); free = $true }) }
                    }
                }
            }
        }
        return @($providerModels.ToArray())
    }
    $items = @()
    if ($null -ne $response.data) { $items = @($response.data) }
    elseif ($response -is [System.Collections.IList]) { $items = @($response) }
    $models = New-Object 'System.Collections.Generic.List[object]'
    foreach ($item in $items) {
        if ($null -eq $item) { continue }
        $id = ''
        if ($item.id) { $id = [string]$item.id } elseif ($item.modelID) { $id = [string]$item.modelID }
        elseif ($item.model) { $id = [string]$item.model }
        if ([string]::IsNullOrWhiteSpace($id)) { continue }
        # Prefer free models when cost information is present.
        $isFree = $true
        try {
            if ($null -ne $item.cost) {
                $cost = $item.cost
                $inputCost = 0.0
                if ($cost -is [System.Collections.IDictionary]) { if ($cost.ContainsKey('input')) { $inputCost = [double]$cost['input'] } }
                elseif ($null -ne $cost.PSObject.Properties['input']) { $inputCost = [double]$cost.input }
                $isFree = ($inputCost -eq 0)
                if (-not $isFree -and $id -notmatch '(?i)free') { continue }
            }
        } catch {}
        [void]$models.Add([pscustomobject]@{ name = $id; displayName = $id; free = $isFree })
    }
    return @($models.ToArray())
}

function ConvertTo-GemmaOpenCodeVariant {
    param([string]$Effort = '')
    switch (([string]$Effort).Trim().ToLowerInvariant()) {
        'none' { return '' }
        'low' { return 'low' }
        'medium' { return 'medium' }
        'high' { return 'high' }
        'xhigh' { return 'high' }
        'max' { return 'high' }
        default { return '' }
    }
}

function Invoke-GemmaOpenCodeGenerate {
    param(
        [Parameter(Mandatory = $true)][string]$Prompt,
        [string]$SystemText = ''
    )
    $baseUrl = Get-GemmaOpenCodeServerUrl
    if (-not $baseUrl) { throw 'OpenCode server not found. Set MIRA_OPENCODE_SERVER_URL or start OpenCode locally.' }
    $openCodeHeaders = Get-GemmaOpenCodeHeaders
    $variant = ConvertTo-GemmaOpenCodeVariant -Effort ([string]$script:Effort)
    # Standard V1 path: cached session + message (multi-turn context server-side).
    try {
        if (-not $script:GemmaOpenCodeSessionId) {
            $sessionResponse = Invoke-RestMethod -Uri ($baseUrl + '/session') -Method Post -Headers $openCodeHeaders -ContentType 'application/json' -Body (@{ title = 'GEMMA' } | ConvertTo-Json -Depth 5) -TimeoutSec 30 -ErrorAction Stop
            if ($sessionResponse.id) { $script:GemmaOpenCodeSessionId = [string]$sessionResponse.id }
        }
        if ($script:GemmaOpenCodeSessionId) {
            $messageModel = $null
            $qualifiedOpenCodeModel = $null
            if (Get-Command Split-GemmaQualifiedModel -ErrorAction SilentlyContinue) {
                $qualifiedOpenCodeModel = Split-GemmaQualifiedModel -Value ([string]$script:MODEL)
            }
            if ($null -ne $qualifiedOpenCodeModel) {
                $messageModel = @{ providerID = [string]$qualifiedOpenCodeModel.Provider; modelID = [string]$qualifiedOpenCodeModel.Model }
            } else {
                $messageModel = @{ providerID = 'opencode'; modelID = [string]$script:MODEL }
            }
            $messageBody = @{
                model = $messageModel
                parts = @(@{ type = 'text'; text = $Prompt })
            }
            if ($SystemText) { $messageBody.system = $SystemText }
            if ($variant) { $messageBody.variant = $variant }
            $messageResponse = Invoke-RestMethod -Uri ($baseUrl + '/session/' + [string]$script:GemmaOpenCodeSessionId + '/message') -Method Post -Headers $openCodeHeaders -ContentType 'application/json' -Body ($messageBody | ConvertTo-Json -Depth 10) -TimeoutSec 120 -ErrorAction Stop
            $v1Text = ''
            if ($messageResponse -is [string]) { $v1Text = $messageResponse }
            elseif ($messageResponse.parts) { $v1Text = [string]::Join("`n", @($messageResponse.parts | Where-Object { $_.type -eq 'text' } | ForEach-Object { [string]$_.text })) }
            elseif ($messageResponse.text) { $v1Text = [string]$messageResponse.text }
            elseif ($messageResponse.content) { $v1Text = [string]$messageResponse.content }
            if ($v1Text) { return [pscustomobject]@{ text = $v1Text; raw = $messageResponse } }
        }
    } catch {
        $script:GemmaOpenCodeSessionId = $null
    }
    $sessionId = [guid]::NewGuid().ToString('N')
    $uri = $baseUrl + '/api/session/' + $sessionId + '/generate'
    $body = @{
        modelID = [string]$script:MODEL
        system  = $SystemText
        prompt  = $Prompt
    }
    if ($variant) { $body.variant = $variant }
    $response = Invoke-RestMethod -Uri $uri -Method Post -Headers $openCodeHeaders -ContentType 'application/json' -Body ($body | ConvertTo-Json -Depth 10) -TimeoutSec 120 -ErrorAction Stop
    $text = ''
    if ($response -is [string]) { $text = $response }
    elseif ($response.text) { $text = [string]$response.text }
    elseif ($response.content) { $text = [string]$response.content }
    elseif ($response.parts) { $text = [string]::Join("`n", @($response.parts | Where-Object { $_.type -eq 'text' } | ForEach-Object { [string]$_.text })) }
    return [pscustomobject]@{ text = $text; raw = $response }
}
