function Get-GemmaShotPromptText {
    param([string]$RawInput)
    $promptText = ''
    $match = [regex]::Match([string]$RawInput, '^(?:\.|/)shot(?:\s+(.*))?$', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if ($match.Success -and $match.Groups[1].Success) {
        $promptText = $match.Groups[1].Value.Trim()
        if ($promptText.StartsWith('-', [StringComparison]::Ordinal)) {
            $promptText = $promptText.Substring(1).Trim()
        }
    }
    if ([string]::IsNullOrWhiteSpace($promptText)) { return 'Analyze this screenshot.' }
    return $promptText
}

function Invoke-GemmaClipboardShot {
    param([string]$RawInput)
    $apartment = ''
    try { $apartment = [string][Threading.Thread]::CurrentThread.GetApartmentState() } catch {}
    if ($apartment -ne 'STA') {
        Write-Host "`n[Clipboard image capture requires an STA PowerShell host (current apartment: $apartment). Launch with powershell.exe -STA.]" -ForegroundColor Yellow
        return $null
    }

    $clipImage = $null
    $memoryStream = $null
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        Add-Type -AssemblyName System.Drawing -ErrorAction Stop
        $clipImage = [System.Windows.Forms.Clipboard]::GetImage()
        if ($null -eq $clipImage) {
            Write-Host "`n[No image found on clipboard]" -ForegroundColor Red
            return $null
        }
        $memoryStream = New-Object System.IO.MemoryStream
        $clipImage.Save($memoryStream, [System.Drawing.Imaging.ImageFormat]::Png)
        $fileBytes = $memoryStream.ToArray()
        $promptText = Get-GemmaShotPromptText -RawInput $RawInput
        Write-Host "`n[Captured screenshot from clipboard: $($fileBytes.Length) bytes]" -ForegroundColor DarkYellow
        return @{
            Parts = @(
                @{ inline_data = @{ mime_type = 'image/png'; data = [Convert]::ToBase64String($fileBytes) } },
                @{ text = $promptText }
            )
        }
    } catch {
        Write-Host "`n[Error: Could not capture clipboard image -> $($_.Exception.Message)]" -ForegroundColor Red
        return $null
    } finally {
        if ($null -ne $memoryStream) { try { $memoryStream.Dispose() } catch {} }
        if ($null -ne $clipImage) { try { $clipImage.Dispose() } catch {} }
    }
}

function Get-GemmaLatestAssistantText {
    param([System.Collections.IList]$History = $null)
    if (-not [string]::IsNullOrWhiteSpace([string]$script:LastAssistantReply)) {
        return [string]$script:LastAssistantReply
    }
    if ($null -eq $History) { return '' }
    for ($turnIndex = $History.Count - 1; $turnIndex -ge 0; $turnIndex--) {
        $turn = $History[$turnIndex]
        if ([string]$turn.role -ne 'model') { continue }
        $parts = @($turn.parts | Where-Object { $null -ne $_.text -and -not $_.thought } | ForEach-Object { [string]$_.text })
        if ($parts.Count -gt 0) { return [string]::Join("`n", $parts) }
    }
    return ''
}

function Invoke-GemmaCopyCommand {
    param([System.Collections.IList]$History = $null)
    $text = Get-GemmaLatestAssistantText -History $History
    if ([string]::IsNullOrWhiteSpace($text)) {
        Write-Host '[There is no assistant reply to copy.]' -ForegroundColor Yellow
        return
    }
    try {
        [void](Invoke-GemmaDirectCommand -Name 'clipboard-write' -Argument $text)
        Write-Host ("[Copied latest assistant reply: {0} characters]" -f $text.Length) -ForegroundColor Green
    } catch {
        Write-Host ("[Could not copy assistant reply: {0}]" -f $_.Exception.Message) -ForegroundColor Red
    }
}

function Get-GemmaPasteUserParts {
    try {
        $clipboard = Invoke-GemmaDirectCommand -Name 'clipboard-read' -Argument ''
        $text = [string]$clipboard.text
        if ([string]::IsNullOrWhiteSpace($text)) {
            Write-Host '[Clipboard has no text to paste.]' -ForegroundColor Yellow
            return $null
        }
        Write-Host ("[Using clipboard text as the next prompt: {0} characters]" -f $text.Length) -ForegroundColor DarkGray
        return ,@(@{ text = $text })
    } catch {
        Write-Host ("[Could not read clipboard text: {0}]" -f $_.Exception.Message) -ForegroundColor Red
        return $null
    }
}

function Invoke-GemmaDirectoryCommand {
    param([string]$Argument = '')
    $target = $Argument.Trim().Trim('"').Trim("'")
    if ([string]::IsNullOrWhiteSpace($target)) {
        Write-Host (Get-Location).Path -ForegroundColor Cyan
        return
    }
    if ($target -eq '-') {
        $target = [string]$script:PreviousDirectory
        if ([string]::IsNullOrWhiteSpace($target)) {
            Write-Host '[No previous directory is available.]' -ForegroundColor Yellow
            return
        }
    }
    try {
        $pathToResolve = if ([IO.Path]::IsPathRooted($target)) { $target } else { Join-Path (Get-Location).Path $target }
        $resolvedTarget = [IO.Path]::GetFullPath($pathToResolve)
        if (-not (Test-Path -LiteralPath $resolvedTarget -PathType Container)) {
            Write-Host ("[Directory not found: {0}]" -f $target) -ForegroundColor Red
            return
        }
        $oldDirectory = (Get-Location).Path
        $oldProcessDirectory = [Environment]::CurrentDirectory
        try {
            Set-Location -LiteralPath $resolvedTarget -ErrorAction Stop
            [IO.Directory]::SetCurrentDirectory((Get-Location).ProviderPath)
            $script:PreviousDirectory = $oldDirectory
            if (Get-Command Update-GemmaWindowTitle -ErrorAction SilentlyContinue) { Update-GemmaWindowTitle }
            Write-Host (Get-Location).Path -ForegroundColor Green
        } catch {
            Set-Location -LiteralPath $oldDirectory -ErrorAction SilentlyContinue
            try { [IO.Directory]::SetCurrentDirectory($oldProcessDirectory) } catch {}
            if (Get-Command Update-GemmaWindowTitle -ErrorAction SilentlyContinue) { Update-GemmaWindowTitle }
            throw
        }
    } catch {
        Write-Host ("[Could not change directory: {0}]" -f $_.Exception.Message) -ForegroundColor Red
    }
}

