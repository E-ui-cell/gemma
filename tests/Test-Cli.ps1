# End to end: real gemma.ps1 -p -> real Turn.ps1 -> loopback mock. No network.
. (Join-Path $PSScriptRoot 'lib/Harness.ps1')
$mock = Start-MockServer

function J($o) { ConvertTo-Json -InputObject $o -Depth 20 -Compress }
$word = [string]([char]0x041F) + [char]0x0440 + [char]0x0438 + [char]0x0432 + [char]0x0456 + [char]0x0442   # Ukrainian "Pryvit"
$rocket = [char]::ConvertFromUtf32(0x1F680)
$text = "$word END-MARK $rocket"

function New-NvidiaSse([string]$Content, [switch]$NoFinish) {
    $ev = @((J @{ id = 'c1'; choices = @(@{ index = 0; delta = @{ role = 'assistant'; content = $Content } }) }))
    if (-not $NoFinish) {
        $ev += J @{ id = 'c1'; choices = @(@{ index = 0; delta = @{}; finish_reason = 'stop' }) }
        $ev += '[DONE]'
    }
    return ConvertTo-SseChunks -Events $ev
}
function Run($label, $model) {
    $r = Invoke-GemmaPrompt -Prompt 'say the marker' -Model $model
    [void](Save-Artifact "$label.out.txt" $r.Output)
    $i = 0
    foreach ($q in $mock.State.Requests) { if ($q.Method -eq 'POST') { $i++; [void](Save-Artifact "$label.request$i.json" $q.Body) } }
    Assert-True (-not $r.TimedOut -and $r.ExitCode -eq 0) "$label : exits by itself, code 0" "timedOut=$($r.TimedOut) code=$($r.ExitCode)"
    $esc = @($mock.State.Requests | Where-Object { $_.Method -eq 'CONNECT' } | ForEach-Object { $_.Host })
    Assert-True ($esc.Count -eq 0) "$label : no request escaped the mock" ($esc -join ',')
    return $r
}
function Posts { @($mock.State.Requests | Where-Object { $_.Method -eq 'POST' }) }

Write-Host '[NVIDIA streaming]'
Add-MockReply $mock -Chunks (New-NvidiaSse $text)
$r = Run 'nvidia' 'nvidia:qwen/qwen4-35b-a3b'
$p = Posts
Assert-True ($p.Count -eq 1) 'exactly one POST' "count=$($p.Count)"
Assert-True ($p.Count -and $p[0].Host -eq 'integrate.api.nvidia.com' -and $p[0].Path -eq '/v1/chat/completions') 'correct provider URL'
Assert-True ($p.Count -and $p[0].Key -eq 'nvidia1') 'first key slot used' "key=$($p[0].Key)"
$body = if ($p.Count) { $p[0].Body | ConvertFrom-Json }
Assert-True ($body.model -eq 'qwen/qwen4-35b-a3b' -and @($body.messages)[-1].role -eq 'user') 'model and last user message'
Assert-True ($body.stream -eq $true -or $null -eq $body.stream_options) 'stream_options only when streaming'
Assert-True ($r.Output.Contains($text)) 'UTF-8 reply split mid-character is printed intact'
Assert-True ($r.Output -notmatch 'CANARY') 'no API key in console output'

Write-Host '[Persisted API key slot]'
$rotationDirectory = Join-Path $env:HOME '.gemma'
[void][IO.Directory]::CreateDirectory($rotationDirectory)
$rotationPath = Join-Path $rotationDirectory 'round-robin.json'
$rotationConfig = @{
    providers = @{
        nvidia = @('CANARY-nvidia2','CANARY-nvidia1')
    }
    indices = @{
        nvidia = 0
    }
}
[IO.File]::WriteAllText($rotationPath, (ConvertTo-Json -InputObject $rotationConfig -Depth 5), (New-Object System.Text.UTF8Encoding($false)))
Reset-Mock $mock
Add-MockReply $mock -Chunks (New-NvidiaSse 'PERSISTED-KEY-OK')
$r = Run 'persisted-key-slot' 'nvidia:qwen/qwen4-35b-a3b'
$p = Posts
Assert-True ($p.Count -eq 1 -and $p[0].Key -eq 'nvidia2') 'round-robin.json key list takes precedence over environment keys' "key=$(if ($p.Count) { $p[0].Key } else { 'none' })"
$savedRotation = Get-Content -LiteralPath $rotationPath -Raw -Encoding UTF8 | ConvertFrom-Json
Assert-True ([int]$savedRotation.indices.nvidia -eq 1) 'successful request persists the following key slot in shared config' "next=$($savedRotation.indices.nvidia)"
Assert-True (@($savedRotation.providers.nvidia).Count -eq 2 -and $savedRotation.providers.nvidia[0] -eq 'CANARY-nvidia2') 'rotation save preserves the configured key list'
Remove-Item -LiteralPath $rotationPath -Force

