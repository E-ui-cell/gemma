# WINDOWS POWERSHELL 5.1 / POWERSHELL 7+
# Multi-session state (hydrogen-rev step 8, core): per-tab Contents, provider,
# model, agent, permission, fold blocks. Full tab-bar rendering lives in the
# line editor prompt status; state switching is via .tab commands here.

if ($null -eq $script:GemmaSessions) { $script:GemmaSessions = @{} }
if ($null -eq $script:GemmaSessionOrder) { $script:GemmaSessionOrder = New-Object 'System.Collections.Generic.List[string]' }
function New-GemmaSessionRecord {
    param([string]$Name = 'main', [System.Collections.ArrayList]$ContentsRef = $null)
    return @{
        Name            = $Name
        Contents        = $ContentsRef
        Provider        = [string]$script:Provider
        Model           = [string]$script:MODEL
        Effort          = [string]$script:Effort
        Permission      = [string]$script:ExecutionPermission
        Agent           = [string]$script:ActiveAgentName
        ChatMode        = [string]$script:ChatMode
        DraftBuffer     = ''
        QueuedPrompts   = New-Object 'System.Collections.Generic.List[string]'
        FoldBlocks      = $null
        UsageStats      = $null
    }
}

function Save-GemmaSessionState {
    param([string]$Name = '')
    if (-not $Name) { $Name = [string]$script:ActiveSessionName }
    if (-not $script:GemmaSessions.ContainsKey($Name)) {
        $script:GemmaSessions[$Name] = New-GemmaSessionRecord -Name $Name -ContentsRef $script:Contents
        if (-not $script:GemmaSessionOrder.Contains($Name)) { [void]$script:GemmaSessionOrder.Add($Name) }
    }
    $record = $script:GemmaSessions[$Name]
    if ($null -eq $record.Contents -and $null -ne $script:Contents) { $record.Contents = $script:Contents }
    $record.Provider = [string]$script:Provider
    $record.Model = [string]$script:MODEL
    $record.Effort = [string]$script:Effort
    $record.Permission = [string]$script:ExecutionPermission
    $record.Agent = [string]$script:ActiveAgentName
    $record.ChatMode = [string]$script:ChatMode
    if ($null -ne $script:GemmaFoldBlocks) { $record.FoldBlocks = $script:GemmaFoldBlocks }
    if ($null -ne $script:GemmaUsageStats) { $record.UsageStats = $script:GemmaUsageStats }
    return $record
}

function Get-GemmaSessionDirectory {
    if (-not [string]::IsNullOrWhiteSpace([string]$script:GemmaSessionDirectoryOverride)) {
        return [IO.Path]::GetFullPath([string]$script:GemmaSessionDirectoryOverride)
    }
    return [IO.Path]::GetFullPath((Join-Path (Join-Path $HOME '.gemma') 'sessions'))
}

function Get-GemmaSessionFilePath {
    param([Parameter(Mandatory = $true)][string]$Name)
    $safeName = $Name.Trim().Trim('"').Trim("'")
    if ($safeName.EndsWith('.json', [StringComparison]::OrdinalIgnoreCase)) {
        $safeName = $safeName.Substring(0, $safeName.Length - 5)
    }
    if ($safeName -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,79}$' -or $safeName -in @('.', '..')) {
        throw "Invalid session name '$Name'. Use letters, numbers, dot, underscore, or hyphen."
    }
    return Join-Path (Get-GemmaSessionDirectory) ($safeName + '.json')
}

function Get-GemmaInitialSessionName {
    $name = 'main'
    if ([IO.File]::Exists((Get-GemmaSessionFilePath -Name $name))) {
        $timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $randomSuffix = [guid]::NewGuid().ToString('N').Substring(0, 8)
        $baseName = 'session-{0}-{1}' -f $timestamp, $randomSuffix
        $name = $baseName
        $suffix = 1
        while ([IO.File]::Exists((Get-GemmaSessionFilePath -Name $name))) {
            $name = '{0}-{1}' -f $baseName, $suffix
            $suffix++
        }
    }
    return $name
}

if (-not $script:ActiveSessionName) { $script:ActiveSessionName = Get-GemmaInitialSessionName }

