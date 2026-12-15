# ==============================================================================
# LOCAL COMMAND PERMISSION + EXECUTION
# ==============================================================================
# ASK mode is policy-based rather than prompt-per-command:
#   - read-only commands run immediately;
#   - commands the user marks "always" are remembered for this session;
#   - everything else asks once, with Enter still meaning Yes.
# Execution runs asynchronously in a runspace so the console stays responsive,
# shows live progress, and can be cancelled with Ctrl+C or a timeout.

if ($null -eq $script:GemmaBackgroundJobs) { $script:GemmaBackgroundJobs = @{} }
if ($null -eq $script:ApprovedCommandPatterns) { $script:ApprovedCommandPatterns = @{} }
if ($null -eq $script:GemmaExecutionRunspace) { $script:GemmaExecutionRunspace = $null }
if ($null -eq $script:GemmaExecutionMainLocation) { $script:GemmaExecutionMainLocation = '' }

$script:GemmaPowerShellWorker = @'
param($Command, $State, $InitialLocation)
$ProgressPreference = 'SilentlyContinue'
$InformationPreference = 'SilentlyContinue'
try {
    if (-not [string]::IsNullOrWhiteSpace([string]$InitialLocation)) {
        Set-Location -LiteralPath ([string]$InitialLocation) -ErrorAction Stop
    }
    $block = [scriptblock]::Create($Command)
    & $block *>&1
} catch {
    $State.Error = [string]$_.Exception.Message
} finally {
    try { $State.CurrentLocation = (Get-Location).Path } catch {}
}
'@

function Get-GemmaCommandSegments {
    param([string]$Command)

    $segments = New-Object 'System.Collections.Generic.List[string]'
    if ([string]::IsNullOrWhiteSpace($Command)) { return @() }

    $builder = New-Object System.Text.StringBuilder
    $quote = [char]0
    $escaped = $false
    for ($i = 0; $i -lt $Command.Length; $i++) {
        $ch = $Command[$i]
        if ($escaped) {
            [void]$builder.Append($ch)
            $escaped = $false
            continue
        }
        if ($ch -eq [char]96) {
            [void]$builder.Append($ch)
            $escaped = $true
            continue
        }
        if ($quote -ne [char]0) {
            [void]$builder.Append($ch)
            if ($ch -eq $quote) { $quote = [char]0 }
            continue
        }
        if ($ch -eq [char]39 -or $ch -eq [char]34) {
            $quote = $ch
            [void]$builder.Append($ch)
            continue
        }
        if ($ch -eq [char]124 -or $ch -eq [char]59 -or $ch -eq [char]10 -or $ch -eq [char]13) {
            $segment = $builder.ToString().Trim()
            if ($segment) { [void]$segments.Add($segment) }
            [void]$builder.Clear()
            continue
        }
        [void]$builder.Append($ch)
    }
    $segment = $builder.ToString().Trim()
    if ($segment) { [void]$segments.Add($segment) }
    return @($segments.ToArray())
}

function Get-GemmaCommandTokens {
    param([string]$Segment)
    return @(
        [regex]::Matches([string]$Segment, '(?:"[^"]*"|''[^'']*''|[^\s]+)') |
            ForEach-Object { $_.Value.Trim('"').Trim("'") } |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    )
}

function Get-GemmaCommandRoot {
    param([string]$Segment)

    $text = ([string]$Segment).Trim()
    if ([string]::IsNullOrWhiteSpace($text)) { return '' }

    # Assignment, subexpression, or control flow: never classify as read-only.
    if ($text -match '^\$[A-Za-z0-9_:]+\s*=' -or $text -match '^\$\(|^`') { return '__unsafe__' }
    if ($text -match '^(if|foreach|for|while|switch|try|trap|function|filter|do|begin|process|end)\b') { return '__unsafe__' }

    $text = $text -replace '^&\s*', ''
    $text = $text -replace '^\.\s+', ''

    $match = [regex]::Match($text, '^(?:"([^"]+)"|''([^'']+)''|([^\s]+))')
    if (-not $match.Success) { return '' }
    $token = if ($match.Groups[1].Success) { $match.Groups[1].Value }
             elseif ($match.Groups[2].Success) { $match.Groups[2].Value }
             else { $match.Groups[3].Value }

    # Module-qualified cmdlets and executable paths reduce to their leaf name.
    $token = ($token -split '[\\/]')[-1]
    $token = $token -replace '(?i)\.exe$', ''
    return $token.ToLowerInvariant()
}

