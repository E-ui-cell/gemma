#requires -Version 5.1
# Test-FixPass.ps1 - regression suite for the payload-integrity fix pass.
# Runs on Windows PowerShell 5.1 (primary) and PowerShell 7+ (CI/Linux).
# Usage:  pwsh -NoProfile -File tests/Test-FixPass.ps1  (or right-click > Run with PowerShell)
param(
    [string]$GemmaRoot = (Split-Path -Parent $PSScriptRoot)
)

$ErrorActionPreference = 'Stop'
$script:FailCount = 0
$script:PassCount = 0

function Assert-True {
    param([bool]$Condition, [string]$Name, [string]$Detail = '')
    if ($Condition) {
        $script:PassCount++
        Write-Host ("  PASS  {0}" -f $Name) -ForegroundColor Green
    } else {
        $script:FailCount++
        Write-Host ("  FAIL  {0} {1}" -f $Name, $Detail) -ForegroundColor Red
    }
}

Write-Host ("GEMMA fix-pass regression suite") -ForegroundColor Cyan
Write-Host ("Engine: PowerShell {0} on {1}" -f $PSVersionTable.PSVersion, [System.Environment]::OSVersion.VersionString) -ForegroundColor DarkGray
Write-Host ("Root:   {0}" -f $GemmaRoot) -ForegroundColor DarkGray
Write-Host ""

# ---------------------------------------------------------------------------
# S1 - syntax parse of every .ps1 in the tree (repo's own Test-ScriptSyntax
#      technique, minus the 5.1-only guard so CI engines can run it too).
# ---------------------------------------------------------------------------
Write-Host "[S1] Parse all .ps1 files" -ForegroundColor Cyan
$parseErrors = @()
foreach ($file in @(Get-ChildItem -LiteralPath $GemmaRoot -Filter '*.ps1' -File -Recurse | Sort-Object FullName)) {
    $tokens = $null
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
    foreach ($err in @($errors)) {
        $rel = $file.FullName.Substring($GemmaRoot.Length).TrimStart('\', '/')
        $parseErrors += ("{0}:{1}:{2} {3}" -f $rel, $err.Extent.StartLineNumber, $err.Extent.StartColumnNumber, $err.Message)
    }
}
Assert-True ($parseErrors.Count -eq 0) ("parse clean ({0} files)" -f @(Get-ChildItem -LiteralPath $GemmaRoot -Filter '*.ps1' -File -Recurse).Count) ($parseErrors -join ' | ')

# ---------------------------------------------------------------------------
# S2 - load every module in the exact gemma.ps1 order (same dependency
#      contract an interactive launch uses).
# ---------------------------------------------------------------------------
Write-Host "[S2] Module load in gemma.ps1 order" -ForegroundColor Cyan
$moduleOrder = @(
    'config/Cli.ps1', 'config/Defaults.ps1',
    'providers/Endpoints.ps1', 'providers/GeminiApi.ps1', 'providers/OpenAI.ps1',
    'providers/Groq.ps1', 'providers/Nvidia.ps1', 'providers/LocalProxy.ps1',
    'providers/OpenCode.ps1', 'providers/Antigravity.ps1', 'ui/ModelPicker.ps1',
    'agent/Execution.ps1', 'agent/Skills.ps1', 'agent/Agents.ps1', 'agent/Tools.ps1',
    'windows/Native.ps1', 'agent/Settings.ps1', 'agent/Conversation.ps1',
    'ui/Theme.ps1', 'ui/Output.ps1', 'ui/FoldBlocks.ps1', 'agent/Sessions.ps1',
    'agent/Subagents.ps1', 'proxy/Translator.ps1', 'proxy/Server.ps1',
    'ui/Tui.ps1', 'ui/LineEditor.ps1', 'agent/ChatLoop.ps1'
)
$loadErrors = @()
foreach ($rel in $moduleOrder) {
    $path = Join-Path $GemmaRoot $rel
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        $loadErrors += ("missing: " + $rel)
        continue
    }
    try { . $path } catch { $loadErrors += ("{0}: {1}" -f $rel, $_.Exception.Message) }
}
Assert-True ($loadErrors.Count -eq 0) ("all {0} modules load" -f $moduleOrder.Count) ($loadErrors -join ' | ')
foreach ($fn in @('Get-GemmaToolConfiguration', 'Build-GemmaNvidiaChatPayload', 'Build-GeminiPayload', 'Start-GemmaChatLoop')) {
    Assert-True ($null -ne (Get-Command $fn -ErrorAction SilentlyContinue)) ("function present: {0}" -f $fn)
}

