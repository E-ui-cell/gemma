# WINDOWS POWERSHELL 5.1
# OpenCode provider: uses the locally running OpenCode server's temporary
# credentials (service.json) and its free model catalogue.
#
# The free-model upstream only accepts requests made by the OpenCode runtime
# itself, so GEMMA cannot call it directly. Instead it talks to the local
# OpenCode server over authenticated loopback HTTP:
#
#   GET  /api/model                       -> free model catalogue
#   POST /api/session                    -> create a session bound to a model
#   POST /api/session/{id}/generate      -> complete one text reply
#
# /generate is stateless and text-only (no tool calls and no token streaming),
# so this provider flattens the GEMMA system prompt and conversation history
# into one prompt and returns a complete answer. Tools remain available to the
# other providers but are not offered while OpenCode is active.

if ($null -eq $script:GemmaOpenCodeServiceCache) { $script:GemmaOpenCodeServiceCache = $null }
if ($null -eq $script:GemmaOpenCodeModelVariants) { $script:GemmaOpenCodeModelVariants = @{} }

# Last-resort catalogue used when the local server is not reachable. These are
# the free models advertised by the OpenCode provider.
$script:GemmaOpenCodeFallbackModels = @(
    'big-pickle'
    'deepseek-v4.1-flash-free'
    'flint-40b-free'
    'hy4-flash-free'
    'iceman-free'
    'mimo-v2.6-flash-free'
    'nemotron-3.5-lightning-free'
    'nemotron-3.5-super-vl-free'
    'seaglass-alpha-free'
    'subq-savant-1.4-free'
    'tidepool-alpha-free'
    'tinsel-alpha-free'
)

function Get-GemmaOpenCodeDefaultModel {
    if (-not [string]::IsNullOrWhiteSpace([string]$MIRA_OPENCODE_DEFAULT_MODEL)) {
        return [string]$MIRA_OPENCODE_DEFAULT_MODEL
    }
    return 'big-pickle'
}

function Get-GemmaOpenCodeAuthHeader {
    param([Parameter(Mandatory = $true)][string]$Password)
    $token = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('opencode:' + $Password))
    return 'Basic ' + $token
}

function Enable-GemmaOpenCodeTls12 {
    # Windows PowerShell 5.1 on Windows 7 defaults to TLS 1.0. A Tailscale
    # Serve endpoint (https://<machine>.<tailnet>.ts.net) needs TLS 1.2.
    try {
        $enabled = [Net.ServicePointManager]::SecurityProtocol
        if (($enabled -band [Net.SecurityProtocolType]::Tls12) -eq 0) {
            [Net.ServicePointManager]::SecurityProtocol = $enabled -bor [Net.SecurityProtocolType]::Tls12
        }
    } catch {}
}

function Get-GemmaOpenCodeEndpointOverrides {
    # Explicit server location, highest priority. Environment variables win
    # over the Defaults.ps1 settings so a machine can point at a remote server
    # without editing files. The password may also come from service.json.
    $url = ''
    $password = ''
    if (-not [string]::IsNullOrWhiteSpace([string]$env:OPENCODE_SERVER_URL)) {
        $url = [string]$env:OPENCODE_SERVER_URL
    } elseif (-not [string]::IsNullOrWhiteSpace([string]$MIRA_OPENCODE_SERVER_URL)) {
        $url = [string]$MIRA_OPENCODE_SERVER_URL
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$env:OPENCODE_SERVER_PASSWORD)) {
        $password = [string]$env:OPENCODE_SERVER_PASSWORD
    } elseif (-not [string]::IsNullOrWhiteSpace([string]$MIRA_OPENCODE_SERVER_PASSWORD)) {
        $password = [string]$MIRA_OPENCODE_SERVER_PASSWORD
    }
    if ([string]::IsNullOrWhiteSpace($url) -and [string]::IsNullOrWhiteSpace($password)) { return $null }
    return [pscustomobject]@{
        Path = 'explicit endpoint'
        Password = $password
        Url = $url.Trim().TrimEnd('/')
        ProcessId = 0
        Explicit = $true
    }
}

function Get-GemmaOpenCodeServiceFileCandidates {
    return @(
        (Join-Path $HOME '.local\state\opencode\service.json')
        (Join-Path $HOME '.config\opencode\service.json')
    )
}

