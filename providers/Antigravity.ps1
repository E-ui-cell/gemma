function Get-AntigravityClientCredentials {
    # Public installed-app credentials from the Antigravity-compatible client reference.
    # They are not user credentials; user refresh/access tokens are stored separately.
    $idBytes = @(49,48,55,49,48,48,54,48,54,48,53,57,49,45,116,109,104,115,115,105,110,50,104,50,49,108,99,114,101,50,51,53,118,116,111,108,111,106,104,52,103,52,48,51,101,112,46,97,112,112,115,46,103,111,111,103,108,101,117,115,101,114,99,111,110,116,101,110,116,46,99,111,109)
    $secretBytes = @(71,79,67,83,80,88,45,75,53,56,70,87,82,52,56,54,76,100,76,74,49,109,76,66,56,115,88,67,52,122,54,113,68,65,102)
    $clientId = if ($env:AGY_GOOGLE_CLIENT_ID) { $env:AGY_GOOGLE_CLIENT_ID } else { -join ([char[]]$idBytes) }
    $clientSecret = if ($env:AGY_GOOGLE_CLIENT_SECRET) { $env:AGY_GOOGLE_CLIENT_SECRET } else { -join ([char[]]$secretBytes) }
    return @{ ClientId = $clientId; ClientSecret = $clientSecret }
}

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

function Get-AntigravityTokenFileMask {
    if (-not [string]::IsNullOrWhiteSpace([string]$MIRA_ANTIGRAVITY_TOKEN_MASK)) { return [string]$MIRA_ANTIGRAVITY_TOKEN_MASK }
    if (-not [string]::IsNullOrWhiteSpace($env:MIRA_ANTIGRAVITY_TOKEN_MASK)) { return [string]$env:MIRA_ANTIGRAVITY_TOKEN_MASK }
    return 'antigravity-oauth-token*'
}

function Get-AntigravityTokenDirectories {
    $dirs = New-Object System.Collections.Generic.List[string]
    $homePath = Get-AntigravityHomeDirectory
    $dirs.Add([System.IO.Path]::GetDirectoryName((Get-AntigravityTokenPath)))
    $dirs.Add([System.IO.Path]::Combine($homePath,'.gemini','antigravity-cli'))
    $dirs.Add([System.IO.Path]::Combine($homePath,'.gemini','agy'))
    if (-not [string]::IsNullOrWhiteSpace([string]$MIRA_ANTIGRAVITY_TOKEN_DIR)) { $dirs.Add([string]$MIRA_ANTIGRAVITY_TOKEN_DIR) }
    if (-not [string]::IsNullOrWhiteSpace($env:MIRA_ANTIGRAVITY_TOKEN_DIR)) { $dirs.Add([string]$env:MIRA_ANTIGRAVITY_TOKEN_DIR) }
    return @($dirs | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
        ForEach-Object { [System.IO.Path]::GetFullPath($_) } | Sort-Object -Unique)
}

function Get-AntigravityTokenFiles {
    $mask = Get-AntigravityTokenFileMask
    $files = New-Object System.Collections.Generic.List[string]
    foreach ($directory in @(Get-AntigravityTokenDirectories)) {
        if (-not (Test-Path -LiteralPath $directory -PathType Container)) { continue }
        foreach ($file in @(Get-ChildItem -LiteralPath $directory -Filter $mask -File -ErrorAction SilentlyContinue)) {
            if ($file.Name -match '\.(tmp|bak)(-|$)' -or $file.Name -match '\.(tmp|bak)$') { continue }
            [void]$files.Add($file.FullName)
        }
    }
    return @($files | Sort-Object -Unique)
}

function Test-AntigravityTokenRotation {
    param([int]$Status = 0, [string]$Reason = '', [string]$Body = '', [string]$Message = '')
    $text = ($Reason + ' ' + $Body + ' ' + $Message)
    if ($Status -eq 429 -or $Status -eq 401) { return $true }
    if ($text -match '(?i)\b(?:VALIDATION_REQUIRED|SUBSCRIPTION_REQUIRED|RESOURCE_EXHAUSTED|QUOTA_EXCEEDED|QUOTA_EXHAUSTED|RATE_LIMIT_EXCEEDED|RATE_LIMIT_EXHAUSTED|MODEL_CAPACITY_EXHAUSTED|NON_RETRYABLE_QUOTA_EXCEEDED|EXHAUSTED)\b') { return $true }
    if ($text -match '(?i)exhausted your capacity|exhausted.*quota|quota.*exhausted|rate.?limit.*exceeded|cloudaicompanionProject') { return $true }
    if ($Status -eq 403 -and $text -match '(?i)VALIDATION_REQUIRED|SUBSCRIPTION_REQUIRED|RESOURCE_EXHAUSTED|QUOTA|RATE_LIMIT|INELIGIBLE|NOT_ELIGIBLE|UNSUPPORTED_CLIENT|VERIFY|TOS_VIOLATION') { return $true }
    return $false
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
    param([hashtable]$TokenData, [string]$Path = '')
    $path = if ([string]::IsNullOrWhiteSpace($Path)) { Get-AntigravityTokenPath } else { $Path }
    $directory = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $directory)) { New-Item -ItemType Directory -Path $directory -Force | Out-Null }
    $json = $TokenData | ConvertTo-Json -Depth 8
    $temp = $path + '.tmp-' + [guid]::NewGuid().ToString('N')
    $backup = $null

    try {
        [System.IO.File]::WriteAllText($temp, $json, (New-Object System.Text.UTF8Encoding($false)))

        if (Test-Path -LiteralPath $path) {
            # File.Replace requires a valid backup path on some .NET/Windows
            # combinations; passing $null can produce "path is not of a legal form".
            $backup = $path + '.bak-' + [guid]::NewGuid().ToString('N')
            [System.IO.File]::Replace($temp, $path, $backup)
            if (Test-Path -LiteralPath $backup) {
                Remove-Item -LiteralPath $backup -Force -ErrorAction SilentlyContinue
            }
        } else {
            [System.IO.File]::Move($temp, $path)
        }
    } finally {
        if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue }
        if ($backup -and (Test-Path -LiteralPath $backup)) {
            Remove-Item -LiteralPath $backup -Force -ErrorAction SilentlyContinue
        }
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
        return Invoke-RestMethod -Uri 'https://oauth2.googleapis.com/token' -Method Post -ContentType 'application/x-www-form-urlencoded' -Body $body -TimeoutSec 15 -ErrorAction Stop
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
        if ($queryValues['state'] -and $queryValues['state'] -cne $state) { throw 'OAuth state validation failed. Restart .auth login.' }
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
    $script:AntigravityProjects = @{}
    Write-Host "`n[Google Antigravity OAuth saved in your home directory.]" -ForegroundColor Green
}

