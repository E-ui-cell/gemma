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

    $text = Convert-GemmaOutputObjectsToString -Objects $newObjects.ToArray() -Width $GEMMA_POWERSHELL_OUTPUT_WIDTH
    $errorText = Convert-GemmaOutputObjectsToString -Objects $newErrors.ToArray() -Width $GEMMA_POWERSHELL_OUTPUT_WIDTH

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
    if ($text.Length -gt $GEMMA_MAX_POWERSHELL_OUTPUT_CHARS) {
        $result.output = $text.Substring(0, $GEMMA_MAX_POWERSHELL_OUTPUT_CHARS) + "`n[PowerShell output truncated]"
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

function Stop-AllGemmaBackgroundJobs {
    # Tear down every background runspace so the process can exit cleanly.
    # Called on Ctrl+C / shutdown; without this an open runspace can make the
    # host hang or throw "standard termination" style errors on exit.
    if ($null -eq $script:GemmaBackgroundJobs) { return }
    foreach ($jobId in @($script:GemmaBackgroundJobs.Keys)) {
        $job = $script:GemmaBackgroundJobs[$jobId]
        if ($null -eq $job) { continue }
        $job.Stopped = $true
        $job.Finished = $true
        try { $job.PowerShell.Stop() } catch {}
        try { $null = $job.PowerShell.EndInvoke($job.Async) } catch {}
        try { $job.PowerShell.Dispose() } catch {}
        try { $job.Runspace.Close() } catch {}
        try { $job.Runspace.Dispose() } catch {}
        if ($job.Stopwatch -and $job.Stopwatch.IsRunning) { try { $job.Stopwatch.Stop() } catch {} }
    }
    $script:GemmaBackgroundJobs.Clear()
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
    try { $width = [int]$GEMMA_POWERSHELL_OUTPUT_WIDTH } catch {}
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
        [switch]$Elevated,
        [switch]$Background
    )

    if ([string]::IsNullOrWhiteSpace($Command)) { throw 'run_powershell requires a command.' }

    Write-GemmaCommandTrace -Command $Command -Kind $(if ($Background) { 'background' } elseif ($Elevated) { 'elevated' } else { 'run' })
    if ($Elevated) {
        $elevatedAuthorization = Resolve-GemmaShellAuthorization -ToolName 'run_powershell' -Command $Command -Elevated $true
        if (-not $elevatedAuthorization.approved) { return $elevatedAuthorization }
        return Invoke-GemmaElevatedPowerShellTool -Command $Command
    }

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


# ===== hydro additions: tracked processes, approvals, cmd tool, type-ahead =====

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
        if (-not $GEMMA_TOOL_LIMITS_UNLIMITED -and $output.Length -gt $GEMMA_MAX_POWERSHELL_OUTPUT_CHARS) { $output = $output.Substring(0,$GEMMA_MAX_POWERSHELL_OUTPUT_CHARS) + [Environment]::NewLine + '[CMD output truncated]' }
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
        $width = [int]$GEMMA_POWERSHELL_OUTPUT_WIDTH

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
        if (-not $GEMMA_TOOL_LIMITS_UNLIMITED -and $output.Length -gt $GEMMA_MAX_POWERSHELL_OUTPUT_CHARS) {
            $output = $output.Substring(0,$GEMMA_MAX_POWERSHELL_OUTPUT_CHARS) + [Environment]::NewLine + '[Elevated PowerShell output truncated]'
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
    if ($Elevated -and [bool]$script:GemmaNoInteractivePrompts) {
        return @{ approved = $false; cancelled = $false; deferred = $true; output = "DEFERRED (non-interactive/subagent): elevated $ToolName requires interactive UAC approval and was not run." }
    }
    $permissionKey = if ($Elevated) { 'elevated:' + $Command } else { $Command }
    $remembered = ($null -ne $script:ApprovedCommandPatterns -and $script:ApprovedCommandPatterns.ContainsKey($permissionKey))
    if ($script:ExecutionPermission -eq 'ask' -and (-not $isReadOnly -or $Elevated) -and -not $remembered -and ($agentPermission -ne 'allow' -or $Elevated)) {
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
            $script:ApprovedCommandPatterns[$permissionKey] = $true
        }
    }
    return @{ approved = $true; is_read_only = $isReadOnly }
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
        $width = 240; try { $width = [int]$GEMMA_POWERSHELL_OUTPUT_WIDTH } catch {}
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
    $script:GemmaTrackedProcesses[$processId] = $process
    if (-not $script:GemmaTrackedProcessOrder.Contains($processId)) { $script:GemmaTrackedProcessOrder.Add($processId) }
    return @{ started = $true; process_id = $processId; process_name = $process.ProcessName; kill_command = ('.kill ' + $processId) }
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

function Stop-GemmaTrackedProcess {
    param([string]$Target = 'last')
    $ids = @()
    $value = if ([string]::IsNullOrWhiteSpace($Target)) { 'last' } else { $Target.Trim() }
    if ($value -ieq 'all') {
        $ids = @($script:GemmaTrackedProcessOrder.ToArray())
    } elseif ($value -ieq 'last') {
        if ($script:GemmaTrackedProcessOrder.Count -gt 0) { $ids = @([int]$script:GemmaTrackedProcessOrder[$script:GemmaTrackedProcessOrder.Count - 1]) }
    } else {
        $processId = 0
        if (-not [int]::TryParse($value,[ref]$processId)) { return @{ stopped = $false; error = 'Use .kill, .kill last, .kill all, or .kill <process-id>.' } }
        $ids = @($processId)
    }
    if ($ids.Count -eq 0) { return @{ stopped = $false; error = 'No tracked GEMMA-launched process was found.' } }
    $results = @()
    foreach ($processId in $ids) {
        if (-not $script:GemmaTrackedProcesses.ContainsKey([int]$processId)) {
            $results += @{ process_id = [int]$processId; stopped = $false; error = 'Process is not tracked by GEMMA.' }
            continue
        }
        $process = $script:GemmaTrackedProcesses[[int]$processId]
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
                    [void]$script:GemmaTrackedProcesses.Remove([int]$processId)
                    [void]$script:GemmaTrackedProcessOrder.Remove([int]$processId)
                    $process.Dispose()
                }
            } catch {}
        }
    }
    return @{ results = @($results) }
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
        if ($first -eq 'git') { if (-not (Test-GemmaGitReadOnly -Segment $seg)) { return $false }; continue }
        if ($first -notin $readOnlyVerbs) { return $false }
    }
    return $true
}

# ===== hydro state initialization (restored from hydro file header) =====
if ($null -eq $script:GemmaTrackedProcesses) { $script:GemmaTrackedProcesses = @{} }
if ($null -eq $script:GemmaTrackedProcessOrder) { $script:GemmaTrackedProcessOrder = New-Object 'System.Collections.Generic.List[int]' }
