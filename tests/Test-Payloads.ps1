# Request shapes. Builders in-process, plus /compact captured on the loopback mock.
. (Join-Path $PSScriptRoot 'lib/Harness.ps1')
foreach ($module in Get-GemmaModulePaths) { . $module }
$mock = Start-MockServer
try {
    $routedUrl = Resolve-GemmaRequestUrl -Url 'https://api.openai.com/v1/responses?case=payload'
    Assert-True ($routedUrl -eq ($mock.Url + '/api.openai.com/v1/responses?case=payload')) 'test endpoint routes the original host and path to loopback'
    $oldBase = $env:GEMMA_TEST_BASE_URL
    try {
        $env:GEMMA_TEST_BASE_URL = 'https://example.invalid'
        $rejectedRemoteBase = $false
        try { [void](Resolve-GemmaRequestUrl -Url 'https://api.openai.com/v1/responses') } catch { $rejectedRemoteBase = $true }
        Assert-True $rejectedRemoteBase 'test endpoint refuses non-loopback destinations'
    } finally { $env:GEMMA_TEST_BASE_URL = $oldBase }
} catch {
    Assert-True $false 'test endpoint route safety' $_.Exception.Message
}

$png = 'iVBORw0KGgo=' * 40
$history = New-Object System.Collections.ArrayList
[void]$history.Add(@{ role = 'user'; parts = @(@{ text = 'first question' }) })
[void]$history.Add(@{ role = 'model'; parts = @(@{ text = 'thinking'; thought = $true; thoughtSignature = 'SIG' }, @{ functionCall = @{ name = 'read_file'; args = @{ path = 'a' } } }, @{ functionCall = @{ name = 'read_file'; args = @{ path = 'b' } } }) })
[void]$history.Add(@{ role = 'user'; parts = @(@{ functionResponse = @{ name = 'read_file'; response = @{ output = ('A' * 20000) } } }, @{ functionResponse = @{ name = 'read_file'; response = @{ output = 'B' } } }) })
[void]$history.Add(@{ role = 'model'; parts = @(@{ text = 'done' }); openaiOutputItems = @(@{ type = 'message'; role = 'assistant'; content = @(@{ type = 'output_text'; text = 'done' }) }) })
[void]$history.Add(@{ role = 'user'; parts = @(@{ text = 'look at this' }, @{ inline_data = @{ mime_type = 'image/png'; data = $png } }) })
$system = @{ parts = @(@{ text = 'system' }) }
$before = ConvertTo-Json -InputObject $history -Depth 30 -Compress

