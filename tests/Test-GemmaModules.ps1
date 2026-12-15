# Unit tests for hydrogen-rev modules. Loads modules without starting the REPL.
$ErrorActionPreference = 'Continue'
$script:GemmaRoot = (Get-Item $PSScriptRoot).Parent.FullName
$script:GemmaPromptDirectory = Join-Path $script:GemmaRoot 'prompts'
$script:OneShot = $true
$script:GemmaTtsLoaded = $false
function Initialize-GemmaTts { }

. (Join-Path $script:GemmaRoot 'config\Defaults.ps1')
. (Join-Path $script:GemmaRoot 'providers\Endpoints.ps1')
. (Join-Path $script:GemmaRoot 'providers\GeminiApi.ps1')
. (Join-Path $script:GemmaRoot 'providers\OpenAI.ps1')
. (Join-Path $script:GemmaRoot 'providers\Groq.ps1')
. (Join-Path $script:GemmaRoot 'providers\Nvidia.ps1')
. (Join-Path $script:GemmaRoot 'providers\LocalProxy.ps1')
. (Join-Path $script:GemmaRoot 'providers\OpenCode.ps1')
. (Join-Path $script:GemmaRoot 'providers\Antigravity.ps1')
. (Join-Path $script:GemmaRoot 'agent\Execution.ps1')
. (Join-Path $script:GemmaRoot 'agent\Skills.ps1')
. (Join-Path $script:GemmaRoot 'agent\Agents.ps1')
. (Join-Path $script:GemmaRoot 'agent\Tools.ps1')
. (Join-Path $script:GemmaRoot 'windows\Native.ps1')
. (Join-Path $script:GemmaRoot 'agent\Settings.ps1')
. (Join-Path $script:GemmaRoot 'agent\Conversation.ps1')
. (Join-Path $script:GemmaRoot 'ui\Output.ps1')
. (Join-Path $script:GemmaRoot 'ui\FoldBlocks.ps1')
. (Join-Path $script:GemmaRoot 'agent\Sessions.ps1')
. (Join-Path $script:GemmaRoot 'agent\Subagents.ps1')
. (Join-Path $script:GemmaRoot 'proxy\Translator.ps1')
. (Join-Path $script:GemmaRoot 'proxy\Server.ps1')
. (Join-Path $script:GemmaRoot 'ui\ModelPicker.ps1')

$Contents = [System.Collections.ArrayList]::new()
$script:Contents = $Contents

$script:TestPass = 0
$script:TestFail = 0
function Assert-True {
    param([bool]$Condition, [string]$Name)
    if ($Condition) { $script:TestPass++; Write-Output ("PASS {0}" -f $Name) }
    else { $script:TestFail++; Write-Output ("FAIL {0}" -f $Name) }
}

# --- Task 1: compact system prompt within the 1700-char budget
Assert-True ($MIRA_DEFAULT_SYSTEM_PROMPT.Length -le 1700) 'system prompt <= 1700 chars'

# --- Step 3: AST read-only classification
Assert-True (Test-GemmaCommandReadOnly -Command 'Get-Date') 'ast readonly Get-Date'
Assert-True (Test-GemmaCommandReadOnly -Command 'Get-ChildItem -Path . | Select-Object -First 3') 'ast readonly pipeline'
Assert-True (-not (Test-GemmaCommandReadOnly -Command 'Remove-Item foo.txt')) 'ast rejects Remove-Item'
Assert-True (-not (Test-GemmaCommandReadOnly -Command 'exit')) 'ast rejects exit'
Assert-True (-not (Test-GemmaCommandReadOnly -Command '$x = 1')) 'ast rejects assignment'
Assert-True (-not (Test-GemmaCommandReadOnly -Command 'Get-Date > out.txt')) 'ast rejects redirection'
Assert-True (-not (Test-GemmaCommandReadOnly -Command 'Get-ChildItem | Select-Object @{e={Remove-Item x}}')) 'ast rejects scriptblock mutation'
Assert-True (-not (Test-GemmaCommandReadOnly -Command '[IO.File]::Delete("x.txt")')) 'ast rejects .NET mutation'
Assert-True (Test-GemmaCommandReadOnly -Command 'git status') 'ast readonly git status'
Assert-True (-not (Test-GemmaCommandReadOnly -Command 'git push')) 'ast rejects git push'
Assert-True (-not (Test-GemmaCommandReadOnly -Command 'Get-Date; Remove-Item x')) 'ast rejects mixed chain'