# ---------------------------------------------------------------------------
# S2b - confirmed review regressions: elevated tool routing, fallback call IDs,
#       and Antigravity request signatures.
# ---------------------------------------------------------------------------
Write-Host "[S2b] Review regression checks" -ForegroundColor Cyan
$powerShellToolCommand = Get-Command Invoke-GemmaPowerShellTool -ErrorAction SilentlyContinue
Assert-True ($null -ne $powerShellToolCommand -and $powerShellToolCommand.Parameters.ContainsKey('Elevated')) "run_powershell accepts the elevated argument"
$savedPermissionState = @{
    ExecutionPermission = $script:ExecutionPermission
    ChatMode = $script:ChatMode
    GemmaNoInteractivePrompts = $script:GemmaNoInteractivePrompts
    ApprovedCommandPatterns = $script:ApprovedCommandPatterns
}
$savedPermissionFunctions = @{
    ReadOnly = (Get-Item Function:\Test-GemmaCommandReadOnly).ScriptBlock
    AgentPermission = (Get-Item Function:\Resolve-GemmaAgentPermission).ScriptBlock
    ApprovalDecision = (Get-Item Function:\Get-GemmaApprovalDecision).ScriptBlock
}
try {
    $script:ExecutionPermission = 'ask'
    $script:ChatMode = ''
    $script:GemmaNoInteractivePrompts = $false
    $script:ApprovedCommandPatterns = @{ 'Get-Item test' = $true }
    $script:GemmaApprovalDecisionCount = 0
    Set-Item Function:\Test-GemmaCommandReadOnly -Value { param([string]$Command) return $true }
    Set-Item Function:\Resolve-GemmaAgentPermission -Value { param([string]$ToolName, [string]$Command) return 'allow' }
    Set-Item Function:\Get-GemmaApprovalDecision -Value {
        param([string]$Prompt)
        $script:GemmaApprovalDecisionCount++
        return @{ approved = $false; cancelled = $false; output = 'declined in regression test' }
    }
    $elevatedAuthorization = Resolve-GemmaShellAuthorization -ToolName 'run_powershell' -Command 'Get-Item test' -Elevated $true
    Assert-True (-not $elevatedAuthorization.approved -and $script:GemmaApprovalDecisionCount -eq 1) "elevated commands still require explicit approval despite ordinary command approval"
} finally {
    Set-Item Function:\Test-GemmaCommandReadOnly -Value $savedPermissionFunctions.ReadOnly
    Set-Item Function:\Resolve-GemmaAgentPermission -Value $savedPermissionFunctions.AgentPermission
    Set-Item Function:\Get-GemmaApprovalDecision -Value $savedPermissionFunctions.ApprovalDecision
    $script:ExecutionPermission = $savedPermissionState.ExecutionPermission
    $script:ChatMode = $savedPermissionState.ChatMode
    $script:GemmaNoInteractivePrompts = $savedPermissionState.GemmaNoInteractivePrompts
    $script:ApprovedCommandPatterns = $savedPermissionState.ApprovedCommandPatterns
    Remove-Variable GemmaApprovalDecisionCount -Scope Script -ErrorAction SilentlyContinue
}
$openAiContents = @(
    @{ role = 'model'; parts = @(
        @{ functionCall = @{ name = 'read_file'; args = @{ path = 'a.txt' } } },
        @{ functionCall = @{ name = 'read_file'; args = @{ path = 'b.txt' } } }
    ) },
    @{ role = 'user'; parts = @(
        @{ functionResponse = @{ name = 'read_file'; response = @{ output = 'a' } } },
        @{ functionResponse = @{ name = 'read_file'; response = @{ output = 'b' } } }
    ) }
)
$openAiMessages = @(ConvertTo-GemmaOpenAIMessages -SystemInstruction $null -Contents $openAiContents)
$generatedCallIds = @($openAiMessages[0].tool_calls | ForEach-Object { [string]$_.id })
$generatedResponseIds = @($openAiMessages | Where-Object { $_.role -eq 'tool' } | ForEach-Object { [string]$_.tool_call_id })
Assert-True ($generatedCallIds.Count -eq 2 -and $generatedCallIds[0] -ne $generatedCallIds[1]) "parallel OpenAI fallback tool-call IDs are unique"
Assert-True (($generatedCallIds -join ',') -eq ($generatedResponseIds -join ',')) "generated OpenAI call IDs pair with fallback tool responses"
$antigravityTokenCommand = Get-Command Get-AntigravityAccessToken -ErrorAction SilentlyContinue
$antigravityRequestCommand = Get-Command Invoke-GemmaAntigravityRequest -ErrorAction SilentlyContinue
Assert-True ($null -ne $antigravityTokenCommand -and $antigravityTokenCommand.Parameters.ContainsKey('Path')) "Antigravity token helper accepts an explicit token path"
Assert-True ($null -ne $antigravityRequestCommand -and $antigravityRequestCommand.Parameters.ContainsKey('RequestType')) "Antigravity request helper accepts request type"
$nvidiaSource = Get-Content -LiteralPath (Join-Path $GemmaRoot 'providers/Nvidia.ps1') -Raw
Assert-True ($nvidiaSource.Contains('[IO.Path]::GetFullPath($CachePath)') -and $nvidiaSource.Contains("'-EncodedCommand'")) "NVIDIA catalog refresh uses a safely encoded background script"
$turnSourceForLastStep = Get-Content -LiteralPath (Join-Path $GemmaRoot 'agent/Turn.ps1') -Raw
Assert-True ($turnSourceForLastStep.Contains('[pscustomobject]@{ role = ''user''')) "last-step prompt uses valid PowerShell object syntax"

