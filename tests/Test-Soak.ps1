# Exercise the real chat loop with deterministic input and loopback replies.
# gemma.ps1 and the interactive editor are never started by this suite.
. (Join-Path $PSScriptRoot 'lib/Harness.ps1')
foreach ($module in Get-GemmaModulePaths) { . $module }
$script:ClipboardMockText = "copied clipboard prompt`nsecond line"
$script:ClipboardMockWritten = ''
function Invoke-GemmaDirectCommand {
    param([string]$Name, [string]$Argument)
    if ($Name -eq 'clipboard-read') { return @{ format = 'unicode-text'; text = $script:ClipboardMockText } }
    if ($Name -eq 'clipboard-write') { $script:ClipboardMockWritten = $Argument; return @{ written = $true } }
    throw "Unexpected direct command: $Name"
}
$script:WindowTitleRefreshCount = 0
function Update-GemmaWindowTitle { $script:WindowTitleRefreshCount++ }
$entrySource = [IO.File]::ReadAllText((Join-Path $script:GemmaRepo 'gemma.ps1'))
Assert-True ($entrySource.Contains("'.copy','.paste','.cd'")) 'copy, paste, and cd are registered for slash completion'
$script:LastAssistantReply = 'latest assistant answer'
Invoke-GemmaCopyCommand
Assert-True ($script:ClipboardMockWritten -eq 'latest assistant answer') '/copy copies the latest assistant reply'
$script:LastAssistantReply = ''
$copyHistory = New-Object System.Collections.ArrayList
[void]$copyHistory.Add(@{ role = 'model'; parts = @(@{ text = 'private thought'; thought = $true }, @{ text = 'saved assistant answer' }) })
Invoke-GemmaCopyCommand -History $copyHistory
Assert-True ($script:ClipboardMockWritten -eq 'saved assistant answer') '/copy fallback excludes thought parts from saved history'
$pasteParts = Get-GemmaPasteUserParts
Assert-True (@($pasteParts).Count -eq 1 -and $pasteParts[0].text -eq $script:ClipboardMockText) '/paste uses clipboard text as the next prompt'
$oldDirectory = (Get-Location).Path
$oldProcessDirectory = [Environment]::CurrentDirectory
$targetDirectory = Join-Path $script:Sandbox 'cd-target'
[void][IO.Directory]::CreateDirectory($targetDirectory)
Invoke-GemmaDirectoryCommand -Argument $targetDirectory
$changedDirectory = (Get-Location).Path
$changedProcessDirectory = [Environment]::CurrentDirectory
Invoke-GemmaDirectoryCommand -Argument '-'
Assert-True ($changedDirectory -eq [IO.Path]::GetFullPath($targetDirectory) -and $changedProcessDirectory -eq $changedDirectory -and (Get-Location).Path -eq $oldDirectory -and [Environment]::CurrentDirectory -eq $oldProcessDirectory) '/cd updates PowerShell and process working directories; /cd - returns to the previous directory'
Assert-True ($script:WindowTitleRefreshCount -eq 2) '/cd refreshes the terminal title after each directory change'

