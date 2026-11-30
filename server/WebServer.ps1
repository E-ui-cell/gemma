# WINDOWS POWERSHELL 5.1
# Local OpenAI-compatible HTTP gateway. Loopback-only listener; upstream calls
# use the explicitly configured OpenAI key candidates and selected model.

$script:GemmaWebServerJob = $null
$script:GemmaWebServerPort = 0

function Start-GemmaWebServer {
    param([int]$Port = 8765)

    if ($script:Provider -ne 'openai') {
        throw "The local OpenAI-compatible server currently requires .provider openai (active provider: '$script:Provider')."
    }
    if ($Port -lt 1024 -or $Port -gt 65535) {
        throw 'Choose a TCP port from 1024 through 65535.'
    }
    if ($null -ne $script:GemmaWebServerJob -and $script:GemmaWebServerJob.State -eq 'Running') {
        throw "GEMMA web server is already running on port $script:GemmaWebServerPort. Use .webserver status or .webserver stop."
    }

    $apiKeys = @(Get-GemmaOpenAIApiKeys | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    if ($apiKeys.Count -eq 0) {
        throw 'No OpenAI API keys are configured. Configure an OpenAI key before starting the server.'
    }

    $tokenBytes = New-Object byte[] 32
    $random = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $random.GetBytes($tokenBytes) } finally { $random.Dispose() }
    $serverToken = ([BitConverter]::ToString($tokenBytes)).Replace('-', '').ToLowerInvariant()
    $workerConfig = @{
        Port = $Port
        Model = [string]$script:MODEL
        ApiKeys = @($apiKeys)
        Token = $serverToken
    }

    $worker = {
        param($Config)
        $ErrorActionPreference = 'Stop'
        Add-Type -AssemblyName System.Net.Http
        $listener = New-Object System.Net.HttpListener
        $prefix = 'http://127.0.0.1:{0}/' -f [int]$Config.Port
        $listener.Prefixes.Add($prefix)
        $httpClient = New-Object System.Net.Http.HttpClient
        $httpClient.Timeout = [System.Threading.Timeout]::InfiniteTimeSpan
        $maxBodyBytes = 10MB

        function Write-GemmaHttpJson {
            param($Context, [int]$StatusCode, [object]$Value)
            $bytes = [System.Text.Encoding]::UTF8.GetBytes(($Value | ConvertTo-Json -Depth 30 -Compress))
            $Context.Response.StatusCode = $StatusCode
            $Context.Response.ContentType = 'application/json; charset=utf-8'
            $Context.Response.Headers['Cache-Control'] = 'no-store'
            $Context.Response.ContentLength64 = $bytes.Length
            $Context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
            $Context.Response.Close()
        }

        function Read-GemmaHttpBody {
            param($Request, [long]$MaximumBytes)
            if ($Request.ContentLength64 -gt $MaximumBytes) { throw 'REQUEST_TOO_LARGE' }
            $memory = New-Object System.IO.MemoryStream
            $buffer = New-Object byte[] 81920
            try {
                while (($read = $Request.InputStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                    if (($memory.Length + $read) -gt $MaximumBytes) { throw 'REQUEST_TOO_LARGE' }
                    $memory.Write($buffer, 0, $read)
                }
                return ,$memory.ToArray()
            } finally { $memory.Dispose() }
        }

        function Write-GemmaUpstreamResponse {
            param($Context, $UpstreamResponse)
            $Context.Response.StatusCode = [int]$UpstreamResponse.StatusCode
            $contentType = $UpstreamResponse.Content.Headers.ContentType
            if ($null -ne $contentType) { $Context.Response.ContentType = $contentType.ToString() }
            foreach ($header in $UpstreamResponse.Headers) {
                if ($header.Key -in @('Transfer-Encoding','Content-Length','Connection','Keep-Alive','Proxy-Authenticate','Proxy-Authorization','TE','Trailer','Upgrade')) { continue }
                try { $Context.Response.Headers[$header.Key] = [string]::Join(',', @($header.Value)) } catch {}
            }
            foreach ($header in $UpstreamResponse.Content.Headers) {
                if ($header.Key -in @('Content-Type','Content-Length','Transfer-Encoding','Content-Encoding')) { continue }
                try { $Context.Response.Headers[$header.Key] = [string]::Join(',', @($header.Value)) } catch {}
            }
            $Context.Response.Headers['Cache-Control'] = 'no-store'
            $Context.Response.SendChunked = $true
            $source = $UpstreamResponse.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
            $buffer = New-Object byte[] 65536
            try {
                while (($read = $source.Read($buffer, 0, $buffer.Length)) -gt 0) {
                    $Context.Response.OutputStream.Write($buffer, 0, $read)
                    $Context.Response.OutputStream.Flush()
                }
            } finally { $source.Dispose() }
            $Context.Response.Close()
        }

        try {
            $listener.Start()
            while ($listener.IsListening) {
                $context = $null
                try { $context = $listener.GetContext() }
                catch [System.Net.HttpListenerException] { break }
                catch [System.ObjectDisposedException] { break }

                try {
                    $request = $context.Request
                    $path = $request.Url.AbsolutePath.TrimEnd('/')
                    if ([string]::IsNullOrEmpty($path)) { $path = '/' }
                    $method = $request.HttpMethod.ToUpperInvariant()

                    if ($path -eq '/health' -and $method -eq 'GET') {
                        Write-GemmaHttpJson -Context $context -StatusCode 200 -Value @{ status='ok'; provider='openai'; model=[string]$Config.Model }
                        continue
                    }

                    # Authenticate all model endpoints. Bind only to IPv4 loopback;
                    # do not expose this credential-forwarding proxy to the LAN.
                    $authorization = [string]$request.Headers['Authorization']
                    $expected = 'Bearer ' + [string]$Config.Token
                    if (-not [string]::Equals($authorization, $expected, [StringComparison]::Ordinal)) {
                        Write-GemmaHttpJson -Context $context -StatusCode 401 -Value @{ error=@{ message='Unauthorized'; type='authentication_error'; code='invalid_api_key' } }
                        continue
                    }

                    if ($path -eq '/v1/models' -and $method -eq 'GET') {
                        Write-GemmaHttpJson -Context $context -StatusCode 200 -Value @{
                            object = 'list'
                            data = @(@{ id=[string]$Config.Model; object='model'; created=0; owned_by='gemma' })
                        }
                        continue
                    }

                    if ($method -ne 'POST' -or $path -notin @('/v1/chat/completions','/v1/responses')) {
                        Write-GemmaHttpJson -Context $context -StatusCode 404 -Value @{ error=@{ message='Endpoint not found'; type='invalid_request_error'; code='not_found' } }
                        continue
                    }

                    $requestBytes = Read-GemmaHttpBody -Request $request -MaximumBytes $maxBodyBytes
                    $requestText = [System.Text.Encoding]::UTF8.GetString($requestBytes)
                    try { $payload = $requestText | ConvertFrom-Json -ErrorAction Stop }
                    catch {
                        Write-GemmaHttpJson -Context $context -StatusCode 400 -Value @{ error=@{ message='Request body must be valid JSON.'; type='invalid_request_error'; code='invalid_json' } }
                        continue
                    }
                    # Keep server-side model selection authoritative; callers can
                    # use any placeholder model ID without overriding configuration.
                    $payload.model = [string]$Config.Model
                    $requestBytes = [System.Text.Encoding]::UTF8.GetBytes(($payload | ConvertTo-Json -Depth 100 -Compress))
                    $upstreamPath = $path
                    $lastResponse = $null
                    $lastError = $null
                    $completed = $false

                    for ($keyOffset = 0; $keyOffset -lt @($Config.ApiKeys).Count -and -not $completed; $keyOffset++) {
                        for ($attempt = 0; $attempt -lt 3 -and -not $completed; $attempt++) {
                            $message = $null
                            $content = $null
                            $upstream = $null
                            try {
                                $message = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Post, ('https://api.openai.com' + $upstreamPath))
                                $message.Headers.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue('Bearer', [string]$Config.ApiKeys[$keyOffset])
                                $message.Headers.Accept.ParseAdd([string]$(if ($payload.stream) { 'text/event-stream' } else { 'application/json' }))
                                $content = New-Object System.Net.Http.ByteArrayContent(,$requestBytes)
                                $content.Headers.ContentType = New-Object System.Net.Http.Headers.MediaTypeHeaderValue('application/json')
                                $message.Content = $content
                                $upstream = $httpClient.SendAsync($message, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
                                $lastResponse = $upstream
                                $status = [int]$upstream.StatusCode
                                $retryable = $status -in @(408,409,429,500,502,503,504)
                                $rotateKey = ($status -eq 401)

                                if ($rotateKey -and $keyOffset -lt (@($Config.ApiKeys).Count - 1)) {
                                    $upstream.Dispose()
                                    $message.Dispose()
                                    if ($null -ne $content) { $content.Dispose() }
                                    break
                                }
                                if ($retryable -and $attempt -lt 2) {
                                    $retryDelay = [int][Math]::Min(8,[Math]::Pow(2,$attempt))
                                    $retryAfterValue = ''
                                    if ($upstream.Headers.RetryAfter -and $upstream.Headers.RetryAfter.Delta) {
                                        $retryAfterValue = [string][Math]::Ceiling($upstream.Headers.RetryAfter.Delta.TotalSeconds)
                                    }
                                    $requestedDelay = 0
                                    if ([int]::TryParse($retryAfterValue,[ref]$requestedDelay) -and $requestedDelay -gt 0) {
                                        $retryDelay = [int][Math]::Min(15,$requestedDelay)
                                    }
                                    $upstream.Dispose()
                                    $message.Dispose()
                                    if ($null -ne $content) { $content.Dispose() }
                                    Start-Sleep -Seconds $retryDelay
                                    continue
                                }

                                Write-GemmaUpstreamResponse -Context $context -UpstreamResponse $upstream
                                $completed = $true
                            } catch {
                                $lastError = $_.Exception.Message
                                if ($context.Response.OutputStream.CanWrite -and -not $completed -and $null -eq $lastResponse) {
                                    if ($attempt -lt 2) {
                                        Start-Sleep -Seconds ([int][Math]::Min(8,[Math]::Pow(2,$attempt)))
                                        continue
                                    }
                                }
                                if (-not $completed) {
                                    try {
                                        Write-GemmaHttpJson -Context $context -StatusCode 502 -Value @{ error=@{ message=('Upstream request failed: ' + $lastError); type='server_error'; code='upstream_error' } }
                                        $completed = $true
                                    } catch { try { $context.Response.Abort() } catch {} }
                                }
                            } finally {
                                if ($null -ne $upstream) { $upstream.Dispose() }
                                if ($null -ne $message) { $message.Dispose() }
                                if ($null -ne $content) { $content.Dispose() }
                            }
                        }
                        if ($completed) { break }
                    }

                    if (-not $completed) {
                        try {
                            if ($null -ne $lastResponse) {
                                Write-GemmaUpstreamResponse -Context $context -UpstreamResponse $lastResponse
                            } else {
                                Write-GemmaHttpJson -Context $context -StatusCode 502 -Value @{ error=@{ message=('Upstream request failed: ' + [string]$lastError); type='server_error'; code='upstream_error' } }
                            }
                        } catch { try { $context.Response.Abort() } catch {} }
                    }
                } catch {
                    $message = [string]$_.Exception.Message
                    $status = if ($message -eq 'REQUEST_TOO_LARGE') { 413 } else { 500 }
                    try { Write-GemmaHttpJson -Context $context -StatusCode $status -Value @{ error=@{ message=$message; type='server_error'; code='request_failed' } } }
                    catch { try { $context.Response.Abort() } catch {} }
                }
            }
        } finally {
            try { if ($listener.IsListening) { $listener.Stop() } } catch {}
            try { $listener.Close() } catch {}
            try { $httpClient.Dispose() } catch {}
        }
    }

    $job = Start-Job -Name ('Gemma-WebServer-{0}' -f $Port) -ArgumentList (,$workerConfig) -ScriptBlock $worker
    Start-Sleep -Milliseconds 500
    if ($job.State -ne 'Running') {
        $reason = ''
        try { $reason = [string]$job.ChildJobs[0].JobStateInfo.Reason.Message } catch {}
        try { Remove-Job -Job $job -Force -ErrorAction SilentlyContinue } catch {}
        if ([string]::IsNullOrWhiteSpace($reason)) { $reason = 'Could not start the HTTP listener. The port may already be in use or Windows may require a URL reservation.' }
        throw "GEMMA web server failed to start: $reason"
    }

    $script:GemmaWebServerJob = $job
    $script:GemmaWebServerPort = $Port
    Write-Host "GEMMA server listening at http://127.0.0.1:$Port" -ForegroundColor Green
    Write-Host 'OpenAI-compatible endpoints: GET /health, GET /v1/models, POST /v1/chat/completions, POST /v1/responses' -ForegroundColor Gray
    Write-Host 'Use this value as the OpenAI API key in your client:' -ForegroundColor Yellow
    Write-Host $serverToken -ForegroundColor Cyan
    Write-Host 'The server is loopback-only. Keep the token private; stop it with .webserver stop.' -ForegroundColor DarkGray
}

function Stop-GemmaWebServer {
    if ($null -eq $script:GemmaWebServerJob) {
        Write-Host '[GEMMA web server is not running.]' -ForegroundColor Yellow
        return
    }
    try {
        if ($script:GemmaWebServerJob.State -eq 'Running') {
            Stop-Job -Job $script:GemmaWebServerJob -ErrorAction SilentlyContinue
        }
        Remove-Job -Job $script:GemmaWebServerJob -Force -ErrorAction SilentlyContinue
    } finally {
        $script:GemmaWebServerJob = $null
        $script:GemmaWebServerPort = 0
    }
    Write-Host '[GEMMA web server stopped.]' -ForegroundColor Green
}

function Invoke-GemmaWebServerCommand {
    param([string]$Argument = '')
    $value = $Argument.Trim()
    if ($value -match '^(?i)start(?:\s+(\d+))?$') {
        $port = 8765
        if ($matches[1]) {
            $parsedPort = 0
            if (-not [int]::TryParse($matches[1], [ref]$parsedPort)) {
                Write-Host 'Port must be an integer from 1024 through 65535.' -ForegroundColor Yellow
                return
            }
            $port = $parsedPort
        }
        try { Start-GemmaWebServer -Port $port }
        catch { Write-Host ("[Could not start web server: {0}]" -f $_.Exception.Message) -ForegroundColor Red }
        return
    }
    if ($value -match '^(?i)stop$') { Stop-GemmaWebServer; return }
    if ($value -match '^(?i)status$' -or [string]::IsNullOrWhiteSpace($value)) {
        if ($null -ne $script:GemmaWebServerJob -and $script:GemmaWebServerJob.State -eq 'Running') {
            Write-Host "[GEMMA web server running at http://127.0.0.1:$script:GemmaWebServerPort]" -ForegroundColor Green
        } elseif ($null -ne $script:GemmaWebServerJob) {
            Write-Host ("[GEMMA web server is not running; job state: {0}. Use .webserver start to restart.]" -f $script:GemmaWebServerJob.State) -ForegroundColor Yellow
        } else {
            Write-Host '[GEMMA web server is not running.]' -ForegroundColor Yellow
        }
        Write-Host 'Usage: .webserver start [port] | .webserver status | .webserver stop' -ForegroundColor DarkGray
        return
    }
    Write-Host 'Usage: .webserver start [port] | .webserver status | .webserver stop' -ForegroundColor Yellow
}