function Get-AntigravityAccessToken {
    param([string]$Path = '')
    $path = if ([string]::IsNullOrWhiteSpace($Path)) { Get-AntigravityTokenPath } else { $Path }
    if ($null -eq $script:AntigravityAccessTokenCache) { $script:AntigravityAccessTokenCache = @{} }
    $cacheKey = $path.ToLowerInvariant()
    if ($script:AntigravityAccessTokenCache.ContainsKey($cacheKey)) {
        $cached = $script:AntigravityAccessTokenCache[$cacheKey]
        if ([DateTimeOffset]$cached.Expiry -gt [DateTimeOffset]::UtcNow.AddMinutes(1)) { return [string]$cached.Token }
    }
    if (-not (Test-Path -LiteralPath $path)) { throw "Not signed in to Google Antigravity. Run .auth login. Token path: $path" }
    $data = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($null -eq $data.token) { throw 'Antigravity token file has an invalid format.' }
    $token = $data.token
    $expiry = [DateTimeOffset]::MinValue
    if ($token.expiry) { [void][DateTimeOffset]::TryParse([string]$token.expiry, [ref]$expiry) }
    if (-not [string]::IsNullOrWhiteSpace([string]$token.access_token) -and $expiry -gt [DateTimeOffset]::UtcNow.AddMinutes(1)) {
        $script:AntigravityAccessTokenCache[$cacheKey] = @{ Token = [string]$token.access_token; Expiry = $expiry }
        return [string]$token.access_token
    }
    if ([string]::IsNullOrWhiteSpace([string]$token.refresh_token)) { throw 'Antigravity access token expired and no refresh token is stored. Run .auth login.' }
    # Serialize refresh+save across threads/runspaces (proxy workers).
    if ($null -eq $script:AntigravityTokenLock) { $script:AntigravityTokenLock = New-Object object }
    $tokenLockTaken = $false
    [System.Threading.Monitor]::Enter($script:AntigravityTokenLock, [ref]$tokenLockTaken)
    try {
        $credentials = Get-AntigravityClientCredentials
        $form = @{ refresh_token = [string]$token.refresh_token; client_id = $credentials.ClientId; client_secret = $credentials.ClientSecret; grant_type = 'refresh_token' }
        $refreshed = Invoke-AntigravityTokenRequest -Form $form
        if ([string]::IsNullOrWhiteSpace([string]$refreshed.access_token)) { throw 'Google OAuth refresh returned no access token.' }
        $token.access_token = [string]$refreshed.access_token
        if ($refreshed.refresh_token) { $token.refresh_token = [string]$refreshed.refresh_token }
        if ($refreshed.token_type) { $token.token_type = [string]$refreshed.token_type }
        $token.expiry = [DateTimeOffset]::UtcNow.AddSeconds([int]$refreshed.expires_in).ToString('o')
        Save-AntigravityToken -TokenData @{ auth_method = 'consumer'; token = $token } -Path $path
        $script:AntigravityAccessTokenCache[$cacheKey] = @{ Token = [string]$token.access_token; Expiry = [DateTimeOffset]::UtcNow.AddSeconds([int]$refreshed.expires_in) }
        return [string]$token.access_token
    } finally {
        if ($tokenLockTaken) { [System.Threading.Monitor]::Exit($script:AntigravityTokenLock) }
    }
}

function Invoke-AntigravityLogout {
    $path = Get-AntigravityTokenPath
    if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force; Write-Host '[Google Antigravity OAuth token removed.]' -ForegroundColor Green }
    else { Write-Host '[No saved Google Antigravity OAuth token.]' -ForegroundColor Yellow }
    $script:AntigravityProject = $null
    $script:AntigravityProjects = @{}
}

function Get-AntigravityWireUserAgent {
    # RFC 7230-clean product token (2-helper.md section 3): parentheses and
    # semicolons in the old hub UA break PS7 HttpClient header validation.
    if ($MIRA_ANTIGRAVITY_IDENTITY -eq 'current') { return 'antigravity/2.39.0' }
    return 'antigravity/2.17.0'
}

function Get-AntigravityRequestUserAgent {
    if ($MIRA_ANTIGRAVITY_IDENTITY -eq 'current') { return (Get-AntigravityWireUserAgent) }
    return 'antigravity'
}

function Get-AntigravityHeaders {
    param([string]$AccessToken)
    $headers = @{
        Authorization = 'Bearer ' + $AccessToken
        'User-Agent' = (Get-AntigravityWireUserAgent)
        'X-Goog-Api-Client' = 'google-cloud-sdk vscode_cloudshelleditor/0.1'
    }
    if ($MIRA_ANTIGRAVITY_IDENTITY -ne 'current') {
        $headers['Client-Metadata'] = '{"ideType":"ANTIGRAVITY","platform":"PLATFORM_UNSPECIFIED","pluginType":"GEMINI"}'
    }
    return $headers
}

