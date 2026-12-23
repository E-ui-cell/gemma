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

function Test-AntigravityAuthenticated {
    # Single source of truth for "is Antigravity OAuth available?". Recognizes
    # every token file Get-AntigravityTokenFiles discovers (default path, .gemini\agy,
    # $MIRA_ANTIGRAVITY_TOKEN_DIR, $MIRA_ANTIGRAVITY_TOKEN_MASK) instead of only
    # the legacy default token path.
    return (@(Get-AntigravityTokenFiles).Count -gt 0)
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
    if (-not (Test-Path -LiteralPath $path)) { throw "Not signed in to Google Antigravity. Run .auth login. Token path: $path" }
    $data = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($null -eq $data.token) { throw 'Antigravity token file has an invalid format.' }
    $token = $data.token
    $expiry = [DateTimeOffset]::MinValue
    if ($token.expiry) { [void][DateTimeOffset]::TryParse([string]$token.expiry, [ref]$expiry) }
    if (-not [string]::IsNullOrWhiteSpace([string]$token.access_token) -and $expiry -gt [DateTimeOffset]::UtcNow.AddMinutes(1)) { return [string]$token.access_token }
    if ([string]::IsNullOrWhiteSpace([string]$token.refresh_token)) { throw 'Antigravity access token expired and no refresh token is stored. Run .auth login.' }
    $credentials = Get-AntigravityClientCredentials
    $form = @{ refresh_token = [string]$token.refresh_token; client_id = $credentials.ClientId; client_secret = $credentials.ClientSecret; grant_type = 'refresh_token' }
    $refreshed = Invoke-AntigravityTokenRequest -Form $form
    if ([string]::IsNullOrWhiteSpace([string]$refreshed.access_token)) { throw 'Google OAuth refresh returned no access token.' }
    $token.access_token = [string]$refreshed.access_token
    if ($refreshed.refresh_token) { $token.refresh_token = [string]$refreshed.refresh_token }
    if ($refreshed.token_type) { $token.token_type = [string]$refreshed.token_type }
    $token.expiry = [DateTimeOffset]::UtcNow.AddSeconds([int]$refreshed.expires_in).ToString('o')
    Save-AntigravityToken -TokenData @{ auth_method = 'consumer'; token = $token } -Path $path
    return [string]$token.access_token
}

function Invoke-AntigravityLogout {
    $path = Get-AntigravityTokenPath
    if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force; Write-Host '[Google Antigravity OAuth token removed.]' -ForegroundColor Green }
    else { Write-Host '[No saved Google Antigravity OAuth token.]' -ForegroundColor Yellow }
    $script:AntigravityProject = $null
    $script:AntigravityProjects = @{}
}

function Get-AntigravityWireUserAgent {
    if ($MIRA_ANTIGRAVITY_IDENTITY -eq 'current') { return 'antigravity-hub/2.39.0 (aidev_client; os_type=windows; arch=amd64; cl=986210228)' }
    return 'antigravity-hub/2.17.0 (aidev_client; os_type=windows; arch=amd64; cl=986210228)'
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
    $url = 'https://daily-cloudcode-pa.googleapis.com/v1internal:' + $Method
    $headers = Get-AntigravityHeaders -AccessToken $AccessToken
    return Invoke-RestMethod -Uri $url -Method Post -Headers $headers -ContentType 'application/json' -Body ($Body | ConvertTo-Json -Depth 30) -ErrorAction Stop
}

function Get-AntigravityProjectForTokenFile {
    param([string]$TokenFile = '', [switch]$OpenValidation)
    if ([string]::IsNullOrWhiteSpace($TokenFile)) { $TokenFile = Get-AntigravityTokenPath }
    if (-not $script:AntigravityProjects) { $script:AntigravityProjects = @{} }
    $cacheKey = [System.IO.Path]::GetFullPath($TokenFile).ToLowerInvariant()
    if ($script:AntigravityProjects.ContainsKey($cacheKey) -and -not [string]::IsNullOrWhiteSpace([string]$script:AntigravityProjects[$cacheKey])) { return [string]$script:AntigravityProjects[$cacheKey] }

    $token = Get-AntigravityAccessToken -Path $TokenFile
    $metadata = @{ ideType = 'ANTIGRAVITY'; platform = 'PLATFORM_UNSPECIFIED'; pluginType = 'GEMINI' }
    if ($MIRA_ANTIGRAVITY_IDENTITY -eq 'current') { $metadata['ideVersion'] = '2.39.0' }
    $body = @{ metadata = $metadata }
    $loaded = Invoke-AntigravityPost -Method 'loadCodeAssist' -Body $body -AccessToken $token
    $project = [string]$loaded.cloudaicompanionProject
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
                    $project = [string]$loaded.cloudaicompanionProject
                } catch { }
            }
        }
    }
    if ([string]::IsNullOrWhiteSpace($project)) { throw 'Google loadCodeAssist did not return cloudaicompanionProject.' }
    $script:AntigravityProjects[$cacheKey] = $project
    $script:AntigravityProject = $project
    return $project
}

function Get-AntigravityProject {
    return Get-AntigravityProjectForTokenFile -TokenFile (Get-AntigravityTokenPath) -OpenValidation
}

function Get-AntigravityModels {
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
                $response = $_.Exception.Response
                if ($null -ne $response) {
                    try { $status = [int]$response.StatusCode } catch {}
                    try {
                        $stream = $response.GetResponseStream()
                        if ($null -ne $stream) { $reader = New-Object System.IO.StreamReader($stream); $errorBody = $reader.ReadToEnd(); $reader.Dispose(); $stream.Dispose() }
                    } catch {}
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
    return @($result | Sort-Object name)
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
                $response = $_.Exception.Response
                if ($null -ne $response) {
                    try { $status = [int]$response.StatusCode } catch {}
                    try {
                        $stream = $response.GetResponseStream()
                        if ($null -ne $stream) { $reader = New-Object System.IO.StreamReader($stream); $errorBody = $reader.ReadToEnd(); $reader.Dispose(); $stream.Dispose() }
                    } catch {}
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


function Invoke-GemmaFallbackWebSearch {
    param([string]$Query)
    # Fallback search engine used when Google Search grounding is OFF or
    # unavailable. No OAuth required; scrapes Bing results and unwraps the
    # /ck/a redirect via the u=a1<base64url> parameter.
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
    $research = "Web search results from the fallback engine (Google Search grounding is OFF):`n" + [string]::Join("`n",$results)
    if ($research.Length -gt $MIRA_MAX_SEARCH_OUTPUT_CHARS) { $research = $research.Substring(0,$MIRA_MAX_SEARCH_OUTPUT_CHARS) + "`n[Search results truncated]" }
    return @{ query=$Query; research=$research; sources=@(); search_queries=@($Query); search_model='bing-fallback' }
}
function Invoke-GemmaWebSearch {
    param([string]$Query,[string]$SearchModel = $MIRA_SEARCH_MODEL)
    if (-not (Test-AntigravityAuthenticated)) { throw 'Web search requires Antigravity OAuth. Run .auth login.' }
    if ([string]::IsNullOrWhiteSpace($Query)) { throw 'web_search requires a non-empty query.' }

    # Antigravity grounds natively with its own selected chat model. Other
    # providers (gemini API) delegate to the dedicated search model.
    $searchModel = $SearchModel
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