function Test-GemmaGitReadOnly {
    param([string]$Segment)

    $tokens = @(Get-GemmaCommandTokens -Segment $Segment)
    $gitIndex = -1
    for ($i = 0; $i -lt $tokens.Count; $i++) {
        if ((Get-GemmaCommandRoot -Segment $tokens[$i]) -eq 'git') { $gitIndex = $i; break }
    }
    if ($gitIndex -lt 0) { return $false }

    $rest = @(
        for ($i = $gitIndex + 1; $i -lt $tokens.Count; $i++) {
            if (-not [string]::IsNullOrWhiteSpace($tokens[$i])) { $tokens[$i] }
        }
    )
    if ($rest.Count -eq 0) { return $true }

    $sub = ([string]$rest[0]).Trim().ToLowerInvariant()
    $safeSubcommands = @(
        'status','diff','log','show','rev-parse','blame','grep','describe',
        'ls-files','cat-file','shortlog','whatchanged','version','help'
    )
    if ($sub -in $safeSubcommands) { return $true }

    $subArgs = @(if ($rest.Count -gt 1) { $rest[1..($rest.Count - 1)] })
    switch ($sub) {
        'branch' {
            if ($subArgs.Count -eq 0) { return $true }
            return (@($subArgs | Where-Object {
                $_ -in @('--list','-l','-a','--all','-r','--remotes','-v','--verbose','--show-current')
            }).Count -eq $subArgs.Count)
        }
        'tag' {
            if ($subArgs.Count -eq 0) { return $true }
            return (@($subArgs | Where-Object { $_ -match '^(--list|-l|-n\d*)$' }).Count -gt 0)
        }
        'remote' {
            if ($subArgs.Count -eq 0) { return $true }
            return (@($subArgs | Where-Object { $_ -in @('-v','--verbose','show') }).Count -gt 0)
        }
        'config' {
            return (@($subArgs | Where-Object { $_ -match '^(--get|--get-all|--list|-l)$' }).Count -gt 0)
        }
        'stash' {
            return ($subArgs.Count -gt 0 -and $subArgs[0] -in @('list','show'))
        }
    }
    return $false
}

function Test-GemmaSegmentReadOnly {
    param([string]$Segment)

    $root = Get-GemmaCommandRoot -Segment $Segment
    if ([string]::IsNullOrWhiteSpace($root) -or $root -eq '__unsafe__') { return $false }
    if ($root -in @('get-credential','read-host','out-gridview','show-command')) { return $false }

    if ($root -eq 'git') { return Test-GemmaGitReadOnly -Segment $Segment }

    # Read-only cmdlet families.
    if ($root -match '^(get|test|measure|select|where|sort|group|compare|format|out|convert|resolve|split|join)-') {
        return $true
    }

    $safeRoots = @(
        'pwd','ls','dir','gci','cat','gc','type','echo','write-output','write-host',
        'write-information','start-sleep',
        'where','whoami','hostname','ver','systeminfo','ipconfig','ping','nslookup',
        'tracert','netstat','tasklist','getmac','pathping'
    )
    if ($root -in $safeRoots) { return $true }

    # Interpreters are only auto-approved for harmless version/help probes.
    if ($root -in @('node','npm','python','py','dotnet','go','cargo','rustc','java','pip','pip3')) {
        $tokens = @(Get-GemmaCommandTokens -Segment $Segment)
        $rest = @()
        if ($tokens.Count -gt 1) { $rest = @($tokens[1..($tokens.Count - 1)]) }
        if ($rest.Count -eq 0) { return $false }
        return (@($rest | Where-Object {
            $_ -in @('--version','-version','-v','--help','-h','help','version')
        }).Count -eq $rest.Count)
    }

    return $false
}

