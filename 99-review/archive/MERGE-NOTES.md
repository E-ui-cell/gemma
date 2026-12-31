# GEMMA Unified Build (gemma-opencode)

One repo merged from the five variants: `gemma-opencode` (base), `gemma-hydro`,
`gemma-opencode-next`, `gemma-thin` (mira), `gemma-lite`.

Branch: `opencode-gemma`. PowerShell 5.1 + 7 compatible.

## What went where

### From gemma-opencode (base, newest main line)
- `agent/Turn.ps1` (4234 lines) with audit fixes J1-J5 (runspace error bodies,
  context-overflow ordering, Responses API stream_options, last-step tool loop,
  NVIDIA SSE EOF hardening + RFC 9110 Retry-After / J7)
- `agent/Conversation.ps1` compaction + bounded contents + context-overflow logic
- `agent/Execution.ps1` permission memory + command classification
- `providers/{Antigravity,GeminiApi,Nvidia,OpenAI}.ps1`, `ui/{Theme,Output,Tui,ModelPicker}.ps1`
- `agent/ChatLoop.ps1` newer pieces: `.help`, `.output`, `.compact <N>` inline,
  `.ask <mode>`, slash-command aliases (`/help`, `/exit`, `/new`, `/models`,
  `/permissions`, `/mode` + unknown-command hint), Ctrl+C catch blocks

### From gemma-hydro (all features ported)
- `agent/Sessions.ps1` - named session tabs (`.loadsession`, path traversal guard)
- `agent/Agents.ps1` + `agents/*.md` - agent registry (`.agent`, `@<agent> <prompt>`)
- `agent/Subagents.ps1` - `spawn_subagent` / `get_subagent_status` / `stop_subagent` tools
- `providers/OpenCode.ps1`, `providers/Groq.ps1`, `providers/Endpoints.ps1` (endpoint
  health, failover, dead-host cache)
- `providers/LocalProxy.ps1` + `proxy/{Server,Translator}.ps1` - OpenAI/Anthropic
  compatible local proxy (`-Serve`, `.proxy`), Gemini<->OpenAI/Anthropic translation
- `ui/FoldBlocks.ps1` (`.expand`, collapsed tool output)
- `ui/LineEditor.ps1` - fast tab-completion menu (identical in hydro and base;
  kept as the unified editor)
- `agent/Settings.ps1` - `.settings`, `.cmdstyle`, `.chat`, `.toolhistory`,
  `.thinking`, `.tab`, `Sync-GemmaConfig`
- `agent/Tools.ps1` - intent-based tool configuration, read/grep/glob/write/edit
  file tools, approval flow (`Resolve-GemmaShellAuthorization`)
- `agent/Tts.ps1` - TTS model pool + `.ttsmodel`, `.speak`, `.stop`
- type-ahead buffer, `TreatControlCAsInput` handling, `.bg`/`& ` background
  commands, `.tasks`, `.kill`, tracked processes
- `tests/` - Test-ScriptSyntax.ps1 + Test-GemmaModules.ps1
- self-limits disabled (`MIRA_TOOL_LIMITS_UNLIMITED = $true`,
  `MIRA_MAX_TOOL_CALLS_PER_TURN = 9999`)

### From gemma-thin (mira)
- J6 port: request-time tool-output bounding + disk spill
  (`Limit-GemmaToolResultOutput` / `Save-GemmaToolOutputSpill` /
  `get_spilled_output` tool) wired into `agent/Turn.ps1`, tool-call count
  guards, tool-history prune hook, batch-cancel propagation
- `extras/mira/` - `mira.ps1` GUI wrapper + test scripts

### From gemma-lite
- `extras/gemma-lite/` - single-file builds (`gemma-lite-3.ps1`,
  `gemma-lite-3-steer.ps1`, `gemma-lite-2.ps1`) + docs
- editor status-line extras ported into `ui/LineEditor.ps1`:
  effort badge, `sse:<mode>` tag, `Q:<n>(paused)` queue tag
- TODO.md backlog: message queue (steering) + wrapped-row editor with bottom
  status bar

### From gemma-opencode-next
Not merged as a branch (it removed the OpenCode provider, opposite direction of
this build); its "disable self limits" change matches hydro's settings and is in.
Its unique ideas (auto-background after 60s, fast antigravity-only /model
catalogue) are available on `remotes/origin/gemma-opencode-next` for later.