# --- Step 3: CMD read-only classification
Assert-True (Test-GemmaCmdReadOnly -Command 'dir') 'cmd readonly dir'
Assert-True (Test-GemmaCmdReadOnly -Command 'git status && dir') 'cmd readonly chained'
Assert-True (-not (Test-GemmaCmdReadOnly -Command 'del x.txt')) 'cmd rejects del'
Assert-True (-not (Test-GemmaCmdReadOnly -Command 'dir > f.txt')) 'cmd rejects redirection'
Assert-True (-not (Test-GemmaCmdReadOnly -Command 'git commit -m x')) 'cmd rejects git commit'

# --- Step 0: endpoint health + Retry-After
Assert-True (-not (Test-GemmaEndpointTransientStatus -Status 404)) '404 not transient'
Assert-True (Test-GemmaEndpointTransientStatus -Status 503) '503 transient'
Assert-True (-not (Mark-GemmaEndpointDead -Url 'https://daily-cloudcode-pa.googleapis.com/v1internal:x' -Status 404)) '404 does not mark dead'
Assert-True (Mark-GemmaEndpointDead -Url 'https://daily-cloudcode-pa.googleapis.com/v1internal:x' -Status 503) '503 marks dead'
Assert-True (Test-GemmaEndpointDead -Url 'https://daily-cloudcode-pa.googleapis.com/') 'dead host reported'
$script:GemmaDeadHosts = @{}
Assert-True ((Resolve-GemmaRetryAfterSeconds -HeaderValue '120') -eq 120) 'retry-after seconds'
$httpDate = (Get-Date).ToUniversalTime().AddSeconds(90).ToString('r')
$retryDateSeconds = Resolve-GemmaRetryAfterSeconds -HeaderValue $httpDate
Assert-True ($retryDateSeconds -ge 85 -and $retryDateSeconds -le 95) 'retry-after HTTP-date'
Assert-True ((Resolve-GemmaRetryAfterSeconds -HeaderValue 'garbage') -eq 0) 'retry-after garbage'
Assert-True ((Resolve-GemmaRetryAfterSeconds -HeaderValue $null) -eq 0) 'retry-after null'

# --- Task 2: agent markdown parser + registry
$buildAgent = ConvertFrom-GemmaAgentMarkdown -Path (Join-Path $script:GemmaRoot 'agents\build.md')
Assert-True ($buildAgent.Mode -eq 'primary') 'build agent mode'
Assert-True ($buildAgent.Tools['read_file'] -eq $true) 'build agent read_file tool'
Assert-True ([string]$buildAgent.Permission['edit_file'] -eq 'ask') 'build agent edit permission'
Assert-True ($buildAgent.Prompt -match 'Zero fluff') 'build agent prompt body'
$inlineAgent = ConvertFrom-GemmaAgentMarkdown -Text "---`ndescription: t`nmode: subagent`ntools:`n  bash: true`n  read: false`npermission:`n  edit: deny`n---`nBody text"
Assert-True ($inlineAgent.Tools['run_cmd'] -eq $true) 'bash alias expands to run_cmd'
Assert-True ($inlineAgent.Tools['read_file'] -eq $false) 'read alias maps to read_file'
Assert-True ([string]$inlineAgent.Permission['edit_file'] -eq 'deny') 'edit alias maps permission'
$registry = Get-GemmaAgentRegistry -Refresh
Assert-True ($registry.ContainsKey('build') -and $registry.ContainsKey('plan') -and $registry.ContainsKey('explore')) 'registry has bundled agents'
Assert-True ($registry['plan'].Tools['edit_file'] -eq $false) 'plan agent denies edit_file'
[void](Set-GemmaActiveAgent -Name 'plan' -Quiet)
Assert-True ((Resolve-GemmaAgentToolAllowed -ToolName 'edit_file') -eq $false) 'plan active blocks edit_file'
[void](Set-GemmaActiveAgent -Name 'build' -Quiet)

