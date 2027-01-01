[CmdletBinding()]
param(
    [Alias('p')][string]$Prompt,
    [Alias('e')][string]$ExplainCommand,
    [Alias('m')][string]$Model = '',
    [switch]$Serve,
    [string]$ProxyHost = '127.0.0.1',
    [int]$ProxyPort = 11434,
    [Alias('h')][switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$RemainingArgs
)

$script:GemmaRoot = $PSScriptRoot
$startupProfileValue = [string]$env:GEMMA_PROFILE_STARTUP
if ([string]::IsNullOrWhiteSpace($startupProfileValue)) { $startupProfileValue = [string]$env:MIRA_PROFILE_STARTUP }
$script:GemmaStartupProfile = ($startupProfileValue -eq '1')
if ($script:GemmaStartupProfile) {
    $script:GemmaStartupStopwatch = [Diagnostics.Stopwatch]::StartNew()
}

# Resolves a module path and fails with a clear message when the installation
# is incomplete. Dot-sourcing inside a helper function would define the module
# in the helper's scope, so callers use `. (Resolve-GemmaModule 'x.ps1')`:
# the function only returns the path, the dot operator loads it here.
function Resolve-GemmaModule {
    param([Parameter(Mandatory = $true)][string]$RelativePath)
    $full = Join-Path $script:GemmaRoot $RelativePath
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
        throw ("Missing GEMMA module: " + $RelativePath + " (expected at " + $full + "). The installation is incomplete; re-extract the whole gemma-opencode folder.")
    }
    return $full
}

# Explorer's legacy "Run with PowerShell" association can append an
# execution-policy wrapper after -File. config\Cli.ps1 strips only that exact
# suffix before GEMMA processes any remaining CLI arguments.
. (Resolve-GemmaModule 'config\Cli.ps1')
$Prompt = Initialize-GemmaCliMode -Prompt $Prompt -ExplainCommand $ExplainCommand -Model $Model -Serve:$Serve -ProxyHost $ProxyHost -ProxyPort $ProxyPort -Help:$Help -RemainingArgs $RemainingArgs
if ($script:GemmaExitAfterInit) { return }

. (Resolve-GemmaModule 'config\Defaults.ps1')
$script:GemmaTtsLoaded = $false
function Initialize-GemmaTts {
    if (-not $script:GemmaTtsLoaded) {
        . (Join-Path $script:GemmaRoot 'agent\Tts.ps1')
        $script:GemmaTtsLoaded = $true
    }
}
$script:GemmaPromptDirectory = Join-Path $PSScriptRoot 'prompts'

. (Resolve-GemmaModule 'providers\Endpoints.ps1')
. (Resolve-GemmaModule 'providers\GeminiApi.ps1')
. (Resolve-GemmaModule 'providers\OpenAI.ps1')
. (Resolve-GemmaModule 'providers\Groq.ps1')
. (Resolve-GemmaModule 'providers\Nvidia.ps1')
. (Resolve-GemmaModule 'providers\LocalProxy.ps1')
. (Resolve-GemmaModule 'providers\OpenCode.ps1')
. (Resolve-GemmaModule 'providers\Antigravity.ps1')
. (Resolve-GemmaModule 'ui\ModelPicker.ps1')
. (Resolve-GemmaModule 'agent\Execution.ps1')
. (Resolve-GemmaModule 'agent\Skills.ps1')
. (Resolve-GemmaModule 'agent\Agents.ps1')
. (Resolve-GemmaModule 'agent\Tools.ps1')
. (Resolve-GemmaModule 'windows\Native.ps1')

. (Resolve-GemmaModule 'agent\Settings.ps1')
. (Resolve-GemmaModule 'agent\Conversation.ps1')
. (Resolve-GemmaModule 'ui\Theme.ps1')
. (Resolve-GemmaModule 'ui\Output.ps1')
. (Resolve-GemmaModule 'ui\FoldBlocks.ps1')
. (Resolve-GemmaModule 'agent\Sessions.ps1')
. (Resolve-GemmaModule 'agent\Subagents.ps1')
. (Resolve-GemmaModule 'proxy\Translator.ps1')
. (Resolve-GemmaModule 'proxy\Server.ps1')

$Contents = New-Object System.Collections.ArrayList
$script:NoSession = $false