$mock = Start-MockServer
function J($o) { ConvertTo-Json -InputObject $o -Depth 20 -Compress }
function Reply([string]$text) {
    ConvertTo-SseChunks -Size 400 -Events @(
        (J @{ choices = @(@{ index = 0; delta = @{ reasoning_content = "considering $text" } }) }),
        (J @{ choices = @(@{ index = 0; delta = @{ content = $text } }) }),
        (J @{ choices = @(@{ index = 0; delta = @{}; finish_reason = 'stop' }) }),
        '[DONE]'
    )
}
function ToolReply([string]$id) {
    ConvertTo-SseChunks -Size 400 -Events @(
        (J @{ choices = @(@{ index = 0; delta = @{ tool_calls = @(@{ index = 0; id = $id; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"big.txt"}' } }) } }) }),
        (J @{ choices = @(@{ index = 0; delta = @{}; finish_reason = 'tool_calls' }) }),
        '[DONE]'
    )
}

$mock.State.Replies.Clear()
[IO.File]::WriteAllText((Join-Path (Get-Location).Path 'big.txt'), ('0123456789 ' * 4000))
$turns = 30
$inputs = New-Object 'System.Collections.Generic.List[string]'
foreach ($i in 1..$turns) {
    if ($i -eq 9) {
        $inputs.Add('POISON-TURN this request fails')
        Add-MockReply $mock -Status 400 -Body '{"error":{"message":"TEST: rejected","code":"bad_request"}}'
    }
    $inputs.Add("turn $i")
    if ($i % 5 -eq 0) { Add-MockReply $mock -Chunks (ToolReply "call_$i") }
    Add-MockReply $mock -Chunks (Reply "answer $i")
    if ($i -eq 20) {
        $inputs.Add('/compact')
        Add-MockReply $mock -Body '{"choices":[{"message":{"role":"assistant","content":"SUMMARY-MARK"}}]}'
    }
}
$inputs.Add('.q')
$script:TestInputs = New-Object System.Collections.Queue
foreach ($inputLine in $inputs) { $script:TestInputs.Enqueue($inputLine) }
$metricsPath = Join-Path $script:Sandbox 'input-counts.txt'
function Read-GemLineFallback {
    param([System.Collections.IList]$Contents)
    [IO.File]::AppendAllText($metricsPath, ([string]$Contents.Count + [char]10))
    if ($script:TestInputs.Count -eq 0) { return '.q' }
    return [string]$script:TestInputs.Dequeue()
}

$script:GemmaRoot = $script:GemmaRepo
$script:GemmaPromptDirectory = Join-Path $script:GemmaRepo 'prompts'
$script:NoSession = $false
$script:OneShot = $false
$script:OneShotCompleted = $false
$script:GemmaTypeAheadBuffer = ''
$script:GemmaTypeAheadCancelled = $false
$script:GemmaInputHistory = New-Object 'System.Collections.Generic.List[string]'
$script:GemmaHistoryIndex = -1
$script:GemmaHistoryDraft = ''
$script:GemmaHistoryMax = $GEMMA_MAX_HISTORY
$script:GemmaCommands = @('.compact', '.q')
$script:Provider = 'nvidia'
$script:MODEL = 'qwen/qwen4-35b-a3b'
$script:ChatMode = 'agent'
$script:ExecutionPermission = 'autopilot'
$script:ActiveSessionName = 'soak-test'
$Prompt = $null
$Contents = New-Object System.Collections.ArrayList

$watch = [Diagnostics.Stopwatch]::StartNew()
Start-GemmaChatLoop
$watch.Stop()
$posts = @($mock.State.Requests | Where-Object { $_.Method -eq 'POST' })
$sizes = @($posts | ForEach-Object { $_.Bytes })
[void](Save-Artifact 'request-bytes.txt' ($sizes -join "`n"))
if ($posts.Count) { [void](Save-Artifact 'last-request.json' $posts[-1].Body) }

Assert-True ($script:TestInputs.Count -eq 0) "scripted chat loop consumed all inputs" "remaining=$($script:TestInputs.Count)"
Assert-True ($posts.Count -ge $turns) "all $turns turns produced provider requests" "requests=$($posts.Count)"
Assert-True ($posts[-1].Body -match 'SUMMARY-MARK' -and $posts[-1].Body -notmatch '"turn 2"') 'after /compact the summary replaces old turns'
Assert-True ($script:LastAssistantReply -match 'answer 30' -and $script:LastAssistantReply -notmatch 'considering') 'thought deltas stay out of the assistant answer'
Assert-True ($script:LastToolOutputLabel -eq 'thoughts' -and $script:LastToolOutput -match 'considering answer 30') 'full thought text remains available to expand after streaming'
$failedTurnRequests = @($posts | Where-Object { $_.Body -match 'POISON-TURN' })
 $afterFailureRequests = @($posts | Where-Object { $_.Body -match '"turn 10"' })
Assert-True ($failedTurnRequests.Count -eq 1 -and $afterFailureRequests.Count -gt 0 -and $afterFailureRequests[0].Body -notmatch 'POISON-TURN') 'failed turn is sent once and rolled back before the next request' "matching requests=$($failedTurnRequests.Count)"
$sizesMaximum = if ($sizes.Count -gt 0) { [long](($sizes | Measure-Object -Maximum).Maximum) } else { 0 }
Assert-True ($sizesMaximum -lt 1MB) 'request size remains bounded through the soak' "max=$sizesMaximum bytes"
$savedSessionFiles = @(Get-ChildItem -LiteralPath (Join-Path $env:HOME '.gemma') -Recurse -File -ErrorAction SilentlyContinue)
$sessionLeaks = @($savedSessionFiles | Where-Object { [IO.File]::ReadAllText($_.FullName) -match 'CANARY-' })
Assert-True ($sessionLeaks.Count -eq 0) 'autosaved session files contain no synthetic credential canaries' (($sessionLeaks | ForEach-Object { $_.Name }) -join ',')
$sessionPath = Get-GemmaSessionFilePath -Name $script:ActiveSessionName
$persistedSession = if ([IO.File]::Exists($sessionPath)) { [IO.File]::ReadAllText($sessionPath) } else { '' }
Assert-True ($persistedSession -match 'answer 30') 'latest turn survives repeated atomic autosaves' "session exists=$([IO.File]::Exists($sessionPath)) bytes=$($persistedSession.Length)"
Assert-True ($mock.State.Errors.Count -eq 0) 'loopback mock completed without internal errors' ($mock.State.Errors -join '; ')
Stop-MockServer $mock
Complete-Suite