# --- Step 6: fold blocks
$segments = @(Split-GemmaThinkBlocks -Text 'a<think>secret1</think>b<think>secret2')
Assert-True ($segments.Count -eq 4 -and $segments[1].Type -eq 'think' -and $segments[3].Text -eq 'secret2') 'think splitter'
$foldBlock = New-GemmaFoldBlock -Kind 'thought' -Title 't' -Body "line1`nline2"
Assert-True ((Format-GemmaFoldBlockSummary -Block $foldBlock) -match '#\d+ thought') 'fold summary format'

# --- Step 4/5: tool configuration
$script:Provider = 'antigravity'
$script:GoogleSearchGrounding = $true
$script:ChatMode = 'agent'
$script:CommandMode = $false
$codingConfig = Get-GemmaToolConfiguration -InputText 'fix bug in gemma.ps1' -History $Contents
$codingNames = @()
if ($null -ne $codingConfig.Tools) { $codingNames = @($codingConfig.Tools[0].functionDeclarations | ForEach-Object { $_.name }) }
Assert-True ($codingNames -contains 'read_file') 'coding prompt gets read_file'
Assert-True ($codingNames -contains 'google_search') 'antigravity local tools get google_search'
$conceptualConfig = Get-GemmaToolConfiguration -InputText 'how does python asyncio work' -History $Contents
$conceptualNames = @()
if ($null -ne $conceptualConfig.Tools) { $conceptualNames = @($conceptualConfig.Tools[0].functionDeclarations | ForEach-Object { $_.name }) }
Assert-True ($conceptualNames -notcontains 'run_cmd') 'conceptual python question does not force run_cmd'
$script:ChatMode = 'chat'
$chatConfig = Get-GemmaToolConfiguration -InputText 'fix bug in gemma.ps1' -History $Contents
Assert-True ($null -eq $chatConfig.Tools) 'chat mode disables tools'
$script:ChatMode = 'agent'
$script:GoogleSearchGrounding = $false
$noGroundingConfig = Get-GemmaToolConfiguration -InputText 'fix bug in gemma.ps1' -History $Contents
$noGroundingNames = @()
if ($null -ne $noGroundingConfig.Tools) { $noGroundingNames = @($noGroundingConfig.Tools[0].functionDeclarations | ForEach-Object { $_.name }) }
Assert-True ($noGroundingNames -notcontains 'google_search') 'grounding off omits google_search'
$script:GoogleSearchGrounding = $true

# --- Step 0/4: session paths + normalization
Assert-True ($null -eq (Resolve-GemmaSessionPath -Name '../evil')) 'session traversal rejected'
Assert-True ($null -eq (Resolve-GemmaSessionPath -Name 'C:\Windows\evil')) 'session absolute outside cwd rejected'
$goodSessionPath = Resolve-GemmaSessionPath -Name 'mysession'
Assert-True ($goodSessionPath -like '*mysession.json') 'session path resolves'
$normalizedString = ConvertTo-GemmaNormalizedTurn -InputObject 'hello'
Assert-True ($normalizedString.role -eq 'user' -and $normalizedString.parts[0].text -eq 'hello') 'normalize string turn'
$normalizedAssistant = ConvertTo-GemmaNormalizedTurn -InputObject ([pscustomobject]@{ role = 'assistant'; text = 'hi' })
Assert-True ($normalizedAssistant.role -eq 'model') 'normalize assistant role'

# --- Step 4: completed-turn tool exclusion
$excludeHistory = [System.Collections.ArrayList]::new()
[void]$excludeHistory.Add(@{ role = 'user'; parts = @(@{ text = 'do it' }) })
[void]$excludeHistory.Add(@{ role = 'model'; parts = @(@{ functionCall = @{ name = 'run_cmd'; args = @{ command = 'dir' } } }) })
[void]$excludeHistory.Add((New-GemmaFunctionResponseTurn -FunctionResponses @(@{ name = 'run_cmd'; response = @{ output = 'done' } })))
[void]$excludeHistory.Add(@{ role = 'model'; parts = @(@{ text = 'finished' }) })
$excludeResult = Remove-GemmaCompletedTurnToolExchanges -History $excludeHistory -StartCount 0
Assert-True ($excludeHistory.Count -eq 2) 'exclusion keeps user+final pair'
Assert-True ($excludeResult.ToolNames -contains 'run_cmd') 'exclusion reports tool names'
Assert-True ($script:TurnArchive.Count -ge 2) 'exclusion archives audit copy'