Write-Host '[NVIDIA key rotation]'
Reset-Mock $mock
Add-MockReply $mock -Status 401 -Body '{"error":{"message":"bad key","code":"invalid_api_key"}}'
Add-MockReply $mock -Chunks (New-NvidiaSse 'ROTATED-OK')
$r = Run 'rotation' 'nvidia:qwen/qwen4-35b-a3b'
$keys = @(Posts | ForEach-Object { $_.Key })
Assert-True (($keys -join ',') -eq 'nvidia1,nvidia2') '401 moves to the second key' "keys=$($keys -join ',')"
Assert-True ($r.Output.Contains('ROTATED-OK')) 'reply after rotation is shown'

Write-Host '[429 with Retry-After]'
Reset-Mock $mock
Add-MockReply $mock -Status 429 -Headers @{ 'Retry-After' = '1' } -Body '{"error":{"message":"slow down"}}'
Add-MockReply $mock -Chunks (New-NvidiaSse 'RETRIED-OK')
$r = Run 'retry429' 'nvidia:qwen/qwen4-35b-a3b'
Assert-True ($r.Output.Contains('RETRIED-OK') -and (Posts).Count -eq 2) '429 is retried once and succeeds' "posts=$((Posts).Count)"

Write-Host '[Tool round trip]'
Reset-Mock $mock
[IO.File]::WriteAllText((Join-Path $script:Sandbox 'work/note.txt'), 'FILE-CONTENT-MARK')
$call = @{ id = 'call_abc'; index = 0; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"note.txt"}' } }
Add-MockReply $mock -Chunks (ConvertTo-SseChunks -Events @(
        (J @{ choices = @(@{ index = 0; delta = @{ role = 'assistant'; tool_calls = @($call) } }) }),
        (J @{ choices = @(@{ index = 0; delta = @{}; finish_reason = 'tool_calls' }) }), '[DONE]'))
Add-MockReply $mock -Chunks (New-NvidiaSse 'TOOL-DONE')
$r = Run 'toolloop' 'nvidia:qwen/qwen4-35b-a3b'
$p = Posts
Assert-True ($p.Count -eq 2) 'tool call causes a second request' "count=$($p.Count)"
if ($p.Count -ge 2) {
    $msgs = @(($p[1].Body | ConvertFrom-Json).messages)
    $asst = @($msgs | Where-Object { $_.tool_calls })[-1]
    $tool = @($msgs | Where-Object { $_.role -eq 'tool' })[-1]
    Assert-True ($tool.tool_call_id -eq @($asst.tool_calls)[0].id) 'tool result id matches the call id'
    Assert-True ($tool.content -match 'FILE-CONTENT-MARK') 'tool result carries the file text'
}

Write-Host '[Truncated stream]'
Reset-Mock $mock
foreach ($i in 1..12) { Add-MockReply $mock -Chunks (New-NvidiaSse 'PARTIAL-ONLY' -NoFinish) }
$r = Run 'truncated' 'nvidia:qwen/qwen4-35b-a3b'
Assert-True ($r.Output -match 'ended without \[DONE\] or finish_reason') 'EOF without finish_reason/[DONE] is reported, not silently accepted'
Assert-True ((Posts).Count -le 4) 'truncated stream retries are bounded' "posts=$((Posts).Count)"
Assert-True ($r.ExitCode -ne 0) 'failed one-shot prompt returns a non-zero exit code' "code=$($r.ExitCode)" -KnownBug 'K1'