function Get-GemmaOpenCodeCredentialEntries {
    # Every service.json GEMMA knows about. Files may contain extra keys such
    # as an "env" block with provider API keys; only password/url/pid matter
    # for authenticating to the server.
    $entries = New-Object 'System.Collections.Generic.List[object]'
    $override = Get-GemmaOpenCodeEndpointOverrides
    if ($null -ne $override) { [void]$entries.Add($override) }

    # Optional endpoint that publishes { url, password } for the current
    # server run (a remote runner can serve it on the tailnet). This keeps the
    # per-run password out of GEMMA's configuration.
    $passwordUrl = ''
    if (-not [string]::IsNullOrWhiteSpace([string]$env:OPENCODE_SERVER_PASSWORD_URL)) {
        $passwordUrl = [string]$env:OPENCODE_SERVER_PASSWORD_URL
    } elseif (-not [string]::IsNullOrWhiteSpace([string]$MIRA_OPENCODE_PASSWORD_URL)) {
        $passwordUrl = [string]$MIRA_OPENCODE_PASSWORD_URL
    }
    if (-not [string]::IsNullOrWhiteSpace($passwordUrl)) {
        try {
            $published = Invoke-RestMethod -Uri $passwordUrl -TimeoutSec 5 -ErrorAction Stop
            $publishedPassword = ''
            $publishedUrl = ''
            if ($null -ne $published.password) { $publishedPassword = [string]$published.password }
            if ($null -ne $published.url) { $publishedUrl = ([string]$published.url).Trim().TrimEnd('/') }
            if (-not [string]::IsNullOrWhiteSpace($publishedPassword)) {
                [void]$entries.Add([pscustomobject]@{
                    Path = $passwordUrl
                    Password = $publishedPassword
                    Url = $publishedUrl
                    ProcessId = 0
                    Explicit = $true
                })
            }
        } catch {}
    }

    foreach ($path in @(Get-GemmaOpenCodeServiceFileCandidates)) {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        try {
            $info = Get-Content -LiteralPath $path -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        } catch {
            continue
        }
        $password = ''
        if ($null -ne $info.password) { $password = [string]$info.password }
        $url = ''
        if ($null -ne $info.url) { $url = ([string]$info.url).Trim().TrimEnd('/') }
        $processId = 0
        if ($null -ne $info.pid) { try { $processId = [int]$info.pid } catch {} }
        [void]$entries.Add([pscustomobject]@{
            Path = $path
            Password = $password
            Url = $url
            ProcessId = $processId
        })
    }
    return @($entries.ToArray())
}

function Get-GemmaOpenCodeListeningPorts {
    param([int]$OwnerId = 0)
    $ports = New-Object 'System.Collections.Generic.List[int]'
    if ($OwnerId -le 0) { return @() }
    if (Get-Command 'Get-NetTCPConnection' -ErrorAction SilentlyContinue) {
        try {
            foreach ($connection in @(Get-NetTCPConnection -State Listen -OwningProcess $OwnerId -ErrorAction SilentlyContinue)) {
                if ($connection.LocalAddress -in @('127.0.0.1', '0.0.0.0', '::1', '::') -and
                    -not $ports.Contains([int]$connection.LocalPort)) {
                    [void]$ports.Add([int]$connection.LocalPort)
                }
            }
        } catch {}
        return @($ports.ToArray())
    }

    # Windows 7 has no Get-NetTCPConnection; parse netstat instead.
    try {
        foreach ($line in @(& netstat -ano -p tcp 2>$null)) {
            $parts = ([string]$line).Trim() -split '\s+'
            if ($parts.Count -lt 5 -or $parts[0] -ne 'TCP' -or $parts[3] -ne 'LISTENING') { continue }
            $netstatOwner = 0
            if (-not [int]::TryParse($parts[4], [ref]$netstatOwner) -or $netstatOwner -ne $OwnerId) { continue }
            $local = [string]$parts[1]
            $port = 0
            if ([int]::TryParse($local.Substring($local.LastIndexOf(':') + 1), [ref]$port) -and
                -not $ports.Contains($port)) {
                [void]$ports.Add($port)
            }
        }
    } catch {}
    return @($ports.ToArray())
}

