#requires -Version 5.1
# Test-TuiFix.ps1 - regression suite for the TUI fix pass:
#   payload-guard notices, bracketed paste, completion latency, model cache.
# Runs on Windows PowerShell 5.1 (primary) and PowerShell 7+ (CI/Linux).
# Usage:  pwsh -NoProfile -File tests/Test-TuiFix.ps1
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

Write-Host ("GEMMA tui-fix regression suite") -ForegroundColor Cyan
Write-Host ("Engine: PowerShell {0} on {1}" -f $PSVersionTable.PSVersion, [System.Environment]::OSVersion.VersionString) -ForegroundColor DarkGray
Write-Host ("Root:   {0}" -f $GemmaRoot) -ForegroundColor DarkGray
Write-Host ""

# ---------------------------------------------------------------------------
# T1 - every .ps1 in the tree still parses cleanly.
# ---------------------------------------------------------------------------
Write-Host "[T1] Parse all .ps1 files" -ForegroundColor Cyan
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
# T1b - internal runtime variables use the GEMMA namespace.
# ---------------------------------------------------------------------------
$legacyInternalVariables = New-Object 'System.Collections.Generic.List[string]'
foreach ($file in @(Get-ChildItem -LiteralPath $GemmaRoot -Filter '*.ps1' -File -Recurse)) {
    if ($file.FullName -eq $PSCommandPath) { continue }
    $source = Get-Content -LiteralPath $file.FullName -Raw
    if ([regex]::IsMatch($source, '\$(?:script:)?MIRA_[A-Za-z0-9_]+|\$script:Mira[A-Za-z0-9_]*|\$Mira[A-Za-z0-9_]*')) {
        [void]$legacyInternalVariables.Add($file.FullName.Substring($GemmaRoot.Length).TrimStart('\', '/'))
    }
}
Assert-True ($legacyInternalVariables.Count -eq 0) "internal variables use GEMMA namespace" ($legacyInternalVariables -join ', ')
$defaultsSource = Get-Content -LiteralPath (Join-Path $GemmaRoot 'config/Defaults.ps1') -Raw
Assert-True ($defaultsSource.Contains('$GEMMA_DEFAULT_MODEL')) "default model uses GEMMA namespace"
$entrySource = Get-Content -LiteralPath (Join-Path $GemmaRoot 'gemma.ps1') -Raw
Assert-True ($entrySource.Contains('$env:GEMMA_PROFILE_STARTUP')) "startup profiling uses GEMMA environment name"
Assert-True ($entrySource.Contains('$env:MIRA_PROFILE_STARTUP')) "startup profiling retains the legacy environment alias"

# ---------------------------------------------------------------------------
# T2 - load every module in the exact gemma.ps1 order.
# ---------------------------------------------------------------------------
Write-Host "[T2] Module load in gemma.ps1 order" -ForegroundColor Cyan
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
# Assert-GemmaPayloadShape is defined in gemma.ps1 itself and is extracted via
# the AST below, so it is not expected from the module load.
foreach ($fn in @('Normalize-GemPasteText', 'Get-GemmaShotPromptText', 'Invoke-GemmaClipboardShot', 'Offload-GemmaCompletedTextAttachments', 'New-GemmaPersistedSessionData', 'ConvertTo-GemmaPersistableValue', 'Write-GemmaSessionDataFile', 'Get-GemmaSavedSessions', 'Start-GemCommandWarmup', 'Get-GemmaModelCompletionCandidates', 'Get-GemmaProviderCompletionModels', 'Save-GemmaModelCompletionCacheToDisk', 'Load-GemmaModelCompletionCacheFromDisk')) {
    Assert-True ($null -ne (Get-Command $fn -ErrorAction SilentlyContinue)) ("function present: {0}" -f $fn)
}

# Extract Assert-GemmaPayloadShape from gemma.ps1 via the AST so the test
# exercises the exact shipped source text.
$tokens = $null; $errors = $null
$entryAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $GemmaRoot 'gemma.ps1'), [ref]$tokens, [ref]$errors)
$guardAst = @($entryAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Assert-GemmaPayloadShape' }, $true))
Assert-True ($guardAst.Count -eq 1) "guard defined exactly once in gemma.ps1" ("found: {0}" -f $guardAst.Count)
. ([scriptblock]::Create($guardAst[0].Extent.Text))

# ---------------------------------------------------------------------------
# T3 - payload guard: thinking-model parts are legal; unknown fields are
#      deduped notices, not per-request issues.
# ---------------------------------------------------------------------------
Write-Host "[T3] Payload guard notices" -ForegroundColor Cyan
$script:GemmaPayloadGuardNoticeSeen = $null

$thinkingContents = New-Object System.Collections.ArrayList
[void]$thinkingContents.Add(@{ role = 'user'; parts = @(@{ text = 'hi' }) })
[void]$thinkingContents.Add(@{ role = 'model'; parts = @(
    @{ text = 'thinking about it'; thought = $true; thoughtSignature = 'c2ln' },
    @{ text = 'the answer'; thoughtSignature = 'c2ln' },
    @{ functionCall = @{ id = 'c1'; name = 'run_cmd'; args = @{ command = 'dir' } }; thoughtSignature = 'c2ln' }
) })
$thinkingShape = Assert-GemmaPayloadShape -SystemInstruction @{ parts = @(@{ text = 'sys' }) } -Contents $thinkingContents
Assert-True ($thinkingShape.Ok -eq $true) "thinking-model parts (thought/thoughtSignature) are legal, zero issues"
Assert-True (@($thinkingShape.Issues).Count -eq 0) "thinking-model history reports no issues"
Assert-True (@($thinkingShape.Notices).Count -eq 0) "thoughtSignature produces no notices"
$thinkingJson = (@{ contents = @($thinkingContents) } | ConvertTo-Json -Depth 12) -join ''
Assert-True ($thinkingJson -match 'c2ln') "thoughtSignature values survive serialization (must round-trip to the API)"

# A truly unknown field is advisory: the part is kept and Ok stays true.
$unknownContents = New-Object System.Collections.ArrayList
[void]$unknownContents.Add(@{ role = 'user'; parts = @(@{ text = 'q'; brandNewField = 'x' }) })
$unknownShape = Assert-GemmaPayloadShape -SystemInstruction $null -Contents $unknownContents
Assert-True ($unknownShape.Ok -eq $true) "unknown-but-harmless field keeps payload Ok"
Assert-True (@($unknownShape.Notices).Count -eq 1) "unknown field reported as a notice" (@($unknownShape.Notices) -join ' | ')
Assert-True ($unknownContents[0].parts[0].text -eq 'q') "part with unknown field is kept untouched"

# Second request with the same shape: deduped, zero new notices.
$unknownShape2 = Assert-GemmaPayloadShape -SystemInstruction $null -Contents $unknownContents
Assert-True (@($unknownShape2.Notices).Count -eq 0) "same unknown field is not re-notified on later requests"

# A different unknown field is a new notice.
$unknownContents2 = New-Object System.Collections.ArrayList
[void]$unknownContents2.Add(@{ role = 'model'; parts = @(@{ text = 'a'; otherNewField = 'y' }) })
$unknownShape3 = Assert-GemmaPayloadShape -SystemInstruction $null -Contents $unknownContents2
Assert-True (@($unknownShape3.Notices).Count -eq 1) "a different unknown field yields one new notice"

# Serious mutations are still issues (not notices).
$poisonContents = New-Object System.Collections.ArrayList
[void]$poisonContents.Add(@{ role = 'model'; parts = @(
    @{ text = 'kept' },
    { Write-Host 'LEAK' }
) })
$poisonShape = Assert-GemmaPayloadShape -SystemInstruction $null -Contents $poisonContents
Assert-True ($poisonShape.Ok -eq $false) "dropped/blanked parts remain hard issues"
Assert-True (@($poisonShape.Issues).Count -ge 1) "scriptblock part is reported as an issue"

# ---------------------------------------------------------------------------
# T4 - paste normalization (shared by bracketed paste and Ctrl+V).
# ---------------------------------------------------------------------------
Write-Host "[T4] Paste normalization" -ForegroundColor Cyan
$crlf = Normalize-GemPasteText -Text ("line1`r`nline2`r`rline3`nline4")
Assert-True ($crlf -eq "line1`nline2`n`nline3`nline4") "CRLF and lone CR normalize to LF" ("got: " + ($crlf -replace "`n", '\n'))

$tabs = Normalize-GemPasteText -Text ("`tcode`t here") -TabWidth 4
Assert-True ($tabs -eq "    code     here") "tabs expand to spaces (default 4)" ("got: '$tabs'")
$tabs2 = Normalize-GemPasteText -Text "a`t" -TabWidth 2
Assert-True ($tabs2 -eq "a  ") "tab width is configurable" ("got: '$tabs2'")

$nul = Normalize-GemPasteText -Text ("a$([char]0)b")
Assert-True ($nul -eq 'ab') "NUL bytes are stripped"

$ctrl = Normalize-GemPasteText -Text ("a$([char]27)$([char]7)b")
Assert-True ($ctrl -eq 'ab') "stray control characters (ESC/BEL) are stripped"
$keptLf = Normalize-GemPasteText -Text "a`nb"
Assert-True ($keptLf -eq "a`nb") "newlines survive normalization"
$nonAscii = Normalize-GemPasteText -Text "héllo wörld — 你好"
Assert-True ($nonAscii -eq "héllo wörld — 你好") "unicode text passes through untouched"

# ---------------------------------------------------------------------------
# T5 - /shot carries its instruction and captures the image in memory.
# ---------------------------------------------------------------------------
Write-Host "[T5] Clipboard screenshot command" -ForegroundColor Cyan
Assert-True ((Get-GemmaShotPromptText -RawInput '/shot - look at this') -eq 'look at this') "slash /shot strips the optional prompt separator"
Assert-True ((Get-GemmaShotPromptText -RawInput '.shot inspect the details') -eq 'inspect the details') "dot .shot keeps the supplied instruction"
Assert-True ((Get-GemmaShotPromptText -RawInput '/shot') -eq 'Analyze this screenshot.') "shot without an instruction uses the default prompt"
$shotSource = (Get-Command Invoke-GemmaClipboardShot).Definition
Assert-True ($shotSource.Contains('System.IO.MemoryStream')) "screenshot encoding uses an in-memory stream"
Assert-True ($shotSource -notmatch '(?i)(WriteAllBytes|Set-Content|Out-File|FileStream)') "screenshot helper does not write image data to disk"
$entrySource = Get-Content -LiteralPath (Join-Path $GemmaRoot 'gemma.ps1') -Raw
Assert-True ($entrySource -match "'\.shot'") "slash-command registry includes /shot"

# ---------------------------------------------------------------------------
# T6 - autosaved sessions omit volatile reasoning/media and can be listed.
# ---------------------------------------------------------------------------
Write-Host "[T6] Session persistence" -ForegroundColor Cyan
$sessionTestRoot = Join-Path ([IO.Path]::GetTempPath()) ('gemma-session-test-' + [guid]::NewGuid().ToString('N'))
$oldSessionDirectoryOverride = $script:GemmaSessionDirectoryOverride
try {
    $script:GemmaSessionDirectoryOverride = $sessionTestRoot
    $sessionContents = @(
        @{ role = 'user'; parts = @(@{ text = 'Review this'; inline_data = @{ mime_type = 'image/png'; data = 'QUJDREVGR0g=' } }) },
        @{ role = 'model'; openaiOutputItems = @(@{ type = 'reasoning'; encrypted_content = 'large-reasoning-payload' }); parts = @(@{ text = 'Done'; thoughtSignature = 'volatile-signature'; thought_signature = 'also-volatile' }) }
    )
    $sessionData = New-GemmaPersistedSessionData -Name 'test-session' -Contents $sessionContents -Provider 'openai' -Model 'gpt-6-luna'
    Assert-True ($sessionData.Contents.Count -eq 2) "session snapshot keeps the flat conversation turn sequence"
    $sessionPath = Get-GemmaSessionFilePath -Name 'test-session'
    Write-GemmaSessionDataFile -Path $sessionPath -SessionData $sessionData
    $savedJson = Get-Content -LiteralPath $sessionPath -Raw -Encoding UTF8
    Assert-True ($savedJson -notmatch 'volatile-signature|large-reasoning-payload|QUJDREVGR0g=') "saved session excludes thought signatures, native reasoning items, and image bytes"
    Assert-True ($savedJson -match 'Media bytes are not stored in the session snapshot') "saved image is replaced with a readable placeholder"
    $savedData = $savedJson | ConvertFrom-Json
    Assert-True (@($savedData.Contents).Count -eq 2) "saved JSON round-trips the expected conversation turns"
    $savedSessions = @(Get-GemmaSavedSessions)
    Assert-True ($savedSessions.Count -eq 1 -and $savedSessions[0].Name -eq 'test-session') "saved sessions can be listed for /resume"
    $rejectedTraversal = $false
    try { [void](Get-GemmaSessionFilePath -Name '../outside') } catch { $rejectedTraversal = $true }
    Assert-True $rejectedTraversal "saved-session names reject path traversal"
} finally {
    $script:GemmaSessionDirectoryOverride = $oldSessionDirectoryOverride
    if (Test-Path -LiteralPath $sessionTestRoot) { Remove-Item -LiteralPath $sessionTestRoot -Recurse -Force }
}

# ---------------------------------------------------------------------------
# T7 - shared request projection bounds tool output without mutating history.
# ---------------------------------------------------------------------------
Write-Host "[T7] Shared payload projection" -ForegroundColor Cyan
$oldKeepCount = $GEMMA_TOOL_OUTPUT_KEEP_COUNT
$oldKeepChars = $GEMMA_TOOL_OUTPUT_KEEP_CHARS
try {
    $GEMMA_TOOL_OUTPUT_KEEP_COUNT = 1
    $GEMMA_TOOL_OUTPUT_KEEP_CHARS = 200
    $payloadHistory = @(
        @{ role = 'model'; parts = @(@{ functionCall = @{ id = 'call-1'; name = 'read_file'; args = @{} } }) },
        @{ role = 'user'; parts = @(@{ functionResponse = @{ id = 'call-1'; name = 'read_file'; response = @{ output = ('x' * 300) } } }) },
        @{ role = 'model'; parts = @(@{ functionCall = @{ id = 'call-2'; name = 'read_file'; args = @{} } }) },
        @{ role = 'user'; parts = @(@{ functionResponse = @{ id = 'call-2'; name = 'read_file'; response = @{ output = ('y' * 300) } } }) }
    )
    $requestHistory = @(ConvertTo-GemmaRequestContents -ContentsObject $payloadHistory)
    $oldOutput = [string]$requestHistory[1].parts[0].functionResponse.response.output
    $newOutput = [string]$requestHistory[3].parts[0].functionResponse.response.output
    Assert-True ($oldOutput -match 'older tool output truncated') "shared projection bounds older tool output"
    Assert-True ($newOutput.Length -eq 300) "shared projection preserves newest tool output"
    Assert-True ([string]$payloadHistory[1].parts[0].functionResponse.response.output -eq ('x' * 300)) "shared projection does not mutate live session history"
    Assert-True ([string]$requestHistory[0].parts[0].functionCall.id -eq 'call-1' -and [string]$requestHistory[1].parts[0].functionResponse.id -eq 'call-1') "tool-call/response pairing remains intact"
} finally {
    $GEMMA_TOOL_OUTPUT_KEEP_COUNT = $oldKeepCount
    $GEMMA_TOOL_OUTPUT_KEEP_CHARS = $oldKeepChars
}

# ---------------------------------------------------------------------------
# T8 - background command warm-up feeds Get-GemCommands.
# ---------------------------------------------------------------------------
Write-Host "[T8] Command warm-up" -ForegroundColor Cyan
$script:GemCommandNameCache = $null
Start-GemCommandWarmup
$warmupDeadline = (Get-Date).AddSeconds(20)
$warmupDone = $false
while ((Get-Date) -lt $warmupDeadline) {
    if ($script:GemCommandWarmup.ContainsKey('names')) { $warmupDone = $true; break }
    Start-Sleep -Milliseconds 200
}
Assert-True $warmupDone "background warm-up completes"
$warmCommands = @(Get-GemCommands 'Get-Comm')
Assert-True ($warmCommands.Count -gt 0 -and $warmCommands -contains 'Get-Command') "Get-GemCommands serves warmed names" (($warmCommands | Select-Object -First 3) -join ',')
# Second start is a no-op (already done).
Start-GemCommandWarmup
Assert-True ($null -ne $script:GemCommandNameCache) "warm-up result adopted into the completion cache"

# Lazy in-session fallback still works when the warm-up has nothing.
$script:GemCommandNameCache = $null
$script:GemCommandWarmup = [hashtable]::Synchronized(@{})
$lazyCommands = @(Get-GemCommands 'Get-Comm')
Assert-True ($lazyCommands.Count -gt 0) "lazy enumeration fallback still works without warm-up"
$script:GemCommandNameCache = $null

# ---------------------------------------------------------------------------
# T9 - model completion: stale-while-revalidate never blocks the editor.
# ---------------------------------------------------------------------------
Write-Host "[T9] Model completion latency" -ForegroundColor Cyan
$script:GemmaModelCatalogCache = $null
$script:GemmaModelCatalogCacheAt = [DateTime]::MinValue
$script:GemmaModelCompletionStaleHintShown = @{}
$script:GemmaProviderCompletionCache = @{}

# Warm disk cache round-trip: seed, save, wipe, reload.
$script:GemmaProviderCompletionCache['antigravity'] = @{
    At = (Get-Date)
    Models = @(
        [pscustomobject]@{ name = 'gemini-2.5-flash-lite'; displayName = 'Flash Lite'; provider = 'antigravity' }
        [pscustomobject]@{ name = 'gemini-3.1-pro'; displayName = 'Pro'; provider = 'antigravity' }
    )
}
$cachePath = Get-GemmaModelCachePath
$hadExistingCache = Test-Path -LiteralPath $cachePath -PathType Leaf
$existingCacheBackup = $null
if ($hadExistingCache) {
    try { $existingCacheBackup = Get-Content -LiteralPath $cachePath -Raw -Encoding UTF8 } catch { $existingCacheBackup = $null }
}
try {
    Save-GemmaModelCompletionCacheToDisk
    Assert-True (Test-Path -LiteralPath $cachePath -PathType Leaf) "disk cache file is written"
    $script:GemmaProviderCompletionCache = @{}
    Load-GemmaModelCompletionCacheFromDisk
    Assert-True ($script:GemmaProviderCompletionCache.ContainsKey('antigravity')) "disk cache reloads into the completion cache"
    $reloaded = @($script:GemmaProviderCompletionCache['antigravity'].Models)
    Assert-True ($reloaded.Count -eq 2 -and $reloaded[0].name -eq 'gemini-2.5-flash-lite') "reloaded model list keeps entries"

    # Serve-stale: a 10-day-old cache entry still answers instantly.
    $script:GemmaProviderCompletionCache['antigravity'].At = (Get-Date).AddDays(-10)
    $staleWatch = [System.Diagnostics.Stopwatch]::StartNew()
    $staleCandidates = @(Get-GemmaModelCompletionCandidates -Prefix 'antigravity:' -Quiet)
    $staleWatch.Stop()
    Assert-True ($staleCandidates.Count -ge 2) "stale cache still serves model candidates (no blocking refetch)"
    Assert-True ($staleCandidates -contains 'antigravity:gemini-2.5-flash-lite') "stale candidates contain the seeded model"
    Assert-True ($staleWatch.ElapsedMilliseconds -lt 1500) ("stale serve is instant ({0} ms)" -f $staleWatch.ElapsedMilliseconds)

    # Fresh entry also instant.
    $freshCandidates = @(Get-GemmaModelCompletionCandidates -Prefix 'antigravity:gemini-2.5' -Quiet)
    Assert-True ($freshCandidates -contains 'antigravity:gemini-2.5-flash-lite') "prefix filter narrows candidates"

    # Cold provider with no keys configured returns empty without poisoning
    # the cache (openai cold path needs no network when unauthenticated).
    $null = Get-GemmaProviderCompletionModels -Provider openai -Quiet
    Assert-True (-not $script:GemmaProviderCompletionCache.ContainsKey('openai')) "failed/empty cold fetch does not poison the cache"

    # Provider prefix completion always available.
    $prefixCandidates = @(Get-GemmaModelCompletionCandidates -Prefix 'anti' -Quiet)
    Assert-True ($prefixCandidates -contains 'antigravity:') "provider prefixes complete without any cache"
} finally {
    if ($hadExistingCache -and $null -ne $existingCacheBackup) {
        Set-Content -LiteralPath $cachePath -Value $existingCacheBackup -Encoding UTF8
    } elseif (-not $hadExistingCache -and (Test-Path -LiteralPath $cachePath -PathType Leaf)) {
        Remove-Item -LiteralPath $cachePath -Force -ErrorAction SilentlyContinue
    }
    $script:GemmaProviderCompletionCache = @{}
}

# ---------------------------------------------------------------------------
# T10 - structural assertions: bracketed paste wiring, timeouts, warm-up hook.
# ---------------------------------------------------------------------------
Write-Host "[T10] Structural wiring" -ForegroundColor Cyan
$lineEditorSource = Get-Content -LiteralPath (Join-Path $GemmaRoot 'ui/LineEditor.ps1') -Raw
Assert-True ($lineEditorSource.Contains('Enable-GemBracketedPaste')) "editor enables bracketed paste"
Assert-True ($lineEditorSource.Contains('Disable-GemBracketedPaste')) "editor disables bracketed paste"
Assert-True ($lineEditorSource.Contains("Write([string][char]27 + '[?2004h')")) "bracketed paste enable sequence is sent"
Assert-True ($lineEditorSource.Contains("Write([string][char]27 + '[?2004l')")) "bracketed paste disable sequence is sent"
Assert-True ($lineEditorSource.Contains('Read-GemBracketedPasteBody')) "paste body reader is wired"
Assert-True ($lineEditorSource.Contains('[pasted {0} line(s), {1} chars]')) "paste receipt is shown for large pastes"
Assert-True ($lineEditorSource.Contains('Get-GemmaModelCompletionCandidates -Prefix $modelPrefix -Quiet')) "model completion runs quiet (no menu overdraw)"
Assert-True ($lineEditorSource.Contains('$burst[$burst.Length - 1] -eq [char]10')) "CR/LF dedupe in the keystroke-burst path"
Assert-True ($lineEditorSource.Contains('Start-Sleep -Milliseconds 20')) "burst tail newline gets a grace wait"
Assert-True ($lineEditorSource.Contains('$pk.KeyChar -eq [char]9 -and $burst.Length -gt 0')) "tabs inside a paste burst expand instead of completing"

$chatLoopSource = Get-Content -LiteralPath (Join-Path $GemmaRoot 'agent/ChatLoop.ps1') -Raw
Assert-True ($chatLoopSource.Contains('Start-GemCommandWarmup')) "chat loop kicks off the command warm-up"
Assert-True ($chatLoopSource.Contains('Invoke-GemmaResumeCommand')) "chat loop handles the standard /resume command"
Assert-True ($chatLoopSource.Contains("Invoke-GemmaCopyCommand -History `$Contents")) "/copy dispatches to the latest-reply clipboard handler"
Assert-True ($chatLoopSource.Contains('Get-GemmaPasteUserParts')) "/paste adds clipboard text as a user prompt"
Assert-True ($chatLoopSource.Contains('Invoke-GemmaDirectoryCommand -Argument $directoryArgument')) "/cd dispatches the working-directory handler"
$gemmaEntrySource = Get-Content -LiteralPath (Join-Path $GemmaRoot 'gemma.ps1') -Raw
Assert-True ($gemmaEntrySource.Contains("'.copy','.paste','.cd'")) "slash commands are registered for completion"

$antigravitySource = Get-Content -LiteralPath (Join-Path $GemmaRoot 'providers/Antigravity.ps1') -Raw
Assert-True ($antigravitySource.Contains('[int]$TimeoutSec = 300')) "Antigravity POST has a default timeout"
Assert-True ($antigravitySource.Contains("-Method 'fetchAvailableModels' -Body @{ project = `$project } -AccessToken `$token -TimeoutSec 25")) "model catalogue fetch uses a 25 s timeout"
Assert-True (([regex]::Matches($antigravitySource, [regex]::Escape("Invoke-AntigravityPost -Method 'fetchAvailableModels'"))).Count -eq 1) "dead duplicated catalogue code is gone"

$defaultsSource = Get-Content -LiteralPath (Join-Path $GemmaRoot 'config/Defaults.ps1') -Raw
Assert-True ($defaultsSource.Contains('$GEMMA_BRACKETED_PASTE')) "Defaults.ps1 documents GEMMA_BRACKETED_PASTE"
Assert-True ($defaultsSource.Contains('$GEMMA_MODEL_CACHE_DISK')) "Defaults.ps1 documents GEMMA_MODEL_CACHE_DISK"
Assert-True ($defaultsSource.Contains('function Update-GemmaWindowTitle')) "window title includes the active working directory"

$turnSource = Get-Content -LiteralPath (Join-Path $GemmaRoot 'agent/Turn.ps1') -Raw
Assert-True ($turnSource.Contains("-ForegroundColor Yellow")) "guard issues print as warnings, not red spam"
Assert-True ($turnSource.Contains("PSObject.Properties['Notices']")) "guard notices are surfaced from the turn runner"
$conversationSource = Get-Content -LiteralPath (Join-Path $GemmaRoot 'agent/Conversation.ps1') -Raw
Assert-True ($conversationSource.Contains('$ContentsObject = ConvertTo-GemmaBoundedToolOutputs')) "provider payloads share the bounded tool-output projection"
Assert-True ($conversationSource.Contains('Offload-GemmaCompletedTextAttachments')) "large text attachments are offloaded after their reply"
Assert-True ($conversationSource.Contains("Build-GemmaOpenAIResponsesPayload -SystemInstruction `$null -Contents `$contents -NoTools")) "manual compaction uses the Responses API for GPT-6 Luna"
Assert-True ($turnSource.Contains("response.reasoning_summary_text.delta")) "OpenAI reasoning summaries enter the folded thought stream"
Assert-True ($turnSource.Contains("ConcurrentQueue[object]")) "stream queue carries thought and answer chunks"
Assert-True ($turnSource.Contains("-not `$thoughtDisplayState.Active")) "spinner does not overwrite the live thought ticker"
$sessionSource = Get-Content -LiteralPath (Join-Path $GemmaRoot 'agent/Sessions.ps1') -Raw
Assert-True ($sessionSource.Contains('[IO.File]::Replace($tempPath, $Path, [NullString]::Value)')) "session snapshots replace atomically on repeat saves"

# ---------------------------------------------------------------------------
# T11 - completion layout math stays sane.
# ---------------------------------------------------------------------------
Write-Host "[T11] Completion layout" -ForegroundColor Cyan
$layout = Get-GemTuiCompletionLayout -Items @('a','b','c','d','e','f','g','h','i','j','k','l') -PromptRow 5
Assert-True ($layout.PageSize -ge 1) "layout has a positive page size"
Assert-True ($layout.Height -eq ($layout.Rows + 3)) "layout height = rows + header/hint/footer"
Assert-True (($layout.Top + $layout.Height) -le ((Get-GemTuiWindowHeight) + (Get-GemTuiWindowTop))) "layout fits inside the viewport"

# ---------------------------------------------------------------------------
Write-Host ""
Write-Host ("Result: {0} passed, {1} failed" -f $script:PassCount, $script:FailCount) -ForegroundColor $(if ($script:FailCount -eq 0) { 'Green' } else { 'Red' })
if ($script:FailCount -gt 0) { exit 1 }
exit 0
