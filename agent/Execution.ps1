if ($null -eq $script:MiraTrackedProcesses) { $script:MiraTrackedProcesses = @{} }
if ($null -eq $script:MiraTrackedProcessOrder) { $script:MiraTrackedProcessOrder = New-Object 'System.Collections.Generic.List[int]' }

function Start-GemmaTrackedProcess {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        [string]$WorkingDirectory = '',
        [switch]$NoNewWindow,
        [ValidateSet('Normal','Hidden','Minimized','Maximized')][string]$WindowStyle = 'Normal'
    )
    $startParameters = @{ FilePath = $FilePath; PassThru = $true; ErrorAction = 'Stop' }
    if ($ArgumentList.Count -gt 0) { $startParameters.ArgumentList = $ArgumentList }
    if (-not [string]::IsNullOrWhiteSpace($WorkingDirectory)) { $startParameters.WorkingDirectory = $WorkingDirectory }
    if ($NoNewWindow) { $startParameters.NoNewWindow = $true } else { $startParameters.WindowStyle = $WindowStyle }
    $process = Start-Process @startParameters
    $processId = [int]$process.Id
    $script:MiraTrackedProcesses[$processId] = $process
    if (-not $script:MiraTrackedProcessOrder.Contains($processId)) { $script:MiraTrackedProcessOrder.Add($processId) }
    return @{ started = $true; process_id = $processId; process_name = $process.ProcessName; kill_command = ('.kill ' + $processId) }
}

function Stop-GemmaTrackedProcess {
    param([string]$Target = 'last')
    $ids = @()
    $value = if ([string]::IsNullOrWhiteSpace($Target)) { 'last' } else { $Target.Trim() }
    if ($value -ieq 'all') {
        $ids = @($script:MiraTrackedProcessOrder.ToArray())
    } elseif ($value -ieq 'last') {
        if ($script:MiraTrackedProcessOrder.Count -gt 0) { $ids = @([int]$script:MiraTrackedProcessOrder[$script:MiraTrackedProcessOrder.Count - 1]) }
    } else {
        $processId = 0
        if (-not [int]::TryParse($value,[ref]$processId)) { return @{ stopped = $false; error = 'Use .kill, .kill last, .kill all, or .kill <process-id>.' } }
        $ids = @($processId)
    }
    if ($ids.Count -eq 0) { return @{ stopped = $false; error = 'No tracked GEMMA-launched process was found.' } }
    $results = @()
    foreach ($processId in $ids) {
        if (-not $script:MiraTrackedProcesses.ContainsKey([int]$processId)) {
            $results += @{ process_id = [int]$processId; stopped = $false; error = 'Process is not tracked by GEMMA.' }
            continue
        }
        $process = $script:MiraTrackedProcesses[[int]$processId]
        $processName = [string]$process.ProcessName
        $wasAlreadyExited = $false
        try {
            $process.Refresh()
            $wasAlreadyExited = [bool]$process.HasExited
            if (-not $process.HasExited) {
                $taskkill = Join-Path $env:SystemRoot 'System32\taskkill.exe'
                if (Test-Path -LiteralPath $taskkill -PathType Leaf) { & $taskkill /PID $processId /T /F 2>&1 | Out-Null }
                $process.Refresh()
                if (-not $process.HasExited) { $process.Kill(); [void]$process.WaitForExit(2000) }
                $process.Refresh()
                if (-not $process.HasExited) { throw 'Process remained active after the termination request.' }
            }
            $results += @{ process_id = [int]$processId; process_name = $processName; stopped = $true; already_exited = $wasAlreadyExited }
        } catch {
            $results += @{ process_id = [int]$processId; process_name = $processName; stopped = $false; error = $_.Exception.Message }
        } finally {
            try {
                $process.Refresh()
                if ($process.HasExited) {
                    [void]$script:MiraTrackedProcesses.Remove([int]$processId)
                    [void]$script:MiraTrackedProcessOrder.Remove([int]$processId)
                    $process.Dispose()
                }
            } catch {}
        }
    }
    return @{ results = @($results) }
}
function Resolve-GemmaApprovalKey {
    param([System.ConsoleKeyInfo]$Key)

    if ($Key.Key -eq [ConsoleKey]::Enter) {
        return @{ approved=$true; cancelled=$false; output='Command approved.' }
    }
    if ($Key.Key -eq [ConsoleKey]::Escape -or
        ($Key.Key -eq [ConsoleKey]::C -and (($Key.Modifiers -band [ConsoleModifiers]::Control) -ne 0))) {
        return @{ approved=$false; cancelled=$true; output='User cancelled the current response.' }
    }

    $character = ([string]$Key.KeyChar).ToLowerInvariant()
    if ($character -eq 'w') {
        return @{ approved=$true; cancelled=$false; remember=$true; output='Command approved; always allow this exact command this session.' }
    }
    if ($character -eq 'a' -or $character -eq 'y') {
        return @{ approved=$true; cancelled=$false; output='Command approved.' }
    }
    if ($character -eq 'd' -or $character -eq 'n') {
        return @{ approved=$false; cancelled=$true; output='User declined the command and cancelled the current response.' }
    }
    return $null
}