function Invoke-AntigravityPost {
    param([string]$Method, [hashtable]$Body, [string]$AccessToken)
    $headers = Get-AntigravityHeaders -AccessToken $AccessToken
    $payloadJson = $Body | ConvertTo-Json -Depth 30
    $endpoints = @()
    if (Get-Command Get-GemmaLiveEndpoints -ErrorAction SilentlyContinue) { $endpoints = @(Get-GemmaLiveEndpoints -Kind 'antigravity') }
    if ($endpoints.Count -eq 0) { $endpoints = @('https://daily-cloudcode-pa.googleapis.com', 'https://cloudcode-pa.googleapis.com', 'https://daily-cloudcode-pa.sandbox.googleapis.com', 'https://autopush-cloudcode-pa.sandbox.googleapis.com') }
    $lastFailure = $null
    $firstNonTransientFailure = $null
    foreach ($endpoint in $endpoints) {
        if (([string]$endpoint).EndsWith('v1internal:')) { $url = [string]$endpoint + $Method }
        elseif (([string]$endpoint).EndsWith('/')) { $url = [string]$endpoint + $Method }
        else { $url = ([string]$endpoint).TrimEnd('/') + '/v1internal:' + $Method }
        $params = @{
            Uri = $url; Method = 'Post'; Headers = $headers; ContentType = 'application/json'
            Body = $payloadJson; TimeoutSec = 15; ErrorAction = 'Stop'
        }
        try {
            $restParams = (Get-Command Invoke-RestMethod).Parameters
            if ($restParams.ContainsKey('SkipHeaderValidation')) { $params['SkipHeaderValidation'] = $true }
            return Invoke-RestMethod @params
        } catch {
            $lastFailure = $_
            $status = 0
            if (Get-Command Read-GemmaHttpFailureInfo -ErrorAction SilentlyContinue) {
                try { $status = [int](Read-GemmaHttpFailureInfo -ErrorRecord $_).Status } catch {}
            }
            if (-not $status) { try { $status = [int]$_.Exception.Response.StatusCode } catch {} }
            if ((Get-Command Mark-GemmaEndpointDead -ErrorAction SilentlyContinue) -and (Test-GemmaEndpointTransientStatus -Status $status)) {
                [void](Mark-GemmaEndpointDead -Url $url -Status $status)
            }
            # Non-transient failures (400/401/403/404/410) never mark the host
            # dead, but still fall through to the next endpoint: a sandbox host
            # can 403 an account that production accepts (probed 2026-12-15).
            if (-not (Test-GemmaEndpointTransientStatus -Status $status) -and $null -eq $firstNonTransientFailure) {
                $firstNonTransientFailure = $_
            }
        }
    }
    if ($null -ne $firstNonTransientFailure) { throw $firstNonTransientFailure }
    throw $lastFailure
}

function Get-GemmaAntigravityProjectId {
    param([AllowNull()][object]$ProjectValue)
    if ($null -eq $ProjectValue) { return '' }
    if ($ProjectValue -is [string]) { return ([string]$ProjectValue).Trim() }
    if ($ProjectValue -is [System.Collections.IDictionary]) {
        if ($ProjectValue.Contains('id')) { return ([string]$ProjectValue['id']).Trim() }
        return ''
    }
    if ($null -ne $ProjectValue.PSObject.Properties['id'] -and $ProjectValue.id) { return ([string]$ProjectValue.id).Trim() }
    return ''
}

function Get-GemmaValidationUrlFromError {
    param([AllowNull()][object]$ErrorRecord)
    if ($null -eq $ErrorRecord) { return '' }
    $bodyText = ''
    try {
        $response = $ErrorRecord.Exception.Response
        if ($null -ne $response) {
            $stream = $response.GetResponseStream()
            if ($null -ne $stream) {
                $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
                $bodyText = $reader.ReadToEnd()
                $reader.Dispose(); $stream.Dispose()
            }
        }
    } catch {}
    if (-not $bodyText) { $bodyText = [string]$ErrorRecord.Exception.Message }
    $match = [regex]::Match($bodyText, '"validation_?[Uu]rl"\s*:\s*"(https?://[^"]+)"')
    if ($match.Success) { return $match.Groups[1].Value }
    return ''
}

function Invoke-AntigravityOnboardUser {
    param(
        [Parameter(Mandatory = $true)][string]$AccessToken,
        [AllowNull()][object]$Loaded,
        [hashtable]$Metadata = @{}
    )
    $tierId = 'free-tier'
    try {
        if ($null -ne $Loaded -and $null -ne $Loaded.PSObject.Properties['currentTier'] -and $Loaded.currentTier -and $Loaded.currentTier.id) {
            $tierId = [string]$Loaded.currentTier.id
        } elseif ($null -ne $Loaded -and $null -ne $Loaded.PSObject.Properties['allowedTiers'] -and @($Loaded.allowedTiers).Count -gt 0 -and @($Loaded.allowedTiers)[0].id) {
            $tierId = [string]@($Loaded.allowedTiers)[0].id
        }
    } catch {}
    $body = @{ tierId = $tierId; metadata = $Metadata }
    for ($attempt = 0; $attempt -lt 5; $attempt++) {
        $operation = Invoke-AntigravityPost -Method 'onboardUser' -Body $body -AccessToken $AccessToken
        $projectId = ''
        try {
            if ($null -ne $operation.PSObject.Properties['response'] -and $null -ne $operation.response -and $null -ne $operation.response.PSObject.Properties['cloudaicompanionProject']) {
                $projectId = Get-GemmaAntigravityProjectId -ProjectValue $operation.response.cloudaicompanionProject
            }
            if (-not $projectId -and $null -ne $operation.PSObject.Properties['cloudaicompanionProject']) {
                $projectId = Get-GemmaAntigravityProjectId -ProjectValue $operation.cloudaicompanionProject
            }
        } catch {}
        if ($projectId) { return $projectId }
        $isDone = $false
        try { $isDone = [bool]$operation.done } catch {}
        if ($isDone) { return '' }
        if ($attempt -lt 4) { Start-Sleep -Seconds 2 }
    }
    return ''
}