function Test-Chat([string]$label, $payload) {
    $json = ConvertTo-Json -InputObject $payload -Depth 30
    [void](Save-Artifact "$label.json" $json)
    $b = $json | ConvertFrom-Json          # assert on what is serialized, not on hashtables
    $ids = @{}; $orphans = 0
    foreach ($m in @($b.messages)) {
        foreach ($c in @($m.tool_calls | Where-Object { $_ })) { $ids[[string]$c.id] = 1 + $ids[[string]$c.id] }
        if ($m.role -eq 'tool' -and -not $ids.ContainsKey([string]$m.tool_call_id)) { $orphans++ }
    }
    Assert-True ($ids.Count -eq 2 -and @($ids.Values | Where-Object { $_ -ne 1 }).Count -eq 0) "$label : parallel calls without ids get unique ids"
    Assert-True ($orphans -eq 0) "$label : every tool message matches a call"
    Assert-True ($json -notmatch 'System\.Management\.Automation|System\.Collections\.') "$label : no .NET type names serialized"
    Assert-True ($json -notmatch 'openaiOutputItems|thoughtSignature') "$label : provider-private fields stripped"
    return $b
}
$script:Provider = 'nvidia'; $script:MODEL = 'qwen/qwen4-35b-a3b'
[void](Test-Chat 'nvidia-vision-history' (Build-GemmaNvidiaChatPayload -SystemInstruction $system -Contents $history))
$script:Provider = 'openai'; $script:MODEL = 'gpt-4o'
$b = Test-Chat 'openai-chat' (Build-GemmaOpenAIChatPayload -SystemInstruction $system -Contents $history)
Assert-True ($b.reasoning_effort -eq 'none' -or $null -eq $b.temperature) 'openai-chat : no temperature with reasoning'
$script:MODEL = 'gpt-6-luna'
$json = ConvertTo-Json -InputObject (Build-GemmaOpenAIResponsesPayload -SystemInstruction $system -Contents $history) -Depth 30
[void](Save-Artifact 'openai-responses.json' $json)
$b = $json | ConvertFrom-Json
$calls = @($b.input | Where-Object { $_.type -eq 'function_call' } | ForEach-Object { $_.call_id })
$outs = @($b.input | Where-Object { $_.type -eq 'function_call_output' } | ForEach-Object { $_.call_id })
Assert-True ($calls.Count -eq 2 -and ($calls -join ',') -eq ($outs -join ',')) 'responses : call_id pairing' "calls=$($calls -join ',') outputs=$($outs -join ',')"
foreach ($provider in @('gemini', 'antigravity')) {
    $script:Provider = $provider; $script:MODEL = 'gemini-3-flash-preview'
    $json = ConvertTo-Json -InputObject (Build-GeminiPayload -SystemInstruction $system -Contents $history) -Depth 30
    [void](Save-Artifact "$provider.json" $json)
    $b = $json | ConvertFrom-Json
    Assert-True ($json -notmatch 'openaiOutputItems' -and $json -match 'thoughtSignature') "$provider : strips OpenAI items, keeps thoughtSignature"
    Assert-True (@($b.contents | Where-Object { $_.role -notin @('user', 'model') }).Count -eq 0) "$provider : roles are user/model"
}
Assert-True ((ConvertTo-Json -InputObject $history -Depth 30 -Compress) -ceq $before) 'building payloads does not mutate the conversation'

Write-Host '[/compact on the wire]'
function Invoke-CompactCase([string]$provider, [string]$model, [string]$wantHost, [string]$reply) {
    Reset-Mock $mock; Add-MockReply $mock -Body $reply
    $script:Provider = $provider; $script:MODEL = $model
    $h = New-Object System.Collections.ArrayList
    foreach ($i in 1..6) { [void]$h.Add(@{ role = 'user'; parts = @(@{ text = "q$i" }) }); [void]$h.Add(@{ role = 'model'; parts = @(@{ text = "a$i" }) }) }
    $changed = $false; $why = ''
    try { $changed = (Invoke-GemmaCompact -History $h -KeepRecentTurns 2).Changed } catch { $why = $_.Exception.Message }
    $req = @($mock.State.Requests | Where-Object { $_.Method -eq 'POST' })
    if ($req.Count) { [void](Save-Artifact "compact-$provider.json" $req[0].Body) }
    $knownHost = if ($provider -eq 'antigravity') { 'K6' } else { '' }
    $sentTo = if ($req.Count) { $req[0].Host } else { "nothing: $why" }
    Assert-True ($sentTo -eq $wantHost) "compact $provider : sent to $wantHost" "sent to $sentTo" -KnownBug $knownHost
    if ($provider -ne 'antigravity') { Assert-True $changed "compact $provider : history replaced by summary" $why }
    if ($provider -eq 'gemini' -and $req.Count) {
        $names = @(($req[0].Body | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $_.Name })
        Assert-True (-not ($names -contains 'stream' -or $names -contains 'max_tokens')) 'compact gemini : only Gemini API fields' "fields=$($names -join ',')" -KnownBug 'K7'
    }
}
$chat = '{"choices":[{"message":{"role":"assistant","content":"SUMMARY"}}]}'
$gem = '{"candidates":[{"content":{"parts":[{"text":"SUMMARY"}]}}]}'
Invoke-CompactCase 'nvidia' 'qwen/qwen4-35b-a3b' 'integrate.api.nvidia.com' $chat
Invoke-CompactCase 'openai' 'gpt-4o' 'api.openai.com' $chat
Invoke-CompactCase 'gemini' 'gemini-3-flash-preview' 'generativelanguage.googleapis.com' $gem
Invoke-CompactCase 'antigravity' 'gemini-3.1-flash-lite' 'daily-cloudcode-pa.googleapis.com' $gem

Stop-MockServer $mock
Complete-Suite