Write-Host '[OpenAI Responses, non-GPT chat, Gemini]'
Reset-Mock $mock
Add-MockReply $mock -Chunks (ConvertTo-SseChunks -Events @(
        (J @{ type = 'response.reasoning_summary_text.delta'; output_index = 0; summary_index = 0; delta = 'LUNA-THOUGHT-PRIVATE' }),
        (J @{ type = 'response.output_text.delta'; output_index = 0; content_index = 0; delta = 'LUNA-OK' }),
        (J @{ type = 'response.completed'; response = @{ id = 'r1'; status = 'completed'; output = @(@{ type = 'message'; role = 'assistant'; content = @(@{ type = 'output_text'; text = 'LUNA-OK' }) }); usage = @{ input_tokens = 1; output_tokens = 1 } } })))
$r = Run 'responses' 'openai:gpt-6-luna'
$p = Posts
Assert-True ($p.Count -ge 1 -and $p[0].Host -eq 'api.openai.com' -and $p[0].Path -eq '/v1/responses') 'gpt-6-luna uses /v1/responses'
Assert-True ($r.Output.Contains('LUNA-OK')) 'Responses stream text is shown'
Assert-True ($r.Output -notmatch 'LUNA-THOUGHT-PRIVATE') 'one-shot output does not leak folded thoughts'
if ($p.Count) { $b = $p[0].Body | ConvertFrom-Json; Assert-True ($null -ne $b.input -and $null -eq $b.messages) 'Responses body uses input, not messages' }

Reset-Mock $mock
Add-MockReply $mock -Chunks (ConvertTo-SseChunks -Events @((J @{ candidates = @(@{ content = @{ role = 'model'; parts = @(@{ text = 'GEMINI-THOUGHT-PRIVATE'; thought = $true }, @{ text = 'GEMINI-OK' }) }; finishReason = 'STOP' }) })))
$r = Run 'gemini' 'gemini:gemini-3-flash-preview'
$p = Posts
Assert-True ($p.Count -ge 1 -and $p[0].Host -eq 'generativelanguage.googleapis.com' -and $p[0].Key -eq 'gemini1') 'gemini host and key'
Assert-True ($r.Output.Contains('GEMINI-OK')) 'gemini stream text is shown'
Assert-True ($r.Output -notmatch 'GEMINI-THOUGHT-PRIVATE') 'one-shot output does not leak folded Gemini thoughts'

Write-Host '[Antigravity]'
Reset-Mock $mock
$tokenDir = Join-Path $env:HOME '.gemini/antigravity-cli'
[void][IO.Directory]::CreateDirectory($tokenDir)
[IO.File]::WriteAllText((Join-Path $tokenDir 'antigravity-oauth-token'), (J @{ token = @{ access_token = 'CANARY-agtoken'; refresh_token = 'CANARY-agrefresh'; expiry = [DateTimeOffset]::UtcNow.AddHours(1).ToString('o') } }))
Add-MockReply $mock -Body '{"cloudaicompanionProject":"test-project"}'
Add-MockReply $mock -Chunks (ConvertTo-SseChunks -Events @((J @{ response = @{ candidates = @(@{ content = @{ role = 'model'; parts = @(@{ text = 'AG-OK' }) }; finishReason = 'STOP' }) } })))
$r = Run 'antigravity' 'antigravity:gemini-3.1-flash-lite'
if ($PSVersionTable.PSEdition -eq 'Core') {
    Assert-True ($r.Output -notmatch 'format of value') 'antigravity project lookup works on PowerShell 7' '' -KnownBug 'K2'
    Skip-Test 'antigravity envelope and stream' 'blocked by K2 on PowerShell 7; runs on 5.1'
} else {
    $gen = @(Posts | Where-Object { $_.Path -match 'GenerateContent' })
    Assert-True ($gen.Count -ge 1 -and $gen[0].Host -eq 'daily-cloudcode-pa.googleapis.com') 'antigravity host'
    if ($gen.Count) {
        $env2 = $gen[0].Body | ConvertFrom-Json
        Assert-True ($env2.project -eq 'test-project' -and $null -ne $env2.request.contents -and $null -eq $env2.request.safetySettings) 'envelope shape: project + request.contents, no safetySettings'
    }
    Assert-True ($r.Output.Contains('AG-OK')) 'antigravity stream text is shown'
}

Assert-True ($mock.State.Errors.Count -eq 0) 'mock server had no internal errors' ($mock.State.Errors -join '; ')
Stop-MockServer $mock
Complete-Suite
