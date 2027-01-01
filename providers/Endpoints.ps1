# WINDOWS POWERSHELL 5.1 / POWERSHELL 7+
# Endpoint registry + dead-host health cache (hydrogen-rev step 0).
# Overrides: ~/.gemma/endpoints.json  e.g. { "antigravity": ["https://.../v1internal:"] }
# An endpoint is marked dead only on transient failures (0, 408, 429, 5xx).
# 404/410 and other client errors never mark a host dead.

if ($null -eq $script:GemmaEndpoints) { $script:GemmaEndpoints = @{} }
if ($null -eq $script:GemmaDeadHosts) { $script:GemmaDeadHosts = @{} }
$script:GemmaEndpointDeadMinutes = 10

# Offline test seam. It is active only in an explicitly marked test process and
# can target loopback HTTP only, so API credentials cannot be redirected remotely.
function Resolve-GemmaRequestUrl {
    param([Parameter(Mandatory = $true)][string]$Url)
    $base = [string]$env:GEMMA_TEST_BASE_URL
    $testMode = ([string]$env:GEMMA_TEST_MODE -eq '1')
    if (-not $testMode) {
        if (-not [string]::IsNullOrWhiteSpace($base)) {
            throw 'GEMMA_TEST_BASE_URL requires GEMMA_TEST_MODE=1; refusing to redirect API traffic.'
        }
        return $Url
    }
    if ([string]::IsNullOrWhiteSpace($base)) {
        throw 'GEMMA_TEST_MODE=1 requires a loopback GEMMA_TEST_BASE_URL.'
    }
    $parsed = $null
    if (-not [Uri]::TryCreate($base, [UriKind]::Absolute, [ref]$parsed) -or $parsed.Scheme -ne 'http' -or -not $parsed.IsLoopback) {
        throw 'GEMMA_TEST_BASE_URL must be a loopback http URL; refusing to redirect API traffic.'
    }
    if ($parsed.UserInfo -or $parsed.Query -or $parsed.Fragment -or $parsed.AbsolutePath -ne '/') {
        throw 'GEMMA_TEST_BASE_URL must not include credentials, a path, a query, or a fragment.'
    }
    $target = [Uri]$Url
    return ($base.TrimEnd('/') + '/' + $target.Host + $target.PathAndQuery)
}

function Get-GemmaEndpointConfig {
    if ($null -ne $script:GemmaEndpointConfigCache) { return $script:GemmaEndpointConfigCache }
    $config = @{}
    $path = Join-Path (Join-Path $HOME '.gemma') 'endpoints.json'
    if (Test-Path -LiteralPath $path -PathType Leaf) {
        try {
            $raw = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($prop in $raw.PSObject.Properties) { $config[[string]$prop.Name.ToLowerInvariant()] = @($prop.Value | ForEach-Object { [string]$_ }) }
        } catch { $config = @{} }
    }
    $script:GemmaEndpointConfigCache = $config
    return $config
}

function Get-GemmaEndpoints {
    param([Parameter(Mandatory = $true)][string]$Kind)
    $key = $Kind.ToLowerInvariant()
    $config = Get-GemmaEndpointConfig
    if ($config.ContainsKey($key) -and @($config[$key]).Count -gt 0) {
        $configured = @($config[$key])
        if ($key -eq 'antigravity') {
            $productionHost = 'cloudcode-pa.googleapis.com'
            $hasProduction = $false
            foreach ($candidate in $configured) {
                try { if (([uri]$candidate).Host -ieq $productionHost) { $hasProduction = $true } } catch {}
            }
            if (-not $hasProduction) { $configured += 'https://cloudcode-pa.googleapis.com' }
        }
        return $configured
    }
    switch ($key) {
        # Order is evidence-based (2-helper.md probe): the *.sandbox.googleapis.com
        # hosts returned 403 for this account under both UAs, while
        # daily-cloudcode-pa.googleapis.com and production succeeded. The
        # production host stays mandatory in the chain; sandbox hosts remain
        # available for environments where they are accepted.
        'antigravity' { return @('https://daily-cloudcode-pa.googleapis.com', 'https://cloudcode-pa.googleapis.com', 'https://daily-cloudcode-pa.sandbox.googleapis.com', 'https://autopush-cloudcode-pa.sandbox.googleapis.com') }
        'gemini'      { return @('https://generativelanguage.googleapis.com/v1beta') }
        default       { return @() }
    }
}