function Get-GemmaOpenCodeListeningUrls {
    param([int[]]$ProcessIds = @())

    # All loopback ports served by the hinted processes, then any other
    # OpenCode process as a fallback when a service file is stale.
    $ports = New-Object 'System.Collections.Generic.List[int]'
    $addOwnerPorts = {
        param([int]$OwnerId)
        foreach ($port in @(Get-GemmaOpenCodeListeningPorts -OwnerId $OwnerId)) {
            if (-not $ports.Contains([int]$port)) { [void]$ports.Add([int]$port) }
        }
    }
    foreach ($processId in @($ProcessIds)) { & $addOwnerPorts $processId }
    if (Get-Command 'Get-NetTCPConnection' -ErrorAction SilentlyContinue) {
        try {
            foreach ($process in @(Get-Process -Name 'opencode' -ErrorAction SilentlyContinue)) { & $addOwnerPorts ([int]$process.Id) }
        } catch {}
    }

    return @($ports | ForEach-Object { 'http://127.0.0.1:' + $_ })
}

function New-GemmaOpenCodeService {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$Password,
        [int]$ProcessId = 0,
        [bool]$Started = $false
    )
    $service = [pscustomobject]@{
        Url = $Url.TrimEnd('/')
        Password = $Password
        Auth = (Get-GemmaOpenCodeAuthHeader -Password $Password)
        ProcessId = $ProcessId
        Started = $Started
    }
    $script:GemmaOpenCodeServiceCache = $service
    return $service
}

function Test-GemmaOpenCodeEndpoint {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$Password,
        [int]$TimeoutSec = 5
    )
    if ([string]::IsNullOrWhiteSpace($Url) -or [string]::IsNullOrWhiteSpace($Password)) { return $false }
    if ($Url -match '^(?i)https://') { Enable-GemmaOpenCodeTls12 }
    try {
        $headers = @{ Authorization = (Get-GemmaOpenCodeAuthHeader -Password $Password) }
        $null = Invoke-RestMethod -Uri ($Url.TrimEnd('/') + '/openapi.json') -Headers $headers -TimeoutSec $TimeoutSec -ErrorAction Stop
        return $true
    } catch {
        return $false
    }
}

function Start-GemmaOpenCodeServer {
    $command = Get-Command 'opencode' -ErrorAction SilentlyContinue
    if ($null -eq $command) { return $null }

    $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    try {
        $listener.Start()
        $port = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
    } finally {
        try { $listener.Stop() } catch {}
    }

    $logPath = Join-Path $env:TEMP ('gemma-opencode-server-' + [guid]::NewGuid().ToString('N') + '.log')
    $errorPath = $logPath + '.err'
    $serverArguments = @('serve', '--port', [string]$port, '--hostname', '127.0.0.1', '--print-logs')
    try {
        if ($command.CommandType -eq 'ExternalScript') {
            $shellPath = (Get-Process -Id $PID).Path
            $arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $command.Source) + $serverArguments
            $process = Start-Process -FilePath $shellPath -ArgumentList $arguments -RedirectStandardOutput $logPath -RedirectStandardError $errorPath -PassThru -WindowStyle Hidden
        } else {
            $process = Start-Process -FilePath $command.Source -ArgumentList $serverArguments -RedirectStandardOutput $logPath -RedirectStandardError $errorPath -PassThru -WindowStyle Hidden
        }
    } catch {
        return $null
    }

    $password = ''
    $deadline = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 300
        if (Test-Path -LiteralPath $logPath) {
            try { $logText = Get-Content -LiteralPath $logPath -Raw -ErrorAction Stop } catch { $logText = '' }
            $match = [regex]::Match([string]$logText, 'server password (\S+)')
            if ($match.Success) { $password = $match.Groups[1].Value; break }
        }
        try { $process.Refresh(); if ($process.HasExited) { break } } catch { break }
    }
    if ([string]::IsNullOrWhiteSpace($password)) { return $null }

    return [pscustomobject]@{
        Url = 'http://127.0.0.1:' + $port
        Password = $password
        Auth = (Get-GemmaOpenCodeAuthHeader -Password $password)
        ProcessId = [int]$process.Id
        Started = $true
    }
}