function Test-GemmaCommandReadOnly {
    param([string]$Command)

    if ([string]::IsNullOrWhiteSpace($Command)) { return $false }

    # Shell-side mutation and dynamic evaluation always require a decision.
    $unsafePattern = '(?i)(\$\(|`|\bInvoke-Expression\b|\biex\b|\bStart-Process\b|\bStart-Job\b|' +
        '\bOut-File\b|\bSet-Content\b|\bAdd-Content\b|\bTee-Object\b|\bExport-Csv\b|' +
        '\bExport-Clixml\b|\bNew-Item\b|\bRemove-Item\b|\bMove-Item\b|\bCopy-Item\b|' +
        '\bRename-Item\b|\bClear-Item\b|\bSet-Item\b|\bSet-ItemProperty\b|' +
        '\bNew-ItemProperty\b|\bRemove-ItemProperty\b)'
    if ($Command -match $unsafePattern) {
        return $false
    }
    # File redirection, but leave stream redirections such as 2>&1 alone.
    if ($Command -match '>>|(?<![0-9])>\s*[^&]') { return $false }

    $segments = @(Get-GemmaCommandSegments -Command $Command)
    if ($segments.Count -eq 0) { return $false }
    foreach ($segment in $segments) {
        if (-not (Test-GemmaSegmentReadOnly -Segment $segment)) { return $false }
    }
    return $true
}

function Get-GemmaCommandSignature {
    param([string]$Command)

    $parts = New-Object 'System.Collections.Generic.List[string]'
    foreach ($segment in @(Get-GemmaCommandSegments -Command $Command)) {
        $root = Get-GemmaCommandRoot -Segment $segment
        if ([string]::IsNullOrWhiteSpace($root)) { continue }
        if ($root -eq 'git') {
            $tokens = @(Get-GemmaCommandTokens -Segment $segment)
            $gitIndex = -1
            for ($i = 0; $i -lt $tokens.Count; $i++) {
                if ((Get-GemmaCommandRoot -Segment $tokens[$i]) -eq 'git') { $gitIndex = $i; break }
            }
            $sub = if ($gitIndex -ge 0 -and ($gitIndex + 1) -lt $tokens.Count) { ([string]$tokens[$gitIndex + 1]).ToLowerInvariant() } else { '' }
            [void]$parts.Add(('git ' + $sub).Trim())
        } else {
            [void]$parts.Add($root)
        }
    }
    return ($parts.ToArray() -join ';')
}

function Clear-GemmaPermissionMemory {
    $script:ApprovedCommandPatterns = @{}
    Write-Host '[Remembered command permissions cleared for this session.]' -ForegroundColor Green
}

function Resolve-GemmaCommandPermission {
    param([string]$Command)

    $isReadOnly = Test-GemmaCommandReadOnly -Command $Command
    $isPlanAgent = [string]$script:ActiveAgent -eq 'plan'
    if ($isPlanAgent -or [bool]$script:GemmaAgentReadOnly) {
        if (-not $isReadOnly) {
            return @{ allowed = $false; reason = 'plan-read-only' }
        }
    }

    if ([string]$script:ExecutionPermission -eq 'autopilot' -and -not $isPlanAgent) {
        return @{ allowed = $true; reason = 'autopilot' }
    }
    if ($isReadOnly -and -not $isPlanAgent) {
        return @{ allowed = $true; reason = 'read-only' }
    }

    $signature = Get-GemmaCommandSignature -Command $Command
    if (-not $isPlanAgent -and -not [string]::IsNullOrWhiteSpace($signature) -and
        $script:ApprovedCommandPatterns.ContainsKey($signature)) {
        return @{ allowed = $true; reason = 'remembered' }
    }

    if ($isPlanAgent) {
        Write-Host '  Permission: [Enter] allow read-only once   [n] deny' -ForegroundColor Yellow
    } else {
        Write-Host '  Permission: [Enter] run once   [a] always allow this command   [n] deny' -ForegroundColor Yellow
    }
    $answer = Read-Host '  Execute'
    $value = if ($null -eq $answer) { '' } else { ([string]$answer).Trim().ToLowerInvariant() }

    if ($value -match '^(n|no)$') {
        return @{ allowed = $false; reason = 'declined' }
    }
    if ($value -match '^(a|always)$' -and -not $isPlanAgent) {
        if (-not [string]::IsNullOrWhiteSpace($signature)) {
            $script:ApprovedCommandPatterns[$signature] = Get-Date
            Write-Host ("  [Always allowed for this session: {0}]" -f $signature) -ForegroundColor DarkGreen
        }
        return @{ allowed = $true; reason = 'remembered now' }
    }
    return @{ allowed = $true; reason = 'approved once' }
}