function ConvertTo-GemmaPersistableValue {
    param([AllowNull()][object]$Value)
    if ($null -eq $Value -or $Value -is [string] -or $Value.GetType().IsValueType) { return $Value }

    if ($Value -is [System.Collections.IDictionary]) {
        $persisted = [ordered]@{}
        $hasMedia = $false
        $mediaBytes = 0
        foreach ($key in @($Value.Keys)) {
            $keyName = [string]$key
            $normalizedKey = $keyName.ToLowerInvariant()
            if ($normalizedKey -in @('thoughtsignature', 'thought_signature', 'openaioutputitems')) { continue }
            if ($normalizedKey -in @('inline_data', 'inlinedata')) {
                $hasMedia = $true
                $mediaBytes += [int]((Get-GemmaMediaBase64Length -InlineData $Value[$key]) * 3 / 4)
                continue
            }
            $persisted[$keyName] = ConvertTo-GemmaPersistableValue -Value $Value[$key]
        }
        if ($hasMedia) {
            $note = New-GemmaMediaStubText -Label 'attached media' -Bytes $mediaBytes -Note 'Media bytes are not stored in the session snapshot.'
            if ($persisted.Contains('text')) { $persisted['text'] = ([string]$persisted['text'] + [Environment]::NewLine + $note) }
            else { $persisted['text'] = $note }
        }
        return $persisted
    }

    if ($Value -is [System.Collections.IEnumerable]) {
        $items = New-Object 'System.Collections.Generic.List[object]'
        foreach ($item in $Value) { [void]$items.Add((ConvertTo-GemmaPersistableValue -Value $item)) }
        return ,@($items.ToArray())
    }

    $properties = @($Value.PSObject.Properties | Where-Object { $_.MemberType -in @('NoteProperty', 'Property') })
    if ($properties.Count -gt 0) {
        $persisted = [ordered]@{}
        $hasMedia = $false
        $mediaBytes = 0
        foreach ($property in $properties) {
            $normalizedKey = $property.Name.ToLowerInvariant()
            if ($normalizedKey -in @('thoughtsignature', 'thought_signature', 'openaioutputitems')) { continue }
            if ($normalizedKey -in @('inline_data', 'inlinedata')) {
                $hasMedia = $true
                try { $mediaBytes += [int]((Get-GemmaMediaBase64Length -InlineData $property.Value) * 3 / 4) } catch {}
                continue
            }
            $persisted[$property.Name] = ConvertTo-GemmaPersistableValue -Value $property.Value
        }
        if ($hasMedia) {
            $note = New-GemmaMediaStubText -Label 'attached media' -Bytes $mediaBytes -Note 'Media bytes are not stored in the session snapshot.'
            if ($persisted.Contains('text')) { $persisted['text'] = ([string]$persisted['text'] + [Environment]::NewLine + $note) }
            else { $persisted['text'] = $note }
        }
        return $persisted
    }
    return $Value
}

function New-GemmaPersistedSessionData {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][object]$Contents,
        [string]$Provider = $script:Provider,
        [string]$Model = $script:MODEL,
        [string]$Agent = $script:ActiveAgentName,
        [string]$Effort = $script:Effort,
        [string]$Permission = $script:ExecutionPermission,
        [string]$ChatMode = $script:ChatMode
    )
    $boundedContents = @(ConvertTo-GemmaBoundedToolOutputs -ContentsObject @($Contents))
    $persistedContents = ConvertTo-GemmaPersistableValue -Value $boundedContents
    foreach ($turn in $persistedContents) {
        foreach ($part in @($turn.parts)) {
            if ($null -eq $part -or $null -eq $part.functionResponse) { continue }
            $response = $part.functionResponse.response
            if ($response -isnot [System.Collections.IDictionary]) { continue }
            foreach ($field in @('output', 'result', 'content', 'error', 'research', 'chunk')) {
                if (-not $response.Contains($field) -or $response[$field] -isnot [string]) { continue }
                $toolText = [string]$response[$field]
                if ($toolText.Length -le 8192) { continue }
                $spill = Save-GemmaToolOutputSpill -Text $toolText -ToolName ([string]$part.functionResponse.name)
                $response[$field] = [string]$spill.Text
            }
        }
    }
    return [ordered]@{
        FormatVersion = 1
        SessionName = $Name
        SavedAt = [DateTime]::UtcNow.ToString('o')
        Provider = $Provider
        Model = $Model
        Agent = $Agent
        Effort = $Effort
        Permission = $Permission
        ChatMode = $ChatMode
        Contents = $persistedContents
    }
}