function Get-GemmaOpenCodeService {
    param([switch]$NoStart, [switch]$Refresh)

    if (-not $Refresh -and $null -ne $script:GemmaOpenCodeServiceCache) {
        return $script:GemmaOpenCodeServiceCache
    }

    $entries = @(Get-GemmaOpenCodeCredentialEntries)
    $passwords = New-Object 'System.Collections.Generic.List[string]'
    $urls = New-Object 'System.Collections.Generic.List[string]'
    $processIds = New-Object 'System.Collections.Generic.List[int]'
    $explicitEntry = $null
    foreach ($entry in $entries) {
        if ($entry.Explicit -and $null -eq $explicitEntry) { $explicitEntry = $entry }
        if (-not [string]::IsNullOrWhiteSpace($entry.Password) -and -not $passwords.Contains($entry.Password)) {
            [void]$passwords.Add($entry.Password)
        }
        if (-not [string]::IsNullOrWhiteSpace($entry.Url) -and -not $urls.Contains($entry.Url)) {
            [void]$urls.Add($entry.Url)
        }
        if ($entry.ProcessId -gt 0 -and -not $processIds.Contains($entry.ProcessId)) {
            [void]$processIds.Add($entry.ProcessId)
        }
    }

    if ($passwords.Count -eq 0) { return $null }

    # An explicit endpoint (environment or Defaults) is authoritative: use
    # only that URL and never fall back to a local server.
    if ($null -ne $explicitEntry -and -not [string]::IsNullOrWhiteSpace($explicitEntry.Url)) {
        foreach ($password in @($passwords.ToArray())) {
            if (Test-GemmaOpenCodeEndpoint -Url $explicitEntry.Url -Password $password) {
                return (New-GemmaOpenCodeService -Url $explicitEntry.Url -Password $password)
            }
        }
        return $null
    }

    # Cross-check every password against every URL from every service file.
    # A stale state file must not hide a valid password in the config file.
    foreach ($url in @($urls.ToArray())) {
        foreach ($password in @($passwords.ToArray())) {
            if (Test-GemmaOpenCodeEndpoint -Url $url -Password $password) {
                return (New-GemmaOpenCodeService -Url $url -Password $password -ProcessId $(if ($processIds.Count -gt 0) { $processIds[0] } else { 0 }))
            }
        }
    }

    # Fall back to ports owned by the hinted process or any other OpenCode
    # process, trying each known password.
    foreach ($url in @(Get-GemmaOpenCodeListeningUrls -ProcessIds @($processIds.ToArray()))) {
        if ($urls.Contains($url)) { continue }
        foreach ($password in @($passwords.ToArray())) {
            if (Test-GemmaOpenCodeEndpoint -Url $url -Password $password) {
                return (New-GemmaOpenCodeService -Url $url -Password $password -ProcessId $(if ($processIds.Count -gt 0) { $processIds[0] } else { 0 }))
            }
        }
    }

    if ($NoStart -or $null -ne $explicitEntry) { return $null }

    $started = Start-GemmaOpenCodeServer
    if ($null -ne $started) {
        $script:GemmaOpenCodeServiceCache = $started
        return $started
    }
    return $null
}