function Write-GemmaCommandTrace {
    param(
        [string]$Command,
        [string]$Kind = 'run',
        [string]$Note = ''
    )

    $bullet = [string][char]0x25CF
    $label = if ($Kind -eq 'background') { 'run_powershell (background)' } else { 'run_powershell' }
    $suffix = if ([string]::IsNullOrWhiteSpace($Note)) { '' } else { '  ' + $Note }
    Write-Host ''
    Write-Host ("  {0} {1}{2}" -f $bullet, $label, $suffix) -ForegroundColor DarkCyan
    foreach ($line in ([string]$Command -split "`r?`n")) {
        Write-Host ('    ' + $line) -ForegroundColor Gray
    }
}

function Write-GemmaCollapsedBlock {
    param(
        [string]$Text,
        [string]$Label = 'output'
    )

    $content = ([string]$Text).TrimEnd()
    if ([string]::IsNullOrWhiteSpace($content)) { return }

    $script:LastToolOutput = $content
    $script:LastToolOutputLabel = $Label
    $script:LastToolOutputExpanded = $false
    $lines = @($content -split "`r?`n")
    Write-Host ('    + {0} {1} line(s)' -f $Label, $lines.Count) -ForegroundColor DarkGray
}

function Write-GemmaCommandResultPreview {
    param([string]$Output)
    Write-GemmaCollapsedBlock -Text $Output -Label 'output'
}

function Invoke-GemmaOutputCommand {
    param(
        [switch]$Collapse,
        [switch]$Toggle
    )

    if ([string]::IsNullOrWhiteSpace([string]$script:LastToolOutput)) {
        Write-Host 'No collapsed output to expand.' -ForegroundColor DarkGray
        return
    }
    $label = if ([string]::IsNullOrWhiteSpace([string]$script:LastToolOutputLabel)) { 'output' } else { [string]$script:LastToolOutputLabel }
    if ($Toggle) { $script:LastToolOutputExpanded = -not [bool]$script:LastToolOutputExpanded }
    elseif ($Collapse) { $script:LastToolOutputExpanded = $false }
    else { $script:LastToolOutputExpanded = $true }

    if (-not $script:LastToolOutputExpanded) {
        $lines = @([string]$script:LastToolOutput -split "`r?`n")
        Write-Host ('    + {0} {1} line(s)' -f $label, $lines.Count) -ForegroundColor DarkGray
        return
    }
    Write-Host ('    ' + $label) -ForegroundColor DarkGray
    Write-Host ([string]$script:LastToolOutput)
}

function Get-GemmaLiveLineWidth {
    try { return [Math]::Max(40, [Console]::WindowWidth - 1) } catch {}
    return 72
}

function Clear-GemmaLiveLine {
    param([int]$Width = 0)
    if ($Width -le 0) { $Width = Get-GemmaLiveLineWidth }
    try {
        Write-Host (([string][char]13) + (' ' * $Width) + ([string][char]13)) -NoNewline
    } catch {}
}

function Convert-GemmaOutputObjectsToString {
    param(
        [object[]]$Objects,
        [int]$Width = 240
    )

    if ($null -eq $Objects -or $Objects.Count -eq 0) { return '' }

    # Out-String renders ErrorRecords with script line context. The model and
    # the user only need the actual error message, so normalize those first.
    $clean = New-Object 'System.Collections.Generic.List[object]'
    foreach ($item in @($Objects)) {
        if ($item -is [System.Management.Automation.ErrorRecord]) {
            $message = ''
            try { $message = [string]$item.Exception.Message } catch {}
            if ([string]::IsNullOrWhiteSpace($message)) { $message = [string]$item }
            [void]$clean.Add(('[Error] ' + $message.Trim()).TrimEnd())
        } else {
            [void]$clean.Add($item)
        }
    }

    try {
        return [string]((@($clean.ToArray()) | Out-String -Width $Width).TrimEnd())
    } catch {
        return [string](@($clean.ToArray()) -join [Environment]::NewLine)
    }
}