function Start-GemmaChatLoop {
# MAIN CHAT LOOP
# ==============================================================================
    # Own TreatControlCAsInput for the whole interactive lifecycle so Ctrl+C is
    # always delivered as a readable key (never a script-terminating signal).
    # NOTE: no scriptblock CancelKeyPress handler — it throws on the OS signal
    # thread (no Runspace). Restored in the finally below on .q exit.
    $previousChatLoopTreatControlCAsInput = $null
    try {
        $previousChatLoopTreatControlCAsInput = [Console]::TreatControlCAsInput
        [Console]::TreatControlCAsInput = $true
    } catch {}
    # Pre-compute the !-command completion list in the background so the first
    # Tab is instant (Start-GemCommandWarmup lives in ui/LineEditor.ps1).
    Start-GemCommandWarmup
    try {
while ($true) {
    if ($script:OneShotCompleted) { break }
    # Single owner of the interactive input buffer.
    if ($script:GemmaTypeAheadCancelled) {
        $script:GemmaTypeAheadCancelled = $false
        continue
    }
    if ($script:OneShot) { $firstLine = $Prompt; $Prompt = $null }
    elseif ([string]$script:GemmaTypeAheadBuffer -and ([string]$script:GemmaTypeAheadBuffer).Contains("`n")) {
        $queuedBuffer = [string]$script:GemmaTypeAheadBuffer
        $queuedNewlineIndex = $queuedBuffer.IndexOf("`n")
        $firstLine = $queuedBuffer.Substring(0, $queuedNewlineIndex)
        $script:GemmaTypeAheadBuffer = $queuedBuffer.Substring($queuedNewlineIndex + 1)
    } else { $firstLine = Read-GemLineFallback -Contents $Contents }
    if ([string]::IsNullOrWhiteSpace($firstLine)) { continue }

    $lineBuffer = [System.Collections.Generic.List[string]]::new()
    $lineBuffer.Add($firstLine)

    $rawInput = [string]::Join("`n", $lineBuffer)
    $trimmedInput = $rawInput.Trim()
    if ($trimmedInput.StartsWith('/') -and $script:CommandPrefixMode -in @('slash', 'both')) {
        $slashCommandName = '.' + (($trimmedInput.Substring(1) -split '\s+')[0].ToLowerInvariant())
        if ($script:GemCommands -contains $slashCommandName -or $slashCommandName -in @('.settings', '.cmdstyle', '.chat', '.toolhistory', '.thinking', '.agent', '.tab', '.bg', '.tasks', '.expand', '.compact', '.proxy', '.ttsmodel')) {
            $trimmedInput = '.' + $trimmedInput.Substring(1)
            $rawInput = $trimmedInput
        }
    }
    # OpenCode-style slash commands map onto GEMMA's native dot commands.
    # Both forms remain valid; unknown slash commands get a short hint instead
    # of being sent to the model as prompt text.
    if ($trimmedInput.StartsWith('/')) {
        $slashMatch = [regex]::Match($trimmedInput,'^/([A-Za-z][A-Za-z0-9_-]*)(.*)$')
        if ($slashMatch.Success) {
            $slashName = $slashMatch.Groups[1].Value.ToLowerInvariant()
            $slashRest = $slashMatch.Groups[2].Value
            $slashAliases = @{
                'help'        = '.help'
                'exit'        = '.q'
                'quit'        = '.q'
                'new'         = '.clear'
                'models'      = '.model'
                'permissions' = '.ask'
                'mode'        = '.ask'
                'resume'      = '.resume'
            }
            if ($slashAliases.ContainsKey($slashName)) {
                $trimmedInput = [string]$slashAliases[$slashName] + $slashRest
                $rawInput = $trimmedInput
            } elseif (('.' + $slashName) -in $script:GemCommands) {
                $trimmedInput = '.' + $slashName + $slashRest
                $rawInput = $trimmedInput
            } else {
                Write-Host ("Unknown command: /{0}. Type /help to see available commands." -f $slashName) -ForegroundColor Yellow
                continue
            }
        } else {
            Write-Host 'Unknown command. Type /help to see available commands.' -ForegroundColor Yellow
            continue
        }
    }
    # MIRA INPUT HISTORY - record accepted input
    if (-not [string]::IsNullOrWhiteSpace($rawInput)) {
        if ($script:GemmaInputHistory.Count -ge $script:GemmaHistoryMax) {
            $script:GemmaInputHistory.RemoveAt(0)
        }
        [void]$script:GemmaInputHistory.Add($rawInput)
    }
    $script:GemmaHistoryIndex = -1
    $script:GemmaHistoryDraft = ''
    $userParts = @()

    # ==========================================================================
    # SYSTEM COMMANDS
    # ==========================================================================
    if ($trimmedInput -eq ".q" -or $trimmedInput -eq "quit") { break }

    if ($trimmedInput -eq "clear" -or $trimmedInput -eq ".clear") {
        $Contents.Clear()
        if (-not $script:NoSession) {
            try { [void](Save-GemmaSessionToDisk) } catch {
                Write-Host ("[Could not save session: {0}]" -f $_.Exception.Message) -ForegroundColor Yellow
            }
        }
        Show-GemmaHome
        continue
    }

    if ($trimmedInput -ieq ".help" -or $trimmedInput.StartsWith(".help ", [StringComparison]::OrdinalIgnoreCase)) {
        Show-GemmaHelp
        continue
    }

    if ($trimmedInput -ieq '.copy') {
        Invoke-GemmaCopyCommand -History $Contents
        continue
    }

    if ($trimmedInput -ieq '.cd' -or $trimmedInput.StartsWith('.cd ', [StringComparison]::OrdinalIgnoreCase)) {
        $directoryArgument = if ($trimmedInput.Length -gt '.cd'.Length) { $trimmedInput.Substring('.cd'.Length).Trim() } else { '' }
        Invoke-GemmaDirectoryCommand -Argument $directoryArgument
        continue
    }

    if ($trimmedInput -eq "compact" -or $trimmedInput -eq ".compact" -or $trimmedInput.StartsWith(".compact ", [StringComparison]::OrdinalIgnoreCase) -or $trimmedInput.StartsWith("/compact", [StringComparison]::OrdinalIgnoreCase)) {
        # /compact: summarize the conversation into a structured checkpoint and
        # keep only the most recent turns verbatim (OpenCode-style compaction).
        $keepArg = 6
        $rest = ""
        if ($trimmedInput.StartsWith(".compact ")) { $rest = $trimmedInput.Substring(".compact".Length).Trim() }
        elseif ($trimmedInput.Length -gt ".compact".Length -and $trimmedInput.Substring(0, ".compact".Length) -eq ".compact") { $rest = $trimmedInput.Substring(".compact".Length).Trim() }
        if ([int]::TryParse($rest, [ref]$keepArg) -and $keepArg -ge 1) { $keepRecent = $keepArg } else { $keepRecent = 6 }
        Write-Host "Compacting conversation..." -ForegroundColor Cyan
        $result = Invoke-GemmaCompact -History $Contents -KeepRecentTurns $keepRecent
        if ($result.Changed) {
            Write-Host $result.Message -ForegroundColor Green
            Write-Host ""
            Write-Host $result.Summary -ForegroundColor DarkGray
            if (-not $script:NoSession) {
                try { [void](Save-GemmaSessionToDisk) } catch {
                    Write-Host ("[Could not save compacted session: {0}]" -f $_.Exception.Message) -ForegroundColor Yellow
                }
            }
        } else {
            Write-Host $result.Message -ForegroundColor Yellow
        }
        continue
    }

    if ($trimmedInput -ieq '.resume' -or $trimmedInput.StartsWith('.resume ', [StringComparison]::OrdinalIgnoreCase)) {
        if ($script:NoSession) {
            Write-Host '[Session resuming is disabled while .oneshot is ON.]' -ForegroundColor Yellow
            continue
        }
        $resumeArgument = if ($trimmedInput.Length -gt '.resume'.Length) { $trimmedInput.Substring('.resume'.Length).Trim() } else { '' }
        Invoke-GemmaResumeCommand -Argument $resumeArgument
        $Contents = $script:Contents
        continue
    }

    if ($trimmedInput -ieq '.skills') {
        $skillList = Get-GemmaSkill -Name 'list'
        Write-Host ("Available skills: " + (@($skillList.skills) -join ', ')) -ForegroundColor Cyan
        Write-Host ("User skill folder: " + $skillList.user_skill_directory) -ForegroundColor DarkGray
        Write-Host "Create your own skill as a .md file in that folder." -ForegroundColor DarkGray
        continue
    }
    if ($trimmedInput -match '^\.skill\s+([a-zA-Z0-9_-]+)$') {
        $loadedSkill = Get-GemmaSkill -Name $matches[1]
        if ($loadedSkill.instructions) { Write-Host $loadedSkill.instructions -ForegroundColor Gray }
        else { Write-Host ([string]$loadedSkill.error) -ForegroundColor Yellow }
        continue
    }

    if ($trimmedInput -ieq '.output' -or $trimmedInput.StartsWith('.output ', [StringComparison]::OrdinalIgnoreCase)) {
        $outputArgument = if ($trimmedInput.Length -gt '.output'.Length) { $trimmedInput.Substring('.output'.Length).Trim().ToLowerInvariant() } else { '' }
        Invoke-GemmaOutputCommand -Collapse:($outputArgument -eq 'collapse' -or $outputArgument -eq 'collapsed')
        continue
    }

    if ($trimmedInput -ieq '.usage') {
        Invoke-GemmaUsageCommand
        continue
    }

    if ($trimmedInput -ieq '.agent' -or $trimmedInput.StartsWith('.agent ', [StringComparison]::OrdinalIgnoreCase)) {
        Invoke-GemmaAgentCommand -Argument $trimmedInput.Substring(6).Trim()
        continue
    }
    if ($trimmedInput -ieq '.cmdstyle' -or $trimmedInput.StartsWith('.cmdstyle ', [StringComparison]::OrdinalIgnoreCase)) {
        Invoke-GemmaCmdStyleCommand -Argument $trimmedInput.Substring(9).Trim()
        continue
    }
    if ($trimmedInput -ieq '.settings' -or $trimmedInput.StartsWith('.settings ', [StringComparison]::OrdinalIgnoreCase)) {
        Invoke-GemmaSettingsCommand -Argument $trimmedInput.Substring(9).Trim()
        continue
    }
    if ($trimmedInput -ieq '.chat' -or $trimmedInput.StartsWith('.chat ', [StringComparison]::OrdinalIgnoreCase)) {
        Invoke-GemmaChatModeCommand -Argument $trimmedInput.Substring(5).Trim()
        continue
    }
    if ($trimmedInput -ieq '.toolhistory' -or $trimmedInput.StartsWith('.toolhistory ', [StringComparison]::OrdinalIgnoreCase)) {
        Invoke-GemmaToolHistoryCommand -Argument $trimmedInput.Substring(12).Trim()
        continue
    }
    if ($trimmedInput -ieq '.thinking' -or $trimmedInput.StartsWith('.thinking ', [StringComparison]::OrdinalIgnoreCase)) {
        Invoke-GemmaThinkingCommand -Argument $trimmedInput.Substring(9).Trim()
        continue
    }
    if ($trimmedInput -ieq '.expand' -or $trimmedInput.StartsWith('.expand ', [StringComparison]::OrdinalIgnoreCase)) {
        Expand-GemmaFoldBlocks -Argument $trimmedInput.Substring(7).Trim()
        continue
    }
    if ($trimmedInput -ieq '.tab' -or $trimmedInput.StartsWith('.tab ', [StringComparison]::OrdinalIgnoreCase)) {
        Invoke-GemmaTabCommand -Argument $trimmedInput.Substring(4).Trim()
        $Contents = $script:Contents
        continue
    }
    if ($trimmedInput -ieq '.proxy' -or $trimmedInput.StartsWith('.proxy ', [StringComparison]::OrdinalIgnoreCase)) {
        if (Get-Command Invoke-GemmaProxyCommand -ErrorAction SilentlyContinue) {
            Invoke-GemmaProxyCommand -Argument $trimmedInput.Substring(6).Trim()
        } else {
            Write-Host '[Local proxy module is not loaded.]' -ForegroundColor Yellow
        }
        continue
    }
    if ($trimmedInput -ieq '.ttsmodel') {
        Initialize-GemmaTts
        Invoke-GemmaTtsModelPicker
        continue
    }
    if ($trimmedInput -match '(?i)^\.tasks?(?:\s+(.*))?$') {
        $taskId = if ($matches[1]) { $matches[1].Trim() } else { '' }
        $bgOutput = Get-GemmaBackgroundOutput -Id $taskId
        foreach ($job in @($bgOutput.jobs)) {
            Write-Host (('[{0}] {1} done={2} exit={3}' -f $job.id, $job.kind, $job.done, $job.exit_code)) -ForegroundColor Cyan
            if ($job.output) { Write-Host ([string]$job.output) -ForegroundColor Gray }
        }
        if (Get-Command Get-GemmaSubagentStatus -ErrorAction SilentlyContinue) {
            $subStatus = Get-GemmaSubagentStatus
            foreach ($subJob in @($subStatus.subagents)) {
                Write-Host (('[subagent {0}] {1} done={2}' -f $subJob.id, $subJob.agent, $subJob.done)) -ForegroundColor Cyan
                if ($subJob.text) { Write-Host ([string]$subJob.text) -ForegroundColor Gray }
            }
        }
        $runningCount = @($bgOutput.jobs | Where-Object { $_.running }).Count
        Write-Host ("[bg: $runningCount running]") -ForegroundColor DarkGray
        continue
    }
    if ($trimmedInput.StartsWith('.bg ', [StringComparison]::OrdinalIgnoreCase) -or $trimmedInput.StartsWith('& ', [StringComparison]::OrdinalIgnoreCase)) {
        $bgRemainder = if ($trimmedInput.StartsWith('.bg ', [StringComparison]::OrdinalIgnoreCase)) { $trimmedInput.Substring(4).Trim() } else { $trimmedInput.Substring(2).Trim() }
        if (-not $bgRemainder) { Write-Host 'Usage: .bg <powershell command> | .bg @<agent> <prompt>' -ForegroundColor Yellow; continue }
        if ($bgRemainder -match '(?s)^@([a-zA-Z0-9_-]+)\s+(.+)$' -and (Get-Command Invoke-GemmaSubagent -ErrorAction SilentlyContinue)) {
            $bgAgentResult = Invoke-GemmaSubagent -Agent $matches[1] -Prompt $matches[2] -Background $true
            Write-Host ("[Subagent started: {0} agent={1}]" -f $bgAgentResult.id, $bgAgentResult.agent) -ForegroundColor Green
        } else {
            $bgJobResult = Start-GemmaBackgroundCommand -Command $bgRemainder -Kind 'powershell'
            Write-Host ("[Background job started: {0}]" -f $bgJobResult.id) -ForegroundColor Green
        }
        continue
    }

    if ($trimmedInput -ieq '.kill' -or $trimmedInput.StartsWith('.kill ',[StringComparison]::OrdinalIgnoreCase)) {
        $killTarget = 'last'
        if ($trimmedInput.Length -gt 5) { $killTarget = $trimmedInput.Substring(5).Trim() }
        $killResult = Stop-GemmaTrackedProcess -Target $killTarget
        if ($null -ne $killResult.results) {
            foreach ($result in @($killResult.results)) {
                if ($result.stopped) { Write-Host (('[Process stopped] {0} (PID {1})' -f $result.process_name,$result.process_id)) -ForegroundColor Yellow }
                else { Write-Host (('[Process not stopped] PID {0}: {1}' -f $result.process_id,$result.error)) -ForegroundColor Yellow }
            }
        }
        if ($killResult.error) { Write-Host ('[Process control] ' + $killResult.error) -ForegroundColor DarkGray }
        continue
    }
    if ($trimmedInput -ieq '.speak') {
        Initialize-GemmaTts
        Invoke-GemmaSpeakLatest -Contents $Contents
        continue
    }

    if ($trimmedInput -ieq '.stop') {
        Initialize-GemmaTts
        Stop-GemmaTtsPlayback
        continue
    }

    if ($trimmedInput -ieq '.replay') {
        Initialize-GemmaTts
        Invoke-GemmaReplayLatest -Contents $Contents
        continue
    }

    if ($trimmedInput -eq ".auth" -or $trimmedInput.StartsWith(".auth ", [StringComparison]::OrdinalIgnoreCase)) {
        $authArgument = ""
        if ($trimmedInput.Length -gt 5) { $authArgument = $trimmedInput.Substring(5).Trim() }
        Invoke-GemmaAuthCommand -Argument $authArgument
        continue
    }

    if ($trimmedInput -eq ".verbose" -or $trimmedInput.StartsWith(".verbose ", [StringComparison]::OrdinalIgnoreCase)) {
        $verboseArgument = if ($trimmedInput.Length -gt 8) { $trimmedInput.Substring(8).Trim().ToLowerInvariant() } else { '' }
        if (-not $verboseArgument) { $script:VerboseOutput = -not $script:VerboseOutput }
        elseif ($verboseArgument -in @('on','true','1','yes')) { $script:VerboseOutput = $true }
        elseif ($verboseArgument -in @('off','false','0','no')) { $script:VerboseOutput = $false }
        else { Write-Host 'Usage: .verbose [on|off]' -ForegroundColor Yellow; continue }
        Write-Host "[Verbose thought summaries: $(if ($script:VerboseOutput) { 'ON' } else { 'OFF' })]" -ForegroundColor $(if ($script:VerboseOutput) { 'Green' } else { 'Yellow' })
        continue
    }

    if ($trimmedInput -ieq ".oneshot" -or $trimmedInput.StartsWith(".oneshot ", [StringComparison]::OrdinalIgnoreCase)) {
        $oneshotArgument = ""
        if ($trimmedInput.Length -gt 8) { $oneshotArgument = $trimmedInput.Substring(8).Trim() }
        Invoke-GemmaOneShotCommand -Argument $oneshotArgument -Contents $Contents
        continue
    }

    if ($trimmedInput -ieq ".streaming" -or $trimmedInput.StartsWith(".streaming ", [StringComparison]::OrdinalIgnoreCase)) {
        $streamingArgument = ""
        if ($trimmedInput.Length -gt ".streaming".Length) { $streamingArgument = $trimmedInput.Substring(".streaming".Length).Trim() }
        Invoke-GemmaStreamingCommand -Argument $streamingArgument
        continue
    }

    if ($trimmedInput -eq ".effort" -or $trimmedInput.StartsWith(".effort ", [StringComparison]::OrdinalIgnoreCase)) {
        $effortArgument = ""
        if ($trimmedInput.Length -gt 7) { $effortArgument = $trimmedInput.Substring(7).Trim() }
        Invoke-GemmaEffortCommand -Argument $effortArgument
        continue
    }

    if ($trimmedInput -ieq '.ask' -or $trimmedInput.StartsWith('.ask ', [StringComparison]::OrdinalIgnoreCase)) {
        $askArgument = ''
        if ($trimmedInput.Length -gt '.ask'.Length) { $askArgument = $trimmedInput.Substring('.ask'.Length).Trim() }
        Invoke-GemmaPermissionCommand -Mode $(if ($askArgument) { $askArgument } else { 'ask' })
        continue
    }
    if ($trimmedInput -ieq '.autopilot') {
        Invoke-GemmaPermissionCommand -Mode autopilot
        continue
    }

    if ($trimmedInput -eq ".sysprompt" -or $trimmedInput.StartsWith(".sysprompt ", [StringComparison]::OrdinalIgnoreCase)) {
        $systemPromptArgument = ""
        if ($trimmedInput.Length -gt ".sysprompt".Length) { $systemPromptArgument = $trimmedInput.Substring(".sysprompt".Length).Trim() }
        Invoke-GemmaSystemPromptCommand -Argument $systemPromptArgument
        continue
    }

    if ($trimmedInput -eq ".grounding" -or $trimmedInput.StartsWith(".grounding ", [StringComparison]::OrdinalIgnoreCase)) {
        $searchArgument = ""
        if ($trimmedInput.Length -gt ".grounding".Length) { $searchArgument = $trimmedInput.Substring(".grounding".Length).Trim() }
        Invoke-GemmaSearchCommand -Argument $searchArgument
        continue
    }
    if ($trimmedInput -eq ".model" -or $trimmedInput.StartsWith(".model ", [StringComparison]::OrdinalIgnoreCase)) {
        $requestedModel = ""
        if ($trimmedInput.Length -gt 6) { $requestedModel = $trimmedInput.Substring(6).Trim() }
        Invoke-GemmaModelPicker -RequestedModel $requestedModel
        continue
    }

    if ($trimmedInput -eq "save" -or $trimmedInput -eq ".save") {
        if ($Contents.Count -gt 0) {
            $lastModelTurn = $Contents | Where-Object { $_.role -eq "model" } | Select-Object -Last 1
            if ($lastModelTurn) {
                $saveText = [string]::Join("`n", @($lastModelTurn.parts | Where-Object { $_.text -and -not $_.thought } | ForEach-Object { [string]$_.text }))
                Save-GeminiCodeBlocks -Text $saveText
            } else {
                Write-Host "`n[No model reply found to extract code from]" -ForegroundColor Yellow
            }
        } else {
            Write-Host "`n[Conversation history is empty]" -ForegroundColor Yellow
        }
        continue
    }

    # ==========================================================================
    # SESSION PERSISTENCE
    # ==========================================================================
    if ($trimmedInput -eq ".exportsession" -or $trimmedInput.StartsWith(".exportsession ", [StringComparison]::OrdinalIgnoreCase)) {
        $sessionName = $trimmedInput.Substring(".exportsession".Length).Trim()
        if (-not $sessionName) { $sessionName = Get-Date -Format 'yyMMddHHmm' }
        $fileName = Resolve-GemmaSessionPath -Name $sessionName
        if (-not $fileName) {
            Write-Host "`n[Error: Invalid session path (traversal or outside the working directory is rejected): $sessionName]" -ForegroundColor Red
            continue
        }
        try {
            $sessionData = New-GemmaPersistedSessionData -Name $sessionName -Contents $Contents
            Write-GemmaSessionDataFile -Path $fileName -SessionData $sessionData
            Write-Host "`n[Session saved to $fileName]" -ForegroundColor Green
        } catch {
            Write-Host ("[Could not export session: {0}]" -f $_.Exception.Message) -ForegroundColor Red
        }
        continue
    }

    if ($trimmedInput -ieq ".loadsession" -or $trimmedInput.StartsWith(".loadsession ", [StringComparison]::OrdinalIgnoreCase)) {
        if ($script:NoSession) {
            Write-Host "[Session loading is disabled while .oneshot is ON.]" -ForegroundColor Yellow
            continue
        }
        $sessionName = $trimmedInput.Substring(12).Trim().Trim('"').Trim("'")
        if (-not $sessionName) {
            Write-Host "`n[Error: Specify a session file name]" -ForegroundColor Red
            continue
        }
        $fileName = Resolve-GemmaSessionPath -Name $sessionName
        if (-not $fileName) {
            Write-Host "`n[Error: Invalid session path (traversal or outside the working directory is rejected): $sessionName]" -ForegroundColor Red
            continue
        }
        if (Test-Path -LiteralPath $fileName) {
            $jsonContent = Get-Content -LiteralPath $fileName -Raw -Encoding UTF8
            $loadedData = $jsonContent | ConvertFrom-Json
            $Contents.Clear()
            foreach ($turn in @($loadedData.Contents)) {
                $normalizedTurn = ConvertTo-GemmaNormalizedTurn -InputObject $turn
                if ($null -ne $normalizedTurn) { [void]$Contents.Add($normalizedTurn) }
            }
            if ($loadedData.Provider -and $loadedData.Model -and (Get-Command Set-GemmaActiveModel -ErrorAction SilentlyContinue)) {
                try { [void](Set-GemmaActiveModel -Provider ([string]$loadedData.Provider) -Model ([string]$loadedData.Model)) } catch {}
            }
            if ($loadedData.Agent -and (Get-Command Set-GemmaActiveAgent -ErrorAction SilentlyContinue)) {
                try { [void](Set-GemmaActiveAgent -Name ([string]$loadedData.Agent) -Quiet) } catch {}
            }
            try { [void](Save-GemmaSessionToDisk) } catch {
                Write-Host ("[Could not autosave loaded session: {0}]" -f $_.Exception.Message) -ForegroundColor Yellow
            }
            Write-Host "`n[Session loaded from $fileName]" -ForegroundColor Green
            if (Get-Command Show-GemmaSessionTranscript -ErrorAction SilentlyContinue) {
                Show-GemmaSessionTranscript -Contents $Contents.ToArray() -Source $fileName
            }
        } else {
            Write-Host "`n[Error: Session file not found -> $fileName]" -ForegroundColor Red
        }
        continue
    }

    # ==========================================================================
    # LOCAL COMMAND EXECUTION (!)
    # ==========================================================================
    if ($trimmedInput -ieq '.paste') {
        $userParts = Get-GemmaPasteUserParts
        if ($null -eq $userParts) { continue }
    }
    elseif ($trimmedInput.StartsWith("!")) {
        $commandToRun = $trimmedInput.Substring(1).Trim()
        Write-Host "`n[Executing local command: $commandToRun]" -ForegroundColor DarkYellow
        try {
            $localWorkingDirectory = ''
            try { $localWorkingDirectory = [string](Get-Location).ProviderPath } catch {}
            $fgLocalResult = Invoke-GemmaForegroundPowerShell -Command $commandToRun -WorkingDirectory $localWorkingDirectory
            if ($fgLocalResult.cancelled) {
                Write-Host '[Command cancelled with Ctrl+C.]' -ForegroundColor Yellow
                $userParts = @( @{ text = "Executed PowerShell Command: $commandToRun`nCancelled with Ctrl+C (isolated runspace stopped; GEMMA host unaffected)." } )
            } else {
                $cmdOutput = [string]$fgLocalResult.output
                if ($cmdOutput) { Write-Host $cmdOutput -ForegroundColor Gray }
                $modelCmdOutput = $cmdOutput
                if ($fgLocalResult.error) { $modelCmdOutput += "`n[Error: $($fgLocalResult.error)]" }
                if (-not $GEMMA_TOOL_LIMITS_UNLIMITED -and $modelCmdOutput.Length -gt $GEMMA_MAX_COMMAND_OUTPUT_CHARS) { $modelCmdOutput = $modelCmdOutput.Substring(0,$GEMMA_MAX_COMMAND_OUTPUT_CHARS) + "`n[Command output truncated before sending to the model]" }
                $userParts = @( @{ text = "Executed PowerShell Command: $commandToRun`nOutput:`n$modelCmdOutput" } )
            }
        } catch {
            $errOutput = $_.Exception.Message
            Write-Host "[Error]: $errOutput" -ForegroundColor Red
            $userParts = @( @{ text = "Executed PowerShell Command: $commandToRun`nError:`n$errOutput" } )
        }
    }
    # ==========================================================================
    # TEXT OR BINARY FILE PROCESSING (.text / .file)
    # ==========================================================================
    elseif ($trimmedInput.StartsWith(".text") -or $trimmedInput.StartsWith(".file")) {
        $isBinary = $trimmedInput.StartsWith(".file")
        $remainder = $trimmedInput.Substring(5).Trim()
        $filePath = ""
        $promptText = ""

        if ([string]::IsNullOrWhiteSpace($remainder)) {
            Add-Type -AssemblyName PresentationFramework
            $openFileDialog = New-Object Microsoft.Win32.OpenFileDialog
            $openFileDialog.Multiselect = $false
            $openFileDialog.Title = "Select a file for GEMMA"
            if ($openFileDialog.ShowDialog() -eq $true) {
                $filePath = $openFileDialog.FileName
                $promptText = if ($isBinary) { "Analyze this attached file." } else { "Analyze this text/code." }
            } else {
                Write-Host "`n[File selection cancelled]" -ForegroundColor Yellow
                continue
            }
        } else {
            if ($remainder.StartsWith('"') -or $remainder.StartsWith("'")) {
                $quote = $remainder.Substring(0,1)
                $endIndex = $remainder.IndexOf($quote, 1)
                if ($endIndex -gt 0) {
                    $filePath = $remainder.Substring(1, $endIndex - 1)
                    if ($remainder.Length -gt ($endIndex + 1)) { $promptText = $remainder.Substring($endIndex + 1).Trim() }
                }
            } else {
                $spaceIndex = $remainder.IndexOf(" ")
                if ($spaceIndex -gt 0) {
                    $filePath = $remainder.Substring(0, $spaceIndex)
                    $promptText = $remainder.Substring($spaceIndex + 1).Trim()
                } else { $filePath = $remainder }
            }
            if (-not $promptText) { $promptText = if ($isBinary) { "Analyze this attached file." } else { "Analyze this text/code." } }
        }

        $filePath = $filePath.Trim('"').Trim("'")
        if (-not (Test-Path $filePath)) {
            Write-Host "`n[Error: File not found -> $filePath]" -ForegroundColor Red
            continue
        }

        if (-not $isBinary) {
            $fileContent = Get-Content -Path $filePath -Raw -Encoding UTF8
            Write-Host "`n[Loaded text file: $filePath]" -ForegroundColor DarkYellow
            $userParts = @( @{ text = "$promptText`n`n[File content of $filePath]:`n$fileContent" } )
        } else {
            $ext = [System.IO.Path]::GetExtension($filePath).ToLower()
            $mimeType = switch ($ext) {
                ".png"  { "image/png" }
                ".jpg"  { "image/jpeg" }
                ".jpeg" { "image/jpeg" }
                ".webp" { "image/webp" }
                ".pdf"  { "application/pdf" }
                ".mp3"  { "audio/mp3" }
                ".wav"  { "audio/wav" }
                ".mp4"  { "video/mp4" }
                ".csv"  { "text/csv" }
                ".html" { "text/html" }
                ".json" { "application/json" }
                default { "text/plain" }
            }
            $fileBytes = [System.IO.File]::ReadAllBytes($filePath)
            $base64 = [Convert]::ToBase64String($fileBytes)
            Write-Host "`n[Attached file: $filePath | Type: $mimeType | Size: $($fileBytes.Length) bytes]" -ForegroundColor DarkYellow
            $userParts = @(
                @{ inline_data = @{ mime_type = $mimeType; data = $base64 } },
                @{ text = $promptText }
            )
        }
    }
    # ===========================================================================
    # FILE DIFF (.diff)
    # ===========================================================================
    elseif ($trimmedInput -eq ".diff" -or $trimmedInput.StartsWith(".diff ")) {
        $remainder = $trimmedInput.Substring(5).Trim()
        $argMatches = [regex]::Matches($remainder, '(?:"([^"]+)"|''([^'']+)''|(\S+))')
        if ($argMatches.Count -lt 2) {
            Write-Host "`n[Usage: .diff \"left\" \"right\" [prompt]]" -ForegroundColor Yellow
            continue
        }

        $left = if ($argMatches[0].Groups[1].Success) { $argMatches[0].Groups[1].Value } elseif ($argMatches[0].Groups[2].Success) { $argMatches[0].Groups[2].Value } else { $argMatches[0].Groups[3].Value }
        $right = if ($argMatches[1].Groups[1].Success) { $argMatches[1].Groups[1].Value } elseif ($argMatches[1].Groups[2].Success) { $argMatches[1].Groups[2].Value } else { $argMatches[1].Groups[3].Value }

        $rightEnd = $argMatches[1].Index + $argMatches[1].Length
        $promptText = if ($rightEnd -lt $remainder.Length) { $remainder.Substring($rightEnd).Trim() } else { "" }

        if (-not (Test-Path -LiteralPath $left)) {
            Write-Host "`n[Error: File not found -> $left]" -ForegroundColor Red
            continue
        }
        if (-not (Test-Path -LiteralPath $right)) {
            Write-Host "`n[Error: File not found -> $right]" -ForegroundColor Red
            continue
        }

        try {
            $leftLines = @(Get-Content -LiteralPath $left -Encoding UTF8)
            $rightLines = @(Get-Content -LiteralPath $right -Encoding UTF8)
            $cmp = @(Compare-Object $leftLines $rightLines)
            $diffLines = New-Object System.Collections.Generic.List[string]
            [void]$diffLines.Add("DIFF: $left <-> $right")
            foreach ($x in $cmp) {
                $prefix = if ($x.SideIndicator -eq '<=') { '- ' } else { '+ ' }
                [void]$diffLines.Add($prefix + [string]$x.InputObject)
            }
            if ($diffLines.Count -eq 1) {
                [void]$diffLines.Add('Files are identical.')
            }

            if ([string]::IsNullOrWhiteSpace($promptText)) {
                $promptText = 'Analyze this diff and explain the important changes. Preserve factual accuracy and distinguish additions, removals, and unchanged behavior.'
            }
            $userParts = @( @{ text = "$promptText`n`n$([string]::Join("`n",$diffLines))" } )
        }
        catch {
            Write-Host "`n[Diff failed]: $($_.Exception.Message)" -ForegroundColor Red
            continue
        }
    }
    # ==========================================================================
    # SCREENSHOT FROM CLIPBOARD (.shot)
    # ==========================================================================
    elseif ($trimmedInput -match '^(?i)\.shot(?:\s|$)') {
        $shot = Invoke-GemmaClipboardShot -RawInput $trimmedInput
        if ($null -eq $shot) { continue }
        $userParts = @($shot.Parts)
    }
    # ==========================================================================
    # STANDARD CHAT INPUT
    # ==========================================================================
    elseif ($trimmedInput -match '(?s)^@([a-zA-Z0-9_-]+)\s+(.+)$') {
        $invokedAgentName = $matches[1]
        $invokedAgentPrompt = $matches[2]
        $invokedAgentDef = $null
        try { $invokedAgentDef = Get-GemmaAgent -Name $invokedAgentName } catch {}
        if ($null -eq $invokedAgentDef -or -not (Get-Command Invoke-GemmaSubagent -ErrorAction SilentlyContinue)) {
            $userParts = @( @{ text = $rawInput } )
        } else {
            $directSubagentResult = Invoke-GemmaSubagent -Agent $invokedAgentName -Prompt $invokedAgentPrompt -Background $false
            $directResultText = [string]$directSubagentResult.text
            if (-not $directResultText -and $directSubagentResult.error) { $directResultText = '[Subagent error] ' + [string]$directSubagentResult.error }
            if (-not $directResultText) { $directResultText = '[Subagent returned no text.]' }
            Write-Host $directResultText -ForegroundColor Cyan
            if (-not $script:NoSession) {
                [void]$Contents.Add(@{ role = 'user'; parts = @(@{ text = $rawInput }) })
                [void]$Contents.Add(@{ role = 'model'; parts = @(@{ text = $directResultText }) })
                try { [void](Save-GemmaSessionToDisk) } catch {
                    Write-Host ("[Could not autosave session: {0}]" -f $_.Exception.Message) -ForegroundColor Yellow
                }
            }
            $script:LastAssistantReply = $directResultText
            if ($script:OneShot) { $script:OneShotCompleted = $true }
            Sync-GemmaConfig
            continue
        }
    }
    else {
        $userParts = @( @{ text = $rawInput } )
    }

    # One-shot mode never sends any previously loaded or accumulated history.
    if ($script:NoSession) { $Contents.Clear() }

    # Snapshot the conversation before this turn.
    $turnStartCount = $Contents.Count
    $userTurn = @{ role = "user"; parts = $userParts }
    [void]$Contents.Add($userTurn)

    # ===========================================================================
    try {
        . (Join-Path $PSScriptRoot 'Turn.ps1')
    }
    finally {
        # Keep this turn, including tool rounds, only until its response completes.
        if ($script:NoSession) { $Contents.Clear() }
        else {
            try { [void](Save-GemmaSessionToDisk) } catch {
                Write-Host ("[Could not autosave session: {0}]" -f $_.Exception.Message) -ForegroundColor Yellow
            }
        }
    }

    }
    }
    catch [System.Management.Automation.PipelineStoppedException] {
        # Ctrl+C stopped the pipeline: leave the loop quietly.
        Write-Host "`n[Stopped.]" -ForegroundColor Yellow
    }
    catch [System.Threading.ThreadAbortException] {
        # Ctrl+C aborted a blocking request/runspace operation.
        [System.Threading.Thread]::ResetAbort()
        Write-Host "`n[Stopped.]" -ForegroundColor Yellow
    }
    catch {
        # Any other termination (console Ctrl+C host shutdown, disposed runspace,
        # etc.) is reported once and the process exits instead of crashing.
        $msg = $_.Exception.Message
        if (-not [string]::IsNullOrWhiteSpace($msg)) {
            Write-Host "`n[Session ended]: $msg" -ForegroundColor Yellow
        } else {
            Write-Host "`n[Session ended.]" -ForegroundColor Yellow
        }
    }
    finally {
        # Always tear down background runspaces so the host can exit cleanly.
        try {
            if (Get-Command Stop-AllGemmaBackgroundJobs -ErrorAction SilentlyContinue) {
                Stop-AllGemmaBackgroundJobs
            }
        } catch {}
        try { if ($null -ne $previousChatLoopTreatControlCAsInput) { [Console]::TreatControlCAsInput = $previousChatLoopTreatControlCAsInput } else { [Console]::TreatControlCAsInput = $false } } catch {}
    }
}
