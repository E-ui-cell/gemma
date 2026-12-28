function Test-GemmaReadOnlyCommand {
    param([string]$Command)
    if ([string]::IsNullOrWhiteSpace($Command)) { return $false }

    if ($Command.Contains('>') -or $Command.Contains('>>') -or $Command.Contains('2>')) {
        return $false
    }

    $writePatterns = @(
        'set-', 'new-', 'remove-', 'copy-', 'move-', 'rename-', 'clear-', 'stop-', 'start-', 
        'restart-', 'disable-', 'enable-', 'add-', 'out-file', 'set-content', 'add-content',
        'reg\s+add', 'reg\s+delete', 'rm\s+', 'del\s+', 'rd\s+', 'icacls', 'takeown',
        'git\s+(commit|push|checkout|reset|merge|rebase|branch\s+-[dD]|tag\s+-[dD])'
    )
    foreach ($pattern in $writePatterns) {
        if ($Command -match "(?i)\b$pattern") {
            return $false
        }
    }

    $readOnlyPatterns = @(
        '^\s*get-', '^\s*test-', '^\s*find-', '^\s*measure-', '^\s*select-', '^\s*where-',
        '^\s*sort-', '^\s*group-', '^\s*format-', '^\s*resolve-path', '^\s*get-command',
        '^\s*dir\b', '^\s*ls\b', '^\s*cat\b', '^\s*type\b', '^\s*echo\b',
        '^\s*git\s+(status|log|diff|branch|show|remote|config\s+--get)',
        '^\s*sls\b', '^\s*ps\b', '^\s*netstat\b', '^\s*ipconfig\b', '^\s*systeminfo\b', '^\s*whoami\b'
    )
    foreach ($pattern in $readOnlyPatterns) {
        if ($Command -match $pattern) {
            return $true
        }
    }

    return $false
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
            Write-Host ("`n[ASK] $Prompt  [A]pprove / [W]rite (all) / [D]eny + stop (press a key, no Enter)" ) -ForegroundColor Yellow -NoNewline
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
            $response = Read-Host ("$Prompt [A/W/D] (Enter = approve)")
            $answer = ([string]$response).Trim().ToLowerInvariant()
            if ([string]::IsNullOrEmpty($answer) -or $answer -in @('a','approve','y','yes')) {
                return @{ approved=$true; cancelled=$false; output='Command approved.' }
            }
            if ($answer -in @('w','write','all')) {
                $script:AutoApproveCurrentTurn = $true
                return @{ approved=$true; cancelled=$false; output='Approved (all remaining steps in response allowed).' }
            }
            if ($answer -in @('d','deny','n','no','q','quit')) {
                return @{ approved=$false; cancelled=$true; output='User declined the command and cancelled the current response.' }
            }
            Write-Host 'Press A to approve, W to write/allow all for response, or D to deny and stop.' -ForegroundColor Yellow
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

function Invoke-GemmaPowerShellTool {
    param([string]$Command, [bool]$Elevated = $false)
    if ([string]::IsNullOrWhiteSpace($Command)) { throw 'run_powershell requires a command.' }

    $executionHost = if ($Elevated) { 'Administrator via Windows UAC' } else { 'PowerShell execution host' }
    Write-Host ([Environment]::NewLine + "[Local command requested by model ($executionHost)]:") -ForegroundColor DarkYellow
    Write-Host $Command -ForegroundColor Gray

    # UAC is the approval step for elevated commands. Do not add a second
    # console confirmation; Windows will display its own consent prompt.
    if (-not $Elevated) {
        if ($script:ExecutionPermission -eq 'ask' -and (Test-GemmaReadOnlyCommand -Command $Command)) {
            Write-Host '  [auto-approved read-only command]' -ForegroundColor DarkCyan
        } else {
            $approvalDecision = Get-GemmaApprovalDecision -Prompt 'Execute this PowerShell command?'
            if (-not $approvalDecision.approved) {
                return @{ approved=$false; elevated=$false; cancelled=[bool]$approvalDecision.cancelled; output=[string]$approvalDecision.output }
            }
        }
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
        try {
            $previousTreatControlCAsInput = [Console]::TreatControlCAsInput
            [Console]::TreatControlCAsInput = $false
        } catch {}
        $global:LASTEXITCODE = $null
        $commandErrors = @()
        $commandOutput = @()
        $commandFailure = $null
        try {
            $commandOutput = @(Invoke-Expression -Command $Command -ErrorVariable +commandErrors *>&1)
        } catch [System.Management.Automation.PipelineStoppedException] {
            $nativeExitCode = $global:LASTEXITCODE
            if ($null -eq $nativeExitCode) { $global:LASTEXITCODE = $previousLastExitCode }
            $cancelResult = @{
                approved = $true
                success = $false
                cancelled = $true
                output = 'Command cancelled with Ctrl+C.'
                current_location = (Get-Location).Path
            }
            if ($null -ne $nativeExitCode) { $cancelResult.exit_code = [int]$nativeExitCode }
            return $cancelResult
        } catch {
            $commandFailure = $_
        }

        $nativeExitCode = $global:LASTEXITCODE
        if ($null -eq $nativeExitCode) { $global:LASTEXITCODE = $previousLastExitCode }
        $powerShellErrorCount = @($commandErrors).Count
        $success = ($null -eq $commandFailure -and $powerShellErrorCount -eq 0)
        if ($null -ne $nativeExitCode -and [int]$nativeExitCode -ne 0) { $success = $false }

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
                current_location = (Get-Location).Path
            }
            if ($null -ne $nativeExitCode) { $failureResult.exit_code = [int]$nativeExitCode }
            return $failureResult
        }

        $toolResult = @{
            approved = $true
            success = $success
            output = $output
            powershell_error_count = $powerShellErrorCount
            current_location = (Get-Location).Path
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

    $autoApproved = $false
    if ($script:ExecutionPermission -eq 'ask' -and (Test-GemmaReadOnlyCommand -Command $Command)) {
        Write-Host '  [auto-approved read-only CMD command]' -ForegroundColor DarkCyan
        $autoApproved = $true
    }

    if (-not $autoApproved) {
        $approvalDecision = Get-GemmaApprovalDecision -Prompt 'Execute this CMD command?'
        if (-not $approvalDecision.approved) {
            return @{ approved=$false; cancelled=[bool]$approvalDecision.cancelled; output=[string]$approvalDecision.output }
        }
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
        try {
            $process.WaitForExit()
        } catch [System.Management.Automation.PipelineStoppedException] {
            if (-not $process.HasExited) {
                try { $taskkill = Join-Path $env:SystemRoot 'System32\taskkill.exe'; if (Test-Path -LiteralPath $taskkill -PathType Leaf) { & $taskkill /PID $process.Id /T /F *> $null } } catch {}
                try { if (-not $process.HasExited) { $process.Kill(); [void]$process.WaitForExit(2000) } } catch {}
            }
            return @{ approved=$true; success=$false; cancelled=$true; output='CMD command cancelled with Ctrl+C.' }
        }
        [void]$stdoutTask.Wait()
        [void]$stderrTask.Wait()
        $output = [string]$stdoutTask.Result
        $stderr = [string]$stderrTask.Result
        if (-not [string]::IsNullOrWhiteSpace($stderr)) { if ($output) { $output += [Environment]::NewLine }; $output += $stderr }
        $exitCode = [int]$process.ExitCode
        if ([string]::IsNullOrWhiteSpace($output)) { $output = if ($exitCode -eq 0) { '[CMD command completed successfully with no output.]' } else { '[CMD command produced no output.]' } }
        if (-not $MIRA_TOOL_LIMITS_UNLIMITED -and $output.Length -gt $MIRA_MAX_COMMAND_OUTPUT_CHARS) { $output = $output.Substring(0,$MIRA_MAX_COMMAND_OUTPUT_CHARS) + [Environment]::NewLine + '[CMD output truncated]' }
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
        ) -Verb RunAs -WindowStyle Hidden -WorkingDirectory $workingDirectory -Wait -PassThru -ErrorAction Stop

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

function Format-GemmaAskUserOptions {
    param(
        [object[]]$Options = @(),
        [bool]$AllowCustom = $true
    )
    $list = New-Object 'System.Collections.Generic.List[object]'
    $seen = @{}
    foreach ($item in @($Options)) {
        if ($null -eq $item) { continue }
        $label = ''
        $description = ''
        if ($item -is [string]) {
            $label = ([string]$item).Trim()
        } elseif ($item -is [System.Collections.IDictionary]) {
            foreach ($k in @('label','title','name','text','option')) {
                if ($item.Contains($k) -and -not [string]::IsNullOrWhiteSpace([string]$item[$k])) { $label = ([string]$item[$k]).Trim(); break }
            }
            foreach ($k in @('description','detail','hint','summary')) {
                if ($item.Contains($k) -and -not [string]::IsNullOrWhiteSpace([string]$item[$k])) { $description = ([string]$item[$k]).Trim(); break }
            }
        } else {
            foreach ($k in @('label','title','name','text','option')) {
                $p = $item.PSObject.Properties[$k]
                if ($null -ne $p -and -not [string]::IsNullOrWhiteSpace([string]$p.Value)) { $label = ([string]$p.Value).Trim(); break }
            }
            foreach ($k in @('description','detail','hint','summary')) {
                $p = $item.PSObject.Properties[$k]
                if ($null -ne $p -and -not [string]::IsNullOrWhiteSpace([string]$p.Value)) { $description = ([string]$p.Value).Trim(); break }
            }
        }
        if ([string]::IsNullOrWhiteSpace($label)) { continue }
        $key = $label.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        [void]$list.Add([pscustomobject]@{ Label = $label; Description = $description; IsCustom = $false })
    }
    if ($AllowCustom) {
        [void]$list.Add([pscustomobject]@{ Label = 'Type custom answer...'; Description = 'Enter your own response'; IsCustom = $true })
    }
    return @($list.ToArray())
}

function Resolve-GemmaAskUserKey {
    param(
        [Parameter(Mandatory = $true)][System.ConsoleKeyInfo]$Key,
        [int]$OptionCount = 0,
        [bool]$MultiSelect = $false
    )
    if ($Key.Key -eq [ConsoleKey]::Escape -or
        ($Key.Key -eq [ConsoleKey]::C -and (($Key.Modifiers -band [ConsoleModifiers]::Control) -ne 0))) {
        return @{ Action = 'cancel' }
    }
    if ($Key.Key -eq [ConsoleKey]::Enter) { return @{ Action = 'confirm' } }
    if ($Key.Key -eq [ConsoleKey]::UpArrow) { return @{ Action = 'move'; Delta = -1 } }
    if ($Key.Key -eq [ConsoleKey]::DownArrow) { return @{ Action = 'move'; Delta = 1 } }
    if ($Key.Key -eq [ConsoleKey]::Home) { return @{ Action = 'home' } }
    if ($Key.Key -eq [ConsoleKey]::End) { return @{ Action = 'end' } }
    if ($MultiSelect -and $Key.Key -eq [ConsoleKey]::Spacebar) { return @{ Action = 'toggle' } }
    $ch = [char]::ToLowerInvariant($Key.KeyChar)
    if ($ch -eq 'k') { return @{ Action = 'move'; Delta = -1 } }
    if ($ch -eq 'j') { return @{ Action = 'move'; Delta = 1 } }
    if ($ch -eq 'q') { return @{ Action = 'cancel' } }
    if ($ch -ge '1' -and $ch -le '9') {
        $idx = ([int][char]$ch) - ([int][char]'1')
        if ($idx -ge 0 -and $idx -lt $OptionCount) {
            if ($MultiSelect) { return @{ Action = 'toggle_index'; Index = $idx } }
            return @{ Action = 'select_index'; Index = $idx }
        }
    }
    return $null
}

function Draw-GemmaAskUserMenu {
    param(
        [string[]]$QuestionLines,
        [object[]]$Items,
        [object[]]$DisplayRows,
        [int]$Top,
        [int]$ClearWidth,
        [int]$VisibleRows,
        [int]$ScrollFirst,
        [int]$SelectedIndex,
        [hashtable]$Checked,
        [bool]$MultiSelect,
        [ConsoleColor]$OldBg
    )
    $menuHeight = $QuestionLines.Count + 1 + $VisibleRows + 1
    [Console]::SetCursorPosition(0,$Top)
    [Console]::ForegroundColor = [ConsoleColor]::Cyan; [Console]::BackgroundColor = $OldBg
    foreach ($ql in $QuestionLines) {
        $outLine = if ($ql.Length -gt $ClearWidth) { $ql.Substring(0,$ClearWidth) } else { $ql }
        [Console]::Write($outLine.PadRight($ClearWidth).Substring(0,$ClearWidth)); [Console]::WriteLine()
    }
    $hint = if ($MultiSelect) { 'Up/Down or j/k move; Space or 1-9 toggle; Enter confirm; Esc cancel' } else { 'Up/Down or j/k move; 1-9 quick pick; Enter select; Esc cancel' }
    [Console]::ForegroundColor = [ConsoleColor]::DarkGray; [Console]::BackgroundColor = $OldBg
    [Console]::Write($hint.PadRight($ClearWidth).Substring(0,$ClearWidth)); [Console]::WriteLine()
    for ($r = 0; $r -lt $VisibleRows; $r++) {
        $d = $DisplayRows[$ScrollFirst + $r]; $opt = $Items[$d.OptionIndex]; $isCur = ($d.OptionIndex -eq $SelectedIndex)
        if ($d.Kind -eq 'option') {
            $ptr = if ($isCur) { '>' } else { ' ' }
            $box = if ($MultiSelect) { if ($Checked.ContainsKey($d.OptionIndex)) { '[x] ' } else { '[ ] ' } } else { '' }
            $lineText = ('  {0} {1}{2}. {3}' -f $ptr,$box,($d.OptionIndex + 1),$opt.Label)
            if ($isCur) { [Console]::ForegroundColor = [ConsoleColor]::White; [Console]::BackgroundColor = [ConsoleColor]::DarkCyan }
            elseif ($opt.IsCustom) { [Console]::ForegroundColor = [ConsoleColor]::Yellow; [Console]::BackgroundColor = $OldBg }
            else { [Console]::ForegroundColor = [ConsoleColor]::Gray; [Console]::BackgroundColor = $OldBg }
        } else {
            $indent = if ($MultiSelect) { '           ' } else { '       ' }
            $lineText = $indent + $opt.Description
            [Console]::ForegroundColor = [ConsoleColor]::DarkGray; [Console]::BackgroundColor = $OldBg
        }
        if ($lineText.Length -gt $ClearWidth) { $lineText = $lineText.Substring(0,[Math]::Max(1,$ClearWidth - 3)) + '...' }
        [Console]::Write($lineText.PadRight($ClearWidth).Substring(0,$ClearWidth)); [Console]::WriteLine()
    }
    [Console]::ForegroundColor = [ConsoleColor]::DarkGray; [Console]::BackgroundColor = $OldBg
    $footer = if ($MultiSelect) { (' {0}/{1} | {2} selected' -f ($SelectedIndex + 1),$Items.Count,$Checked.Count) } else { (' {0}/{1} options' -f ($SelectedIndex + 1),$Items.Count) }
    [Console]::Write($footer.PadRight($ClearWidth).Substring(0,$ClearWidth))
    [Console]::SetCursorPosition(0,[Math]::Min($Top + $menuHeight,[Console]::BufferHeight - 1))
}

function Read-GemmaAskUserSelection {
    param(
        [Parameter(Mandatory = $true)][string]$Question,
        [Parameter(Mandatory = $true)][object[]]$Items,
        [bool]$MultiSelect = $false,
        [scriptblock]$KeyReader = $null
    )
    $windowWidth = 80; $windowHeight = 24
    try { $windowWidth = [Math]::Max(24,[Console]::WindowWidth); $windowHeight = [Math]::Max(10,[Console]::WindowHeight) } catch {}
    $clearWidth = [Math]::Max(20,$windowWidth - 1)

    $qLines = New-Object 'System.Collections.Generic.List[string]'
    foreach ($rawLine in @($Question -split '\r?\n')) {
        $cur = $rawLine.TrimEnd()
        if ([string]::IsNullOrEmpty($cur)) { [void]$qLines.Add(''); continue }
        while ($cur.Length -gt $clearWidth) {
            $brk = $cur.LastIndexOf(' ',$clearWidth)
            if ($brk -lt 8) { $brk = $clearWidth }
            [void]$qLines.Add($cur.Substring(0,$brk).TrimEnd())
            $cur = $cur.Substring($brk).TrimStart()
        }
        if ($cur.Length -gt 0) { [void]$qLines.Add($cur) }
    }
    if ($qLines.Count -eq 0) { [void]$qLines.Add($Question) }

    $displayRows = New-Object 'System.Collections.Generic.List[object]'
    $optionFirstRow = New-Object 'System.Collections.Generic.List[int]'
    $optionLastRow = New-Object 'System.Collections.Generic.List[int]'
    for ($i = 0; $i -lt $Items.Count; $i++) {
        [void]$optionFirstRow.Add($displayRows.Count)
        [void]$displayRows.Add([pscustomobject]@{ Kind = 'option'; OptionIndex = $i })
        if (-not [string]::IsNullOrWhiteSpace($Items[$i].Description)) {
            [void]$displayRows.Add([pscustomobject]@{ Kind = 'desc'; OptionIndex = $i })
        }
        [void]$optionLastRow.Add($displayRows.Count - 1)
    }

    $visibleRows = [Math]::Max(1,[Math]::Min($displayRows.Count,$windowHeight - $qLines.Count - 4))
    $menuHeight = $qLines.Count + 1 + $visibleRows + 1
    $selectedIndex = 0; $checked = @{}; $cancelled = $false; $confirmed = $false; $scrollFirst = 0
    $useConsolePos = ($null -eq $KeyReader) -or (-not [Console]::IsOutputRedirected)
    $top = 0; $oldFg = $null; $oldBg = [ConsoleColor]::Black; $previousTreatControlC = $null; $restoreControlC = $false
    if ($useConsolePos) {
        $windowTop = [Console]::WindowTop; $top = [Console]::CursorTop
        if ((($windowTop + $windowHeight) - $top) -lt ($menuHeight + 1)) {
            [Console]::Write(([Environment]::NewLine * (($menuHeight + 1) - (($windowTop + $windowHeight) - $top))))
            $top = [Console]::CursorTop
        }
        $oldFg = [Console]::ForegroundColor; $oldBg = [Console]::BackgroundColor
    }

    $render = {
        if (-not $useConsolePos) { return }
        $firstRow = $optionFirstRow[$selectedIndex]; $lastRow = $optionLastRow[$selectedIndex]
        if ($firstRow -lt $scrollFirst) { $scrollFirst = $firstRow }
        elseif ($lastRow -ge ($scrollFirst + $visibleRows)) { $scrollFirst = [Math]::Max(0,$lastRow - $visibleRows + 1) }
        if (($scrollFirst + $visibleRows) -gt $displayRows.Count) { $scrollFirst = [Math]::Max(0,$displayRows.Count - $visibleRows) }
        Draw-GemmaAskUserMenu -QuestionLines $qLines.ToArray() -Items $Items -DisplayRows $displayRows.ToArray() -Top $top -ClearWidth $clearWidth -VisibleRows $visibleRows -ScrollFirst $scrollFirst -SelectedIndex $selectedIndex -Checked $checked -MultiSelect $MultiSelect -OldBg $oldBg
    }

    try {
        if ($null -eq $KeyReader) {
            try { $previousTreatControlC = [Console]::TreatControlCAsInput; [Console]::TreatControlCAsInput = $true; $restoreControlC = $true } catch {}
        }
        & $render
        while (-not $confirmed -and -not $cancelled) {
            $k = if ($null -ne $KeyReader) { & $KeyReader } else { [Console]::ReadKey($true) }
            $act = Resolve-GemmaAskUserKey -Key $k -OptionCount $Items.Count -MultiSelect $MultiSelect
            if ($null -eq $act) { continue }
            switch ($act.Action) {
                'move' { $selectedIndex = [Math]::Max(0,[Math]::Min($Items.Count - 1,$selectedIndex + [int]$act.Delta)); & $render }
                'home' { $selectedIndex = 0; & $render }
                'end' { $selectedIndex = $Items.Count - 1; & $render }
                'toggle' { if ($checked.ContainsKey($selectedIndex)) { [void]$checked.Remove($selectedIndex) } else { $checked[$selectedIndex] = $true }; & $render }
                'toggle_index' { $idx = [int]$act.Index; $selectedIndex = $idx; if ($checked.ContainsKey($idx)) { [void]$checked.Remove($idx) } else { $checked[$idx] = $true }; & $render }
                'select_index' { $selectedIndex = [int]$act.Index; $confirmed = $true }
                'confirm' { $confirmed = $true }
                'cancel' { $cancelled = $true }
            }
        }
    } finally {
        if ($restoreControlC) { try { [Console]::TreatControlCAsInput = $previousTreatControlC } catch {} }
        if ($useConsolePos) {
            [Console]::ForegroundColor = $oldFg; [Console]::BackgroundColor = $oldBg
            try {
                $bufHeight = [Console]::BufferHeight
                for ($r = 0; $r -lt $menuHeight; $r++) {
                    $target = $top + $r
                    if ($target -ge 0 -and $target -lt $bufHeight) { [Console]::SetCursorPosition(0,$target); [Console]::Write((' ' * $clearWidth)) }
                }
                [Console]::SetCursorPosition(0,[Math]::Min($top,$bufHeight - 1))
            } catch {}
        }
    }
    if ($cancelled) { return [pscustomobject]@{ Cancelled = $true; Indices = @() } }
    if ($MultiSelect) {
        $indices = @($checked.Keys | Sort-Object)
        if ($indices.Count -eq 0) { $indices = @($selectedIndex) }
        return [pscustomobject]@{ Cancelled = $false; Indices = @($indices) }
    }
    return [pscustomobject]@{ Cancelled = $false; Indices = @($selectedIndex) }
}