function Initialize-GemmaExecutionRunspace {
    $state = ''
    if ($null -ne $script:GemmaExecutionRunspace) {
        try { $state = [string]$script:GemmaExecutionRunspace.RunspaceStateInfo.State } catch { $state = 'Broken' }
    }
    if ($state -eq 'Opened') { return $script:GemmaExecutionRunspace }

    if ($null -ne $script:GemmaExecutionRunspace) {
        try { $script:GemmaExecutionRunspace.Close() } catch {}
        try { $script:GemmaExecutionRunspace.Dispose() } catch {}
        $script:GemmaExecutionRunspace = $null
    }

    $runspace = [Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
    $runspace.Open()
    $script:GemmaExecutionRunspace = $runspace
    $script:GemmaExecutionMainLocation = (Get-Location).Path
    return $runspace
}

function Invoke-GemmaBackgroundPowerShellStart {
    param([string]$Command)

    $runspace = [Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
    $runspace.Open()
    $powershell = [Management.Automation.PowerShell]::Create()
    $powershell.Runspace = $runspace
    $state = [hashtable]::Synchronized(@{
        CurrentLocation = (Get-Location).Path
        Error = ''
    })

    $initialLocation = (Get-Location).Path
    [void]$powershell.AddScript($script:GemmaPowerShellWorker).AddArgument($Command).AddArgument($state).AddArgument($initialLocation)

    $output = New-Object 'System.Management.Automation.PSDataCollection[psobject]'
    $input = New-Object 'System.Management.Automation.PSDataCollection[psobject]'
    $input.Complete()
    $async = $powershell.BeginInvoke($input, $output)

    $jobId = 'job-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    $script:GemmaBackgroundJobs[$jobId] = @{
        Id = $jobId
        Command = $Command
        PowerShell = $powershell
        Runspace = $runspace
        Async = $async
        Output = $output
        State = $state
        StartedAt = Get-Date
        Stopwatch = [Diagnostics.Stopwatch]::StartNew()
        ReportedOutput = 0
        ReportedErrors = 0
        Finished = $false
        Stopped = $false
    }
    return $jobId
}

function Get-GemmaBackgroundPowerShellOutput {
    param(
        [string]$JobId,
        [int]$WaitSeconds = 2
    )

    if ([string]::IsNullOrWhiteSpace($JobId) -or $JobId.Trim().ToLowerInvariant() -eq 'list') {
        $jobs = @(
            foreach ($job in @($script:GemmaBackgroundJobs.Values)) {
                @{
                    job_id = [string]$job.Id
                    status = if ($job.Stopped) { 'stopped' } elseif ($job.Async.IsCompleted) { 'completed' } else { 'running' }
                    elapsed_seconds = [Math]::Round($job.Stopwatch.Elapsed.TotalSeconds, 1)
                    command = [string]$job.Command
                }
            }
        )
        return @{ jobs = $jobs }
    }

    if (-not $script:GemmaBackgroundJobs.ContainsKey($JobId)) {
        return @{ error = "Unknown background job '$JobId'. Use job_id 'list' to see active jobs." }
    }
    $job = $script:GemmaBackgroundJobs[$JobId]

    $wait = [Math]::Max(0, [Math]::Min(15, $WaitSeconds))
    $deadline = [DateTime]::UtcNow.AddSeconds($wait)
    while (-not $job.Async.IsCompleted -and [DateTime]::UtcNow -lt $deadline) {
        Start-Sleep -Milliseconds 100
    }

    $newObjects = New-Object 'System.Collections.Generic.List[object]'
    $totalOutput = [int]$job.Output.Count
    for ($i = [int]$job.ReportedOutput; $i -lt $totalOutput; $i++) {
        [void]$newObjects.Add($job.Output[$i])
    }
    $job.ReportedOutput = $totalOutput

    $newErrors = New-Object 'System.Collections.Generic.List[object]'
    $allErrors = @($job.PowerShell.Streams.Error)
    for ($i = [int]$job.ReportedErrors; $i -lt $allErrors.Count; $i++) {
        [void]$newErrors.Add($allErrors[$i])
    }
    $job.ReportedErrors = $allErrors.Count

    $text = Convert-GemmaOutputObjectsToString -Objects $newObjects.ToArray() -Width $MIRA_POWERSHELL_OUTPUT_WIDTH
    $errorText = Convert-GemmaOutputObjectsToString -Objects $newErrors.ToArray() -Width $MIRA_POWERSHELL_OUTPUT_WIDTH

    if ($job.Async.IsCompleted -and -not $job.Finished) {
        try { $null = $job.PowerShell.EndInvoke($job.Async) } catch {}
        if ($job.Stopwatch.IsRunning) { $job.Stopwatch.Stop() }
        $job.Finished = $true
    }

    $status = if ($job.Stopped) { 'stopped' }
              elseif (-not $job.Async.IsCompleted) { 'running' }
              elseif (-not [string]::IsNullOrWhiteSpace([string]$job.State.Error)) { 'failed' }
              else { 'completed' }

    $result = @{
        job_id = [string]$job.Id
        status = $status
        elapsed_seconds = [Math]::Round($job.Stopwatch.Elapsed.TotalSeconds, 1)
        output = $text
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$job.State.Error)) {
        $result.error = [string]$job.State.Error
    } elseif (-not [string]::IsNullOrWhiteSpace($errorText)) {
        $result.error = $errorText
    }
    if ($status -ne 'running') { $result.current_location = [string]$job.State.CurrentLocation }
    if ($text.Length -gt $MIRA_MAX_POWERSHELL_OUTPUT_CHARS) {
        $result.output = $text.Substring(0, $MIRA_MAX_POWERSHELL_OUTPUT_CHARS) + "`n[PowerShell output truncated]"
    }
    return $result
}

