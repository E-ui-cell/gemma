# WINDOWS POWERSHELL 5.1 / POWERSHELL 7+
# Subagent runtime (hydrogen-rev step 9). Each subagent runs in an isolated
# child runspace: independent $Contents, agent prompt/permissions/model from
# agents/*.md, $GemmaNoInteractivePrompts = $true (mutating tools are deferred
# proposals, never a blocking ReadKey). Depth capped by $GEMMA_MAX_SUBAGENT_DEPTH.
# The child never writes to the parent console; results return as objects.

if ($null -eq $script:GemmaSubagentJobs) { $script:GemmaSubagentJobs = @{} }
if ($null -eq $script:GemmaSubagentDepth) { $script:GemmaSubagentDepth = 0 }

function Get-GemmaSubagentChildScript {
    return {
        param($Root, $AgentName, $PromptText, $ProviderOverride, $ModelOverride, $EffortOverride, $Depth, $PermissionMode, $WorkDir, $ParentChatMode)
        $ErrorActionPreference = 'Continue'
        $script:GemmaRoot = $Root
        $script:OneShot = $true
        $script:GemmaNoInteractivePrompts = $true
        $script:GemmaSuppressConsoleOutput = $true
        $script:GemmaSubagentDepth = [int]$Depth
        if ($WorkDir -and (Test-Path -LiteralPath $WorkDir -PathType Container)) {
            try { Set-Location -LiteralPath $WorkDir -ErrorAction Stop } catch {}
        }
        . (Join-Path $Root 'config\Defaults.ps1')
        . (Join-Path $Root 'providers\Endpoints.ps1')
        . (Join-Path $Root 'providers\GeminiApi.ps1')
        . (Join-Path $Root 'providers\OpenAI.ps1')
        . (Join-Path $Root 'providers\Groq.ps1')
        . (Join-Path $Root 'providers\Nvidia.ps1')
        . (Join-Path $Root 'providers\LocalProxy.ps1')
        . (Join-Path $Root 'providers\OpenCode.ps1')
        . (Join-Path $Root 'providers\Antigravity.ps1')
        . (Join-Path $Root 'ui\ModelPicker.ps1')
        . (Join-Path $Root 'agent\Execution.ps1')
        . (Join-Path $Root 'agent\Skills.ps1')
        . (Join-Path $Root 'agent\Agents.ps1')
        . (Join-Path $Root 'agent\Tools.ps1')
        . (Join-Path $Root 'windows\Native.ps1')
        . (Join-Path $Root 'agent\Settings.ps1')
        . (Join-Path $Root 'agent\Conversation.ps1')
        . (Join-Path $Root 'ui\Output.ps1')
        . (Join-Path $Root 'ui\FoldBlocks.ps1')
        . (Join-Path $Root 'agent\Subagents.ps1')
        $script:StreamingMode = 'off'
        if ($ProviderOverride) { $script:Provider = [string]$ProviderOverride }
        if ($ModelOverride) { $script:MODEL = [string]$ModelOverride }
        if ($EffortOverride) { $script:Effort = [string]$EffortOverride }
        if ($PermissionMode) { $script:ExecutionPermission = [string]$PermissionMode }
        if ($ParentChatMode -eq 'plan') { $script:ChatMode = 'plan' }
        [void](Set-GemmaActiveAgent -Name $AgentName -Quiet)
        $activeSteps = $null
        try { $activeSteps = (Get-GemmaAgent -Name $AgentName).Steps } catch {}
        if ($null -ne $activeSteps -and [int]$activeSteps -gt 0) { $GEMMA_MAX_TOOL_ROUNDS = [int]$activeSteps }
        $Contents = [System.Collections.ArrayList]::new()
        $script:Contents = $Contents
        $rawInput = [string]$PromptText
        $trimmedInput = $rawInput.Trim()
        $userTurn = @{ role = 'user'; parts = @(@{ text = $rawInput }) }
        [void]$Contents.Add($userTurn)
        $turnStartCount = 0
        . (Join-Path $Root 'agent\Turn.ps1')
        $lastModelTurn = $null
        foreach ($turn in $Contents) { if ($turn.role -eq 'model') { $lastModelTurn = $turn } }
        $replyText = ''
        if ($null -ne $lastModelTurn) {
            $replyText = [string]::Join("`n", @($lastModelTurn.parts | Where-Object { $_.text -and -not $_.thought } | ForEach-Object { [string]$_.text }))
        }
        [pscustomobject]@{ Text = $replyText; Error = [string]$script:LastTurnError; TurnCount = $Contents.Count }
    }
}

