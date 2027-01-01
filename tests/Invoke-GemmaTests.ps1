#requires -Version 5.1
[CmdletBinding()]
param(
    [string[]]$Suite = @(),
    [int]$TimeoutSec = 0,
    [switch]$Soak,
    [switch]$DumpPayloads,
    [string]$JsonOut = '',
    [switch]$List
)

$ErrorActionPreference = 'Stop'
if ($TimeoutSec -lt 0 -or $TimeoutSec -gt 3600) {
    throw 'TimeoutSec must be between 1 and 3600, or 0 to use each suite default.'
}
$testsDir = $PSScriptRoot
$repo = Split-Path -Parent $testsDir
$definitions = @(
    [pscustomobject]@{ Name = 'Cli'; File = 'Test-Cli.ps1'; Group = 'Core'; TimeoutSec = 120 },
    [pscustomobject]@{ Name = 'Payloads'; File = 'Test-Payloads.ps1'; Group = 'Core'; TimeoutSec = 90 },
    [pscustomobject]@{ Name = 'Sessions'; File = 'Test-Sessions.ps1'; Group = 'Core'; TimeoutSec = 60 },
    [pscustomobject]@{ Name = 'Static'; File = 'Test-Static.ps1'; Group = 'Core'; TimeoutSec = 60 },
    [pscustomobject]@{ Name = 'Tools'; File = 'Test-Tools.ps1'; Group = 'Core'; TimeoutSec = 90 },
    [pscustomobject]@{ Name = 'FixPass'; File = 'Test-FixPass.ps1'; Group = 'Core'; TimeoutSec = 120 },
    [pscustomobject]@{ Name = 'TuiFix'; File = 'Test-TuiFix.ps1'; Group = 'Core'; TimeoutSec = 120 },
    [pscustomobject]@{ Name = 'Soak'; File = 'Test-Soak.ps1'; Group = 'Soak'; TimeoutSec = 240 }
)