function Get-GemmaOpenCodeModels {
    param([switch]$Refresh)

    $ids = New-Object 'System.Collections.Generic.List[string]'
    $service = Get-GemmaOpenCodeService -NoStart
    if ($null -ne $service) {
        try {
            $response = Invoke-RestMethod -Uri ($service.Url + '/api/model') -Headers @{ Authorization = $service.Auth } -TimeoutSec 15 -ErrorAction Stop
            foreach ($item in @($response.data)) {
                if ($null -eq $item) { continue }
                if ([string]$item.providerID -ne 'opencode') { continue }
                if ($item.enabled -eq $false) { continue }
                $isFree = $true
                try {
                    $cost = @($item.cost)
                    if ($cost.Count -gt 0 -and $null -ne $cost[0] -and $null -ne $cost[0].input) {
                        if (([double]$cost[0].input) -gt 0) { $isFree = $false }
                    }
                } catch {}
                if (-not $isFree) { continue }
                $id = ([string]$item.id).Trim()
                if (-not [string]::IsNullOrWhiteSpace($id) -and -not $ids.Contains($id)) { [void]$ids.Add($id) }
                # Remember the model's variants (for example low/high/max).
                # They select the upstream reasoning effort when a session is
                # created.
                if (-not [string]::IsNullOrWhiteSpace($id)) {
                    $variantIds = New-Object 'System.Collections.Generic.List[string]'
                    foreach ($variant in @($item.variants)) {
                        if ($null -eq $variant) { continue }
                        $variantId = ([string]$variant.id).Trim()
                        if (-not [string]::IsNullOrWhiteSpace($variantId) -and -not $variantIds.Contains($variantId)) {
                            [void]$variantIds.Add($variantId)
                        }
                    }
                    $script:GemmaOpenCodeModelVariants[$id] = @($variantIds.ToArray())
                }
            }
        } catch {}
    }

    if ($ids.Count -eq 0) {
        foreach ($id in @($script:GemmaOpenCodeFallbackModels)) {
            if (-not [string]::IsNullOrWhiteSpace([string]$id) -and -not $ids.Contains([string]$id)) {
                [void]$ids.Add([string]$id)
            }
        }
    }

    $models = New-Object 'System.Collections.Generic.List[object]'
    foreach ($id in @($ids.ToArray() | Sort-Object)) {
        [void]$models.Add([pscustomobject]@{
            name = [string]$id
            displayName = [string]$id
            supportedGenerationMethods = @('generateContent')
        })
    }
    return @($models.ToArray())
}

function Build-GemmaOpenCodePrompt {
    param(
        [object]$SystemInstruction,
        [System.Collections.IList]$Contents
    )

    # Reuse the OpenAI message normalizer so GEMMA's conversation shape is
    # flattened exactly once, including any tool history left over from a
    # previous provider.
    $messages = ConvertTo-GemmaOpenAIMessages -SystemInstruction $SystemInstruction -Contents $Contents

    $builder = New-Object System.Text.StringBuilder
    [void]$builder.AppendLine('Continue the conversation below. Reply only as the assistant to the final user message. Do not repeat the transcript.')
    [void]$builder.AppendLine()
    foreach ($message in $messages) {
        if ($null -eq $message) { continue }
        $role = [string]$message.role
        $content = $message.content
        if ($null -eq $content) { $content = '' }
        if ($content -isnot [string]) {
            $textParts = New-Object 'System.Collections.Generic.List[string]'
            foreach ($part in @($content)) {
                if ($null -eq $part) { continue }
                # ConvertTo-GemmaOpenAIMessages returns content as an array of
                # plain strings; other providers may return typed parts.
                if ($part -is [string]) { [void]$textParts.Add($part) }
                elseif ($null -ne $part.text) { [void]$textParts.Add([string]$part.text) }
                elseif ($null -ne $part.image_url) { [void]$textParts.Add('[image omitted]') }
                else { [void]$textParts.Add([string]$part) }
            }
            $content = ($textParts.ToArray() -join [Environment]::NewLine)
        }

        $label = switch ($role) {
            'system' { 'System' }
            'assistant' { 'Assistant' }
            'tool' { 'Tool' }
            default { 'User' }
        }
        [void]$builder.AppendLine('[' + $label + ']')
        [void]$builder.AppendLine([string]$content)
        [void]$builder.AppendLine()
    }

    return $builder.ToString().Trim()
}

function Get-GemmaOpenCodeVariant {
    param(
        [Parameter(Mandatory = $true)][string]$Model,
        [string]$Effort = ''
    )

    # The free models expose named variants that set the upstream reasoning
    # effort. Map GEMMA's effort to the closest variant the model has.
    if ([string]::IsNullOrWhiteSpace($Effort) -or $Effort -in @('none')) { return '' }
    $variants = @()
    if ($null -ne $script:GemmaOpenCodeModelVariants -and $script:GemmaOpenCodeModelVariants.ContainsKey($Model)) {
        $variants = @($script:GemmaOpenCodeModelVariants[$Model])
    }
    if ($variants.Count -eq 0) { return '' }
    if ($variants -contains $Effort) { return $Effort }

    $rank = @{ minimal = 0; low = 1; medium = 2; high = 3; xhigh = 4; max = 5 }
    $requestedRank = if ($rank.ContainsKey($Effort)) { [int]$rank[$Effort] } else { 2 }
    $best = ''
    $bestDistance = [int]::MaxValue
    foreach ($variant in $variants) {
        $variantRank = if ($rank.ContainsKey([string]$variant)) { [int]$rank[[string]$variant] } else { 2 }
        $distance = [Math]::Abs($variantRank - $requestedRank)
        if ($distance -lt $bestDistance) {
            $bestDistance = $distance
            $best = [string]$variant
        }
    }
    return $best
}

