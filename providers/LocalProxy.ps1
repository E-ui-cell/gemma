# WINDOWS POWERSHELL 5.1 / POWERSHELL 7+
# Local proxy / OpenAI-compatible client provider (4-proxy-review): lets GEMMA
# itself consume local models or any OpenAI-compatible gateway (Ollama on
# :11434/v1, LM Studio, the bundled GEMMA proxy, OpenAI-compatible routers).
# Base URL: $GEMMA_PROXY_CLIENT_URL / $env:MIRA_PROXY_URL
# (default http://127.0.0.1:11434/v1). Optional bearer: $env:MIRA_PROXY_API_KEY.

function Get-GemmaProxyClientBaseUrl {
    if ($env:MIRA_PROXY_URL) { return ([string]$env:MIRA_PROXY_URL).TrimEnd('/') }
    if ($GEMMA_PROXY_CLIENT_URL) { return ([string]$GEMMA_PROXY_CLIENT_URL).TrimEnd('/') }
    return 'http://127.0.0.1:11434/v1'
}

function Get-GemmaProxyClientHeaders {
    $headers = @{}
    $proxyClientKey = ''
    if ($env:MIRA_PROXY_API_KEY) { $proxyClientKey = [string]$env:MIRA_PROXY_API_KEY }
    elseif ($GEMMA_PROXY_CLIENT_API_KEY) { $proxyClientKey = [string]$GEMMA_PROXY_CLIENT_API_KEY }
    if ($proxyClientKey) { $headers['Authorization'] = 'Bearer ' + $proxyClientKey }
    return $headers
}

function Get-ProxyClientModels {
    $baseUrl = Get-GemmaProxyClientBaseUrl
    try {
        $response = Invoke-RestMethod -Uri ($baseUrl + '/models') -Method Get -Headers (Get-GemmaProxyClientHeaders) -TimeoutSec 10 -ErrorAction Stop
    } catch {
        return @()
    }
    $models = New-Object 'System.Collections.Generic.List[object]'
    $items = @()
    if ($null -ne $response.data) { $items = @($response.data) }
    elseif ($response -is [System.Collections.IList]) { $items = @($response) }
    elseif ($null -ne $response.models) { $items = @($response.models) }
    foreach ($item in $items) {
        if ($null -eq $item) { continue }
        $id = ''
        if ($item.id) { $id = [string]$item.id }
        elseif ($item.name) { $id = [string]$item.name }
        elseif ($item.model) { $id = [string]$item.model }
        if (-not $id) { continue }
        [void]$models.Add([pscustomobject]@{ name = $id; displayName = $id })
    }
    return @($models.ToArray())
}

function Build-GemmaProxyClientChatPayload {
    param(
        [object]$SystemInstruction,
        [System.Collections.IList]$Contents,
        [bool]$Streaming = $false
    )
    $payload = [ordered]@{
        model = [string]$script:MODEL
        messages = (ConvertTo-GemmaOpenAIMessages -SystemInstruction $SystemInstruction -Contents $Contents)
    }
    $tools = @(ConvertTo-GemmaOpenAITools -GeminiTools $GeminiTools)
    if ($tools.Count -gt 0) {
        $payload.tools = $tools
        $payload.tool_choice = 'auto'
    }
    if ($Streaming) { $payload.stream = $true }
    return $payload
}
