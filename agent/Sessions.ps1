# WINDOWS POWERSHELL 5.1 / POWERSHELL 7+
# Multi-session state (hydrogen-rev step 8, core): per-tab Contents, provider,
# model, agent, permission, fold blocks. Full tab-bar rendering lives in the
# line editor prompt status; state switching is via .tab commands here.

if ($null -eq $script:GemmaSessions) { $script:GemmaSessions = @{} }
if ($null -eq $script:GemmaSessionOrder) { $script:GemmaSessionOrder = New-Object 'System.Collections.Generic.List[string]' }
if (-not $script:ActiveSessionName) { $script:ActiveSessionName = 'main' }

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
    if ($null -ne $script:MiraUsageStats) { $record.UsageStats = $script:MiraUsageStats }
    return $record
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
    if ($null -ne $record.UsageStats) { $script:MiraUsageStats = $record.UsageStats }
    return $true
}

function Switch-GemmaSession {
    param([Parameter(Mandatory = $true)][string]$Name)
    if ($Name -ieq [string]$script:ActiveSessionName) {
        Write-Host ("[Session '{0}' is already active.]" -f $Name) -ForegroundColor Cyan
        return $true
    }
    [void](Save-GemmaSessionState)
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