## Integration fixes found by the test suite
- `Resolve-GemmaRetryAfterSeconds`: canonical definition in Conversation.ps1 with
  `-HeaderValue` alias (Endpoints callers) + positional (Turn callers)
- `Test-GemmaCmdReadOnly` now calls `Test-GemmaGitReadOnly -Segment` (base param name)
- `ConvertTo-GemmaOpenAIMessages`: deterministic synthetic tool-call id pairing
  (hydro scheme `call_<name>_<batch>_<index>`) instead of unmatched GUIDs
- screenshot tool declaration is intent-gated so Antigravity/Gemini native
  grounding keeps `Tools = $null` for ordinary questions
- `Invoke-GemmaForegroundPowerShell`: hydro implementation (success key,
  -WorkingDirectory, Ctrl+C cancel) replaces the base one
- `Resolve-GemmaSessionPath`: rejects Windows drive paths on any platform

## Verification
- `tests/Test-ScriptSyntax.ps1`: 44 files parsed, 0 failures (PS 7.4.6)
- `tests/Test-GemmaModules.ps1`: 104 pass / 0 fail

## Load order (gemma.ps1)
Cli -> Defaults -> Endpoints -> GeminiApi -> OpenAI -> Groq -> Nvidia ->
LocalProxy -> OpenCode -> Antigravity -> ModelPicker -> Execution -> Skills ->
Agents -> Tools -> Native -> Settings -> Conversation -> Theme -> Output ->
FoldBlocks -> Sessions -> Subagents -> Translator -> Server -> Tui -> LineEditor
-> ChatLoop (Turn.ps1 is dot-sourced per turn inside the chat loop).

## Key commands
`.help .model .agent .settings .tab .bg .tasks .kill .proxy .serve .speak .stop
.ttsmodel .chat .cmdstyle .toolhistory .thinking .expand .compact .save
.exportsession .loadsession .shot .output .usage .skills .auth .ask .grounding
.effort .streaming .replay .q` plus slash aliases (`/help /new /models ...`).


## Fix pass: payload integrity + PS 5.1 hardening (gemma.ps1)

Symptom addressed: models "glitch" on the merged build - tool calls printed as
plain text, and a suspicion that script code reaches the request payload.

1. `gemma.ps1` - added `Assert-GemmaPayloadShape`, a structural guard that runs
   before every request. It checks part KEYS and VALUE TYPES only (never message
   content): a foreign object in a part (ErrorRecord, ScriptBlock, ArrayList,
   bare string) is dropped or blanked and reported in red, instead of letting
   `ConvertTo-Json` serialize .NET source/type dumps into the payload. Module
   loading now goes through `Resolve-GemmaModule`, so a missing module produces
   a clear "installation is incomplete" message instead of a cryptic error.
   Collections use `New-Object`; no PS 7-only syntax (verified by scan).
2. `agent/Tools.ps1` - the full toolset is declared by default for every
   provider (opencode parity). Intent-gated declarations were the direct cause
   of the model emitting tool calls as text when the keyword regexes missed.
   `$GEMMA_INTENT_GATED_TOOLS = $true` in `config/Defaults.ps1` restores the old
   gating. Also fixed the Antigravity override whose `$needsScreenshot = $true`
   was silently overwritten further down.
3. `providers/Nvidia.ps1` - `stream_options.include_usage` is no longer sent
   when `stream=false` (`.streaming off`); Turn.ps1 adds it only when streaming.
   That invalid combination made every non-streaming NVIDIA request fail.
4. `agent/Turn.ps1` - one-line hook invoking the guard at the top of each turn.

Win 7 / Windows PowerShell 5.1: all edits avoid `??`, `?.`, ternaries,
`-Parallel`, `-AsHashtable`; files keep UTF-8 BOM + CRLF like the rest of the tree.

Verification: tests/Test-FixPass.ps1 (36 assertions, PowerShell 5.1+/7):
syntax-parse 43 files, module load in gemma.ps1 order, tool-declaration
policy (full set + gating flag + command mode), NVIDIA payload shape,
payload guard leak/drop/placeholder behavior, clean-payload no-op + JSON round-trip.


## Fix pass: TUI real-world feedback (payload-guard noise, completion latency, multiline paste)

Symptom addressed (from live use on Antigravity/gemini-2.5-flash-lite): the
`[payload-guard] ... unexpected field(s) thoughtSignature` warnings reprinted on
every request; TUI menu completion felt slow; multiline pasting into the editor
was fragile.