function Write-GemmaSessionDataFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][object]$SessionData
    )
    $directory = [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($Path))
    [void][IO.Directory]::CreateDirectory($directory)
    $tempPath = $Path + '.tmp-' + [guid]::NewGuid().ToString('N')
    try {
        $json = ConvertTo-Json -InputObject $SessionData -Depth 100
        [IO.File]::WriteAllText($tempPath, $json, (New-Object System.Text.UTF8Encoding($false)))
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($tempPath, $Path, [NullString]::Value) }
        else { [IO.File]::Move($tempPath, $Path) }
    } finally {
        if ([IO.File]::Exists($tempPath)) { [IO.File]::Delete($tempPath) }
    }
}

function Save-GemmaSessionToDisk {
    param([string]$Name = '')
    if ($script:NoSession) { return '' }
    if (-not $Name) { $Name = [string]$script:ActiveSessionName }
    $record = Save-GemmaSessionState -Name $Name
    $data = New-GemmaPersistedSessionData -Name $Name -Contents $record.Contents `
        -Provider $record.Provider -Model $record.Model -Agent $record.Agent `
        -Effort $record.Effort -Permission $record.Permission -ChatMode $record.ChatMode
    $path = Get-GemmaSessionFilePath -Name $Name
    Write-GemmaSessionDataFile -Path $path -SessionData $data
    return $path
}

function Get-GemmaSavedSessions {
    $directory = Get-GemmaSessionDirectory
    if (-not [IO.Directory]::Exists($directory)) { return @() }
    $sessions = New-Object 'System.Collections.Generic.List[object]'
    foreach ($file in [IO.Directory]::GetFiles($directory, '*.json')) {
        try {
            $name = [IO.Path]::GetFileNameWithoutExtension($file)
            if ($name -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,79}$') { continue }
            $lastWrite = [IO.File]::GetLastWriteTimeUtc($file).ToString('o')
            [void]$sessions.Add([pscustomobject]@{
                Name = $name
                Path = $file
                SavedAt = $lastWrite
                Provider = ''
                Model = ''
            })
        } catch {
            Write-Host ("[Could not inspect session file '{0}': {1}]" -f $file, $_.Exception.Message) -ForegroundColor Yellow
        }
    }
    return @($sessions.ToArray() | Sort-Object SavedAt -Descending)
}

function Resume-GemmaSessionFromDisk {
    param([Parameter(Mandatory = $true)][string]$Name)
    $path = Get-GemmaSessionFilePath -Name $Name
    if (-not [IO.File]::Exists($path)) { throw "Saved session '$Name' was not found." }
    $data = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
    if ($null -eq $data.Contents) { throw "Saved session '$Name' has no conversation history." }
    $contents = New-Object System.Collections.ArrayList
    foreach ($turn in @($data.Contents)) {
        $normalizedTurn = ConvertTo-GemmaNormalizedTurn -InputObject $turn
        if ($null -ne $normalizedTurn) { [void]$contents.Add($normalizedTurn) }
    }
    if ($null -ne $script:Contents -and @($script:Contents).Count -gt 0) {
        try { [void](Save-GemmaSessionToDisk) } catch {
            Write-Host ("[Could not save current session before resume: {0}]" -f $_.Exception.Message) -ForegroundColor Yellow
        }
    }
    $record = New-GemmaSessionRecord -Name $Name -ContentsRef $contents
    foreach ($field in @('Provider', 'Model', 'Agent', 'Effort', 'Permission', 'ChatMode')) {
        if (-not [string]::IsNullOrWhiteSpace([string]$data.$field)) { $record[$field] = [string]$data.$field }
    }
    $script:GemmaSessions[$Name] = $record
    if (-not $script:GemmaSessionOrder.Contains($Name)) { [void]$script:GemmaSessionOrder.Add($Name) }
    [void](Restore-GemmaSessionState -Name $Name)
    return $path
}