function Get-GemmaApprovalDecision {
    param(
        [string]$Prompt = 'Execute this command?',
        [scriptblock]$KeyReader = $null
    )

    if ($script:ExecutionPermission -ne 'ask') {
        return @{ approved=$true; cancelled=$false; output='ASK is disabled.' }
    }

    $previousTreatControlCAsInput = $null
    $restoreControlCMode = $false
    $useKeyReader = ($null -ne $KeyReader)
    try {
        if (-not $useKeyReader -and -not [Console]::IsInputRedirected) {
            try {
                $previousTreatControlCAsInput = [Console]::TreatControlCAsInput
                [Console]::TreatControlCAsInput = $true
                $restoreControlCMode = $true
                $useKeyReader = $true
            } catch {
                $useKeyReader = $false
            }
        }

        if ($useKeyReader) {
            # Drain pre-typed keys into the type-ahead buffer so earlier typing
            # can never accidentally approve/deny this prompt.
            try {
                if ($null -eq $KeyReader) {
                    while ([Console]::KeyAvailable) {
                        $queued = [Console]::ReadKey($true)
                        if ($queued.Key -eq [ConsoleKey]::C -and (($queued.Modifiers -band [ConsoleModifiers]::Control) -ne 0)) {
                            $script:GemmaTypeAheadCancelled = $true
                        } elseif ($queued.Key -eq [ConsoleKey]::Enter) {
                            $script:GemmaTypeAheadBuffer += "`n"
                        } elseif ($queued.Key -eq [ConsoleKey]::Backspace) {
                            $drainBuffer = [string]$script:GemmaTypeAheadBuffer
                            if ($drainBuffer.Length -gt 0) { $script:GemmaTypeAheadBuffer = $drainBuffer.Substring(0, $drainBuffer.Length - 1) }
                        } elseif (-not [char]::IsControl($queued.KeyChar)) {
                            $script:GemmaTypeAheadBuffer += [string]$queued.KeyChar
                        }
                    }
                }
            } catch {}
            if ($script:GemmaTypeAheadCancelled) {
                $script:GemmaTypeAheadCancelled = $false
                return @{ approved=$false; cancelled=$true; output='User cancelled the current response.' }
            }
            Write-Host ("`n[ASK] $Prompt  [A]pprove once / [W]allow always (this session) / [D]eny + stop (press a key, no Enter)" ) -ForegroundColor Yellow -NoNewline
            while ($true) {
                $key = if ($null -ne $KeyReader) { & $KeyReader } else { [Console]::ReadKey($true) }
                $decision = Resolve-GemmaApprovalKey -Key $key
                if ($null -eq $decision) { continue }
                if ($decision.approved) { Write-Host '  [approved]' -ForegroundColor Green }
                else { Write-Host '  [denied; response stopped]' -ForegroundColor Yellow }
                return $decision
            }
        }

        while ($true) {
            $response = Read-Host ("$Prompt [A/D] (Enter = approve)")
            $answer = ([string]$response).Trim().ToLowerInvariant()
            if ([string]::IsNullOrEmpty($answer) -or $answer -in @('a','approve','y','yes')) {
                return @{ approved=$true; cancelled=$false; output='Command approved.' }
            }
            if ($answer -in @('d','deny','n','no','q','quit')) {
                return @{ approved=$false; cancelled=$true; output='User declined the command and cancelled the current response.' }
            }
            Write-Host 'Press A to approve or D to deny and stop the response.' -ForegroundColor Yellow
        }
    } finally {
        if ($restoreControlCMode) {
            try { [Console]::TreatControlCAsInput = $previousTreatControlCAsInput } catch {}
        }
    }
}

function Invoke-GemmaPermissionCommand {
    param([ValidateSet('ask','autopilot')][string]$Mode)
    $script:ExecutionPermission = $Mode
    if ($Mode -eq 'ask') {
        Write-Host '[Local command permission mode: ASK | A = approve, D = deny and stop this response; Enter = approve.]' -ForegroundColor Cyan
    } else {
        Write-Host '[Local command permission mode: AUTOPILOT | requested commands execute without confirmation.]' -ForegroundColor Yellow
    }
}

function Add-GemmaTypeAheadKey {
    param([System.ConsoleKeyInfo]$Key)
    if ($Key.Key -eq [ConsoleKey]::C -and (($Key.Modifiers -band [ConsoleModifiers]::Control) -ne 0)) {
        $script:GemmaTypeAheadCancelled = $true
        return $true
    }
    if ($Key.Key -eq [ConsoleKey]::Enter) { $script:GemmaTypeAheadBuffer += "`n" }
    elseif ($Key.Key -eq [ConsoleKey]::Backspace) {
        $buf = [string]$script:GemmaTypeAheadBuffer
        if ($buf.Length -gt 0) { $script:GemmaTypeAheadBuffer = $buf.Substring(0, $buf.Length - 1) }
    } elseif (-not [char]::IsControl($Key.KeyChar)) {
        $script:GemmaTypeAheadBuffer += [string]$Key.KeyChar
    }
    return $false
}

function Test-GemmaGitReadOnly {
    param([string]$CommandText)
    $parts = @(([string]$CommandText).Trim() -split '\s+' | Where-Object { $_ })
    if ($parts.Count -lt 2 -or $parts[0].ToLowerInvariant() -ne 'git') { return $false }
    $sub = $parts[1].ToLowerInvariant()
    if ($sub -notin @('status', 'diff', 'log', 'show', 'rev-parse', 'ls-files', 'describe', 'branch', 'remote', 'tag', 'blame', 'grep')) { return $false }
    $rest = @($parts | Select-Object -Skip 2)
    foreach ($arg in $rest) {
        if ($arg -match '^(?i)(--output|-o|--ext-diff|--exec|--upload-pack|--open-files-in-pager|--paginate|-c)(=|$)' -or
            $arg -match '^-O') { return $false }
    }
    if ($sub -eq 'branch') {
        foreach ($arg in $rest) {
            if ($arg -match '^-[dDmMcC]' -or $arg -match '^--(delete|move|copy|force)') { return $false }
            if ($arg -notmatch '^-') { return $false }
        }
        return $true
    }
    if ($sub -eq 'remote') {
        if ($rest.Count -eq 0) { return $true }
        return ($rest[0].ToLowerInvariant() -in @('-v', 'show', 'get-url'))
    }
    if ($sub -eq 'tag') {
        foreach ($arg in $rest) {
            if ($arg -match '^-[dflmaus]' -or $arg -match '^--') { return $false }
            if ($arg -notmatch '^-') { return $false }
        }
        return $true
    }
    return $true
}