# ---------------------------------------------------------------------------
# S2c - session and payload integrity regressions from the review.
# ---------------------------------------------------------------------------
Write-Host "[S2c] Session and payload integrity checks" -ForegroundColor Cyan
$savedSessionDirectoryOverride = $script:GemmaSessionDirectoryOverride
$sessionTestDirectory = Join-Path ([IO.Path]::GetTempPath()) ('gemma-fixpass-' + [guid]::NewGuid().ToString('N'))
try {
    [void][IO.Directory]::CreateDirectory($sessionTestDirectory)
    $script:GemmaSessionDirectoryOverride = $sessionTestDirectory
    $mainSessionPath = Get-GemmaSessionFilePath -Name 'main'
    [IO.File]::WriteAllText($mainSessionPath, 'existing session must survive')
    $initialSessionName = Get-GemmaInitialSessionName
    Assert-True ($initialSessionName -ne 'main' -and [IO.File]::ReadAllText($mainSessionPath) -eq 'existing session must survive') "fresh session selection never reuses or overwrites an existing main session"
} finally {
    $script:GemmaSessionDirectoryOverride = $savedSessionDirectoryOverride
    if ([IO.Directory]::Exists($sessionTestDirectory)) { Remove-Item -LiteralPath $sessionTestDirectory -Recurse -Force }
}

$largeImageData = 'A' * 800000
$largeImageEstimate = Get-GemmaTurnEstimatedTokens -Turn @{ parts = @(@{ inline_data = @{ data = $largeImageData } }) }
Assert-True ($largeImageEstimate -eq 2048) "base64 image size does not inflate the text token estimate"

$overflowHistory = New-Object System.Collections.ArrayList
[void]$overflowHistory.Add(@{ role = 'user'; parts = @(@{ inline_data = @{ data = 'older-image' } }) })
[void]$overflowHistory.Add(@{ role = 'user'; parts = @(@{ inline_data = @{ data = 'current-image' } }) })
$removedOldImages = Remove-GemmaConsumedImages -History $overflowHistory -ToIndex 1
Assert-True ($removedOldImages -eq 1 -and $null -ne $overflowHistory[0].parts[0].text -and $overflowHistory[1].parts[0].inline_data.data -eq 'current-image') "overflow trimming preserves the current turn image"