function Invoke-GemmaSubagent {
    param(
        [Parameter(Mandatory = $true)][string]$Agent,
        [Parameter(Mandatory = $true)][string]$Prompt,
        [bool]$Background = $false
    )
    $maxDepth = 2
    if ($null -ne $GEMMA_MAX_SUBAGENT_DEPTH) { $maxDepth = [int]$GEMMA_MAX_SUBAGENT_DEPTH }
    if ([int]$script:GemmaSubagentDepth -ge $maxDepth) {
        return @{ error = "Subagent depth limit ($maxDepth) reached; refusing to spawn '$Agent'." }
    }
    $agentDef = $null
    try { $agentDef = Get-GemmaAgent -Name $Agent } catch {}
    if ($null -eq $agentDef) {
        $available = ''
        try { $available = ((Get-GemmaAgentRegistry).Keys -join ', ') } catch {}
        return @{ error = "Unknown subagent '$Agent'. Available: $available" }
    }
    $providerOverride = [string]$script:Provider
    $modelOverride = [string]$script:MODEL
    $qualifiedModel = $null
    if ($agentDef.Model -and $agentDef.Model -ne 'inherit') {
        $qualifiedModel = $agentDef.Model
    } elseif ($GEMMA_SUBAGENT_MODEL) {
        $qualifiedModel = [string]$GEMMA_SUBAGENT_MODEL
    }
    if ($qualifiedModel -and (Get-Command Split-GemmaQualifiedModel -ErrorAction SilentlyContinue)) {
        $qualifiedSplit = Split-GemmaQualifiedModel -Value $qualifiedModel
        if ($null -ne $qualifiedSplit) {
            $providerOverride = [string]$qualifiedSplit.Provider
            $modelOverride = [string]$qualifiedSplit.Model
        }
    }
    $effortOverride = ''
    if ($agentDef.Effort) { $effortOverride = [string]$agentDef.Effort }
    $depth = [int]$script:GemmaSubagentDepth + 1
    $permissionMode = [string]$script:ExecutionPermission
    $parentWorkDir = ''
    try { $parentWorkDir = [string](Get-Location).ProviderPath } catch {}
    $parentChatMode = [string]$script:ChatMode

    $runspace = [Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
    $runspace.Open()
    $ps = [Management.Automation.PowerShell]::Create()
    $ps.Runspace = $runspace
    $childScript = Get-GemmaSubagentChildScript
    [void]$ps.AddScript($childScript).AddArgument([string]$script:GemmaRoot).AddArgument($agentDef.Name).AddArgument($Prompt).AddArgument($providerOverride).AddArgument($modelOverride).AddArgument($effortOverride).AddArgument($depth).AddArgument($permissionMode).AddArgument($parentWorkDir).AddArgument($parentChatMode)
    $async = $ps.BeginInvoke()

    if ($Background) {
        $id = 'sub-' + (Get-Date -Format 'HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6)
        $script:GemmaSubagentJobs[$id] = @{
            Id = $id; Agent = $agentDef.Name; PowerShell = $ps; Runspace = $runspace; Async = $async
            StartedAt = Get-Date; Done = $false; Output = ''; Error = ''
        }
        return @{ id = $id; started = $true; agent = $agentDef.Name; background = $true }
    }

    $cancelled = $false
    while (-not $async.IsCompleted) {
        try {
            if (-not [Console]::IsInputRedirected -and [Console]::KeyAvailable) {
                $key = [Console]::ReadKey($true)
                if (Add-GemmaTypeAheadKey -Key $key) { $cancelled = $true; try { $ps.Stop() } catch {}; break }
            }
        } catch {}
        Start-Sleep -Milliseconds 100
    }
    $outputText = ''; $errorText = ''
    if ($cancelled) {
        try { [void]$ps.EndInvoke($async) } catch {}
        $errorText = 'Subagent cancelled with Ctrl+C.'
    } else {
        try {
            $items = @($ps.EndInvoke($async))
            if ($items.Count -gt 0) {
                $outputText = [string]$items[$items.Count - 1].Text
                if ($items[$items.Count - 1].Error) { $errorText = [string]$items[$items.Count - 1].Error }
            }
            $streamErrors = @($ps.Streams.Error)
            if ($streamErrors.Count -gt 0 -and -not $outputText -and -not $errorText) { $errorText = [string]$streamErrors[0].Exception.Message }
        } catch { $errorText = [string]$_.Exception.Message }
    }
    try { $ps.Dispose(); $runspace.Dispose() } catch {}
    $fold = $null
    if (Get-Command New-GemmaFoldBlock -ErrorAction SilentlyContinue) {
        $fold = New-GemmaFoldBlock -Kind 'subagent' -Title $agentDef.Name -Body $outputText
    }
    $result = @{ agent = $agentDef.Name; background = $false; text = $outputText }
    if ($errorText) { $result.error = $errorText }
    if ($null -ne $fold) { $result.fold_id = $fold.Id }
    return $result
}

function Get-GemmaSubagentStatus {
    param([string]$Id = '')
    $ids = @()
    if ($Id) { $ids = @($Id) } else { $ids = @($script:GemmaSubagentJobs.Keys) }
    $results = @()
    foreach ($jobId in $ids) {
        if (-not $script:GemmaSubagentJobs.ContainsKey($jobId)) { $results += @{ id = $jobId; found = $false }; continue }
        $job = $script:GemmaSubagentJobs[$jobId]
        if (-not $job.Done -and $job.Async.IsCompleted) {
            try {
                $items = @($job.PowerShell.EndInvoke($job.Async))
                if ($items.Count -gt 0) {
                    $job.Output = [string]$items[$items.Count - 1].Text
                    if ($items[$items.Count - 1].Error) { $job.Error = [string]$items[$items.Count - 1].Error }
                }
                $errs = @($job.PowerShell.Streams.Error)
                if ($errs.Count -gt 0 -and -not $job.Output -and -not $job.Error) { $job.Error = [string]$errs[0].Exception.Message }
            } catch { $job.Error = [string]$_.Exception.Message }
            try { $job.PowerShell.Dispose(); $job.Runspace.Dispose() } catch {}
            $job.Done = $true
        }
        $results += @{ id = $jobId; agent = $job.Agent; done = [bool]$job.Done; running = -not [bool]$job.Done; text = [string]$job.Output; error = [string]$job.Error; started_at = [string]$job.StartedAt }
    }
    return @{ subagents = @($results) }
}

function Stop-GemmaSubagent {
    param([string]$Id = '')
    $target = $Id
    if (-not $target) {
        $latest = @($script:GemmaSubagentJobs.Keys | Sort-Object) | Select-Object -Last 1
        $target = [string]$latest
    }
    if (-not $target -or -not $script:GemmaSubagentJobs.ContainsKey($target)) { return @{ stopped = $false; error = "Unknown subagent job: $target" } }
    $job = $script:GemmaSubagentJobs[$target]
    try { $job.PowerShell.Stop() } catch {}
    try { $job.PowerShell.Dispose(); $job.Runspace.Dispose() } catch {}
    $job.Done = $true
    if (-not $job.Output) { $job.Output = '[stopped]' }
    return @{ stopped = $true; id = $target; agent = $job.Agent }
}