function Invoke-GemmaResumeCommand {
    param([string]$Argument = '')
    $name = ([string]$Argument).Trim().Trim('"').Trim("'")
    if (-not $name) {
        $sessions = @(Get-GemmaSavedSessions)
        if ($sessions.Count -eq 0) {
            Write-Host '[No saved sessions. New conversations are saved automatically after each turn.]' -ForegroundColor Yellow
            return
        }
        foreach ($session in $sessions) {
            Write-Host ('{0,-24} saved {1}' -f $session.Name, $session.SavedAt) -ForegroundColor Cyan
        }
        Write-Host 'Usage: /resume <name>' -ForegroundColor DarkGray
        return
    }
    try {
        $path = Resume-GemmaSessionFromDisk -Name $name
        Write-Host ("[Resumed session '{0}' from {1}]" -f $name, $path) -ForegroundColor Green
        if (Get-Command Show-GemmaSessionTranscript -ErrorAction SilentlyContinue) {
            Show-GemmaSessionTranscript -Contents $script:Contents.ToArray() -Source $path
        }
    } catch {
        Write-Host ("[Could not resume session: {0}]" -f $_.Exception.Message) -ForegroundColor Red
    }
}

function Restore-GemmaSessionState {
    param([Parameter(Mandatory = $true)][string]$Name)
    if (-not $script:GemmaSessions.ContainsKey($Name)) { return $false }
    $record = $script:GemmaSessions[$Name]
    $script:ActiveSessionName = $Name
    if ($null -ne $record.Contents) { $script:Contents = $record.Contents }
    if ($record.Provider) { $script:Provider = $record.Provider }
    if ($record.Model) { $script:MODEL = $record.Model }
    if ($record.Effort) { $script:Effort = $record.Effort }
    if ($record.Permission) { $script:ExecutionPermission = $record.Permission }
    if ($record.ChatMode) { $script:ChatMode = $record.ChatMode }
    if ($record.Agent -and (Get-Command Set-GemmaActiveAgent -ErrorAction SilentlyContinue)) {
        [void](Set-GemmaActiveAgent -Name $record.Agent -Quiet)
    }
    if ($null -ne $record.FoldBlocks) { $script:GemmaFoldBlocks = $record.FoldBlocks }
    if ($null -ne $record.UsageStats) { $script:GemmaUsageStats = $record.UsageStats }
    return $true
}

function Switch-GemmaSession {
    param([Parameter(Mandatory = $true)][string]$Name)
    if ($Name -ieq [string]$script:ActiveSessionName) {
        Write-Host ("[Session '{0}' is already active.]" -f $Name) -ForegroundColor Cyan
        return $true
    }
    [void](Save-GemmaSessionState)
    try { [void](Save-GemmaSessionToDisk) } catch {
        Write-Host ("[Could not save session '{0}': {1}]" -f $script:ActiveSessionName, $_.Exception.Message) -ForegroundColor Yellow
    }
    if ($script:GemmaSessions.ContainsKey($Name)) {
        [void](Restore-GemmaSessionState -Name $Name)
        Write-Host ("[Session: {0} ({1} turns)]" -f $Name, $(if ($null -ne $script:Contents) { $script:Contents.Count } else { 0 })) -ForegroundColor Green
        return $true
    }
    $newContents = [System.Collections.ArrayList]::new()
    $script:GemmaSessions[$Name] = New-GemmaSessionRecord -Name $Name -ContentsRef $newContents
    $script:GemmaSessions[$Name].FoldBlocks = New-Object 'System.Collections.Generic.List[object]'
    $script:GemmaSessions[$Name].UsageStats = $null
    [void]$script:GemmaSessionOrder.Add($Name)
    [void](Restore-GemmaSessionState -Name $Name)
    Write-Host ("[New session: {0}]" -f $Name) -ForegroundColor Green
    return $true
}