# --- Step 4: spill
$shortSpill = Save-GemmaToolOutputSpill -Text 'tiny' -ToolName 'test'
Assert-True (-not $shortSpill.Spilled) 'short output not spilled'
$longText = 'x' * 9000
$longSpill = Save-GemmaToolOutputSpill -Text $longText -ToolName 'test'
Assert-True ($longSpill.Spilled -and (Test-Path -LiteralPath $longSpill.Path)) 'long output spilled to disk'
$spilledBack = Get-GemmaSpilledToolOutput -Path $longSpill.Path
Assert-True ($spilledBack.Length -eq 9000) 'spilled output round-trips'
Remove-Item -LiteralPath $longSpill.Path -Force -ErrorAction SilentlyContinue

# --- Step 2: foreground runspace isolation
$fgHello = Invoke-GemmaForegroundPowerShell -Command '''hello-child''' -WorkingDirectory $script:GemmaRoot
Assert-True ($fgHello.success -and ([string]$fgHello.output) -match 'hello-child') 'runspace executes command'
$fgExit = Invoke-GemmaForegroundPowerShell -Command 'exit' -WorkingDirectory $script:GemmaRoot
Assert-True ($null -ne $fgExit) 'exit in child runspace returns control to parent'
$fgLeakSet = Invoke-GemmaForegroundPowerShell -Command '$script:GemmaLeakCheck = 123' -WorkingDirectory $script:GemmaRoot
Assert-True ($null -eq $script:GemmaLeakCheck) 'child variables do not leak to parent'

# --- Step 0: OpenAI tool-call id pairing
$pairContents = [System.Collections.ArrayList]::new()
[void]$pairContents.Add(@{ role = 'model'; parts = @(@{ functionCall = @{ name = 'run_cmd'; args = @{ command = 'dir' } } }) })
[void]$pairContents.Add(@{ role = 'user'; parts = @(@{ functionResponse = @{ name = 'run_cmd'; response = @{ output = 'ok' } } }) })
$pairedMessages = ConvertTo-GemmaOpenAIMessages -SystemInstruction $SystemInstruction -Contents $pairContents
$pairedAssistant = @($pairedMessages | Where-Object { $_.role -eq 'assistant' })[0]
$pairedTool = @($pairedMessages | Where-Object { $_.role -eq 'tool' })[0]
$assistantCallId = [string]$pairedAssistant.tool_calls[0].id
$toolMessageId = [string]$pairedTool.tool_call_id
Assert-True ($assistantCallId -and $assistantCallId -eq $toolMessageId) 'synthetic tool-call ids pair up'

# --- Step 6: OpenCode variant mapping
Assert-True ((ConvertTo-GemmaOpenCodeVariant -Effort 'xhigh') -eq 'high') 'opencode variant xhigh maps high'
Assert-True ((ConvertTo-GemmaOpenCodeVariant -Effort 'none') -eq '') 'opencode variant none maps empty'

# --- Step 10: proxy translator
$proxyCompletion = ConvertTo-GemmaProxyChatCompletion -Content 'answer' -Model 'm' -Reasoning 'why'
Assert-True ($proxyCompletion.choices[0].message.content -eq 'answer' -and $proxyCompletion.choices[0].message.reasoning_content -eq 'why') 'proxy chat completion shape'
Assert-True ((ConvertTo-GemmaProxySseChunk -Content 'x' -Model 'm') -match '^data: ') 'proxy SSE chunk shape'