function Stop-GemmaBackgroundPowerShell {
    param([string]$JobId)

    if ([string]::IsNullOrWhiteSpace($JobId) -or -not $script:GemmaBackgroundJobs.ContainsKey($JobId)) {
        return @{ error = "Unknown background job '$JobId'. Use job_id 'list' to see active jobs." }
    }
    $job = $script:GemmaBackgroundJobs[$JobId]
    $job.Stopped = $true
    try { $job.PowerShell.Stop() } catch {}
    try { $null = $job.PowerShell.EndInvoke($job.Async) } catch {}
    if ($job.Stopwatch.IsRunning) { $job.Stopwatch.Stop() }
    $job.Finished = $true

    $result = Get-GemmaBackgroundPowerShellOutput -JobId $JobId -WaitSeconds 0
    $result.status = 'stopped'
    return $result
}

function Invoke-GemmaForegroundPowerShell {
    param([string]$Command)

    $runspace = Initialize-GemmaExecutionRunspace

    # Keep the shared runspace aligned with the main shell when the user has
    # changed directory through !cd, while preserving tool-side state otherwise.
    $mainLocation = (Get-Location).Path
    $syncLocation = $null
    if ([string]$script:GemmaExecutionMainLocation -ne $mainLocation) {
        $syncLocation = $mainLocation
        $script:GemmaExecutionMainLocation = $mainLocation
    }

    $powershell = [Management.Automation.PowerShell]::Create()
    $powershell.Runspace = $runspace
    $state = [hashtable]::Synchronized(@{
        CurrentLocation = $null
        Error = ''
    })
    [void]$powershell.AddScript($script:GemmaPowerShellWorker).AddArgument($Command).AddArgument($state).AddArgument($syncLocation)

    $output = New-Object 'System.Management.Automation.PSDataCollection[psobject]'
    $input = New-Object 'System.Management.Automation.PSDataCollection[psobject]'
    $input.Complete()

    $oldTreatControlCAsInput = $null
    $canReadKeys = $false
    try {
        $canReadKeys = -not [Console]::IsInputRedirected
        if ($canReadKeys) {
            $oldTreatControlCAsInput = [Console]::TreatControlCAsInput
            [Console]::TreatControlCAsInput = $true
        }
    } catch {
        $canReadKeys = $false
        $oldTreatControlCAsInput = $null
    }

    $async = $null
    $cancelled = $false
    $timedOut = $false
    $autoBackground = $false
    $stopwatch = [Diagnostics.Stopwatch]::StartNew()
    $frames = @('|','/','-','\')
    $frameIndex = 0
    $timeoutSeconds = [int]$MIRA_COMMAND_TIMEOUT_SECONDS
    $autoBackgroundSeconds = [int]$MIRA_AUTO_BACKGROUND_SECONDS
    try {
        $async = $powershell.BeginInvoke($input, $output)
        $deadline = if ($timeoutSeconds -gt 0) { [DateTime]::UtcNow.AddSeconds($timeoutSeconds) } else { [DateTime]::MaxValue }

        while (-not $async.IsCompleted) {
            if ($canReadKeys -and [Console]::KeyAvailable) {
                $key = [Console]::ReadKey($true)
                if ($key.Key -eq [ConsoleKey]::C -and (($key.Modifiers -band [ConsoleModifiers]::Control) -ne 0)) {
                    $cancelled = $true
                    break
                }
            }
            if ([DateTime]::UtcNow -ge $deadline) {
                $timedOut = $true
                break
            }
            $frame = $frames[$frameIndex % $frames.Length]
            if ($autoBackgroundSeconds -gt 0 -and $stopwatch.Elapsed.TotalSeconds -ge $autoBackgroundSeconds) {
                $autoBackground = $true
                break
            }
            $frameIndex++
            $elapsed = [Math]::Round($stopwatch.Elapsed.TotalSeconds, 1)
            Write-Host (([string][char]13) + ("  {0} running {1}s  Ctrl+C to stop   " -f $frame, $elapsed)) -NoNewline -ForegroundColor DarkGray
            Start-Sleep -Milliseconds 150
        }

        if ($cancelled -or $timedOut) {
            try { $powershell.Stop() } catch {}
        }
        try { $null = $powershell.EndInvoke($async) } catch {}
        if ($autoBackground) {
            # Stop foreground polling but keep the command running in background
            $bgCommand = $Command
            $jobResult = Invoke-GemmaBackgroundPowerShellStart -Command $bgCommand
            $jobId = $jobResult.Id
            Write-Host ("    auto-backgrounded after {0}s; job id {1}. Use get_background_output (job_id={1}) to read progress, stop_background_command to stop." -f $autoBackgroundSeconds, $jobId) -ForegroundColor DarkCyan
            return @{
                approved = $true
                background = $true
                job_id = $jobId
                status = 'running'
                output = ('Background command started with job id {0}. Use get_background_output (job_id={0}) to read progress and stop_background_command to stop.' -f $jobId)
            }
        }
    } finally {
        $stopwatch.Stop()
        Clear-GemmaLiveLine
        if ($null -ne $oldTreatControlCAsInput) {
            try { [Console]::TreatControlCAsInput = $oldTreatControlCAsInput } catch {}
        }
    }

    $objects = New-Object 'System.Collections.Generic.List[object]'
    for ($i = 0; $i -lt $output.Count; $i++) { [void]$objects.Add($output[$i]) }
    foreach ($errorRecord in @($powershell.Streams.Error)) { [void]$objects.Add($errorRecord) }

    $text = Convert-GemmaOutputObjectsToString -Objects $objects.ToArray() -Width $MIRA_POWERSHELL_OUTPUT_WIDTH
    if ($text.Length -gt $MIRA_MAX_POWERSHELL_OUTPUT_CHARS) {
        $text = $text.Substring(0, $MIRA_MAX_POWERSHELL_OUTPUT_CHARS) + "`n[PowerShell output truncated]"
    }

    $currentLocation = [string]$state.CurrentLocation
    if ([string]::IsNullOrWhiteSpace($currentLocation)) {
        try { $currentLocation = (Get-Location).Path } catch {}
    }

    if ($cancelled) {
        return @{
            approved = $true
            cancelled = $true
            output = if ($text) { $text + "`n[Command cancelled by user.]" } else { '[Command cancelled by user.]' }
            current_location = $currentLocation
        }
    }
    if ($timedOut) {
        return @{
            approved = $true
            timed_out = $true
            error = "Command timed out after $timeoutSeconds seconds and was stopped. Break it into smaller steps or raise MIRA_COMMAND_TIMEOUT_SECONDS."
            output = $text
            current_location = $currentLocation
        }
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$state.Error)) {
        return @{
            approved = $true
            error = [string]$state.Error
            output = $text
            current_location = $currentLocation
        }
    }
    return @{
        approved = $true
        output = $text
        current_location = $currentLocation
    }
}

