# Real Invoke-GemmaToolCall against files in the sandbox. No model, no network.
. (Join-Path $PSScriptRoot 'lib/Harness.ps1')
foreach ($module in Get-GemmaModulePaths) { . $module }
function Tool($name, $toolArgs) {
    try { return Invoke-GemmaToolCall -Call ([pscustomobject]@{ name = $name; args = [pscustomobject]$toolArgs }) }
    catch { return @{ error = $_.Exception.Message } }
}
$script:ExecutionPermission = 'autopilot'; $script:ChatMode = 'agent'

Write-Host '[Files]'
[IO.File]::WriteAllText("$PWD/crlf.txt", "one`r`ntwo`r`nthree`r`ndup`r`ndup`r`n")
$r = Tool 'read_file' @{ path = 'crlf.txt'; offset = 2; limit = 1 }
Assert-True ($r.content -match 'two' -and $r.content -notmatch 'three' -and $r.start_line -eq 2) 'read_file honours offset/limit'
$r = Tool 'edit_file' @{ path = 'crlf.txt'; old_string = "one`ntwo"; new_string = "1`n2" }
Assert-True ([IO.File]::ReadAllText("$PWD/crlf.txt").StartsWith("1`r`n2`r`n")) 'edit_file: LF old_string edits a CRLF file and keeps CRLF' "$($r.error)"
$r = Tool 'edit_file' @{ path = 'crlf.txt'; old_string = 'dup'; new_string = 'x' }
Assert-True ($r.error -and [IO.File]::ReadAllText("$PWD/crlf.txt") -notmatch 'x') 'edit_file rejects an ambiguous match'
[void](Tool 'write_file' @{ path = 'new.ps1'; content = 'Write-Output 1' })
$bytes = [IO.File]::ReadAllBytes("$PWD/new.ps1")
Assert-True ($bytes[0] -eq 0xEF) 'write_file gives a new .ps1 a UTF-8 BOM' '' -KnownBug 'K10'
[void][IO.Directory]::CreateDirectory("$PWD/node_modules/pkg")
[IO.File]::WriteAllText("$PWD/node_modules/pkg/x.js", 'NEEDLE'); [IO.File]::WriteAllText("$PWD/mine.txt", 'NEEDLE')
$r = Tool 'grep_files' @{ pattern = 'NEEDLE' }
Assert-True ($r.match_count -eq 1) 'grep_files skips node_modules' "matches=$($r.match_count)" -KnownBug 'K9'

Write-Host '[Shell]'
# SAFETY: never let a test reach the real UAC path; on Windows it opens a dialog
# and the run hangs until the watchdog kills it.
$script:ElevatedCalls = 0
function Invoke-GemmaElevatedPowerShellTool { param($Command) $script:ElevatedCalls++; return @{ approved = $true; output = 'stub-elevated' } }
$realForeground = ${function:Invoke-GemmaForegroundPowerShell}
function Invoke-GemmaForegroundPowerShell { param($Command, $WorkingDirectory, $TimeoutSeconds) $script:Reached++; return @{ approved = $true; output = 'stub' } }
$script:Reached = 0
[void](Tool 'run_powershell' @{ command = 'Write-Output hi' })
Assert-True ($script:ElevatedCalls -eq 0 -and $script:Reached -eq 1) 'run_powershell without elevated=true runs unelevated' "elevated=$($script:ElevatedCalls) normal=$($script:Reached)" -KnownBug 'K12'
if ($script:OnWindows) {
    $r = & $realForeground -Command 'Write-Output SHELL-MARK'
    Assert-True (($r.output -join '') -match 'SHELL-MARK') 'foreground executor returns output' "$($r.error)"
    $r = Tool 'run_cmd' @{ command = 'echo CMD-MARK' }
    Assert-True (($r.output -join '') -match 'CMD-MARK') 'run_cmd returns output' "$($r.error)"
} else { Skip-Test 'foreground executor / run_cmd' 'needs Windows' }

Write-Host '[Permission gate]'
# Call the function the way a fixed Tools.ps1 will (no -Elevated), and record
# whether execution was reached. "No file appeared" would pass falsely wherever
# execution itself is broken.
function Invoke-Gate([string]$label, [bool]$shouldRun, [string]$bug = '', [string]$command = 'Set-Content -LiteralPath x.txt -Value x') {
    $script:Reached = 0; $r = $null; $why = ''
    try { $r = Invoke-GemmaPowerShellTool -Command $command } catch { $why = $_.Exception.Message }
    $verb = if ($shouldRun) { 'runs' } else { 'is blocked' }
    Assert-True (($script:Reached -gt 0) -eq $shouldRun) "$label : $verb" "reached=$($script:Reached) $why $($r.output)" -KnownBug $bug
    return [pscustomobject]@{ Result = $r; Error = $why }
}
[void](Invoke-Gate 'control: agent + autopilot, mutating command' $true)
$script:ExecutionPermission = 'ask'; $script:GemmaNoInteractivePrompts = $true; $script:ApprovedCommandPatterns = @{}
[void](Invoke-Gate 'control: ask, read-only command' $true '' 'Get-ChildItem')
$g = Invoke-Gate 'subagent + ask, mutating command' $false
Assert-True ([bool]$g.Result.deferred) 'subagent + ask : reports deferred instead of calling Read-Host' "$($g.Error)" -KnownBug 'K5'
$script:GemmaNoInteractivePrompts = $false; $script:ExecutionPermission = 'autopilot'
$script:ChatMode = 'plan'
[void](Invoke-Gate '.chat plan + autopilot, mutating command' $false 'K3')
$r = Tool 'write_file' @{ path = 'plan.txt'; content = 'x' }
Assert-True (-not (Test-Path "$PWD/plan.txt")) '.chat plan : write_file is blocked'
$script:ChatMode = 'agent'
[void](Set-GemmaActiveAgent -Name 'plan' -Quiet)
$script:ExecutionPermission = 'autopilot'
[void](Invoke-Gate '.agent plan + autopilot, mutating command' $false 'K4')
Complete-Suite