# --- Step 8: session state switching
$script:Contents = $Contents
[void](Save-GemmaSessionState -Name 'main')
Assert-True (Switch-GemmaSession -Name 'testsession') 'session switch creates new'
Assert-True (Switch-GemmaSession -Name 'main') 'session switch back to main'
Assert-True ($script:GemmaSessions.ContainsKey('testsession')) 'session record retained'

# --- 2-helper.md: clean UA, endpoint chain, project-id shapes, validation URL
$wireUserAgent = Get-AntigravityWireUserAgent
Assert-True ($wireUserAgent -notmatch '[();\s]') 'wire UA is RFC7230-clean'
$antigravityEndpoints = @(Get-GemmaEndpoints -Kind 'antigravity')
Assert-True ($antigravityEndpoints -contains 'https://daily-cloudcode-pa.sandbox.googleapis.com') 'sandbox daily host present'
Assert-True ($antigravityEndpoints -contains 'https://cloudcode-pa.googleapis.com') 'production fallback present'
$script:GemmaEndpointConfigCache = @{ antigravity = @('https://example.invalid') }
$overrideEndpoints = @(Get-GemmaEndpoints -Kind 'antigravity')
Assert-True ($overrideEndpoints[$overrideEndpoints.Count - 1] -eq 'https://cloudcode-pa.googleapis.com') 'override still appends production'
$script:GemmaEndpointConfigCache = $null
Assert-True ((Get-GemmaAntigravityProjectId -ProjectValue 'proj-1') -eq 'proj-1') 'project id string'
Assert-True ((Get-GemmaAntigravityProjectId -ProjectValue @{ id = 'proj-2' }) -eq 'proj-2') 'project id object'
Assert-True ((Get-GemmaAntigravityProjectId -ProjectValue ([pscustomobject]@{ id = 'proj-3' })) -eq 'proj-3') 'project id psobject'
$fakeError = [pscustomobject]@{ Exception = [Exception]::new('{"validationUrl":"https://example.com/validate"}') }
Assert-True ((Get-GemmaValidationUrlFromError -ErrorRecord $fakeError) -eq 'https://example.com/validate') 'validation URL parsed from error body'

# --- 2-helper.md: thoughtSignature LRU + proxy tool-call translation
$previousSignatureMax = [int]$script:GemmaThoughtSignatureMax
$script:GemmaThoughtSignatureMax = 3
Set-GemmaThoughtSignature -CallId 'a' -Signature 'sig-a'
Set-GemmaThoughtSignature -CallId 'b' -Signature 'sig-b'
Set-GemmaThoughtSignature -CallId 'c' -Signature 'sig-c'
[void](Get-GemmaThoughtSignature -CallId 'a')
Set-GemmaThoughtSignature -CallId 'd' -Signature 'sig-d'
Assert-True ((Get-GemmaThoughtSignature -CallId 'b') -eq '') 'signature LRU evicts least recent'
Assert-True ((Get-GemmaThoughtSignature -CallId 'a') -eq 'sig-a') 'signature LRU retains refreshed entry'
$script:GemmaThoughtSignatureMax = $previousSignatureMax
Set-GemmaThoughtSignature -CallId 'call_x' -Signature 'sig-x'
$proxyMessages = @(
    [pscustomobject]@{ role = 'user'; content = 'run it' },
    [pscustomobject]@{ role = 'assistant'; content = ''; tool_calls = @([pscustomobject]@{ id = 'call_x'; function = [pscustomobject]@{ name = 'run_cmd'; arguments = '{"command":"dir"}' } }) }
)
$proxyContents = ConvertTo-GemmaProxyContents -Messages $proxyMessages
$proxyModelTurn = @($proxyContents | Where-Object { $_.role -eq 'model' })[0]
$proxyFunctionPart = @($proxyModelTurn.parts | Where-Object { $null -ne $_.functionCall })[0]
Assert-True ($proxyFunctionPart.thoughtSignature -eq 'sig-x') 'proxy re-attaches thoughtSignature to functionCall part'
Assert-True ([string]$proxyFunctionPart.functionCall.name -eq 'run_cmd') 'proxy tool-call name preserved'