function Test-GemmaEndpointTransientStatus {
    param([int]$Status)
    return ($Status -eq 0 -or $Status -eq 408 -or $Status -eq 429 -or ($Status -ge 500 -and $Status -le 599))
}

function Test-GemmaEndpointDead {
    param([Parameter(Mandatory = $true)][string]$Url)
    $hostKey = ''
    try { $hostKey = ([uri]$Url).Host.ToLowerInvariant() } catch { $hostKey = $Url.ToLowerInvariant() }
    if (-not $script:GemmaDeadHosts.ContainsKey($hostKey)) { return $false }
    $until = [datetime]$script:GemmaDeadHosts[$hostKey]
    if ((Get-Date) -ge $until) { [void]$script:GemmaDeadHosts.Remove($hostKey); return $false }
    return $true
}

function Mark-GemmaEndpointDead {
    param([Parameter(Mandatory = $true)][string]$Url, [int]$Status = 0)
    if (-not (Test-GemmaEndpointTransientStatus -Status $Status)) { return $false }
    $hostKey = ''
    try { $hostKey = ([uri]$Url).Host.ToLowerInvariant() } catch { $hostKey = $Url.ToLowerInvariant() }
    $script:GemmaDeadHosts[$hostKey] = (Get-Date).AddMinutes([double]$script:GemmaEndpointDeadMinutes)
    return $true
}

function Get-GemmaLiveEndpoints {
    param([Parameter(Mandatory = $true)][string]$Kind)
    $all = @(Get-GemmaEndpoints -Kind $Kind)
    $live = @($all | Where-Object { -not (Test-GemmaEndpointDead -Url $_) })
    if ($live.Count -eq 0) { return $all }
    return $live
}