$requested = @($Suite | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$selected = New-Object 'System.Collections.Generic.List[object]'
if ($requested.Count -gt 0) {
    foreach ($name in $requested) {
        $definition = @($definitions | Where-Object {
            $_.Name -ieq $name -or $_.File -ieq $name -or ('Test-' + $_.Name) -ieq $name
        })
        if ($definition.Count -ne 1) {
            [Console]::Error.WriteLine(("Unknown suite '{0}'. Use -List to see valid suite names." -f $name))
            exit 2
        }
        if ($definition[0].Group -eq 'Soak' -and -not $Soak) {
            [Console]::Error.WriteLine('The Soak suite is opt-in; add -Soak.')
            exit 2
        }
        if (-not @($selected | Where-Object { $_.Name -eq $definition[0].Name }).Count) {
            [void]$selected.Add($definition[0])
        }
    }
} else {
    foreach ($definition in $definitions) {
        if ($definition.Group -eq 'Core' -or ($Soak -and $definition.Group -eq 'Soak')) {
            [void]$selected.Add($definition)
        }
    }
}

if ($List) {
    $definitions | Select-Object Name, File, Group, TimeoutSec | Format-Table -AutoSize
    exit 0
}
if ($selected.Count -eq 0) {
    [Console]::Error.WriteLine('No suites selected; refusing to report an empty run as successful.')
    exit 2
}

$hostTag = if ($PSVersionTable.PSEdition -eq 'Core') { 'ps' + $PSVersionTable.PSVersion.Major } else { 'ps51' }
$runId = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffZ') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
$artifactRoot = Join-Path (Join-Path $testsDir '.artifacts') (Join-Path $hostTag $runId)
$null = [IO.Directory]::CreateDirectory($artifactRoot)
$artifactLogRoot = Join-Path $artifactRoot 'logs'
[void][IO.Directory]::CreateDirectory($artifactLogRoot)

$savedEnvironment = @{}
foreach ($entry in [Environment]::GetEnvironmentVariables().GetEnumerator()) {
    $savedEnvironment[[string]$entry.Key] = [string]$entry.Value
}
$env:GEMMA_TEST_SANDBOX = $artifactRoot
$env:GEMMA_TEST_ARTIFACT_ROOT = $artifactRoot
. (Join-Path $testsDir 'lib/Harness.ps1')

$canaries = @('CANARY-nvidia1', 'CANARY-nvidia2', 'CANARY-openai1', 'CANARY-gemini1', 'CANARY-agtoken', 'CANARY-agrefresh')
$providerEnvironmentNames = @(
    'GEMINI_API_KEY', 'GEMINI_API_KEYS', 'GOOGLE_API_KEY', 'GOOGLE_API_KEYS',
    'OPENAI_API_KEY', 'OPENAI_API_KEYS', 'NVIDIA_API_KEY', 'NVIDIA_API_KEYS',
    'NVIDIA_API_KEY2', 'NIM_API_KEY', 'NIM_API_KEYS', 'GROQ_API_KEY',
    'GROQ_API_KEYS', 'ANTIGRAVITY_ACCESS_TOKEN', 'ANTIGRAVITY_REFRESH_TOKEN',
    'MIRA_GEMINI_API_KEY', 'MIRA_GEMINI_API_KEYS', 'MIRA_OPENAI_API_KEY',
    'MIRA_OPENAI_API_KEYS', 'MIRA_NVIDIA_API_KEY', 'MIRA_NVIDIA_API_KEYS'
)
$rows = New-Object 'System.Collections.Generic.List[object]'
$runStarted = [DateTime]::UtcNow
$failed = 0

try {
    foreach ($definition in $selected) {
        $suiteRoot = Join-Path ([IO.Path]::GetTempPath()) ('gemma-test-' + [guid]::NewGuid().ToString('N'))
        $homeDir = Join-Path $suiteRoot 'home'
        $tempDir = Join-Path $suiteRoot 'temp'
        $workDir = Join-Path $suiteRoot 'work'
        $appDataDir = Join-Path $suiteRoot 'appdata'
        foreach ($directory in @($homeDir, $tempDir, $workDir, $appDataDir)) {
            [void][IO.Directory]::CreateDirectory($directory)
        }

        try {
            foreach ($name in $providerEnvironmentNames) {
                [Environment]::SetEnvironmentVariable($name, $null, 'Process')
            }
            foreach ($name in @($savedEnvironment.Keys)) {
                if ([string]$name -match '(?i)(API[_-]?KEY|ACCESS[_-]?TOKEN|REFRESH[_-]?TOKEN|SECRET|^MIRA_|^GEMMA_.*(KEY|TOKEN)|^(GEMINI|GOOGLE|OPENAI|NVIDIA|NIM|NGC|GROQ|TAVILY)_|_PROXY$)') {
                    [Environment]::SetEnvironmentVariable([string]$name, $null, 'Process')
                }
            }
            foreach ($name in @('HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'NO_PROXY', 'http_proxy', 'https_proxy', 'all_proxy', 'no_proxy')) {
                [Environment]::SetEnvironmentVariable($name, $null, 'Process')
            }
            $env:GEMMA_TEST_BASE_URL = ''
            $env:GEMMA_TEST_MODE = '0'
            $env:GEMMA_TEST_SANDBOX = $suiteRoot
            $env:GEMMA_TEST_ARTIFACT_ROOT = $artifactRoot
            $env:GEMMA_TEST_CANARIES = $canaries -join '|'
            $env:GEMMA_TEST_DUMP_PAYLOADS = if ($DumpPayloads) { '1' } else { '0' }
            $env:HOME = $homeDir
            $env:USERPROFILE = $homeDir
            $env:LOCALAPPDATA = $appDataDir
            $env:APPDATA = $appDataDir
            $env:TEMP = $tempDir
            $env:TMP = $tempDir
            $env:TMPDIR = $tempDir
            $env:TERM = 'xterm-256color'
            $env:NO_COLOR = '1'
            $env:NVIDIA_API_KEY = $canaries[0]
            $env:NVIDIA_API_KEY2 = $canaries[1]
            $env:OPENAI_API_KEY = $canaries[2]
            $env:GEMINI_API_KEY = $canaries[3]
            if ($definition.Name -in @('FixPass', 'TuiFix')) {
                foreach ($name in @('NVIDIA_API_KEY', 'NVIDIA_API_KEY2', 'OPENAI_API_KEY', 'GEMINI_API_KEY')) {
                    [Environment]::SetEnvironmentVariable($name, $null, 'Process')
                }
            }

            $file = Join-Path $testsDir $definition.File
            $limit = if ($TimeoutSec -gt 0) { $TimeoutSec } else { [int]$definition.TimeoutSec }
            Write-Host ("=== RUN {0} (timeout {1}s) ===" -f $definition.Name, $limit) -ForegroundColor Cyan
            $watch = [Diagnostics.Stopwatch]::StartNew()
            $result = Invoke-Engine -File $file -TimeoutSec $limit -WorkDir $workDir
            $watch.Stop()
            $safeOutput = Protect-GemmaTestText -Text $result.Stdout
            $safeError = Protect-GemmaTestText -Text $result.Stderr
            Write-Host ($safeOutput + $safeError).TrimEnd()

            $summaryMatch = [regex]::Match(($safeOutput + $safeError), 'Result:\s*(\d+)\s+passed,\s*(\d+)\s+failed(?:,\s*(\d+)\s+known)?(?:,\s*(\d+)\s+skipped)?')
            $status = 'PASS'
            $assertions = 0; $failures = 0; $known = 0; $skips = 0
            if ($result.TimedOut) { $status = 'TIMEOUT' }
            elseif (-not $summaryMatch.Success) { $status = 'NO_RESULT' }
            else {
                $passes = [int]$summaryMatch.Groups[1].Value
                $failures = [int]$summaryMatch.Groups[2].Value
                if ($summaryMatch.Groups[3].Success) { $known = [int]$summaryMatch.Groups[3].Value }
                if ($summaryMatch.Groups[4].Success) { $skips = [int]$summaryMatch.Groups[4].Value }
                $assertions = $passes + $failures + $known
                if ($result.ExitCode -ne 0 -or $failures -gt 0) { $status = 'FAIL' }
                elseif ($known -gt 0) { $status = 'KNOWN_FAILURES' }
                elseif ($skips -gt 0) { $status = 'PARTIAL' }
            }
            if ($status -ne 'PASS') { $failed++ }

            $stdoutPath = Join-Path $artifactLogRoot ($definition.Name + '.stdout.txt')
            [IO.File]::WriteAllText($stdoutPath, $safeOutput, $script:Utf8)
            $stderrPath = Join-Path $artifactLogRoot ($definition.Name + '.stderr.txt')
            [IO.File]::WriteAllText($stderrPath, $safeError, $script:Utf8)
            Write-Host ("=== {0} {1} ({2} ms, {3} assertions, {4} known, {5} skipped) ===" -f $definition.Name, $status, $watch.ElapsedMilliseconds, $assertions, $known, $skips) -ForegroundColor $(if ($status -eq 'PASS') { 'Green' } else { 'Red' })
            [void]$rows.Add([pscustomobject]@{
                suite = $definition.Name
                status = $status
                exitCode = $result.ExitCode
                elapsedMs = $watch.ElapsedMilliseconds
                assertions = $assertions
                failures = $failures
                knownFailures = $known
                skips = $skips
                timeoutSec = $limit
                stdout = $stdoutPath
                stderr = $stderrPath
            })
        } finally {
            foreach ($name in @([Environment]::GetEnvironmentVariables().Keys)) {
                if (-not $savedEnvironment.ContainsKey([string]$name)) {
                    [Environment]::SetEnvironmentVariable([string]$name, $null, 'Process')
                }
            }
            foreach ($name in $savedEnvironment.Keys) {
                [Environment]::SetEnvironmentVariable([string]$name, [string]$savedEnvironment[$name], 'Process')
            }
            if (Test-Path -LiteralPath $suiteRoot) {
                Remove-Item -LiteralPath $suiteRoot -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }
} finally {
    foreach ($name in @([Environment]::GetEnvironmentVariables().Keys)) {
        if (-not $savedEnvironment.ContainsKey([string]$name)) {
            [Environment]::SetEnvironmentVariable([string]$name, $null, 'Process')
        }
    }
    foreach ($name in $savedEnvironment.Keys) {
        [Environment]::SetEnvironmentVariable([string]$name, [string]$savedEnvironment[$name], 'Process')
    }
}

$summary = [pscustomobject]@{
    schemaVersion = 1
    repository = 'E-ui-cell/gemma'
    branch = 'gemma-merged-glm5'
    startedUtc = $runStarted.ToString('o')
    host = [pscustomobject]@{
        edition = $PSVersionTable.PSEdition
        version = [string]$PSVersionTable.PSVersion
        os = [Environment]::OSVersion.VersionString
        clr = [string]$PSVersionTable.CLRVersion
    }
    artifacts = $artifactRoot
    failedSuites = $failed
    suites = @($rows.ToArray())
}
$reportPath = Join-Path $artifactRoot 'report.json'
if ($JsonOut) {
    $reportPath = $JsonOut
    if (-not [IO.Path]::IsPathRooted($reportPath)) {
        $reportPath = Join-Path (Get-Location).Path $reportPath
    }
}
$reportParent = Split-Path -Parent $reportPath
if ($reportParent) { [void][IO.Directory]::CreateDirectory($reportParent) }
$reportJson = Protect-GemmaTestText -Text ($summary | ConvertTo-Json -Depth 12)
[IO.File]::WriteAllText($reportPath, $reportJson, $script:Utf8)

$passed = @($rows | Where-Object { $_.status -eq 'PASS' }).Count
Write-Host ''
Write-Host ("SUMMARY: {0}/{1} suites PASS; {2} suite(s) partial or failed. Report: {3}" -f $passed, $rows.Count, $failed, $reportPath)
if ($failed -gt 0) { exit 1 }
exit 0