function Invoke-GemmaTabCommand {
    param([string]$Argument = '')
    $parts = @(([string]$Argument).Trim() -split '\s+' | Where-Object { $_ })
    $verb = if ($parts.Count -gt 0) { $parts[0].ToLowerInvariant() } else { 'list' }
    [void](Save-GemmaSessionState)
    try { [void](Save-GemmaSessionToDisk) } catch {
        Write-Host ("[Could not save session '{0}': {1}]" -f $script:ActiveSessionName, $_.Exception.Message) -ForegroundColor Yellow
    }
    switch ($verb) {
        'list' {
            foreach ($name in @($script:GemmaSessionOrder.ToArray())) {
                $marker = if ($name -ceq [string]$script:ActiveSessionName) { '*' } else { ' ' }
                $count = 0
                $rec = $script:GemmaSessions[$name]
                if ($null -ne $rec.Contents) { $count = $rec.Contents.Count }
                Write-Host ("{0} {1} ({2} turns, {3}/{4})" -f $marker, $name, $count, $rec.Provider, $rec.Model) -ForegroundColor Cyan
            }
        }
        'new' {
            $name = if ($parts.Count -gt 1) { $parts[1] } else { 'session' + (Get-Date -Format 'HHmmss') }
            [void](Switch-GemmaSession -Name $name)
        }
        'switch' {
            if ($parts.Count -lt 2) { Write-Host 'Usage: .tab switch <name>' -ForegroundColor Yellow; return }
            [void](Switch-GemmaSession -Name $parts[1])
        }
        'fork' {
            $name = if ($parts.Count -gt 1) { $parts[1] } else { 'fork' + (Get-Date -Format 'HHmmss') }
            $copy = [System.Collections.ArrayList]::new()
            foreach ($turn in $script:Contents) { [void]$copy.Add($turn) }
            $script:GemmaSessions[$name] = New-GemmaSessionRecord -Name $name -ContentsRef $copy
            [void]$script:GemmaSessionOrder.Add($name)
            [void](Restore-GemmaSessionState -Name $name)
            Write-Host ("[Forked session: {0}]" -f $name) -ForegroundColor Green
        }
        'rename' {
            if ($parts.Count -lt 2) { Write-Host 'Usage: .tab rename <new-name>' -ForegroundColor Yellow; return }
            if ($script:GemmaSessions.ContainsKey($parts[1])) { Write-Host ("[Session '{0}' already exists.]" -f $parts[1]) -ForegroundColor Yellow; return }
            $old = [string]$script:ActiveSessionName
            $script:GemmaSessions[$parts[1]] = $script:GemmaSessions[$old]
            $script:GemmaSessions[$parts[1]].Name = $parts[1]
            [void]$script:GemmaSessions.Remove($old)
            $idx = $script:GemmaSessionOrder.IndexOf($old)
            if ($idx -ge 0) { $script:GemmaSessionOrder[$idx] = $parts[1] }
            $script:ActiveSessionName = $parts[1]
            try {
                $newPath = Save-GemmaSessionToDisk -Name $parts[1]
                $oldPath = Get-GemmaSessionFilePath -Name $old
                if ($oldPath -ne $newPath -and [IO.File]::Exists($oldPath)) { [IO.File]::Delete($oldPath) }
            } catch {
                Write-Host ("[Could not persist session rename: {0}]" -f $_.Exception.Message) -ForegroundColor Yellow
            }
            Write-Host ("[Session renamed to: {0}]" -f $parts[1]) -ForegroundColor Green
        }
        'close' {
            $name = if ($parts.Count -gt 1) { $parts[1] } else { [string]$script:ActiveSessionName }
            if ($name -ceq [string]$script:ActiveSessionName) {
                Write-Host '[Cannot close the active session; switch first.]' -ForegroundColor Yellow; return
            }
            if ($script:GemmaSessions.ContainsKey($name)) {
                [void]$script:GemmaSessions.Remove($name)
                [void]$script:GemmaSessionOrder.Remove($name)
                Write-Host ("[Session closed: {0}]" -f $name) -ForegroundColor Green
            }
        }
        default { Write-Host 'Usage: .tab [list|new <name>|switch <name>|fork <name>|rename <name>|close <name>]' -ForegroundColor Yellow }
    }
}