function Test-GemmaCommandReadOnly {
    param([string]$Command)
    if ([string]::IsNullOrWhiteSpace($Command)) { return $false }
    $tokens = $null; $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($Command, [ref]$tokens, [ref]$parseErrors)
    if ($null -ne $parseErrors -and @($parseErrors).Count -gt 0) { return $false }
    if ($null -eq $ast) { return $false }
    $bad = $ast.FindAll({ param($node)
        $node -is [System.Management.Automation.Language.AssignmentStatementAst] -or
        $node -is [System.Management.Automation.Language.FileRedirectionAst] -or
        $node -is [System.Management.Automation.Language.ScriptBlockExpressionAst] -or
        $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst]
    }, $true)
    if ($null -ne $bad -and @($bad).Count -gt 0) { return $false }
    $safeCmdlets = @('get-*', 'test-*', 'measure-*', 'select-*', 'sort-object', 'format-*', 'out-string', 'out-host', 'write-output', 'write-host', 'write-verbose', 'write-information', 'compare-object', 'group-object', 'join-path', 'resolve-path', 'split-path', 'convertto-json', 'convertfrom-json', 'convertto-csv', 'convertfrom-csv', 'get-location', 'get-date')
    $commands = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true)
    if ($null -eq $commands -or @($commands).Count -eq 0) { return $false }
    foreach ($cmdAst in @($commands)) {
        if ($cmdAst.InvocationOperator -ne [System.Management.Automation.Language.TokenKind]::Unknown) { return $false }
        $name = [string]$cmdAst.GetCommandName()
        if (-not $name) {
            # Non-literal command name (variable/expression): conservative reject.
            return $false
        }
        $lower = $name.ToLowerInvariant()
        if ($lower -eq 'git') {
            $segment = $cmdAst.Extent.Text
            if (-not (Test-GemmaGitReadOnly -CommandText $segment)) { return $false }
            continue
        }
        if ($lower -in @('rg', 'findstr')) { continue }
        $allowed = $false
        foreach ($pattern in $safeCmdlets) { if ($lower -like $pattern) { $allowed = $true; break } }
        if (-not $allowed) { return $false }
    }
    return $true
}

function Split-GemmaCmdSegments {
    param([string]$Command)
    $segments = New-Object 'System.Collections.Generic.List[string]'
    $current = New-Object System.Text.StringBuilder
    $inSingle = $false; $inDouble = $false
    $i = 0
    while ($i -lt $Command.Length) {
        $ch = $Command[$i]
        if ($ch -eq "'" -and -not $inDouble) { $inSingle = -not $inSingle; [void]$current.Append($ch); $i++; continue }
        if ($ch -eq '"' -and -not $inSingle) { $inDouble = -not $inDouble; [void]$current.Append($ch); $i++; continue }
        if (-not $inSingle -and -not $inDouble) {
            if ($ch -eq '&' -and $i + 1 -lt $Command.Length -and $Command[$i + 1] -eq '&') {
                [void]$segments.Add($current.ToString()); [void]$current.Clear(); $i += 2; continue
            }
            if ($ch -eq '|' -and $i + 1 -lt $Command.Length -and $Command[$i + 1] -eq '|') {
                [void]$segments.Add($current.ToString()); [void]$current.Clear(); $i += 2; continue
            }
            if ($ch -in @('&', '|', ';')) {
                [void]$segments.Add($current.ToString()); [void]$current.Clear(); $i++; continue
            }
        }
        [void]$current.Append($ch); $i++
    }
    if ($current.Length -gt 0) { [void]$segments.Add($current.ToString()) }
    return @($segments.ToArray())
}

function Test-GemmaCmdReadOnly {
    param([string]$Command)
    if ([string]::IsNullOrWhiteSpace($Command) -or $Command -match '[\r\n<>()]') { return $false }
    $readOnlyVerbs = @('dir', 'type', 'findstr', 'find', 'tasklist', 'systeminfo', 'hostname', 'whoami', 'where', 'rg', 'echo', 'ver', 'date', 'time', 'cls', 'cd')
    foreach ($segment in @(Split-GemmaCmdSegments -Command $Command)) {
        $seg = ([string]$segment).Trim()
        if (-not $seg) { continue }
        if ($seg -match '[<>]') { return $false }
        $first = (@($seg -split '\s+' | Where-Object { $_ }))[0].Trim('"').ToLowerInvariant()
        $first = [IO.Path]::GetFileNameWithoutExtension($first)
        if ($first -eq 'git') { if (-not (Test-GemmaGitReadOnly -CommandText $seg)) { return $false }; continue }
        if ($first -notin $readOnlyVerbs) { return $false }
    }
    return $true
}