function Invoke-GemmaPermissionCommand {
    param([string]$Mode = 'ask')

    $value = ([string]$Mode).Trim().ToLowerInvariant()
    if ($value -eq 'reset') {
        Clear-GemmaPermissionMemory
        return
    }
    if ($value -eq 'status') {
        Write-Host ("[Local command permission mode: {0} | remembered commands: {1}]" -f
            ([string]$script:ExecutionPermission).ToUpperInvariant(),
            $script:ApprovedCommandPatterns.Count) -ForegroundColor Cyan
        return
    }
    if ($value -notin @('ask','autopilot')) {
        Write-Host 'Usage: .ask | .autopilot | .ask reset | .ask status' -ForegroundColor Yellow
        return
    }
    if ($value -eq 'autopilot' -and [string]$script:ActiveAgent -eq 'plan') {
        Write-Host '[Plan agent is read-only and always asks; leave plan mode with .agent default to use autopilot.]' -ForegroundColor Yellow
        return
    }

    $script:ExecutionPermission = $value
    if ($value -eq 'ask') {
        Write-Host '[Local command permission mode: ASK | read-only commands run automatically; other commands prompt once and can be remembered with "a".]' -ForegroundColor Cyan
    } else {
        Write-Host '[Local command permission mode: AUTOPILOT | requested commands execute without confirmation.]' -ForegroundColor Yellow
    }
}