$savedSpillFunction = (Get-Item Function:\Save-GemmaToolOutputSpill).ScriptBlock
$attachmentHistory = New-Object System.Collections.ArrayList
[void]$attachmentHistory.Add(@{ role = 'user'; parts = @(@{ text = "Please explain this file`n`n[File content of sample.ps1]:`nfile-only-body" }) })
try {
    $script:GemmaLastSpilledText = $null
    Set-Item Function:\Save-GemmaToolOutputSpill -Value {
        param([string]$Text, [string]$ToolName = 'tool')
        $script:GemmaLastSpilledText = $Text
        return @{ Spilled = $true; Text = '[file body spilled]'; Path = 'mock' }
    }
    [void](Offload-GemmaCompletedTextAttachments -History $attachmentHistory)
    $offloadedAttachmentText = [string]$attachmentHistory[0].parts[0].text
    Assert-True ($script:GemmaLastSpilledText -eq 'file-only-body' -and $offloadedAttachmentText.StartsWith("Please explain this file`n`n[File content of sample.ps1]:") -and $offloadedAttachmentText.EndsWith('[file body spilled]')) "attachment offload preserves the user's prompt and spills only file content"
} finally {
    Set-Item Function:\Save-GemmaToolOutputSpill -Value $savedSpillFunction
    Remove-Variable GemmaLastSpilledText -Scope Script -ErrorAction SilentlyContinue
}