function Initialize-GemmaExecutionRunspace {
    if ($null -ne $script:GemmaExecRunspace) {
        try {
            if ($script:GemmaExecRunspace.RunspaceStateInfo.State -eq [System.Management.Automation.Runspaces.RunspaceState]::Opened) { return $script:GemmaExecRunspace }
        } catch {}
        try { $script:GemmaExecRunspace.Dispose() } catch {}
        $script:GemmaExecRunspace = $null
    }
    $runspace = [Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
    $runspace.Open()
    $script:GemmaExecRunspace = $runspace
    $script:GemmaExecRunspaceInitialized = $false
    return $runspace
}

function Invoke-GemmaForegroundPowerShell {
    param(
        [Parameter(Mandatory = $true)][string]$Command,
        [string]$WorkingDirectory = '',
        [int]$TimeoutSeconds = 0
    )
    $runspace = Initialize-GemmaExecutionRunspace
    $ps = [Management.Automation.PowerShell]::Create()
    $ps.Runspace = $runspace
    $width = 240
    try { $width = [int]$MIRA_POWERSHELL_OUTPUT_WIDTH } catch {}
    $childScript = {
        param($CommandText, $WorkDir, $OutWidth)
        $ErrorActionPreference = 'Continue'
        $ProgressPreference = 'SilentlyContinue'
        $InformationPreference = 'SilentlyContinue'
        if ($WorkDir) { try { Set-Location -LiteralPath $WorkDir -ErrorAction Stop } catch {} }
        $global:LASTEXITCODE = $null
        $global:Error.Clear()
        $collected = @()
        $failure = $null
        try { $collected = @(Invoke-Expression -Command $CommandText *>&1) } catch { $failure = $_ }
        $errCount = 0
        try { $errCount = @($global:Error).Count } catch {}
        if ($null -ne $failure -and $errCount -eq 0) { $errCount = 1 }
        $text = ''
        if ($collected.Count -gt 0) { $text = [string]($collected | Out-String -Width $OutWidth) }
        $exitCode = $null
        try { if ($null -ne $global:LASTEXITCODE) { $exitCode = [int]$global:LASTEXITCODE } } catch {}
        [pscustomobject]@{
            Text = $text
            ErrorCount = $errCount
            ErrorMessage = if ($null -ne $failure) { [string]$failure.Exception.Message } else { '' }
            ExitCode = $exitCode
            Location = [string](Get-Location).Path
        }
    }
    $execWorkDirArg = if (-not $script:GemmaExecRunspaceInitialized) { $WorkingDirectory } else { '' }
    [void]$ps.AddScript($childScript).AddArgument($Command).AddArgument($execWorkDirArg).AddArgument($width)
    $async = $ps.BeginInvoke()
    $cancelled = $false; $timedOut = $false
    $watch = [Diagnostics.Stopwatch]::StartNew()
    while (-not $async.IsCompleted) {
        if ($TimeoutSeconds -gt 0 -and $watch.Elapsed.TotalSeconds -gt $TimeoutSeconds) {
            $timedOut = $true
            try { $ps.Stop() } catch {}
            break
        }
        try {
            if (-not [Console]::IsInputRedirected -and [Console]::KeyAvailable) {
                $key = [Console]::ReadKey($true)
                if (Add-GemmaTypeAheadKey -Key $key) { $cancelled = $true; try { $ps.Stop() } catch {}; break }
            }
        } catch {}
        Start-Sleep -Milliseconds 100
    }
    $resultObj = $null; $outputText = ''; $errorCount = 0; $errorMessage = ''; $exitCode = $null; $location = $execWorkDirArg
    if (-not $cancelled -and -not $timedOut) {
        try {
            $outputItems = @($ps.EndInvoke($async))
            if ($outputItems.Count -gt 0) { $resultObj = $outputItems[$outputItems.Count - 1] }
            if ($null -ne $resultObj) {
                $outputText = [string]$resultObj.Text
                $errorCount = [int]$resultObj.ErrorCount
                $errorMessage = [string]$resultObj.ErrorMessage
                if ($null -ne $resultObj.ExitCode) { $exitCode = [int]$resultObj.ExitCode }
                if ($resultObj.Location) { $location = [string]$resultObj.Location }
            }
        } catch [System.Management.Automation.PipelineStoppedException] {
            $cancelled = $true
        } catch {
            $errorMessage = [string]$_.Exception.Message; $errorCount = [Math]::Max(1, $errorCount)
        }
        if (-not $cancelled -and -not $timedOut) { $script:GemmaExecRunspaceInitialized = $true }
    } else {
        try { $null = $ps.BeginStop($null, $null) } catch {}
        try { $ps.Dispose() } catch {}
        $deadExecRunspace = $script:GemmaExecRunspace
        $script:GemmaExecRunspace = $null
        $script:GemmaExecRunspaceInitialized = $false
        try { if ($null -ne $deadExecRunspace) { $deadExecRunspace.CloseAsync() } } catch {}
        $ps = $null
    }
    if ($null -ne $ps) { try { $ps.Dispose() } catch {} }
    if ($null -ne $exitCode) {
        $success = (-not $cancelled -and -not $timedOut -and -not $errorMessage -and [int]$exitCode -eq 0)
    } else {
        $success = (-not $cancelled -and -not $timedOut -and $errorCount -eq 0 -and -not $errorMessage)
    }
    return @{
        success = $success
        cancelled = $cancelled
        timed_out = $timedOut
        output = $outputText
        error = $errorMessage
        powershell_error_count = $errorCount
        exit_code = $exitCode
        current_location = $location
    }
}

function Start-GemmaBackgroundCommand {
    param(
        [Parameter(Mandatory = $true)][string]$Command,
        [ValidateSet('powershell', 'cmd')][string]$Kind = 'powershell'
    )
    if ($null -eq $script:GemmaBackgroundJobs) { $script:GemmaBackgroundJobs = @{} }
    if ($null -eq $script:GemmaBackgroundOrder) { $script:GemmaBackgroundOrder = New-Object 'System.Collections.Generic.List[string]' }
    $id = 'bg' + (Get-Date -Format 'HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6)
    if ($Kind -eq 'cmd') {
        $commandProcessor = [string]$env:ComSpec
        if (-not $commandProcessor) { $commandProcessor = Join-Path $env:SystemRoot 'System32\cmd.exe' }
        $process = New-Object System.Diagnostics.Process
        $si = New-Object System.Diagnostics.ProcessStartInfo
        $si.FileName = $commandProcessor; $si.Arguments = '/d /c ' + $Command
        $si.UseShellExecute = $false; $si.CreateNoWindow = $true
        $si.RedirectStandardOutput = $true; $si.RedirectStandardError = $true
        $process.StartInfo = $si
        [void]$process.Start()
        $job = @{ Id = $id; Kind = $Kind; Command = $Command; Process = $process; StdOut = $process.StandardOutput.ReadToEndAsync(); StdErr = $process.StandardError.ReadToEndAsync(); StartedAt = Get-Date; Done = $false; Output = ''; ExitCode = $null }
    } else {
        $runspace = [Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
        $runspace.Open()
        $ps = [Management.Automation.PowerShell]::Create()
        $ps.Runspace = $runspace
        $workDir = ''
        try { $workDir = [string](Get-Location).ProviderPath } catch {}
        $width = 240; try { $width = [int]$MIRA_POWERSHELL_OUTPUT_WIDTH } catch {}
        $childScript = {
            param($CommandText, $WorkDir, $OutWidth)
            $ErrorActionPreference = 'Continue'; $ProgressPreference = 'SilentlyContinue'; $InformationPreference = 'SilentlyContinue'
            if ($WorkDir) { try { Set-Location -LiteralPath $WorkDir } catch {} }
            $collected = @(); $failure = $null
            try { $collected = @(Invoke-Expression -Command $CommandText *>&1) } catch { $failure = $_ }
            $text = ''
            if ($collected.Count -gt 0) { $text = [string]($collected | Out-String -Width $OutWidth) }
            [pscustomobject]@{ Text = $text; ErrorMessage = if ($failure) { [string]$failure.Exception.Message } else { '' } }
        }
        [void]$ps.AddScript($childScript).AddArgument($Command).AddArgument($workDir).AddArgument($width)
        $async = $ps.BeginInvoke()
        $job = @{ Id = $id; Kind = $Kind; Command = $Command; PowerShell = $ps; Runspace = $runspace; Async = $async; StartedAt = Get-Date; Done = $false; Output = ''; ExitCode = $null }
    }
    $script:GemmaBackgroundJobs[$id] = $job
    [void]$script:GemmaBackgroundOrder.Add($id)
    return @{ id = $id; started = $true; kind = $Kind; command = $Command }
}

function Get-GemmaBackgroundOutput {
    param([string]$Id = '')
    if ($null -eq $script:GemmaBackgroundJobs -or $script:GemmaBackgroundJobs.Count -eq 0) {
        return @{ jobs = @() }
    }
    $ids = @()
    if ($Id) { $ids = @($Id) } else { $ids = @($script:GemmaBackgroundOrder.ToArray()) }
    $results = @()
    foreach ($jobId in $ids) {
        if (-not $script:GemmaBackgroundJobs.ContainsKey($jobId)) { $results += @{ id = $jobId; found = $false }; continue }
        $job = $script:GemmaBackgroundJobs[$jobId]
        if (-not $job.Done) {
            if ($job.Kind -eq 'cmd') {
                try { $job.Process.Refresh() } catch {}
                if ($job.Process.HasExited) {
                    try { [void]$job.StdOut.Wait(2000); [void]$job.StdErr.Wait(2000) } catch {}
                    $job.Output = ([string]$job.StdOut.Result) + [Environment]::NewLine + ([string]$job.StdErr.Result)
                    try { $job.ExitCode = [int]$job.Process.ExitCode } catch {}
                    $job.Done = $true
                }
            } else {
                if ($job.Async.IsCompleted) {
                    try {
                        $items = @($job.PowerShell.EndInvoke($job.Async))
                        if ($items.Count -gt 0) { $job.Output = [string]$items[$items.Count - 1].Text; $job.ExitCode = if ([string]$items[$items.Count - 1].ErrorMessage) { 1 } else { 0 } }
                    } catch { $job.Output = [string]$_.Exception.Message; $job.ExitCode = 1 }
                    try { $job.PowerShell.Dispose(); $job.Runspace.Dispose() } catch {}
                    $job.Done = $true
                }
            }
        }
        $results += @{ id = $jobId; kind = $job.Kind; command = $job.Command; done = [bool]$job.Done; running = -not [bool]$job.Done; exit_code = $job.ExitCode; output = [string]$job.Output; started_at = [string]$job.StartedAt }
    }
    return @{ jobs = @($results) }
}

function Stop-GemmaBackgroundCommand {
    param([string]$Id = '')
    if ($null -eq $script:GemmaBackgroundJobs -or $script:GemmaBackgroundJobs.Count -eq 0) { return @{ stopped = $false; error = 'No background jobs.' } }
    $target = if ($Id) { $Id } else { $script:GemmaBackgroundOrder[$script:GemmaBackgroundOrder.Count - 1] }
    if (-not $script:GemmaBackgroundJobs.ContainsKey($target)) { return @{ stopped = $false; error = "Unknown job: $target" } }
    $job = $script:GemmaBackgroundJobs[$target]
    try {
        if ($job.Kind -eq 'cmd') {
            if (-not $job.Process.HasExited) {
                $taskkill = Join-Path $env:SystemRoot 'System32\taskkill.exe'
                if (Test-Path -LiteralPath $taskkill -PathType Leaf) { & $taskkill /PID $job.Process.Id /T /F *> $null }
                try { if (-not $job.Process.HasExited) { $job.Process.Kill() } } catch {}
            }
            $job.Done = $true
        } else {
            try { $job.PowerShell.Stop() } catch {}
            try { $job.PowerShell.Dispose(); $job.Runspace.Dispose() } catch {}
            $job.Done = $true; $job.Output = '[stopped]'
        }
    } catch { return @{ stopped = $false; id = $target; error = [string]$_.Exception.Message } }
    return @{ stopped = $true; id = $target }
}

function Resolve-GemmaShellAuthorization {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('run_powershell', 'run_cmd')][string]$ToolName,
        [Parameter(Mandatory = $true)][string]$Command,
        [bool]$Elevated = $false
    )
    $isReadOnly = $false
    try {
        $isReadOnly = if ($ToolName -eq 'run_powershell') { Test-GemmaCommandReadOnly -Command $Command } else { Test-GemmaCmdReadOnly -Command $Command }
    } catch {}

    if ([string]$script:ChatMode -eq 'plan' -and -not $isReadOnly) {
        return @{ approved = $false; cancelled = $false; output = "Plan mode: mutating $ToolName commands are denied." }
    }
    $agentPermission = $null
    if (Get-Command Resolve-GemmaAgentPermission -ErrorAction SilentlyContinue) {
        $agentPermission = Resolve-GemmaAgentPermission -ToolName $ToolName -Command $Command
    }
    if ($agentPermission -eq 'deny') {
        return @{ approved = $false; cancelled = $false; output = "Active agent permission denies $ToolName for this command." }
    }
    $remembered = ($null -ne $script:ApprovedCommandPatterns -and $script:ApprovedCommandPatterns.ContainsKey($Command))
    if (-not $Elevated -and $script:ExecutionPermission -eq 'ask' -and -not $isReadOnly -and -not $remembered -and $agentPermission -ne 'allow') {
        if ([bool]$script:GemmaNoInteractivePrompts) {
            return @{ approved = $false; cancelled = $false; deferred = $true; output = "DEFERRED (non-interactive/subagent): mutating command requires approval and was not run: $Command" }
        }
        $label = if ($ToolName -eq 'run_powershell') { 'Execute this PowerShell command?' } else { 'Execute this CMD command?' }
        $decision = Get-GemmaApprovalDecision -Prompt $label
        if (-not $decision.approved) {
            $res = @{ approved = $false; cancelled = [bool]$decision.cancelled; output = [string]$decision.output }
            if ($decision.cancelled) { $res['gemma_user_cancelled'] = $true }
            return $res
        }
        if ($decision.ContainsKey('remember') -and $decision['remember']) {
            if ($null -eq $script:ApprovedCommandPatterns) { $script:ApprovedCommandPatterns = @{} }
            $script:ApprovedCommandPatterns[$Command] = $true
        }
    }
    return @{ approved = $true; is_read_only = $isReadOnly }
}

function Invoke-GemmaPowerShellTool {
    param([string]$Command, [bool]$Elevated = $false)
    if ([string]::IsNullOrWhiteSpace($Command)) { throw 'run_powershell requires a command.' }

    $executionHost = if ($Elevated) { 'Administrator via Windows UAC' } else { 'PowerShell execution host' }
    Write-Host ([Environment]::NewLine + "[Local command requested by model ($executionHost)]:") -ForegroundColor DarkYellow
    Write-Host $Command -ForegroundColor Gray

    # UAC is the approval step for elevated commands. Do not add a second
    # console confirmation; Windows will display its own consent prompt.
    $shellAuth = Resolve-GemmaShellAuthorization -ToolName 'run_powershell' -Command $Command -Elevated $Elevated
    if (-not $shellAuth.approved) {
        $deniedResult = @{ approved=$false; elevated=$Elevated; cancelled=[bool]$shellAuth.cancelled; output=[string]$shellAuth.output }
        if ($shellAuth.ContainsKey('deferred')) { $deniedResult.deferred = [bool]$shellAuth.deferred }
        if ($shellAuth.ContainsKey('gemma_user_cancelled')) { $deniedResult.gemma_user_cancelled = $true }
        return $deniedResult
    }

    if ($Elevated) {
        $previousApprovedToolState = $script:InApprovedPowerShellTool
        try {
            $script:InApprovedPowerShellTool = $true
            return Invoke-GemmaElevatedPowerShellTool -Command $Command
        } finally {
            $script:InApprovedPowerShellTool = $previousApprovedToolState
        }
    }

    $previousProgressPreference = $ProgressPreference
    $previousInformationPreference = $InformationPreference
    $previousApprovedToolState = $script:InApprovedPowerShellTool
    $previousTreatControlCAsInput = $null
    $previousLastExitCode = $global:LASTEXITCODE
    try {
        $script:InApprovedPowerShellTool = $true
        $ProgressPreference = 'SilentlyContinue'
        $InformationPreference = 'SilentlyContinue'
        $childWorkingDirectory = ''
        try { $childWorkingDirectory = [string](Get-Location).ProviderPath } catch {}
        $fgResult = Invoke-GemmaForegroundPowerShell -Command $Command -WorkingDirectory $childWorkingDirectory
        if ($fgResult.cancelled -or $fgResult.timed_out) {
            return @{ approved=$true; success=$false; cancelled=[bool]$fgResult.cancelled; timed_out=[bool]$fgResult.timed_out; output='Command cancelled with Ctrl+C.'; current_location=[string]$fgResult.current_location }
        }
        $commandOutput = @([string]$fgResult.output)
        $commandErrors = @()
        if ([int]$fgResult.powershell_error_count -gt 0) { $commandErrors = @('error') * [int]$fgResult.powershell_error_count }
        $commandFailure = $null
        if ($fgResult.error) { $commandFailure = [pscustomobject]@{ Exception = [Exception]::new([string]$fgResult.error) } }
        $nativeExitCode = $fgResult.exit_code
        $powerShellErrorCount = [int]$fgResult.powershell_error_count
        if ($null -ne $nativeExitCode) {
            $success = ($null -eq $commandFailure -and [int]$nativeExitCode -eq 0)
        } else {
            $success = ($null -eq $commandFailure -and $powerShellErrorCount -eq 0)
        }

        $output = @($commandOutput) | Out-String -Width $MIRA_POWERSHELL_OUTPUT_WIDTH
        if ([string]::IsNullOrWhiteSpace([string]$output)) {
            if ($success) {
                $output = '[Command completed successfully with no output.]'
            } else {
                $output = '[Command produced no output; inspect the reported status and error fields.]'
            }
        }
        if (-not $MIRA_TOOL_LIMITS_UNLIMITED -and $output.Length -gt $MIRA_MAX_POWERSHELL_OUTPUT_CHARS) {
            $output = $output.Substring(0,$MIRA_MAX_POWERSHELL_OUTPUT_CHARS) + [Environment]::NewLine + '[PowerShell output truncated]'
        }

        if ($null -ne $commandFailure) {
            $failureResult = @{
                approved = $true
                success = $false
                error = [string]$commandFailure.Exception.Message
                powershell_error_count = $powerShellErrorCount
                current_location = [string]$fgResult.current_location
            }
            if ($null -ne $nativeExitCode) { $failureResult.exit_code = [int]$nativeExitCode }
            return $failureResult
        }

        $toolResult = @{
            approved = $true
            success = $success
            output = $output
            powershell_error_count = $powerShellErrorCount
            current_location = [string]$fgResult.current_location
        }
        if ($null -ne $nativeExitCode) { $toolResult.exit_code = [int]$nativeExitCode }
        return $toolResult
    } catch [System.Management.Automation.PipelineStoppedException] {
        if ($null -eq $global:LASTEXITCODE) { $global:LASTEXITCODE = $previousLastExitCode }
        return @{ approved=$true; success=$false; cancelled=$true; output='Command cancelled with Ctrl+C.'; current_location=(Get-Location).Path }
    } catch {
        return @{ approved=$true; success=$false; error=$_.Exception.Message; current_location=(Get-Location).Path }
    } finally {
        if ($null -ne $previousTreatControlCAsInput) {
            try { [Console]::TreatControlCAsInput = $previousTreatControlCAsInput } catch {}
        }
        $ProgressPreference = $previousProgressPreference
        $InformationPreference = $previousInformationPreference
        $script:InApprovedPowerShellTool = $previousApprovedToolState
    }
}

function Invoke-GemmaCmdTool {
    param([string]$Command)
    if ([string]::IsNullOrWhiteSpace($Command)) { throw 'run_cmd requires a non-empty CMD command.' }

    Write-Host ([Environment]::NewLine + '[Local command requested by model (CMD.exe)]') -ForegroundColor DarkYellow
    Write-Host $Command -ForegroundColor Gray

    $shellAuthCmd = Resolve-GemmaShellAuthorization -ToolName 'run_cmd' -Command $Command
    if (-not $shellAuthCmd.approved) {
        $deniedCmdResult = @{ approved=$false; cancelled=[bool]$shellAuthCmd.cancelled; output=[string]$shellAuthCmd.output }
        if ($shellAuthCmd.ContainsKey('deferred')) { $deniedCmdResult.deferred = [bool]$shellAuthCmd.deferred }
        if ($shellAuthCmd.ContainsKey('gemma_user_cancelled')) { $deniedCmdResult.gemma_user_cancelled = $true }
        return $deniedCmdResult
    }

    $commandProcessor = [string]$env:ComSpec
    if ([string]::IsNullOrWhiteSpace($commandProcessor)) { $commandProcessor = Join-Path $env:SystemRoot 'System32\cmd.exe' }
    if (-not (Test-Path -LiteralPath $commandProcessor -PathType Leaf)) { throw 'Windows CMD executable was not found.' }
    $workingDirectory = [Environment]::CurrentDirectory
    try { $location = Get-Location; if ($location.Provider.Name -eq 'FileSystem') { $workingDirectory = $location.ProviderPath } } catch {}

    $process = New-Object System.Diagnostics.Process
    try {
        $startInfo = New-Object System.Diagnostics.ProcessStartInfo
        $startInfo.FileName = $commandProcessor
        $startInfo.Arguments = '/d /c ' + $Command
        $startInfo.WorkingDirectory = $workingDirectory
        $startInfo.UseShellExecute = $false
        $startInfo.CreateNoWindow = $true
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true
        $process.StartInfo = $startInfo
        if (-not $process.Start()) { throw 'CMD process did not start.' }
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        $cmdCancelled = $false
        while ($true) {
            try { $process.Refresh() } catch {}
            if ($process.HasExited) { break }
            try {
                if (-not [Console]::IsInputRedirected -and [Console]::KeyAvailable) {
                    $cmdKey = [Console]::ReadKey($true)
                    if (Add-GemmaTypeAheadKey -Key $cmdKey) { $cmdCancelled = $true; break }
                }
            } catch {}
            Start-Sleep -Milliseconds 100
        }
        if ($cmdCancelled) {
            try { $taskkill = Join-Path $env:SystemRoot 'System32\taskkill.exe'; if (Test-Path -LiteralPath $taskkill -PathType Leaf) { & $taskkill /PID $process.Id /T /F *> $null } } catch {}
            try { $process.Refresh(); if (-not $process.HasExited) { $process.Kill(); [void]$process.WaitForExit(2000) } } catch {}
            return @{ approved=$true; success=$false; cancelled=$true; output='CMD command cancelled with Ctrl+C.' }
        }
        [void]$stdoutTask.Wait()
        [void]$stderrTask.Wait()
        $output = [string]$stdoutTask.Result
        $stderr = [string]$stderrTask.Result
        if (-not [string]::IsNullOrWhiteSpace($stderr)) { if ($output) { $output += [Environment]::NewLine }; $output += $stderr }
        $exitCode = [int]$process.ExitCode
        if ([string]::IsNullOrWhiteSpace($output)) { $output = if ($exitCode -eq 0) { '[CMD command completed successfully with no output.]' } else { '[CMD command produced no output.]' } }
        if (-not $MIRA_TOOL_LIMITS_UNLIMITED -and $output.Length -gt $MIRA_MAX_POWERSHELL_OUTPUT_CHARS) { $output = $output.Substring(0,$MIRA_MAX_POWERSHELL_OUTPUT_CHARS) + [Environment]::NewLine + '[CMD output truncated]' }
        return @{ approved=$true; success=($exitCode -eq 0); exit_code=$exitCode; output=$output; current_location=$workingDirectory }
    } finally {
        $process.Dispose()
    }
}

function Invoke-GemmaElevatedPowerShellTool {
    param([Parameter(Mandatory = $true)][string]$Command)

    $token = [guid]::NewGuid().ToString('N')
    $temporaryDirectory = Join-Path ([IO.Path]::GetTempPath()) ('gemma-elevated-' + $token)
    $outputPath = Join-Path $temporaryDirectory 'output.txt'
    $statusPath = Join-Path $temporaryDirectory 'status.txt'
    $location = Get-Location

    try {
        [void][IO.Directory]::CreateDirectory($temporaryDirectory)

        # The UAC credential prompt may use a different administrator account.
        # Grant access only to this user and the local Administrators group so
        # the elevated child can return its output without exposing temp files
        # to other standard users.
        $directoryAcl = Get-Acl -LiteralPath $temporaryDirectory -ErrorAction Stop
        $directoryAcl.SetAccessRuleProtection($true, $false)
        $currentUserSid = [Security.Principal.WindowsIdentity]::GetCurrent().User
        $administratorsSid = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')
        $inheritance = [Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [Security.AccessControl.InheritanceFlags]::ObjectInherit
        $propagation = [Security.AccessControl.PropagationFlags]::None
        $rights = [Security.AccessControl.FileSystemRights]::FullControl
        $allow = [Security.AccessControl.AccessControlType]::Allow
        $userRule = New-Object Security.AccessControl.FileSystemAccessRule($currentUserSid,$rights,$inheritance,$propagation,$allow)
        $adminRule = New-Object Security.AccessControl.FileSystemAccessRule($administratorsSid,$rights,$inheritance,$propagation,$allow)
        $directoryAcl.SetAccessRule($userRule)
        $directoryAcl.AddAccessRule($adminRule)
        Set-Acl -LiteralPath $temporaryDirectory -AclObject $directoryAcl -ErrorAction Stop

        $commandBase64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Command))
        $outputPathBase64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($outputPath))
        $statusPathBase64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($statusPath))
        $locationPathBase64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([string]$location.Path))
        $width = [int]$MIRA_POWERSHELL_OUTPUT_WIDTH

        # ShellExecute/UAC does not support reliable stdout redirection.
        # The elevated child therefore writes output and exit status to this
        # one-use, ACL-protected directory.
        $childScript = @'