function Invoke-GemmaPowerShellTool {
    param(
        [string]$Command,
        [switch]$Background
    )

    if ([string]::IsNullOrWhiteSpace($Command)) { throw 'run_powershell requires a command.' }

    Write-GemmaCommandTrace -Command $Command -Kind $(if ($Background) { 'background' } else { 'run' })
    if ($Background -and ([string]$script:ActiveAgent -eq 'plan' -or [bool]$script:GemmaAgentReadOnly)) {
        Write-Host '    declined: plan agent is read-only; background commands are disabled.' -ForegroundColor DarkYellow
        return @{ approved = $false; output = 'Plan agent is read-only; background commands are disabled.' }
    }
    $decision = Resolve-GemmaCommandPermission -Command $Command
    if (-not $decision.allowed) {
        Write-Host '    declined' -ForegroundColor DarkYellow
        $message = if ([string]$decision.reason -eq 'plan-read-only') {
            'Plan agent is read-only; mutating commands are blocked.'
        } else {
            'User declined command execution.'
        }
        return @{ approved = $false; output = $message }
    }
    if ($decision.reason -notin @('approved once','remembered now')) {
        Write-Host ('    permission: ' + [string]$decision.reason) -ForegroundColor DarkGray
    }

    if ($Background) {
        try {
            $jobId = Invoke-GemmaBackgroundPowerShellStart -Command $Command
        } catch {
            return @{ approved = $true; error = ('Could not start background command: ' + $_.Exception.Message) }
        }
        Write-Host ("    started {0}; read it with get_background_output, stop it with stop_background_command." -f $jobId) -ForegroundColor DarkCyan
        return @{
            approved = $true
            background = $true
            job_id = $jobId
            status = 'running'
            output = ("Background command started with job id {0}. Use get_background_output (job_id={0}) to read progress and stop_background_command to stop it." -f $jobId)
        }
    }

    try {
        $result = Invoke-GemmaForegroundPowerShell -Command $Command
    } catch {
        return @{ approved = $true; error = ('Could not execute command: ' + $_.Exception.Message) }
    }

    if (-not [string]::IsNullOrWhiteSpace([string]$result.output)) {
        Write-GemmaCommandResultPreview -Output ([string]$result.output)
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$result.error)) {
        Write-Host ('    error: ' + [string]$result.error) -ForegroundColor DarkYellow
    }
    return $result
}


# ==============================================================================

function Invoke-GemmaQuickWeb {
    param([ValidateSet('weather','public-ip','cheatsheet')][string]$Action,[string]$Query = '')
    switch ($Action) {
        'weather' {
            $location = $Query.Trim()
            $url = if ($location) { 'https://wttr.in/' + [Uri]::EscapeDataString($location) + '?format=3' } else { 'https://wttr.in/?format=3' }
        }
        'public-ip' { $url = 'https://api.ipify.org' }
        'cheatsheet' {
            $topic = $Query.Trim().Trim('/')
            if (-not $topic) { $url = 'https://cht.sh/' }
            else {
                $encoded = (@($topic -split '/') | ForEach-Object { [Uri]::EscapeDataString($_) }) -join '/'
                $url = 'https://cht.sh/' + $encoded
            }
        }
    }
    $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
    if ($null -ne $curl) {
        $result = & $curl.Source -fsS --max-time 15 --max-filesize 50000 $url 2>&1
        $exitCode = $LASTEXITCODE
        if ($exitCode -ne 0) { throw "Quick web request failed (curl exit $exitCode): $([string]::Join(' ',@($result)))" }
        return [string]::Join([Environment]::NewLine,@($result))
    }
    $response = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 15 -ErrorAction Stop
    return [string]$response.Content
}