function Get-AntigravityProjectForTokenFile {
    param([string]$TokenFile = '', [switch]$OpenValidation)
    if ([string]::IsNullOrWhiteSpace($TokenFile)) { $TokenFile = Get-AntigravityTokenPath }
    if (-not $script:AntigravityProjects) { $script:AntigravityProjects = @{} }
    $cacheKey = [System.IO.Path]::GetFullPath($TokenFile).ToLowerInvariant()
    if ($script:AntigravityProjects.ContainsKey($cacheKey) -and -not [string]::IsNullOrWhiteSpace([string]$script:AntigravityProjects[$cacheKey])) { return [string]$script:AntigravityProjects[$cacheKey] }
    if ($null -eq $script:AntigravityProjectFailures) { $script:AntigravityProjectFailures = @{} }
    if ($script:AntigravityProjectFailures.ContainsKey($cacheKey)) {
        $cachedFailure = $script:AntigravityProjectFailures[$cacheKey]
        if ((Get-Date) -lt ([datetime]$cachedFailure.At).AddMinutes(10)) {
            throw ("Google loadCodeAssist did not return cloudaicompanionProject. (cached failure for this token file: {0})" -f [string]$cachedFailure.Reason)
        }
        [void]$script:AntigravityProjectFailures.Remove($cacheKey)
    }

    $token = Get-AntigravityAccessToken -Path $TokenFile
    $metadata = @{ ideType = 'ANTIGRAVITY'; platform = 'PLATFORM_UNSPECIFIED'; pluginType = 'GEMINI' }
    if ($MIRA_ANTIGRAVITY_IDENTITY -eq 'current') { $metadata['ideVersion'] = '2.39.0' }
    $body = @{ metadata = $metadata }
    $loaded = $null
    try { $loaded = Invoke-AntigravityPost -Method 'loadCodeAssist' -Body $body -AccessToken $token }
    catch {
        $errorValidationUrl = Get-GemmaValidationUrlFromError -ErrorRecord $_
        if ($errorValidationUrl) {
            $loaded = [pscustomobject]@{ ineligibleTiers = @([pscustomobject]@{ reasonCode = 'VALIDATION_REQUIRED'; validationUrl = $errorValidationUrl }) }
        } else {
            $script:AntigravityProjectFailures[$cacheKey] = @{ At = Get-Date; Reason = [string]$_.Exception.Message }
            throw
        }
    }
    $project = Get-GemmaAntigravityProjectId -ProjectValue $(if ($null -ne $loaded) { $loaded.cloudaicompanionProject } else { $null })
    if ([string]::IsNullOrWhiteSpace($project) -and $OpenValidation) {
        $challenge = @($loaded.ineligibleTiers | Where-Object {
            $null -ne $_ -and
            $_.PSObject.Properties['reasonCode'] -and $_.reasonCode -eq 'VALIDATION_REQUIRED' -and
            $_.PSObject.Properties['validationUrl'] -and -not [string]::IsNullOrWhiteSpace([string]$_.validationUrl)
        })[0]
        if ($null -ne $challenge -and -not $script:AntigravityValidationLinkOpened) {
            $script:AntigravityValidationLinkOpened = $true
            try { Start-Process ([string]$challenge.validationUrl) -ErrorAction Stop } catch { }
            for ($attempt = 0; $attempt -lt 12 -and [string]::IsNullOrWhiteSpace($project); $attempt++) {
                Start-Sleep -Seconds 10
                try {
                    $loaded = Invoke-AntigravityPost -Method 'loadCodeAssist' -Body $body -AccessToken $token
                    $project = Get-GemmaAntigravityProjectId -ProjectValue $loaded.cloudaicompanionProject
                } catch { }
            }
        }
    }
    if ([string]::IsNullOrWhiteSpace($project)) {
        try { $project = Invoke-AntigravityOnboardUser -AccessToken $token -Loaded $loaded -Metadata $metadata } catch {}
    }
    if ([string]::IsNullOrWhiteSpace($project)) {
        $failureReason = 'no cloudaicompanionProject'
        try {
            if ($null -ne $loaded -and @($loaded.ineligibleTiers).Count -gt 0) {
                $failureReason = 'ineligible tiers: ' + ((@($loaded.ineligibleTiers) | ForEach-Object { [string]$_.reasonCode }) -join ',')
            }
        } catch {}
        $script:AntigravityProjectFailures[$cacheKey] = @{ At = Get-Date; Reason = $failureReason }
        throw 'Google loadCodeAssist did not return cloudaicompanionProject.'
    }
    if ($script:AntigravityProjectFailures.ContainsKey($cacheKey)) { [void]$script:AntigravityProjectFailures.Remove($cacheKey) }
    $script:AntigravityProjects[$cacheKey] = $project
    $script:AntigravityProject = $project
    return $project
}

function Get-AntigravityProject {
    return Get-AntigravityProjectForTokenFile -TokenFile (Get-AntigravityTokenPath) -OpenValidation
}

function Get-AntigravityModels {
    if ($null -ne $script:AntigravityModelCatalogCache -and ((Get-Date) - $script:AntigravityModelCatalogCacheAt).TotalMinutes -lt 5) {
        return $script:AntigravityModelCatalogCache
    }
    $catalog = $null
    $lastFailure = $null
    $tokenFiles = @(Get-AntigravityTokenFiles)
    if ($tokenFiles.Count -eq 0) { throw 'Google loadCodeAssist did not return cloudaicompanionProject.' }
    foreach ($tokenFile in $tokenFiles) {
        try {
            $token = Get-AntigravityAccessToken -Path $tokenFile
            $project = Get-AntigravityProjectForTokenFile -TokenFile $tokenFile
            $catalog = Invoke-AntigravityPost -Method 'fetchAvailableModels' -Body @{ project = $project } -AccessToken $token
            break
        } catch {
            $lastFailure = $_
            $status = 0
            $errorBody = ''
            try {
                if (Get-Command Read-GemmaHttpFailureInfo -ErrorAction SilentlyContinue) {
                    $httpFailureInfo = Read-GemmaHttpFailureInfo -ErrorRecord $_
                    $status = [int]$httpFailureInfo.Status
                    $errorBody = [string]$httpFailureInfo.Body
                }
            } catch {}
            if (-not (Test-AntigravityTokenRotation -Status $status -Reason $errorBody -Body $errorBody -Message ([string]$_.Exception.Message))) { throw }
        }
    }
    if ($null -eq $catalog) { if ($null -ne $lastFailure) { throw $lastFailure }; throw 'Antigravity returned no selectable models.' }

    # Google returns a per-account Search model list for the dedicated research
    # backend used by Gemini API web_search. This list does not gate native Search
    # on the user's selected Antigravity chat model.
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
            [void]$result.Add([pscustomobject]@{ name = ($id -replace '^models/',''); displayName = $display })
        }
    }
    if ($result.Count -eq 0) { throw 'Antigravity returned no selectable models.' }
    $script:AntigravityModelCatalogCache = @($result | Sort-Object name)
    $script:AntigravityModelCatalogCacheAt = Get-Date
    return $script:AntigravityModelCatalogCache
}

function Invoke-GemmaAuthCommand {
    param([string]$Argument = '')
    $action = $Argument.Trim().ToLowerInvariant()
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
                Write-Host "`nGoogle Antigravity: signed in ($email)" -ForegroundColor Green
                Write-Host "Token file: $path" -ForegroundColor DarkGray
            } catch { Write-Host '[Saved token file exists but could not be read.]' -ForegroundColor Red }
        } else {
            Write-Host "`nGoogle Antigravity: not signed in" -ForegroundColor Yellow
            Write-Host 'Run .auth login to connect.' -ForegroundColor DarkGray
        }
        return
    }
    Write-Host 'Usage: .auth login | .auth status | .auth logout' -ForegroundColor Yellow
}

