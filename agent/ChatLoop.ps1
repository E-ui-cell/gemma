function Start-GemmaChatLoop {
# MAIN CHAT LOOP
# ==============================================================================
while ($true) {
    if ($script:OneShotCompleted) { break }
    # Single owner of the interactive input buffer.
    if ($script:OneShot) { $firstLine = $Prompt; $Prompt = $null } else { $firstLine = Read-GemLineFallback -Contents $Contents }
    if ([string]::IsNullOrWhiteSpace($firstLine)) { continue }

    $lineBuffer = [System.Collections.Generic.List[string]]::new()
    $lineBuffer.Add($firstLine)

    $rawInput = [string]::Join("`n", $lineBuffer)
    $trimmedInput = $rawInput.Trim()    # MIRA INPUT HISTORY - record accepted input
    if (-not [string]::IsNullOrWhiteSpace($rawInput)) {
        if ($script:MiraInputHistory.Count -ge $script:MiraHistoryMax) {
            $script:MiraInputHistory.RemoveAt(0)
        }
        [void]$script:MiraInputHistory.Add($rawInput)
    }
    $script:MiraHistoryIndex = -1
    $script:MiraHistoryDraft = ''
    $userParts = @()

    # ==========================================================================
    # SYSTEM COMMANDS
    # ==========================================================================
    if ($trimmedInput -eq ".q" -or $trimmedInput -eq "quit") { break }

    if ($trimmedInput -eq "clear" -or $trimmedInput -eq ".clear") {
        $Contents.Clear()
        Clear-Host
        Write-Host "History reset.`n" -ForegroundColor Yellow
        continue
    }
    if ($trimmedInput -eq ".resume" -or $trimmedInput -eq "/resume") {
        if (-not (Test-GemmaSessionCheckpoint)) {
            Write-Host "`n[No checkpoint found - nothing to resume.]" -ForegroundColor Yellow
            continue
        }
        $ckpt = Read-GemmaSessionCheckpoint
        if ($null -eq $ckpt -or @($ckpt.Contents).Count -eq 0) {
            Write-Host "`n[Checkpoint is empty or unreadable - nothing to resume.]" -ForegroundColor Yellow
            continue
        }
        $restored = @(
            foreach ($turn in @($ckpt.Contents)) {
                if ($null -eq $turn) { continue }
                $t = [pscustomobject]@{ role = [string]$turn.role; parts = @($turn.parts) }
                if ($null -ne $turn.openaiOutputItems) { $t.openaiOutputItems = @($turn.openaiOutputItems) }
                $t
            }
        )
        $Contents.Clear()
        foreach ($turn in $restored) { [void]$Contents.Add($turn) }
        if (-not [string]::IsNullOrWhiteSpace([string]$ckpt.Provider)) {
            $p = [string]$ckpt.Provider
            $m = [string]$ckpt.Model
            if ($p -eq 'gemini' -and $m -match '^gemini-' -and (Test-AntigravityAuthenticated)) {
                $p = 'antigravity'
            }
            $script:Provider = $p
        }
        if (-not [string]::IsNullOrWhiteSpace([string]$ckpt.Model)) {
            $script:MODEL = [string]$ckpt.Model
        }
        Write-Host ("`n[Resumed checkpoint: {0} turn(s), saved {1} (provider {2}, model {3}).]" -f $Contents.Count, $ckpt.SavedAt, $script:Provider, $script:MODEL) -ForegroundColor Green
        Show-GemmaSessionTranscript -Contents $Contents.ToArray() -Source "(checkpoint)"
        continue
    }

    if ($trimmedInput -eq ".cd") {
        Write-Host ("`n[Current directory: " + (Get-Location).Path + "]") -ForegroundColor Cyan
        continue
    }
    if ($trimmedInput -match '^\.cd\s+(.+)$') {
        $targetPath = $Matches[1].Trim()
        if (($targetPath.StartsWith('"') -and $targetPath.EndsWith('"')) -or ($targetPath.StartsWith("'") -and $targetPath.EndsWith("'"))) {
            if ($targetPath.Length -ge 2) { $targetPath = $targetPath.Substring(1, $targetPath.Length - 2) }
        }
        $targetDir = $targetPath
        if (-not [System.IO.Path]::IsPathRooted($targetDir)) {
            $targetDir = Join-Path (Get-Location).Path $targetDir
        }
        if (Test-Path -LiteralPath $targetDir -PathType Container) {
            Set-Location -LiteralPath $targetDir
            [System.IO.Directory]::SetCurrentDirectory((Get-Location).ProviderPath)
            if (Get-Command Update-GemmaWindowTitle -ErrorAction SilentlyContinue) { Update-GemmaWindowTitle }
            Write-Host ("`n[Working directory changed to: " + (Get-Location).Path + "]") -ForegroundColor Green
        } else {
            Write-Host ("`n[Directory not found: " + $targetPath + "]") -ForegroundColor Red
        }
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

    if ($trimmedInput -ieq '.usage') {
        Invoke-GemmaUsageCommand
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

    if ($trimmedInput -ieq '.ask') {
        Invoke-GemmaPermissionCommand -Mode ask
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

    if ($trimmedInput -eq ".team" -or $trimmedInput.StartsWith(".team ", [StringComparison]::OrdinalIgnoreCase)) {
        $teamArgument = if ($trimmedInput.Length -gt 5) { $trimmedInput.Substring(5).Trim().ToLowerInvariant() } else { '' }
        if (-not $teamArgument) { $script:TeamMode = -not [bool]$script:TeamMode }
        elseif ($teamArgument -in @('on','true','1','yes')) { $script:TeamMode = $true }
        elseif ($teamArgument -in @('off','false','0','no')) { $script:TeamMode = $false }
        else {
            $teamPrompt = $trimmedInput.Substring(5).Trim()
            Invoke-GemmaTeamTurn -UserPrompt $teamPrompt -History $Contents
            continue
        }
        Write-Host "[3-Pass Team Mode: $(if ($script:TeamMode) { 'ON (Architect > Coder > Reviewer)' } else { 'OFF' })]" -ForegroundColor $(if ($script:TeamMode) { 'Green' } else { 'Yellow' })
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
                $lastModelText = (@($lastModelTurn.parts | Where-Object { $null -ne $_.text -and -not $_.thought } | ForEach-Object { [string]$_.text }) -join "`n")
                Save-GeminiCodeBlocks -Text $lastModelText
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
        $fileName = if ($sessionName.EndsWith(".json")) { $sessionName } else { "$sessionName.json" }

        if ($null -ne (Get-Command -Name Remove-GemmaConsumedImages -ErrorAction SilentlyContinue)) { [void](Remove-GemmaConsumedImages -History $Contents -FromIndex 0) }
        $sessionData = @{
            SessionName = "Mira" # <-- Change this to match your session name
            Contents    = $Contents
        }
        $sessionData | ConvertTo-Json -Depth 10 | Set-Content -Path $fileName -Encoding UTF8
        Write-Host "`n[Session saved to $fileName]" -ForegroundColor Green
        continue
    }

    if ($trimmedInput -ieq ".loadsession" -or $trimmedInput.StartsWith(".loadsession ", [StringComparison]::OrdinalIgnoreCase)) {
        if ($script:NoSession) {
            Write-Host "[Session loading is disabled while .oneshot is ON.]" -ForegroundColor Yellow
            continue
        }
        $sessionName = $trimmedInput.Substring(12).Trim()
        if (-not $sessionName) {
            Write-Host "`n[Error: Specify a session file name]" -ForegroundColor Red
            continue
        }
        $fileName = if ($sessionName.EndsWith(".json")) { $sessionName } else { "$sessionName.json" }
        if (Test-Path $fileName) {
            $jsonContent = Get-Content -Path $fileName -Raw -Encoding UTF8
            $loadedData = $jsonContent | ConvertFrom-Json
            $Contents.Clear()
            foreach ($turn in $loadedData.Contents) { [void]$Contents.Add($turn) }
            Write-Host "`n[Session loaded from $fileName]" -ForegroundColor Green
        } else {
            Write-Host "`n[Error: Session file not found -> $fileName]" -ForegroundColor Red
        }
        continue
    }

    # ==========================================================================
    # LOCAL COMMAND EXECUTION (!)
    # ==========================================================================
    if ($trimmedInput.StartsWith("!")) {
        $commandToRun = $trimmedInput.Substring(1).Trim()
        Write-Host "`n[Executing local command: $commandToRun]" -ForegroundColor DarkYellow
        try {
            $cmdOutput = Invoke-Expression $commandToRun 2>&1 | Out-String
            Write-Host $cmdOutput -ForegroundColor Gray
            # Command output is shown locally only; nothing is sent to the model.
            $userParts = @( @{ text = "Executed PowerShell Command: $commandToRun (output shown locally, not sent to the model)" } )
        } catch {
            $errOutput = $_.Exception.Message
            Write-Host "[Error]: $errOutput" -ForegroundColor Red
            $userParts = @( @{ text = "Executed PowerShell Command: $commandToRun (failed locally: $errOutput)" } )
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
            $openFileDialog.Title = "Select a file for Mira"
            if ($openFileDialog.ShowDialog() -eq $true) {
                $filePath = $openFileDialog.FileName
                $promptText = if ($isBinary) { "Analyze this attached file." } else { "Analyze this text/code." }
            } else {
        if (-not [string]::IsNullOrWhiteSpace([string]$ckpt.Provider)) {
            $p = [string]$ckpt.Provider
            $m = [string]$ckpt.Model
            if ($p -eq 'gemini' -and $m -match '^gemini-' -and (Test-AntigravityAuthenticated)) {
                $p = 'antigravity'
            }
            $script:Provider = $p
        }
        if (-not [string]::IsNullOrWhiteSpace([string]$ckpt.Model)) {
            $script:MODEL = [string]$ckpt.Model
        }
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
            # Attach raw bytes as-is. No re-encoding, no format conversion.
            $inlinePart = @{ inline_data = @{ mime_type = $mimeType; data = [Convert]::ToBase64String($fileBytes) } }
            Write-Host "`n[Attached file: $filePath | Type: $mimeType | Size: $($fileBytes.Length) bytes]" -ForegroundColor DarkYellow
            $userParts = @(
                $inlinePart,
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
    # COPY LAST ASSISTANT MESSAGE (.copy)
    # ==========================================================================
    elseif ($trimmedInput -eq '.copy' -or $trimmedInput.StartsWith('.copy ')) {
        $lastModelTurn = $Contents | Where-Object { $_.role -eq 'model' } | Select-Object -Last 1
        if (-not $lastModelTurn) {
            Write-Host "`n[No model reply to copy]" -ForegroundColor Yellow
            continue
        }
        $copyText = (@($lastModelTurn.parts | Where-Object { $null -ne $_.text -and -not $_.thought } | ForEach-Object { [string]$_.text }) -join "`n").Trim()
        if ([string]::IsNullOrWhiteSpace($copyText)) {
            Write-Host "`n[Last model reply has no text to copy]" -ForegroundColor Yellow
            continue
        }
        $copied = $false
        try {
            Set-Clipboard -Value $copyText -ErrorAction Stop
            $copied = $true
        } catch {}
        if (-not $copied) {
            try {
                Initialize-GemmaNativeWindows
                [GemmaNativeWindows]::WriteText($copyText)
                $copied = $true
            } catch {
                Write-Host ("`n[Clipboard write failed]: " + $_.Exception.Message) -ForegroundColor Red
                continue
            }
        }
        Write-Host ("`n[Copied last reply to the clipboard: {0} characters]" -f $copyText.Length) -ForegroundColor Green
        continue
    }
    # ==========================================================================
    # PASTE CLIPBOARD AND SEND (.paste)
    # Text is saved in the working directory, then sent. A copied file or image
    # is sent as inline base64; inline bytes are dropped after the answer.
    # ==========================================================================
    elseif ($trimmedInput -eq '.paste' -or $trimmedInput.StartsWith('.paste ')) {
        $pastePrompt = ''
        if ($trimmedInput.Length -gt 6) { $pastePrompt = $trimmedInput.Substring(6).Trim() }
        $pasteError = ''
        $fileDrops = @()
        $clipImage = $null
        $clipText = $null
        try { Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop } catch {}
        try { Add-Type -AssemblyName System.Drawing -ErrorAction Stop } catch {}
        try {
            if ([System.Windows.Forms.Clipboard]::ContainsFileDropList()) {
                $fileDrops = @([System.Windows.Forms.Clipboard]::GetFileDropList())
            }
        } catch { $pasteError = $_.Exception.Message }
        if ($fileDrops.Count -eq 0) {
            try {
                if ([System.Windows.Forms.Clipboard]::ContainsImage()) {
                    $clipImage = [System.Windows.Forms.Clipboard]::GetImage()
                }
            } catch { if (-not $pasteError) { $pasteError = $_.Exception.Message } }
        }
        if ($fileDrops.Count -eq 0 -and $null -eq $clipImage) {
            try { $clipText = [string](Get-Clipboard -Raw -ErrorAction Stop) } catch {}
            if ([string]::IsNullOrEmpty($clipText)) {
                try {
                    Initialize-GemmaNativeWindows
                    $clipText = [string][GemmaNativeWindows]::ReadText()
                } catch { if (-not $pasteError) { $pasteError = $_.Exception.Message } }
            }
        }
        if ($fileDrops.Count -gt 0) {
            $pasteParts = New-Object System.Collections.Generic.List[object]
            $listed = New-Object System.Collections.Generic.List[string]
            foreach ($droppedPath in $fileDrops) {
                $droppedPath = [string]$droppedPath
                if (-not (Test-Path -LiteralPath $droppedPath -PathType Leaf)) {
                    Write-Host ("`n[Clipboard file is not a file: {0}]" -f $droppedPath) -ForegroundColor Yellow
                    continue
                }
                $ext = [System.IO.Path]::GetExtension($droppedPath).ToLowerInvariant()
                $mimeType = switch ($ext) {
                    '.png' { 'image/png' } '.jpg' { 'image/jpeg' } '.jpeg' { 'image/jpeg' }
                    '.gif' { 'image/gif' } '.webp' { 'image/webp' } '.bmp' { 'image/bmp' }
                    '.pdf' { 'application/pdf' } '.mp3' { 'audio/mp3' } '.wav' { 'audio/wav' }
                    '.mp4' { 'video/mp4' } '.json' { 'application/json' } '.csv' { 'text/csv' }
                    '.html' { 'text/html' } '.xml' { 'text/xml' } default { 'application/octet-stream' }
                }
                $fileBytes = [System.IO.File]::ReadAllBytes($droppedPath)
                [void]$pasteParts.Add(@{ inline_data = @{ mime_type = $mimeType; data = [Convert]::ToBase64String($fileBytes) } })
                [void]$listed.Add(('{0} ({1}, {2} bytes)' -f $droppedPath, $mimeType, $fileBytes.Length))
                Write-Host ("`n[Pasted file: {0} | {1} | {2} bytes]" -f $droppedPath, $mimeType, $fileBytes.Length) -ForegroundColor DarkYellow
            }
            if ($pasteParts.Count -eq 0) { continue }
            $note = "Pasted file(s) from the clipboard:`n" + ($listed -join "`n")
            if (-not [string]::IsNullOrWhiteSpace($pastePrompt)) { $note = $pastePrompt + "`n`n" + $note }
            [void]$pasteParts.Add(@{ text = $note })
            $userParts = @($pasteParts.ToArray())
        }
        elseif ($null -ne $clipImage) {
            $ms = New-Object System.IO.MemoryStream
            $clipImage.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
            $fileBytes = $ms.ToArray()
            $ms.Dispose()
            $clipImage.Dispose()
            $note = 'Pasted image from the clipboard.'
            if (-not [string]::IsNullOrWhiteSpace($pastePrompt)) { $note = $pastePrompt + "`n`n" + $note }
            Write-Host ("`n[Pasted clipboard image: {0} bytes]" -f $fileBytes.Length) -ForegroundColor DarkYellow
            $userParts = @(
                @{ inline_data = @{ mime_type = 'image/png'; data = [Convert]::ToBase64String($fileBytes) } },
                @{ text = $note }
            )
        }
        elseif (-not [string]::IsNullOrWhiteSpace($clipText)) {
            $stamp = Get-Date -Format 'HH.mm.ss-MM.dd.yy'
            $clipName = 'clip_t_{0}.txt' -f $stamp
            $clipPath = Join-Path (Get-Location).Path $clipName
            [System.IO.File]::WriteAllText($clipPath, $clipText, [System.Text.UTF8Encoding]::new($false))
            Write-Host ("`n[Pasted clipboard text saved to {0} ({1} characters)]" -f $clipPath, $clipText.Length) -ForegroundColor DarkYellow
            $sent = "[Clipboard text saved to {0}]:`n{1}" -f $clipName, $clipText
            if (-not [string]::IsNullOrWhiteSpace($pastePrompt)) { $sent = $pastePrompt + "`n`n" + $sent }
            $userParts = @( @{ text = $sent } )
        }
        else {
            if ([string]::IsNullOrWhiteSpace($pasteError)) { $pasteError = 'Clipboard is empty or its format is not text, a file, or an image.' }
            Write-Host ("`n[Paste failed]: " + $pasteError) -ForegroundColor Red
            continue
        }
    }
    # ==========================================================================
    # SCREENSHOT FROM CLIPBOARD (.shot)
    # ==========================================================================
    elseif ($trimmedInput -eq ".shot" -or $trimmedInput.StartsWith(".shot ")) {
        Add-Type -AssemblyName System.Windows.Forms
        $clipImage = [System.Windows.Forms.Clipboard]::GetImage()
        if ($null -eq $clipImage) {
            Write-Host "`n[No image found on clipboard]" -ForegroundColor Red
            continue
        }
        $promptText = "Analyze this screenshot."
        if ($trimmedInput.Length -gt 5) { $promptText = $trimmedInput.Substring(5).Trim() }
        $ms = New-Object System.IO.MemoryStream
        $clipImage.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
        $fileBytes = $ms.ToArray()
        $ms.Dispose()
        $clipImage.Dispose()
        # Clipboard is already PNG; attach raw bytes as-is.
        $inlinePart = @{ inline_data = @{ mime_type = "image/png"; data = [Convert]::ToBase64String($fileBytes) } }
        Write-Host "`n[Captured screenshot from clipboard: $($fileBytes.Length) bytes]" -ForegroundColor DarkYellow
        $userParts = @(
            $inlinePart,
            @{ text = $promptText }
        )
    }
    # ==========================================================================
    # STANDARD CHAT INPUT
    # ==========================================================================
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
    }

}
}