1. `gemma.ps1` - `Assert-GemmaPayloadShape` now knows the full Gemini Part
   schema (snake_case + camelCase): `thoughtSignature`/`thought_signature`,
   `thought`, `inline_data/inlineData`, `functionCall/_call`,
   `functionResponse/_response`, `fileData/_data`, `executableCode/_code`,
   `codeExecutionResult/_result`, `videoMetadata/_metadata`. A thinking
   model's history is legal and produces zero output. Genuinely unknown
   fields are downgraded to advisory notices, deduped per distinct field
   combination per session (Turn.ps1 prints them once, DarkGray). Issues
   (dropped/blanked parts) still surface, now Yellow instead of Red spam.
2. `providers/Antigravity.ps1` - `Invoke-AntigravityPost` gained a TimeoutSec
   parameter (default 300 for `generateContent` chat turns; 25 s explicit on
   `loadCodeAssist`/`fetchAvailableModels` catalog calls) so a hung endpoint
   can no longer stall model discovery. Removed ~43 lines of dead duplicated
   code after the early `return` in `Get-AntigravityModels`.
3. `ui/ModelPicker.ps1` - Tab completion never blocks the editor on network
   I/O anymore: per-provider model lists are served stale-while-revalidate
   (any cached list answers instantly; refreshes happen via `.model` /
   `.model refresh`). Lists persist to `~/.gemma/model-completion-cache.json`
   and warm-start the next session (`$GEMMA_MODEL_CACHE_DISK = 'off'`
   disables). Empty fetch results no longer poison the cache. The `.model`
   browse picker prints a one-line "[Fetching model catalogues...]" hint and
   falls back to the last known list when every provider fetch fails.
   Editor-side calls pass `-Quiet` so hints never scribble over menu geometry.
4. `ui/LineEditor.ps1` - bracketed paste mode (DECSET 2004): enabled on
   entry for VT-capable terminals (WT_SESSION/ConEmu/TERM, gated by
   `$GEMMA_BRACKETED_PASTE`), disabled in a `finally` on every exit path. The
   ESC[200~ ... ESC[201~ payload is consumed with a state machine that
   flushes partial-marker confusion, caps runaway pastes at 2 MB, normalizes
   CRLF/CR to LF, expands tabs (so pasted indentation never triggers Tab
   completion), and strips NUL/control characters. Large pastes print a
   one-line "[pasted N line(s), M chars]" receipt. Paste works during
   history-search and with the completion menu open. The legacy keystroke
   burst path (conhost) was hardened: StringBuilder accumulation (one
   undoable edit + one redraw instead of per-char inserts), CR/LF dedupe,
   20 ms grace for chunked delivery, tabs-in-paste expand to spaces, and a
   trailing CR/LF glued to a paste is treated as pasted text, not a submit
   (safe-paste: Enter still submits; paste-with-trailing-newline no longer
   auto-submits).
5. `ui/LineEditor.ps1` + `agent/ChatLoop.ps1` - `Start-GemCommandWarmup`
   pre-computes the `!command` completion list on a background runspace
   while the user reads the banner, so the first `!<cmd>` Tab is instant
   (Get-Command over PATH took 1-3 s).
6. `ui/Theme.ps1` - `.help` documents Ctrl+J (newline) and paste behavior.
7. `config/Defaults.ps1` - new settings: `$GEMMA_BRACKETED_PASTE`,
   `$GEMMA_PASTE_TAB_WIDTH`, `$GEMMA_MODEL_CACHE_DISK`.

Windows PowerShell 5.1 compatibility: no `??`, `?.`, ternaries or `-Parallel`;
the warm-up uses `[powershell]::Create()` + a synchronized hashtable.

Verification: new `tests/Test-TuiFix.ps1` (61 assertions) - parse 44 files,
module load in order, guard notices
(thoughtSignature silent, dedupe, unknown-field advisory, hard issues kept),
paste normalization (CRLF/CR/tabs/NUL/control/unicode), command warm-up
(background + adoption + lazy fallback), model completion latency
(disk round-trip, stale-serve instant, no cache poisoning, provider
prefixes), structural wiring (bracketed paste, timeouts, warm-up hook,
-quiet completion), completion layout math. Plus the existing
`tests/Test-FixPass.ps1` (36 assertions) still passes untouched.