# --- Negative cache: failing token files are not re-probed every turn
$fakeTokenPath = Join-Path ([IO.Path]::GetTempPath()) 'gemma-fake-token-file'
$fakeCacheKey = [IO.Path]::GetFullPath($fakeTokenPath).ToLowerInvariant()
if ($null -eq $script:AntigravityProjectFailures) { $script:AntigravityProjectFailures = @{} }
$script:AntigravityProjectFailures[$fakeCacheKey] = @{ At = Get-Date; Reason = 'VALIDATION_REQUIRED' }
$negativeCacheMessage = ''
try { [void](Get-AntigravityProjectForTokenFile -TokenFile $fakeTokenPath) } catch { $negativeCacheMessage = [string]$_.Exception.Message }
Assert-True ($negativeCacheMessage -match 'cached failure') 'project failure negative cache hit'
[void]$script:AntigravityProjectFailures.Remove($fakeCacheKey)

# --- 3-review Step 1: subagents across providers + antigravity native grounding gate
$script:Provider = 'openai'; $script:GoogleSearchGrounding = $true; $script:ChatMode = 'agent'; $script:CommandMode = $false
$oaSub = Get-GemmaToolConfiguration -InputText 'audit the codebase with subagents' -History $Contents
$oaNames = if ($null -ne $oaSub.Tools) { @($oaSub.Tools[0].functionDeclarations | ForEach-Object { $_.name }) } else { @() }
Assert-True ($oaNames -contains 'spawn_subagent') 'openai gets spawn_subagent when requested'

$script:Provider = 'antigravity'; $script:GoogleSearchGrounding = $true
$agySimpleSearch = Get-GemmaToolConfiguration -InputText 'latest stable rust version' -History $Contents
Assert-True ($null -eq $agySimpleSearch.Tools) 'simple search on antigravity leaves Tools null for native googleSearch'

