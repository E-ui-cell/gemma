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