function Resolve-GemmaRetryAfterSeconds {
    param([AllowNull()][object]$HeaderValue)
    if ($null -eq $HeaderValue) { return 0 }
    $text = ([string]$HeaderValue).Trim()
    if ([string]::IsNullOrWhiteSpace($text)) { return 0 }
    $seconds = 0
    if ([int]::TryParse($text, [ref]$seconds)) { return [Math]::Max(0, $seconds) }
    # RFC 9110 HTTP-date, e.g. "Wed, 21 Oct 2015 07:28:00 GMT"
    $parsed = [datetime]::MinValue
    $styles = [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal
    if ([datetime]::TryParse($text, [Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$parsed)) {
        return [Math]::Max(0, [int][Math]::Ceiling(($parsed - (Get-Date).ToUniversalTime()).TotalSeconds))
    }
    return 0
}

function Split-GemmaQualifiedModel {
    param([AllowNull()][object]$Value)
    if ($null -eq $Value) { return $null }
    $text = ([string]$Value).Trim()
    if (-not $text) { return $null }
    $knownProviders = @('openai', 'antigravity', 'gemini', 'groq', 'nvidia', 'nim', 'opencode')
    if ($text -match '^([a-zA-Z0-9_-]+):(.+)$') {
        $providerCandidate = $matches[1].ToLowerInvariant()
        if ($providerCandidate -notin $knownProviders) { return $null }
        if ($providerCandidate -eq 'nim') { $providerCandidate = 'nvidia' }
        return [pscustomobject]@{ Provider = $providerCandidate; Model = $matches[2].Trim(); Qualified = $true }
    }
    if ($text -match '^([a-zA-Z0-9_-]+)/(.+)$' -and $text -notmatch '^openai/gpt-oss') {
        $providerCandidate = $matches[1].ToLowerInvariant()
        if ($providerCandidate -notin $knownProviders) { return $null }
        if ($providerCandidate -eq 'nim') { $providerCandidate = 'nvidia' }
        return [pscustomobject]@{ Provider = $providerCandidate; Model = $matches[2].Trim(); Qualified = $true }
    }
    return $null
}

function Read-GemmaHttpFailureInfo {
    param([Parameter(Mandatory = $true)]$ErrorRecord)
    $status = 0; $body = ''; $retryAfter = 0; $headersMap = @{}
    $resp = $null
    $cursor = $ErrorRecord.Exception
    while ($null -ne $cursor -and $null -eq $resp) {
        try { $resp = $cursor.Response } catch {}
        if ($null -eq $resp) { try { $cursor = $cursor.InnerException } catch { $cursor = $null } }
    }
    if ($null -ne $resp) {
        try { $status = [int]$resp.StatusCode } catch {}
        if ($resp -is [System.Net.HttpWebResponse]) {
            try { $retryAfter = Resolve-GemmaRetryAfterSeconds -HeaderValue $resp.Headers['Retry-After'] } catch {}
            try {
                foreach ($hk in @($resp.Headers.AllKeys)) { $headersMap[([string]$hk).ToLowerInvariant()] = [string]$resp.Headers[$hk] }
            } catch {}
            try {
                $s = $resp.GetResponseStream()
                if ($null -ne $s) { $r = New-Object IO.StreamReader($s, [Text.Encoding]::UTF8); $body = $r.ReadToEnd(); $r.Dispose(); $s.Dispose() }
            } catch {}
        } else {
            # PowerShell 7+ HttpResponseMessage (no GetResponseStream/AllKeys)
            try {
                foreach ($kv in $resp.Headers) {
                    $headersMap[([string]$kv.Key).ToLowerInvariant()] = ([string]::Join(',', @($kv.Value)))
                }
                if ($headersMap.ContainsKey('retry-after')) { $retryAfter = Resolve-GemmaRetryAfterSeconds -HeaderValue $headersMap['retry-after'] }
            } catch {}
            try {
                if ($null -ne $resp.Content) { $body = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult() }
            } catch {}
        }
    }
    if (-not $body) {
        try { if ($null -ne $ErrorRecord.ErrorDetails -and $ErrorRecord.ErrorDetails.Message) { $body = [string]$ErrorRecord.ErrorDetails.Message } } catch {}
    }
    return [pscustomobject]@{ Status = $status; Body = $body; RetryAfter = $retryAfter; Headers = $headersMap }
}

function Remove-GemmaStaleCacheFiles {
    param(
        [Parameter(Mandatory = $true)][string]$Directory,
        [int]$MaxMB = 100,
        [int]$TtlDays = 7
    )
    if (-not (Test-Path -LiteralPath $Directory -PathType Container)) { return }
    $cutoff = (Get-Date).AddDays(-[double]$TtlDays)
    $files = @(Get-ChildItem -LiteralPath $Directory -File -Recurse -ErrorAction SilentlyContinue)
    foreach ($file in $files) {
        if ($file.LastWriteTime -lt $cutoff) { try { Remove-Item -LiteralPath $file.FullName -Force -ErrorAction Stop } catch {} }
    }
    $files = @(Get-ChildItem -LiteralPath $Directory -File -Recurse -ErrorAction SilentlyContinue | Sort-Object LastWriteTime)
    $total = 0L
    foreach ($file in $files) { $total += [long]$file.Length }
    $maxBytes = [long]$MaxMB * 1MB
    foreach ($file in $files) {
        if ($total -le $maxBytes) { break }
        try { Remove-Item -LiteralPath $file.FullName -Force -ErrorAction Stop; $total -= [long]$file.Length } catch {}
    }
}