$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
$InformationPreference = 'SilentlyContinue'
$command = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__COMMAND_B64__'))
$outputPath = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__OUTPUT_PATH_B64__'))
$statusPath = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__STATUS_PATH_B64__'))
$locationPath = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__LOCATION_PATH_B64__'))
$width = [int]'__OUTPUT_WIDTH__'
$global:LASTEXITCODE = $null
$global:Error.Clear()
$result = @()
$exitCode = 0
try {
    if (-not [string]::IsNullOrWhiteSpace($locationPath)) {
        try { Set-Location -LiteralPath $locationPath -ErrorAction Stop } catch {}
    }
    $result = @(Invoke-Expression -Command $command *>&1)
    if ($null -ne $global:LASTEXITCODE) {
        $exitCode = [int]$global:LASTEXITCODE
    } elseif ($global:Error.Count -gt 0) {
        $exitCode = 1
    }
} catch {
    $result += $_
    $exitCode = 1
}
try {
    $rendered = ''
    if ($result.Count -gt 0) {
        $rendered = [string]($result | Out-String -Width $width)
    }
    [IO.File]::WriteAllText($outputPath, $rendered, [System.Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText($statusPath, [string]$exitCode, [Text.Encoding]::ASCII)
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
exit $exitCode
'@
        $childScript = $childScript.Replace('__COMMAND_B64__', $commandBase64)
        $childScript = $childScript.Replace('__OUTPUT_PATH_B64__', $outputPathBase64)
        $childScript = $childScript.Replace('__STATUS_PATH_B64__', $statusPathBase64)
        $childScript = $childScript.Replace('__LOCATION_PATH_B64__', $locationPathBase64)
        $childScript = $childScript.Replace('__OUTPUT_WIDTH__', [string]$width)
        $encodedScript = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($childScript))

        $powerShellExeName = if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh.exe' } else { 'powershell.exe' }
        $powerShellExe = Join-Path $PSHOME $powerShellExeName
        if (-not (Test-Path -LiteralPath $powerShellExe -PathType Leaf)) {
            $powerShellExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        }

        $workingDirectory = [Environment]::CurrentDirectory
        if ($location.Provider.Name -eq 'FileSystem' -and
            -not [string]::IsNullOrWhiteSpace([string]$location.ProviderPath)) {
            $workingDirectory = [string]$location.ProviderPath
        }
        if (-not (Test-Path -LiteralPath $workingDirectory -PathType Container)) {
            $workingDirectory = $env:SystemRoot
        }

        $process = Start-Process -FilePath $powerShellExe -ArgumentList @(
            '-NoLogo', '-NoProfile', '-NonInteractive',
            '-EncodedCommand', $encodedScript
        ) -Verb RunAs -WindowStyle Hidden -WorkingDirectory $workingDirectory -PassThru -ErrorAction Stop
        $elevatedCancelled = $false
        while ($true) {
            try { $process.Refresh() } catch {}
            if ($process.HasExited) { break }
            try {
                if (-not [Console]::IsInputRedirected -and [Console]::KeyAvailable) {
                    $elevKey = [Console]::ReadKey($true)
                    if (Add-GemmaTypeAheadKey -Key $elevKey) { $elevatedCancelled = $true; break }
                }
            } catch {}
            Start-Sleep -Milliseconds 100
        }
        if ($elevatedCancelled) {
            try { $taskkill = Join-Path $env:SystemRoot 'System32\taskkill.exe'; if (Test-Path -LiteralPath $taskkill -PathType Leaf) { & $taskkill /PID $process.Id /T /F *> $null } } catch {}
            try { $process.Refresh(); if (-not $process.HasExited) { $process.Kill() } } catch {}
            return @{ approved=$true; elevated=$true; cancelled=$true; output='Elevated PowerShell cancelled with Ctrl+C (kill attempted).' }
        }

        $output = ''
        if (Test-Path -LiteralPath $outputPath -PathType Leaf) {
            $output = [IO.File]::ReadAllText($outputPath, [Text.Encoding]::UTF8)
        }
        if (-not $MIRA_TOOL_LIMITS_UNLIMITED -and $output.Length -gt $MIRA_MAX_POWERSHELL_OUTPUT_CHARS) {
            $output = $output.Substring(0,$MIRA_MAX_POWERSHELL_OUTPUT_CHARS) + [Environment]::NewLine + '[Elevated PowerShell output truncated]'
        }

        if (-not (Test-Path -LiteralPath $statusPath -PathType Leaf)) {
            return @{
                approved = $true
                elevated = $true
                output = $output
                exit_code = [int]$process.ExitCode
                error = 'Elevated PowerShell exited without writing its completion status.'
                current_location = [string]$location.Path
            }
        }

        $statusText = [IO.File]::ReadAllText($statusPath, [Text.Encoding]::ASCII).Trim()
        $exitCode = 0
        if (-not [int]::TryParse($statusText, [ref]$exitCode)) {
            $exitCode = [int]$process.ExitCode
        }

        return @{
            approved = $true
            elevated = $true
            output = $output
            exit_code = $exitCode
            current_location = [string]$location.Path
        }
    } catch {
        $nativeErrorCode = 0
        $exception = $_.Exception
        while ($null -ne $exception) {
            if ($exception -is [System.ComponentModel.Win32Exception]) {
                $nativeErrorCode = [int]$exception.NativeErrorCode
                break
            }
            $exception = $exception.InnerException
        }
        if ($nativeErrorCode -eq 1223 -or $_.Exception.Message -match '(?i)canceled|cancelled by the user') {
            return @{ approved=$false; elevated=$true; cancelled=$true; output='Windows UAC elevation was cancelled by the user.' }
        }
        return @{ approved=$false; elevated=$true; error=$_.Exception.Message }
    } finally {
        if (Test-Path -LiteralPath $temporaryDirectory) {
            Remove-Item -LiteralPath $temporaryDirectory -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

function Invoke-GemmaQuickWeb {
    param([ValidateSet('weather','public-ip','cheatsheet')][string]$Action,[string]$Query = '')
    $urls = @()
    switch ($Action) {
        'weather' {
            $location = $Query.Trim()
            $suffix = if ($location) { '/' + [Uri]::EscapeDataString($location) } else { '' }
            $urls = @('https://wttr.in' + $suffix + '?format=3', 'https://wttr.is' + $suffix + '?format=3')
        }
        'public-ip' { $urls = @('https://api.ipify.org', 'https://ifconfig.me/ip') }
        'cheatsheet' {
            $topic = $Query.Trim().Trim('/')
            if (-not $topic) { $urls = @('https://cht.sh/') }
            else {
                $encoded = (@($topic -split '/') | ForEach-Object { [Uri]::EscapeDataString($_) }) -join '/'
                $urls = @('https://cht.sh/' + $encoded, 'https://cheat.sh/' + $encoded)
            }
        }
    }
    # ~/.gemma/links.json overrides: { "weather": "https://example/{query}", ... }
    $linksPath = Join-Path (Join-Path $HOME '.gemma') 'links.json'
    if (Test-Path -LiteralPath $linksPath -PathType Leaf) {
        try {
            $links = Get-Content -LiteralPath $linksPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $override = $links.$Action
            if ($override) {
                $queryText = $Query.Trim()
                $urls = @(([string]$override) -replace '\{query\}', [Uri]::EscapeDataString($queryText)) + $urls
            }
        } catch {}
    }
    $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
    $lastFailure = ''
    foreach ($url in $urls) {
        try {
            if ($null -ne $curl) {
                $result = & $curl.Source -fsS --max-time 15 --max-filesize 50000 $url 2>&1
                if ($LASTEXITCODE -ne 0) { throw "curl exit $LASTEXITCODE" }
                return [string]::Join([Environment]::NewLine, @($result))
            }
            $response = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 15 -ErrorAction Stop
            return [string]$response.Content
        } catch { $lastFailure = $_.Exception.Message }
    }
    throw "Quick web request failed for action '$Action': $lastFailure"
}