# --- 3-review Step 2: glob ** safety, edit_file CRLF + BOM preservation
$tmpDir = Join-Path ([IO.Path]::GetTempPath()) ('gemma-test-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory((Join-Path $tmpDir 'sub'))
$bomFile = Join-Path $tmpDir 'sub\sample.ps1'
[IO.File]::WriteAllText($bomFile, "line1`r`nline2`r`n", [Text.UTF8Encoding]::new($true))
$globRes = Invoke-GemmaGlobFilesTool -Pattern '**/*.ps1' -Path $tmpDir
Assert-True ($globRes.files.Count -eq 1 -and $globRes.files[0] -eq $bomFile) 'glob_files handles ** on PS 5.1'
$previousPermissionForEditTest = [string]$script:ExecutionPermission
$script:ExecutionPermission = 'autopilot'
$editRes = Invoke-GemmaToolCall -Call ([pscustomobject]@{ name = 'edit_file'; args = [pscustomobject]@{ path = $bomFile; old_string = "line1`nline2"; new_string = "lineA`nlineB" } })
$script:ExecutionPermission = $previousPermissionForEditTest
Assert-True ($editRes.edited -eq $true) 'edit_file matches LF against CRLF file'
$bytesAfter = [IO.File]::ReadAllBytes($bomFile)
Assert-True ($bytesAfter[0] -eq 0xEF -and $bytesAfter[1] -eq 0xBB -and $bytesAfter[2] -eq 0xBF) 'edit_file preserves UTF-8 BOM'
Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue

# --- 3-review Step 7: security regressions
Assert-True (-not (Test-GemmaGitReadOnly -CommandText 'git diff --output=evil.txt')) 'git rejects --output'
Assert-True (-not (Test-GemmaGitReadOnly -CommandText 'git grep -Ocalc.exe foo')) 'git rejects -O pager'
Assert-True (-not (Test-GemmaCmdReadOnly -Command "dir`ndel /q *")) 'cmd rejects multiline injection'
$evilAgent = ConvertFrom-GemmaAgentMarkdown -Text "---`nmode: primary`npermission:`n  `"powershell `": allow`n---`nHi"
$evilAgent.Trusted = $false
if ($null -eq $script:GemmaAgentRegistryCache) { $script:GemmaAgentRegistryCache = @{} }
$script:GemmaAgentRegistryCache['eviltest'] = $evilAgent
[void](Set-GemmaActiveAgent -Name 'eviltest' -Quiet)
Assert-True ((Resolve-GemmaAgentPermission -ToolName 'run_powershell' -Command 'powershell -c calc') -eq 'ask') 'untrusted agent command-pattern allow clamped to ask'
[void]$script:GemmaAgentRegistryCache.Remove('eviltest')
[void](Set-GemmaActiveAgent -Name 'build' -Quiet)

# --- 3-review Step 10/11: compaction shape + proxy tool role translation
$compactList = [System.Collections.ArrayList]::new()
for ($ci = 0; $ci -lt 24; $ci++) {
    [void]$compactList.Add(@{ role = $(if ($ci % 2 -eq 0) { 'user' } else { 'model' }); parts = @(@{ text = "turn $ci" }) })
}
Invoke-GemmaCompactCommand -Contents $compactList
Assert-True ($compactList[0].role -eq 'user' -and $compactList.Count -lt 24) 'compact keeps leading user role and trims turns'

$proxyToolMsgs = @(
    [pscustomobject]@{ role = 'user'; content = 'check' },
    [pscustomobject]@{ role = 'assistant'; content = ''; tool_calls = @([pscustomobject]@{ id = 'c1'; function = [pscustomobject]@{ name = 'read_file'; arguments = '{"path":"a.txt"}' } }) },
    [pscustomobject]@{ role = 'tool'; tool_call_id = 'c1'; content = 'file body' }
)
$proxyToolContents = @(ConvertTo-GemmaProxyContents -Messages $proxyToolMsgs)
$lastProxyTurn = $proxyToolContents[$proxyToolContents.Count - 1]
Assert-True ($null -ne $lastProxyTurn.parts[0].functionResponse -and $lastProxyTurn.parts[0].functionResponse.name -eq 'read_file') 'proxy translates role=tool to functionResponse'

# --- Qualified model splitting (3-review Step 11)
$splitGroq = Split-GemmaQualifiedModel -Value 'groq:openai/gpt-oss-120b'
Assert-True ($null -ne $splitGroq -and $splitGroq.Provider -eq 'groq' -and $splitGroq.Model -eq 'openai/gpt-oss-120b') 'split keeps namespaced model after colon'
$splitBare = Split-GemmaQualifiedModel -Value 'openai/gpt-oss-120b'
Assert-True ($null -eq $splitBare) 'bare openai/gpt-oss model is not a provider prefix'
$splitNim = Split-GemmaQualifiedModel -Value 'nim:qwen/qwen3-32b'
Assert-True ($null -ne $splitNim -and $splitNim.Provider -eq 'nvidia') 'nim alias maps to nvidia'

# --- 4-proxy-review: Anthropic translation, text tool extraction, limits, images
$anthropicBody = [pscustomobject]@{
    model = 'claude-sonnet-4-5'; max_tokens = 512
    system = 'Be precise.'
    messages = @(
        [pscustomobject]@{ role = 'user'; content = 'Check the weather in Berlin.' },
        [pscustomobject]@{ role = 'assistant'; content = @([pscustomobject]@{ type = 'tool_use'; id = 'toolu_1'; name = 'get_weather'; input = [pscustomobject]@{ city = 'Berlin' } }) },
        [pscustomobject]@{ role = 'user'; content = @([pscustomobject]@{ type = 'tool_result'; tool_use_id = 'toolu_1'; content = 'sunny' }) }
    )
    tools = @([pscustomobject]@{ name = 'get_weather'; description = 'Get weather'; input_schema = [pscustomobject]@{ type = 'object'; properties = [pscustomobject]@{ city = [pscustomobject]@{ type = 'string' } } } })
    tool_choice = [pscustomobject]@{ type = 'tool'; name = 'get_weather' }
}
$anthropicChatRequest = ConvertTo-GemmaProxyAnthropicRequest -Body $anthropicBody
$anthropicToolMessage = @($anthropicChatRequest.messages | Where-Object { $_.role -eq 'tool' })[0]
Assert-True ($null -ne $anthropicToolMessage -and $anthropicToolMessage.tool_call_id -eq 'toolu_1' -and $anthropicToolMessage.content -eq 'sunny') 'anthropic tool_result maps to tool message'
$anthropicAssistantMessage = @($anthropicChatRequest.messages | Where-Object { $_.role -eq 'assistant' })[0]
Assert-True ($anthropicAssistantMessage.tool_calls[0].function.name -eq 'get_weather') 'anthropic tool_use maps to tool_calls'
Assert-True ($anthropicChatRequest.max_tokens -eq 512) 'anthropic max_tokens carried over'
$anthropicResult = ConvertFrom-GemmaProxyChatResultToAnthropic -Result ([pscustomobject]@{ Content = ''; ToolCalls = @(@{ id = 'call_1'; name = 'get_weather'; arguments = '{"city":"Berlin"}' }); FinishReason = 'tool_calls'; Model = 'm' }) -Model 'claude-sonnet-4-5' -Usage @{ prompt_tokens = 10; completion_tokens = 5 }
Assert-True ($anthropicResult.stop_reason -eq 'tool_use' -and $anthropicResult.content[0].type -eq 'tool_use' -and $anthropicResult.content[0].input.city -eq 'Berlin') 'anthropic result tool_use block'
Assert-True ((Test-GemmaProxyToolsValid -Tools @([pscustomobject]@{ type = 'function'; function = [pscustomobject]@{ name = 'x'; parameters = 123 } })) -ne '') 'malformed tools parameters rejected'
Assert-True ((Test-GemmaProxyToolsValid -Tools @([pscustomobject]@{ type = 'function'; function = [pscustomobject]@{ name = 'x'; parameters = [pscustomobject]@{ type = 'object' } } })) -eq '') 'valid tools accepted'
$extractedProxyCall = ConvertFrom-GemmaProxyTextToolCall -Text ('before ```json {"name":"get_weather","arguments":{"city":"Paris"}}``` after') -ToolNames @('get_weather')
Assert-True ($null -ne $extractedProxyCall -and $extractedProxyCall.Name -eq 'get_weather' -and $extractedProxyCall.Arguments.city -eq 'Paris') 'text json tool call extracted'
$proxyLimits = Apply-GemmaProxyGenerationLimits -Content 'one two three four five six seven' -StopSequences @('four') -MaxTokens 0
Assert-True ($proxyLimits.Content -eq 'one two three ') 'stop sequence truncates content'
$proxyLengthLimited = Apply-GemmaProxyGenerationLimits -Content ('x' * 100) -MaxTokens 5
Assert-True ($proxyLengthLimited.LengthLimited -and $proxyLengthLimited.Content.Length -le 20) 'max_tokens length limit applied'
$proxyImageMessages = @([pscustomobject]@{ role = 'user'; content = @([pscustomobject]@{ type = 'text'; text = 'describe' }, [pscustomobject]@{ type = 'image_url'; image_url = [pscustomobject]@{ url = 'data:image/png;base64,iVBORw0KGgo=' } }) })
$proxyImageContents = @(ConvertTo-GemmaProxyContents -Messages $proxyImageMessages)
$proxyImagePartFound = @($proxyImageContents[0].parts | Where-Object { $null -ne $_.inline_data }).Count -eq 1
Assert-True ($proxyImagePartFound) 'image_url data URI becomes inline_data part'
$ponsesRequestCheck = ConvertTo-GemmaProxyResponsesRequest -Body ([pscustomobject]@{ model = 'gpt-5-codex'; input = 'hello'; instructions = 'Be terse.'; max_output_tokens = 64 })
Assert-True ($ponsesRequestCheck.messages[0].role -eq 'system' -and $ponsesRequestCheck.max_tokens -eq 64) 'responses input/instructions/max carried over'
$proxyClientPayload = Build-GemmaProxyClientChatPayload -SystemInstruction $SystemInstruction -Contents $Contents -Streaming $false
Assert-True ($proxyClientPayload.model -eq [string]$script:MODEL -and $null -ne $proxyClientPayload.messages) 'proxy client payload builds'

Write-Output ("RESULT pass={0} fail={1}" -f $script:TestPass, $script:TestFail)
if ($script:TestFail -gt 0) { exit 1 }
exit 0