function New-GemmaOpenCodeRequest {
    param(
        [Parameter(Mandatory = $true)][string]$Prompt,
        [Parameter(Mandatory = $true)][string]$Model
    )

    $service = Get-GemmaOpenCodeService
    if ($null -eq $service) {
        $override = Get-GemmaOpenCodeEndpointOverrides
        if ($null -ne $override -and -not [string]::IsNullOrWhiteSpace($override.Url)) {
            throw ("OpenCode server at {0} is not reachable or rejected the password. Check OPENCODE_SERVER_URL/OPENCODE_SERVER_PASSWORD and the server's service.json password." -f $override.Url)
        }
        throw 'OpenCode is not available. Start OpenCode once so it writes its service credentials, or set OPENCODE_SERVER_URL and OPENCODE_SERVER_PASSWORD for a remote server.'
    }
    if ($service.Url -match '^(?i)https://') { Enable-GemmaOpenCodeTls12 }

    $headers = @{
        Authorization = $service.Auth
        'Content-Type' = 'application/json'
    }
    $sessionBody = @{
        title = 'GEMMA'
        model = @{
            id = [string]$Model
            providerID = 'opencode'
        }
    }
    $effort = ''
    if (Get-Command 'Get-GemmaRequestEffort' -ErrorAction SilentlyContinue) {
        try { $effort = [string](Get-GemmaRequestEffort -Provider 'opencode' -Model $Model) } catch { $effort = '' }
    }
    $variant = Get-GemmaOpenCodeVariant -Model ([string]$Model) -Effort $effort
    if (-not [string]::IsNullOrWhiteSpace($variant)) {
        $sessionBody.model.variant = $variant
    }
    $sessionBody = $sessionBody | ConvertTo-Json -Depth 6

    $session = Invoke-RestMethod -Uri ($service.Url + '/api/session') -Method Post -Headers $headers -Body $sessionBody -TimeoutSec 30 -ErrorAction Stop
    $sessionId = [string]$session.data.id
    if ([string]::IsNullOrWhiteSpace($sessionId)) {
        throw 'OpenCode did not return a session ID.'
    }

    $body = @{ prompt = [string]$Prompt } | ConvertTo-Json -Depth 4
    return [pscustomobject]@{
        Url = $service.Url + '/api/session/' + $sessionId + '/generate'
        Headers = @{ Authorization = $service.Auth }
        Body = $body
        SessionId = $sessionId
        Service = $service
    }
}

function ConvertFrom-GemmaOpenCodeResponse {
    param([Parameter(Mandatory = $true)]$Response)

    if ($null -eq $Response.data) {
        $detail = ''
        if ($null -ne $Response.message) { $detail = [string]$Response.message }
        elseif ($null -ne $Response.error -and $null -ne $Response.error.message) { $detail = [string]$Response.error.message }
        if ([string]::IsNullOrWhiteSpace($detail)) { $detail = 'No response data returned.' }
        throw ('OpenCode generation failed. ' + $detail)
    }

    $text = [string]$Response.data.text
    if ([string]::IsNullOrWhiteSpace($text)) { $text = '' }

    $inputTokens = 0
    $outputTokens = 0
    $tokens = $Response.data.tokens
    if ($null -ne $tokens) {
        try { if ($null -ne $tokens.input) { $inputTokens = [int]$tokens.input } } catch {}
        try { if ($null -ne $tokens.output) { $outputTokens = [int]$tokens.output } } catch {}
    }

    return [pscustomobject]@{
        candidates = @([pscustomobject]@{
            content = [pscustomobject]@{
                role = 'model'
                parts = @([pscustomobject]@{ text = $text })
            }
            finishReason = 'STOP'
        })
        usageMetadata = [pscustomobject]@{
            promptTokenCount = $inputTokens
            candidatesTokenCount = $outputTokens
        }
        opencode = [pscustomobject]@{
            cost = $Response.data.cost
            tokens = $tokens
        }
    }
}