function Get-GemmaSearchModelCandidates {
    param([string]$PreferredModel = $MIRA_SEARCH_MODEL)

    # Discover Search-capable models for the separate research agent used by
    # Gemini API web_search. This is not used to filter Antigravity chat models.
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
        # Compatibility fallback only when this account's endpoint omits the
        # capability field; do not invent additional Search-capable models.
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
                $response = Invoke-GemmaAntigravityRequest -Payload $Payload -Model $candidateModel -RequestType 'web_search'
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
        Write-Host 'Usage: .grounding on | .grounding off | .grounding status' -ForegroundColor Yellow
    }
}

function Invoke-GemmaAntigravityRequest {
    param(
        [System.Collections.IDictionary]$Payload,
        [string]$Model = $script:MODEL,
        [ValidateSet('agent','web_search')][string]$RequestType = 'agent'
    )
    $Payload.systemInstruction.role = 'user'
    if ($Payload.Contains('safetySettings')) { [void]$Payload.Remove('safetySettings') }
    $requestId = 'agent-' + [guid]::NewGuid().ToString('N')

    $tokenFiles = @(Get-AntigravityTokenFiles)
    if ($tokenFiles.Count -eq 0) { throw 'Google loadCodeAssist did not return cloudaicompanionProject.' }
    $lastFailure = $null
    foreach ($tokenFile in $tokenFiles) {
        try {
            $token = Get-AntigravityAccessToken -Path $tokenFile
            $project = Get-AntigravityProjectForTokenFile -TokenFile $tokenFile
            $envelope = @{ project = $project; requestId = $requestId; request = $Payload; model = $Model; userAgent = (Get-AntigravityRequestUserAgent); requestType = $RequestType }
            return Invoke-AntigravityPost -Method 'generateContent' -Body $envelope -AccessToken $token
        } catch {
            $lastFailure = $_
            $status = 0
            $errorBody = ''
            $reason = ''
            try {
                if (Get-Command Read-GemmaHttpFailureInfo -ErrorAction SilentlyContinue) {
                    $httpFailureInfo = Read-GemmaHttpFailureInfo -ErrorRecord $_
                    $status = [int]$httpFailureInfo.Status
                    $errorBody = [string]$httpFailureInfo.Body
                }
            } catch {}
            if ($errorBody) { $reason = $errorBody }
            if (-not (Test-AntigravityTokenRotation -Status $status -Reason $reason -Body $errorBody -Message ([string]$_.Exception.Message))) { throw }
        }
    }
    if ($null -ne $lastFailure -and ([string]$lastFailure.Exception.Message) -match '(?i)cloudaicompanionProject') {
        $token = Get-AntigravityAccessToken
        $project = Get-AntigravityProject
        $envelope = @{ project = $project; requestId = $requestId; request = $Payload; model = $Model; userAgent = (Get-AntigravityRequestUserAgent); requestType = $RequestType }
        return Invoke-AntigravityPost -Method 'generateContent' -Body $envelope -AccessToken $token
    }
    if ($null -ne $lastFailure) { throw $lastFailure }
    throw 'Google loadCodeAssist did not return cloudaicompanionProject.'
}