# Extract Assert-GemmaPayloadShape from gemma.ps1 via the AST so the test
# exercises the exact shipped source text.
$tokens = $null; $errors = $null
$entryAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $GemmaRoot 'gemma.ps1'), [ref]$tokens, [ref]$errors)
$guardAst = @($entryAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Assert-GemmaPayloadShape' }, $true))
Assert-True ($guardAst.Count -eq 1) "guard defined exactly once in gemma.ps1" ("found: {0}" -f $guardAst.Count)
# Dot-source the definition so the function exists in this scope, then call it.
. ([scriptblock]::Create($guardAst[0].Extent.Text))

# ---------------------------------------------------------------------------
# S3 - tool declarations: full toolset by default, flag restores gating.
# ---------------------------------------------------------------------------
Write-Host "[S3] Tool declaration policy" -ForegroundColor Cyan
$script:Provider = 'nvidia'   # merged default provider
$script:ChatMode = 'agent'
$script:CommandMode = $false
$script:AgenticWebSearchEnabled = $true
$GEMMA_INTENT_GATED_TOOLS = $false

$fullSet = Get-GemmaToolConfiguration -InputText 'hello there'
$fullNames = @(@($fullSet.Tools | ForEach-Object { $_.functionDeclarations } | ForEach-Object { [string]$_.name }))
foreach ($expected in @('run_powershell', 'run_cmd', 'read_file', 'glob_files', 'grep_files', 'edit_file', 'write_file', 'windows_action', 'quick_web', 'screenshot', 'web_search', 'get_current_datetime', 'get_skill')) {
    Assert-True ($fullNames -contains $expected) ("full toolset declares {0} (no-intent input)" -f $expected)
}

$GEMMA_INTENT_GATED_TOOLS = $true
$gatedSet = Get-GemmaToolConfiguration -InputText 'hello there'
$gatedNames = @(@($gatedSet.Tools | ForEach-Object { $_.functionDeclarations } | ForEach-Object { [string]$_.name }))
Assert-True (-not ($gatedNames -contains 'run_powershell')) "gating restored with GEMMA_INTENT_GATED_TOOLS=true (no-intent input)"
$GEMMA_INTENT_GATED_TOOLS = $false

# Command mode must never declare tools.
$script:CommandMode = $true
$cmdSet = Get-GemmaToolConfiguration -InputText 'list files'
Assert-True ($null -eq $cmdSet.Tools) "command mode declares no tools"
$script:CommandMode = $false

# ---------------------------------------------------------------------------
# S4 - NVIDIA base payload: no stream_options when stream=false.
# ---------------------------------------------------------------------------
Write-Host "[S4] NVIDIA payload shape" -ForegroundColor Cyan
$script:MODEL = 'qwen/qwen4-35b-a3b'
$GeminiTools = $null
$GeminiToolConfig = $null
$nvPayload = Build-GemmaNvidiaChatPayload -SystemInstruction @{ parts = @(@{ text = 'sys' }) } -Contents @(@{ role = 'user'; parts = @(@{ text = 'hi' }) })
Assert-True ($nvPayload['stream'] -eq $false) "NVIDIA base payload stream=false"
Assert-True (-not $nvPayload.Contains('stream_options')) "no stream_options without streaming (J3 class bug)"

# ---------------------------------------------------------------------------
# S5 - payload guard: poisoned history must not leak source into JSON.
# ---------------------------------------------------------------------------
Write-Host "[S5] Payload shape guard" -ForegroundColor Cyan
$poisonSi = @{
    parts = @(
        @{ text = 'You are a helpful assistant.' }
        42   # bare foreign object in the system instruction
    )
}
$poisonContents = New-Object System.Collections.ArrayList
[void]$poisonContents.Add(@{ role = 'user'; parts = @(
    @{ text = 'valid user question' }
) })
[void]$poisonContents.Add(@{ role = 'model'; parts = @(
    @{ text = 'valid model answer' },
    'bare string part',
    { Write-Host 'LEAKED-SOURCE-CODE' },                     # scriptblock part
    @{ text = @{ nested = 'object' } },                      # non-string text
    @{ value = 'foreign key object' },                       # no payload keys
    @{ functionCall = @{ id = 'c1'; name = 'run_powershell'; args = @{ command = 'dir' } } }
) })
[void]$poisonContents.Add(@{ role = 'assistant'; parts = @(@{ text = 'bad role turn' }) })

$poisonOutcome = 'serialized'
$poisonJson = ''
try {
    $poisonJson = (@{ systemInstruction = $poisonSi; contents = @($poisonContents) } | ConvertTo-Json -Depth 12 -ErrorAction Stop) -join ''
    if ($poisonJson -match 'LEAKED-SOURCE-CODE') { $poisonOutcome = 'leaked-source' }
} catch {
    # PS 7 ConvertTo-Json throws on the scriptblock part; PS 5.1 leaks its
    # source text instead. Either way the unguarded payload is defective.
    $poisonOutcome = 'unserializable'
}
Assert-True ($poisonOutcome -ne 'serialized') ("un-guarded poisoned payload is defective ({0})" -f $poisonOutcome)

$shape = Assert-GemmaPayloadShape -SystemInstruction $poisonSi -Contents $poisonContents
Assert-True ($shape.Ok -eq $false) ("guard reports issues ({0})" -f @($shape.Issues).Count)
$fixedJson = ''
$fixedOk = $false
try { $fixedJson = (@{ systemInstruction = $poisonSi; contents = @($poisonContents) } | ConvertTo-Json -Depth 12 -ErrorAction Stop) -join ''; $fixedOk = $true } catch {}
Assert-True $fixedOk "guarded payload serializes cleanly on every engine"
Assert-True ($fixedJson -notmatch 'LEAKED-SOURCE-CODE') "guarded payload no longer contains script source"
Assert-True ($fixedJson -match 'removed non-text value of type') "non-string text replaced with an explicit placeholder"
Assert-True ($fixedJson -match 'bare string part') "bare string part normalized, content preserved"
Assert-True ($fixedJson -match 'valid model answer') "valid text parts untouched"
Assert-True ($fixedJson -match '"name":\s*"run_powershell"') "valid functionCall part untouched"
Assert-True ($poisonContents.Count -eq 3) "turn count preserved (no turns dropped)"

# ---------------------------------------------------------------------------
# S6 - guard leaves a clean payload alone; result serializes end to end.
# ---------------------------------------------------------------------------
Write-Host "[S6] Guard no-op on clean payload" -ForegroundColor Cyan
$cleanSi = @{ parts = @(@{ text = 'You are a helpful assistant.' }) }
$cleanContents = New-Object System.Collections.ArrayList
[void]$cleanContents.Add(@{ role = 'user'; parts = @(@{ text = 'what is 2+2' }) })
[void]$cleanContents.Add(@{ role = 'model'; parts = @(@{ text = '4' }) })
$cleanShape = Assert-GemmaPayloadShape -SystemInstruction $cleanSi -Contents $cleanContents
Assert-True ($cleanShape.Ok -eq $true) "clean payload passes with zero issues"
$built = Build-GeminiPayload -SystemInstruction $cleanSi -Contents $cleanContents
$roundTrip = $built | ConvertTo-Json -Depth 30 | ConvertFrom-Json
Assert-True ($roundTrip.contents[0].parts[0].text -eq 'what is 2+2') "round-trip payload keeps the user text"
Assert-True ($roundTrip.systemInstruction.parts[0].text -like 'You are*') "round-trip payload keeps the system text"

# ---------------------------------------------------------------------------
Write-Host ""
Write-Host ("Result: {0} passed, {1} failed" -f $script:PassCount, $script:FailCount) -ForegroundColor $(if ($script:FailCount -eq 0) { 'Green' } else { 'Red' })
if ($script:FailCount -gt 0) { exit 1 }
exit 0