# Interactive input state
$script:GemmaInputHistory = New-Object 'System.Collections.Generic.List[string]'
$script:GemmaHistoryIndex = -1
$script:GemmaHistoryDraft = ''
$script:GemmaHistoryMax = $GEMMA_MAX_HISTORY
$script:GemCommands = @('.help','.q','.clear','.diff','.file','.text','.save','.copy','.paste','.cd','.exportsession','.loadsession','.resume','.shot','.model','.sysprompt','.effort','.verbose','.oneshot','.streaming','.auth','.grounding','.ask','.autopilot','.skills','.skill','.usage','.speak','.stop','.replay','.kill','.agent','.cmdstyle','.settings','.chat','.toolhistory','.thinking','.tab','.bg','.tasks','.expand','.compact','.output','.proxy','.ttsmodel')

. (Resolve-GemmaModule 'ui\Tui.ps1')
. (Resolve-GemmaModule 'ui\LineEditor.ps1')

. (Resolve-GemmaModule 'agent\ChatLoop.ps1')

# ==============================================================================
# PAYLOAD SHAPE GUARD
# The request payload is built from plain hashtables. When a foreign object
# (ErrorRecord, ScriptBlock, ArrayList, a bare string...) slips into a part,
# ConvertTo-Json serializes it: the model then receives PowerShell source or
# .NET type dumps instead of conversation text and starts "glitching".
# This guard runs before every request. It only checks STRUCTURE (part keys and
# value types), never message content, so pasted code inside a text part is
# untouched. Malformed parts are dropped or blanked and reported, never sent.
# ==============================================================================
function Assert-GemmaPayloadShape {
    param(
        [AllowNull()][object]$SystemInstruction,
        [AllowNull()][object]$Contents
    )
    $issues = New-Object 'System.Collections.Generic.List[string]'
    $notices = New-Object 'System.Collections.Generic.List[string]'
    # Known Gemini Part fields (snake_case + camelCase variants). thoughtSignature
    # and thought come back from thinking models and MUST be returned verbatim
    # with the part, so they are fully legal here.
    $allowedKeys = @(
        'text','thought',
        'inline_data','inlineData',
        'functionCall','function_call','functionResponse','function_response',
        'thoughtSignature','thought_signature',
        'fileData','file_data',
        'executableCode','executable_code',
        'codeExecutionResult','code_execution_result',
        'videoMetadata','video_metadata'
    )
    # Advisory notices: the part is legal, the serializer is safe, and nothing
    # about the payload changes. Reported once per distinct field combination
    # per session so a thinking-model history does not re-warn on every request.
    if ($null -eq $script:GemmaPayloadGuardNoticeSeen) {
        $script:GemmaPayloadGuardNoticeSeen = New-Object 'System.Collections.Generic.HashSet[string]'
    }

    $fixParts = {
        param($Parts, [string]$Where, $Issues)
        $kept = New-Object 'System.Collections.Generic.List[object]'
        $index = 0
        $changed = $false
        foreach ($part in @($Parts)) {
            $index++
            if ($null -eq $part) {
                [void]$Issues.Add(("[payload-guard] {0} part {1}: dropped a null part." -f $Where, $index))
                $changed = $true
                continue
            }
            if ($part -is [string]) {
                # Normalize a bare string into a proper text part; nothing is lost.
                [void]$kept.Add(@{ text = [string]$part })
                $changed = $true
                continue
            }
            $isDictionary = ($part -is [System.Collections.IDictionary])
            $keys = @()
            if ($isDictionary) {
                $keys = @($part.Keys | ForEach-Object { [string]$_ })
            } elseif ($null -ne $part.PSObject.Properties) {
                $keys = @($part.PSObject.Properties | ForEach-Object { [string]$_.Name })
            }
            $knownKeys = @($keys | Where-Object { $allowedKeys -contains $_ })
            if ($knownKeys.Count -eq 0) {
                # Foreign object: never let ConvertTo-Json describe it to the model.
                $typeName = ''
                try { $typeName = $part.GetType().FullName } catch { $typeName = 'unknown' }
                [void]$Issues.Add(("[payload-guard] {0} part {1}: dropped a non-content object of type {2}." -f $Where, $index, $typeName))
                $changed = $true
                continue
            }
            $unknownKeys = @($keys | Where-Object { $allowedKeys -notcontains $_ })
            if ($unknownKeys.Count -gt 0) {
                $notice = "[payload-guard] {0} part {1}: unexpected field(s) {2} kept out of the known schema." -f $Where, $index, ($unknownKeys -join ', ')
                # Dedupe on the field combination: turn indexes shift with
                # compaction, so key on the fields, not the position.
                $noticeKey = (($unknownKeys | Sort-Object) -join ',')
                if (-not $script:GemmaPayloadGuardNoticeSeen.Contains($noticeKey)) {
                    [void]$script:GemmaPayloadGuardNoticeSeen.Add($noticeKey)
                    [void]$notices.Add($notice)
                }
            }
            # A text field must be a plain string. A ScriptBlock or collection
            # would be stringified into source code by the serializer, so it is
            # blanked instead. The model sees an explicit placeholder.
            $hasText = $false
            $textValue = $null
            if ($isDictionary) {
                if ($part.Contains('text')) { $hasText = $true; $textValue = $part['text'] }
            } elseif ($null -ne $part.PSObject.Properties['text']) {
                $hasText = $true; $textValue = $part.text
            }
            if ($hasText -and $null -ne $textValue -and $textValue -isnot [string]) {
                $typeName = ''
                try { $typeName = $textValue.GetType().FullName } catch { $typeName = 'unknown' }
                $placeholder = '[payload-guard: removed non-text value of type ' + $typeName + ']'
                if ($isDictionary) { $part['text'] = $placeholder }
                else { $part.text = $placeholder }
                [void]$Issues.Add(("[payload-guard] {0} part {1}: replaced a non-string text value of type {2} with a placeholder." -f $Where, $index, $typeName))
                $changed = $true
            }
            [void]$kept.Add($part)
        }
        return [pscustomobject]@{ Parts = @($kept.ToArray()); Changed = $changed }
    }

    # --- system instruction ---
    if ($null -ne $SystemInstruction) {
        $siParts = $null
        $isDictionary = ($SystemInstruction -is [System.Collections.IDictionary])
        if ($isDictionary) {
            if ($SystemInstruction.Contains('parts')) { $siParts = $SystemInstruction['parts'] }
        } elseif ($null -ne $SystemInstruction.PSObject.Properties['parts']) {
            $siParts = $SystemInstruction.parts
        }
        if ($null -ne $siParts) {
            $fixed = & $fixParts $siParts 'system instruction' $issues
            if ($fixed.Changed) {
                if ($isDictionary) { $SystemInstruction['parts'] = $fixed.Parts }
                else { $SystemInstruction.parts = $fixed.Parts }
            }
        }
    }

    # --- conversation turns ---
    if ($null -ne $Contents) {
        $turnIndex = 0
        foreach ($turn in @($Contents)) {
            $turnIndex++
            if ($null -eq $turn) { continue }
            $role = ''
            $isDictionary = ($turn -is [System.Collections.IDictionary])
            if ($isDictionary) {
                if ($turn.Contains('role')) { $role = [string]$turn['role'] }
            } elseif ($null -ne $turn.PSObject.Properties['role']) {
                $role = [string]$turn.role
            }
            if ($role -notin @('user', 'model')) {
                [void]$issues.Add(("[payload-guard] turn {0}: role '{1}' is not user/model; the provider may reject or misread this turn." -f $turnIndex, $role))
            }
            $turnParts = $null
            if ($isDictionary) {
                if ($turn.Contains('parts')) { $turnParts = $turn['parts'] }
            } elseif ($null -ne $turn.PSObject.Properties['parts']) {
                $turnParts = $turn.parts
            }
            if ($null -eq $turnParts) { continue }
            $fixed = & $fixParts $turnParts ('turn ' + $turnIndex) $issues
            if ($fixed.Changed) {
                if ($isDictionary) { $turn['parts'] = $fixed.Parts }
                else { $turn.parts = $fixed.Parts }
            }
        }
    }

    $issueArray = @($issues.ToArray())
    return [pscustomobject]@{
        Ok = ($issueArray.Count -eq 0)
        Issues = $issueArray
        Notices = @($notices.ToArray())
    }
}

if ($script:GemmaStartupProfile) {
    $script:GemmaStartupStopwatch.Stop()
    Write-Host (('[GEMMA startup] Module load: {0} ms' -f $script:GemmaStartupStopwatch.ElapsedMilliseconds)) -ForegroundColor DarkGray
}
try { [void](Set-GemmaActiveAgent -Name 'build' -Quiet) } catch {}
if ($script:InitialRequestedModel) {
    Invoke-GemmaModelPicker -RequestedModel ([string]$script:InitialRequestedModel)
}
if ($script:ServeMode) {
    Start-GemmaProxyServer -HostAddress ([string]$script:CliProxyHost) -Port ([int]$script:CliProxyPort)
    return
}
Start-GemmaChatLoop