function Test-GemmaSearchIntent {
    param([string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    $request = $Text.Trim()

    # Questions ABOUT the previous Search operation are conversation, not
    # requests to search again. Likewise, explicit instructions not to search.
    if ($request -match '(?i)^\s*(?:why|what|how)\b.{0,120}\b(?:search(?:ing|ed)?|google\s+search|grounding)\b' -or
        $request -match '(?i)^\s*(?:чому|навіщо|що\s+ти)\b.{0,120}\b(?:шукаєш|гуглиш|пошук|перевіряєш)\b') {
        return $false
    }
    if ($request -match '(?i)\b(?:do\s+not|don''t|dont|stop|without|avoid|no\s+need\s+to)\b.{0,40}\b(?:search|browse|google)\b' -or
        $request -match '(?i)\b(?:не\s+шукати|не\s+шукай|не\s+потрібно\s+шукати|без\s+пошуку|не\s+переглядай)\b') {
        return $false
    }

    # The host exposes a dedicated local date/time tool. Do not Search for
    # the computer's current date/time when that tool can answer directly.
    if ($request -match '(?i)\b(?:what(?:''s|\s+is)\s+(?:the\s+)?(?:current\s+|local\s+)?(?:date|time)|current\s+(?:local\s+)?(?:date|time)|today''s\s+date|what\s+day\s+is\s+it|local\s+time)\b' -and
        $request -notmatch '(?i)\b(?:in|for)\s+[A-Z][a-z]+\b') {
        return $false
    }

    # Weather has a dedicated quick_web tool; do not spend the native Search
    # preflight on ordinary weather requests.
    $explicitSearch = ($request -match '(?i)\b(?:search(?:\s+for)?|google(?:\s+search)?|browse(?:\s+the\s+web)?|look\s+up|research|fact[- ]?check)\b') -or
        ($request -match '(?i)\b(?:пошукай|погугли|зроби\s+пошук|пошук\s+в\s+інтернеті|шукай\s+(?:в\s+інтернеті|у\s+мережі)|досліди|зроби\s+дослідження|перевір\s+(?:факти|через\s+інтернет|в\s+інтернеті)|знайди\s+(?:в\s+інтернеті|у\s+мережі|онлайн|джерела|інформацію\s+про)|переглянь\s+веб)\b')
    if ($request -match '(?i)\bweather\b' -and -not $explicitSearch) { return $false }
    if ($explicitSearch) { return $true }

    # Freshness/current-events requests need native Google Search. Short
    # conversational replies ("ok", "what?", "ll", etc.) do not.
    $freshness = ($request -match '(?i)\b(?:latest|current|currently|recent|recently|newest|breaking|live|right\s+now|today|tonight|this\s+(?:morning|afternoon|evening|week|month|year)|last\s+(?:(?:\d+|few|several)\s+)?(?:minutes?|hours?|days?|weeks?)|past\s+\d+\s+(?:minutes?|hours?|days?|weeks?)|up[- ]to[- ]date|as\s+of\s+now)\b') -or
        ($request -match '(?i)\b(?:актуальн\w*|поточн\w*|останні\w*|свіж\w*|нещодавн\w*|сьогодні|зараз|цієї\s+ночі|цього\s+(?:ранку|дня|тижня|місяця|року)|за\s+останні\s+\d+\s+(?:хвилин\w*|годин\w*|днів\w*|тижнів\w*))\b')
    if ($freshness -and (
        $request -match '(?i)\b(?:what|who|when|where|how|show|get|give|list|tell|find|check|verify|compare|update|updates|status|price|version|rate|news|headline|headlines|happening)\b' -or
        $request -match '(?i)\b(?:що|хто|коли|де|як|покажи|знайди|перевір|порівняй|онови|оновлення|статус|ціна|версія|курс|новини|заголовки|відбувається|розкажи)\b'
    )) {
        return $true
    }

    # A request for news/headlines implies current reporting unless it clearly
    # asks a general or historical question.
    if (($request -match '(?i)\b(?:news|headlines|breaking\s+news)\b' -and
        $request -match '(?i)\b(?:show|get|give|list|tell|find|check|latest|today|recent|current|updates?)\b') -or
        ($request -match '(?i)\b(?:новин\w*|заголовк\w*)\b' -and
        $request -match '(?i)\b(?:покажи|знайди|перевір|останні|сьогодні|актуальні|свіжі|оновлення|розкажи)\b')) {
        return $true
    }

    return $false
}

function Invoke-GemmaAntigravityGoogleSearchPreflight {
    if (-not $script:GoogleSearchGrounding) {
        throw 'This request needs Google Search, but grounding is OFF. Enable it with .grounding on or rephrase as a normal chat request.'
    }
    if ($script:CommandMode) { return }
    if (@(Get-AntigravityTokenFiles).Count -eq 0) {
        throw 'This request needs Google Search, but Antigravity OAuth is not available. Run .auth login.'
    }

    # Search only the current user request. Include earlier user prompts solely
    # when the current request explicitly refers back to prior context. Never
    # feed assistant-generated news summaries back as Search instructions.
    if ($Contents.Count -eq 0) {
        throw 'Google Search could not find the current user request.'
    }
    $currentUserTurn = $Contents[$Contents.Count - 1]
    if ($null -eq $currentUserTurn -or $currentUserTurn.role -ne 'user') {
        throw 'Google Search could not identify the current user request.'
    }
    $currentTextParts = @(
        @($currentUserTurn.parts) |
            Where-Object { $null -ne $_.text -and -not $_.thought } |
            ForEach-Object { ([string]$_.text).Trim() } |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    )
    if ($currentTextParts.Count -eq 0) {
        throw 'Google Search could not find text in the current user request.'
    }
    $searchContext = [string]::Join([Environment]::NewLine, $currentTextParts)
    if ($searchContext -match '(?i)\b(?:that|those|these|it|there|same|previous|above|earlier)\b') {
        $priorUserRequests = New-Object System.Collections.Generic.List[string]
        for ($i = $Contents.Count - 2; $i -ge 0 -and $priorUserRequests.Count -lt 3; $i--) {
            $entry = $Contents[$i]
            if ($null -eq $entry -or $entry.role -ne 'user') { continue }
            $priorParts = @(
                @($entry.parts) |
                    Where-Object { $null -ne $_.text -and -not $_.thought } |
                    ForEach-Object { ([string]$_.text).Trim() } |
                    Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
            )
            if ($priorParts.Count -gt 0) {
                $priorUserRequests.Insert(0,[string]::Join([Environment]::NewLine,$priorParts))
            }
        }
        if ($priorUserRequests.Count -gt 0) {
            $searchContext = 'Earlier user requests for reference only:' + [Environment]::NewLine +
                [string]::Join(([Environment]::NewLine + [Environment]::NewLine),$priorUserRequests) +
                [Environment]::NewLine + [Environment]::NewLine +
                'Current request (the only request to research):' + [Environment]::NewLine + $searchContext
        }
    }
    if ($searchContext.Length -gt 16000) {
        $searchContext = $searchContext.Substring($searchContext.Length - 16000)
    }

    # This is an isolated native Google Search request using the SAME selected
    # Antigravity model. It is not mixed with the local functionDeclarations.
    $searchInstruction = 'You are the Google Search phase for an explicit web/current-information request. Research ONLY the current user request. Use earlier user requests solely to resolve explicit references; never re-search an earlier topic merely because it appears in conversation history. Do not answer from memory. Verify dates and return a concise factual research brief with source-specific details. Do not invent sources. If Google Search cannot be used or produces no grounded results, return no fabricated substitute.'
    $searchPayload = @{
        systemInstruction = @{
            role = 'user'
            parts = @(@{ text = $searchInstruction })
        }
        contents = @(@{
            role = 'user'
            parts = @(@{ text = $searchContext })
        })
        tools = @(@{ googleSearch = @{} })
        toolConfig = @{ includeServerSideToolInvocations = $true }
    }

    $searchResponse = $null
    $lastFailure = ''
    for ($attempt = 0; $attempt -lt 3; $attempt++) {
        try {
            # Retry only the identical request on the identical model after a
            # transient service error. Never switch models or skip Search.
            $searchResponse = Invoke-GemmaAntigravityRequest -Payload $searchPayload -Model $script:MODEL -RequestType 'web_search'
            $lastFailure = ''
            break
        } catch {
            $lastFailure = $_.Exception.Message
            $status = 0
            $body = ''
            try {
                $webResponse = $_.Exception.Response
                if ($null -ne $webResponse) {
                    $status = [int]$webResponse.StatusCode
                    $stream = $webResponse.GetResponseStream()
                    if ($null -ne $stream) {
                        $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
                        $body = $reader.ReadToEnd()
                        $reader.Dispose()
                        $stream.Dispose()
                    }
                }
            } catch {}
            if ($body) { $lastFailure += ' | Google response: ' + $body }

            $transient = $status -in @(408,429,500,502,503,504)
            if (-not $transient -or $attempt -ge 2) {
                if ($status -gt 0) {
                    throw "Mandatory Google Search failed for selected Antigravity model '$script:MODEL' (HTTP $status). No ungrounded answer was generated. $lastFailure"
                }
                throw "Mandatory Google Search failed for selected Antigravity model '$script:MODEL'. No ungrounded answer was generated. $lastFailure"
            }
            $delay = [int][Math]::Min(8,2 * [Math]::Pow(2,$attempt))
            Start-Sleep -Seconds $delay
        }
    }

    if ($null -eq $searchResponse -or $null -eq $searchResponse.response) {
        throw "Mandatory Google Search returned no response from selected model '$script:MODEL'. No ungrounded answer was generated. $lastFailure"
    }
    $result = $searchResponse.response
    if ($null -eq $result.candidates -or $result.candidates.Count -eq 0) {
        throw "Mandatory Google Search returned no candidates from selected model '$script:MODEL'. No ungrounded answer was generated."
    }

    $candidate = $result.candidates[0]
    $metadata = $candidate.groundingMetadata
    if ($null -eq $metadata -or (
        @($metadata.webSearchQueries).Count -eq 0 -and
        @($metadata.groundingChunks).Count -eq 0
    )) {
        $finishReason = [string]$candidate.finishReason
        $promptBlockReason = [string]$result.promptFeedback.blockReason
        $candidateText = [string]::Join(' ', @(
            @($candidate.content.parts) |
                Where-Object { $_.text -and -not $_.thought } |
                ForEach-Object { ([string]$_.text).Trim() } |
                Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
        ))
        $candidateText = ($candidateText -replace '\s+',' ').Trim()
        if ($candidateText.Length -gt 320) {
            $candidateText = $candidateText.Substring(0,320) + '...'
        }
        $diagnostic = New-Object System.Collections.Generic.List[string]
        if ($finishReason) { [void]$diagnostic.Add('finishReason=' + $finishReason) }
        if ($promptBlockReason) { [void]$diagnostic.Add('promptBlockReason=' + $promptBlockReason) }
        if ($candidateText) { [void]$diagnostic.Add('candidateText="' + $candidateText + '"') }
        if ($diagnostic.Count -eq 0) { [void]$diagnostic.Add('the response contained no visible block reason or candidate text') }
        $detail = [string]::Join('; ', $diagnostic.ToArray())
        throw "Selected Antigravity model '$script:MODEL' returned no Google Search grounding metadata ($detail). Search was not confirmed. This response does not establish whether the model declined the query, omitted Search, or the account/server restricted it. No ungrounded answer was generated."
    }

    $researchParts = @(
        @($candidate.content.parts) |
            Where-Object { $_.text -and -not $_.thought } |
            ForEach-Object { ([string]$_.text).Trim() } |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    )
    $queryLines = @(
        @($metadata.webSearchQueries) |
            Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } |
            ForEach-Object { '- ' + [string]$_ }
    )
    $sourceLines = New-Object System.Collections.Generic.List[string]
    $seenSources = @{}
    foreach ($chunk in @($metadata.groundingChunks)) {
        if ($chunk.web -and $chunk.web.uri) {
            $uri = [string]$chunk.web.uri
            if (-not $seenSources.ContainsKey($uri)) {
                $seenSources[$uri] = $true
                $title = if ($chunk.web.title) { [string]$chunk.web.title } else { $uri }
                [void]$sourceLines.Add(('- ' + $title + ' — ' + $uri))
            }
        }
    }

    $researchText = [string]::Join(([Environment]::NewLine + [Environment]::NewLine), $researchParts)
    if ($queryLines.Count -gt 0) {
        if ($researchText) { $researchText += [Environment]::NewLine + [Environment]::NewLine }
        $researchText += 'Google Search queries:' + [Environment]::NewLine + [string]::Join([Environment]::NewLine, $queryLines)
    }
    if ($sourceLines.Count -gt 0) {
        if ($researchText) { $researchText += [Environment]::NewLine + [Environment]::NewLine }
        $researchText += 'Google Search sources:' + [Environment]::NewLine + [string]::Join([Environment]::NewLine, @($sourceLines))
    }
    if ([string]::IsNullOrWhiteSpace($researchText)) {
        throw "Selected Antigravity model '$script:MODEL' returned grounding metadata but no readable research. No ungrounded answer was generated."
    }
    if (-not $MIRA_TOOL_LIMITS_UNLIMITED -and $researchText.Length -gt $MIRA_MAX_SEARCH_OUTPUT_CHARS) {
        $researchText = $researchText.Substring(0,$MIRA_MAX_SEARCH_OUTPUT_CHARS) + [Environment]::NewLine + '[Grounded Search context truncated]'
    }

    # Add verified Search material to the current user message. The answer
    # request consumes grounded context and does not receive googleSearch.
    $currentUserTurn = $Contents[$Contents.Count - 1]
    if ($null -eq $currentUserTurn -or $currentUserTurn.role -ne 'user') {
        throw 'Mandatory Google Search could not attach results to the current user turn.'
    }
    $currentUserTurn.parts = @($currentUserTurn.parts) + @(@{
        text = "Mandatory Google Search results from selected Antigravity model '$script:MODEL'. Use these grounded results as the factual basis of your answer. Preserve dates and uncertainty, cite supplied source URLs, and do not claim additional searches." + [Environment]::NewLine + [Environment]::NewLine + $researchText
    })

}


function Invoke-GemmaAntigravityGoogleSearchForQuery {
    param([Parameter(Mandatory = $true)][string]$Query)
    if (-not $script:GoogleSearchGrounding) { throw 'Google Search grounding is disabled by .grounding off.' }
    if (@(Get-AntigravityTokenFiles).Count -eq 0) { throw 'google_search requires Antigravity OAuth. Run .auth login.' }
    $payload = @{
        systemInstruction = @{ role = 'user'; parts = @(@{ text = 'You are a web research tool. Use Google Search to investigate the supplied query. Return a concise factual research brief, preserve uncertainty and dates, and include source-specific details. Do not invent sources or claim to have searched unless grounding metadata is returned.' }) }
        contents = @(@{ role = 'user'; parts = @(@{ text = "Search the web for this exact request. Return a concise factual research brief grounded in the search results. Request: $Query" }) })
        tools = @(@{ googleSearch = @{} })
        toolConfig = @{ includeServerSideToolInvocations = $true }
    }
    $model = [string]$script:MODEL
    $call = Invoke-GemmaAntigravitySearchRequest -Payload $payload -Model $model
    $result = $call.result
    if ($null -eq $result.response -or $null -eq $result.response.candidates -or $result.response.candidates.Count -eq 0) {
        throw "Google Search returned no candidates from model '$model'."
    }
    $candidate = $result.response.candidates[0]
    $metadata = $candidate.groundingMetadata
    if ($null -eq $metadata -or (@($metadata.webSearchQueries).Count -eq 0 -and @($metadata.groundingChunks).Count -eq 0)) {
        throw "Model '$model' returned no Google Search grounding metadata. No ungrounded text will be presented as search results."
    }
    $parts = @($candidate.content.parts | Where-Object { $_.text -and -not $_.thought } | ForEach-Object { [string]$_.text.Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $sourceLines = New-Object System.Collections.Generic.List[string]
    $seen = @{}
    foreach ($chunk in @($metadata.groundingChunks)) {
        if ($chunk.web -and $chunk.web.uri) {
            $uri = [string]$chunk.web.uri
            if (-not $seen.ContainsKey($uri)) {
                $seen[$uri] = $true
                $title = if ($chunk.web.title) { [string]$chunk.web.title } else { $uri }
                [void]$sourceLines.Add(('- ' + $title + ' — ' + $uri))
            }
        }
    }
    $text = [string]::Join(([Environment]::NewLine + [Environment]::NewLine), $parts)
    if ($sourceLines.Count -gt 0) {
        if ($text) { $text += [Environment]::NewLine + [Environment]::NewLine }
        $text += 'Google Search sources:' + [Environment]::NewLine + [string]::Join([Environment]::NewLine, @($sourceLines.ToArray()))
    }
    if (-not $text) { throw "Model '$model' returned grounding metadata but no readable research." }
    return $text
}

function Invoke-GemmaTavilyWebSearch {
    param([Parameter(Mandatory = $true)][string]$Query)
    $apiKey = [string]$env:TAVILY_API_KEY
    if (-not $apiKey) { throw 'Tavily web_search requires TAVILY_API_KEY (no keyless endpoint is configured). For Antigravity, .auth login enables native Google Search.' }
    $body = @{ api_key = $apiKey; query = $Query; search_depth = 'advanced'; max_results = 5; include_answer = $true }
    $response = Invoke-RestMethod -Uri 'https://api.tavily.com/search' -Method Post -ContentType 'application/json' -Body ($body | ConvertTo-Json -Depth 6) -TimeoutSec 30 -ErrorAction Stop
    $lines = New-Object System.Collections.Generic.List[string]
    if ($response.answer) { [void]$lines.Add([string]$response.answer) }
    foreach ($item in @($response.results)) {
        if ($null -eq $item) { continue }
        [void]$lines.Add(('- ' + [string]$item.title + ' — ' + [string]$item.url))
        if ($item.content) { [void]$lines.Add(([string]$item.content).Trim()) }
    }
    return [string]::Join([Environment]::NewLine, @($lines.ToArray()))
}

function Invoke-GemmaWebSearchWithProvider {
    param([Parameter(Mandatory = $true)][string]$Query)
    if ([string]$script:Provider -eq 'antigravity' -and @(Get-AntigravityTokenFiles).Count -gt 0) {
        return Invoke-GemmaAntigravityGoogleSearchForQuery -Query $Query
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$env:TAVILY_API_KEY)) {
        return Invoke-GemmaTavilyWebSearch -Query $Query
    }
    if (@(Get-AntigravityTokenFiles).Count -gt 0) {
        $res = Invoke-GemmaWebSearch -Query $Query
        return [string]$res.research
    }
    $geminiKeys = @(Get-GeminiApiKeys)
    if ($geminiKeys.Count -gt 0) {
        $body = @{
            contents = @(@{ role = 'user'; parts = @(@{ text = "Search the web and return a concise factual brief with sources for: $Query" }) })
            tools = @(@{ googleSearch = @{} })
        } | ConvertTo-Json -Depth 10
        $uri = "https://generativelanguage.googleapis.com/v1beta/models/$MIRA_SEARCH_MODEL`:generateContent"
        $resp = Invoke-RestMethod -Uri $uri -Method Post -Headers @{ 'x-goog-api-key' = [string]$geminiKeys[0] } -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 45 -ErrorAction Stop
        $cand = @($resp.candidates)[0]
        if ($null -ne $cand -and $null -ne $cand.content) {
            return [string]::Join("`n", @($cand.content.parts | Where-Object { $_.text -and -not $_.thought } | ForEach-Object { [string]$_.text }))
        }
    }
    throw ('web_search unavailable: set TAVILY_API_KEY, configure GEMINI_API_KEY, or run .auth login.')
}

function Invoke-GemmaWebSearch {
    param([string]$Query)
    if (@(Get-AntigravityTokenFiles).Count -eq 0) { throw 'Web search requires Antigravity OAuth. Run .auth login.' }
    if ([string]::IsNullOrWhiteSpace($Query)) { throw 'web_search requires a non-empty query.' }

    # This research agent is invoked only by Gemini Developer API models. It uses
    # the configured Gemini 3.1 Flash Lite Search model through Antigravity OAuth.
    $searchModel = $MIRA_SEARCH_MODEL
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
                [void]$sources.Add(('- ' + $title + ' — ' + $uri))
            }
        }
    }
    $queries = @($metadata.webSearchQueries | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { '- ' + [string]$_ })
    $research = [string]::Join("`n`n",$parts)
    if ($queries.Count -gt 0) { if ($research) { $research += "`n`n" }; $research += "Google Search queries:`n" + [string]::Join("`n",$queries) }
    if ($sources.Count -gt 0) { if ($research) { $research += "`n`n" }; $research += "Google Search sources:`n" + [string]::Join("`n",$sources) }
    if ([string]::IsNullOrWhiteSpace($research)) { throw "Model '$searchModel' returned grounding metadata but no readable research or sources." }
    if (-not $MIRA_TOOL_LIMITS_UNLIMITED -and $research.Length -gt $MIRA_MAX_SEARCH_OUTPUT_CHARS) { $research = $research.Substring(0,$MIRA_MAX_SEARCH_OUTPUT_CHARS) + "`n[Search results truncated]" }
    return @{ query=$Query; research=$research; sources=@($sources); search_queries=@($metadata.webSearchQueries); search_model=$searchModel }
}
