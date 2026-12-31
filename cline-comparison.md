# GEMMA vs Cline: context window, turns, tools, and model guidance

Comparison of how [Cline](https://github.com/cline/cline) (v4.1.30, studied from source)
handles context economy versus GEMMA, and what was ported into GEMMA's PowerShell code.

## 1. Context window management

| Aspect | Cline | GEMMA (before) | GEMMA (after port) |
|---|---|---|---|
| Trigger | Compact at 90% of window (`COMPACTION_TRIGGER_RATIO`), provider-reported input tokens floor the char estimates | Trim only when configured (`$GEMMA_CONTEXT_TOKENS`) or reactively after a 400 context error | Unchanged trigger, but proactive trimming now stops at **85% of the window** (`$GEMMA_CONTEXT_TARGET_RATIO`, Cline's target-ratio pattern) so estimate error cannot bounce straight into another overflow |
| What gets removed | Older messages replaced by a **summary of the dropped work** (`basic-compaction.ts` `<SYSTEM_NOTICE>` blocks; agentic mode optionally LLM-summarizes via `summarize-conversation.ts`) | Oldest whole turns **silently dropped** (`Limit-GemmaHistory`) - the model lost all trace of prior work | Oldest turns are dropped **and summarized** into one rolling `[compacted work summary]` note (deterministic, no LLM call): user requests, tool calls/results, last 3 assistant conclusions; later compactions merge into the same note instead of stacking |
| Recent history protection | `findCutIndex` preserves ~20k recent tokens, never summarizes away the latest typed user prompt | Never trims the last turn (`Count -gt 1` guard) | Unchanged (equivalent protection) |
| Manual compaction | `/condense` slash command | `Invoke-GemmaCompact` (LLM structured summary, manual) | Unchanged - the deterministic note covers the automatic path, the LLM summary remains for manual use |

## 2. Turns

| Aspect | Cline | GEMMA |
|---|---|---|
| Turn model | Each API call is an iteration; tool rounds append messages to one conversation; compaction runs before every request | One user turn = many API rounds (`$GEMMA_MAX_TOOL_ROUNDS = 3200`); compaction runs before every request in `Turn.ps1` |
| Recovery on overflow | `overflowRecovery` forces deterministic basic compaction (never LLM-dependent) after a provider context rejection | Reactive trim (`Limit-GemmaHistory -LimitTokens 4096 -Force`) + retry; self-heal path now detects note changes via `Get-GemmaHistoryNoteText` |
| Result | Model keeps a trace of its own actions across compaction | Same, after the port |

## 3. Tools

| Aspect | Cline | GEMMA (before) | GEMMA (after port) |
|---|---|---|---|
| Tool result storage | Full in session, but **truncated to 2,000 chars** when serialized for compaction (`TOOL_RESULT_CHAR_LIMIT`, `FILE_CONTENT_CHAR_LIMIT`) | Full forever in history; only emergency trims | Request-time bounding: newest **6** tool results verbatim, older ones truncated to **2,000 chars** + stub (`ConvertTo-GemmaBoundedToolOutputs`, `$GEMMA_TOOL_OUTPUT_KEEP_COUNT/_KEEP_CHARS`); shared history keeps full fidelity |
| Images | File/image blocks bounded similarly | `ConvertTo-GemmaBoundedContents` (opencode boundMedia pattern) | Unchanged |
| Tool definitions | Provider-native tool schemas + model-tool routing | Gemini function declarations / OpenAI tools per provider | Unchanged |## 4. What Cline tells models (system prompt) - and what GEMMA now tells theirs

Cline's system prompt (`sdk/packages/shared/src/prompt/system/act.ts` + `cline.ts`) gives
every model:

1. An `<env>` block: platform, date, IDE, working directory.
2. Workspace metadata: git branch + latest commit hash (the model knows the repo state).
3. Working rules: gather context before acting, use only confirmed libraries, no
   placeholders, show planning, absolute paths, parallel tool calls, **verify edited
   files at the end**, summarize when done.
4. Mode contracts (plan/act/yolo) and per-project rules (`.clinerules`).

GEMMA's default prompt was minimal and models did not know the working directory,
the date, the git state, or that **completed work in a repo must be committed**.

Ported into `config\Defaults.ps1`:

- `Get-GemmaEnvironmentBlock` / `Update-GemmaSystemPromptEnvironment` /
  `Sync-GemmaSystemPromptEnvironment`: a dynamic `<environment>` block (platform,
  PowerShell version, date, working directory, **git branch / latest commit /
  uncommitted-change count**) appended to every system prompt (default, custom
  `.sysprompt`, `.agent` profiles) and refreshed before each request (throttled
  to 15 s). Idempotent marker-based replacement.
- Default system prompt extended with Cline-style working rules, including:
  *"When the working directory is a git repository and you completed file changes
  for a task, the work must be committed: stage the changed files and create a
  commit with a concise message... never push unless the user asks."*
  The existing `.ask`/`.autopilot` permission mode still gates the commit command.

## 5. Deliberately not ported (yet)

- **Agentic (LLM) compaction** (`agentic-compaction.ts`): GEMMA already has the manual
  LLM path (`Invoke-GemmaCompact`); the automatic path stays deterministic so recovery
  never depends on another successful API call (same principle as Cline's
  `overflowRecovery`).
- **Mode-notice plumbing** (`<user_input mode=...>` wrappers): GEMMA's plan agent is a
  separate prompt profile, not a per-message mode tag.
- **Provider-reported token floors** (`previousRequestInputTokens`): GEMMA's ~4
  chars/token estimate plus the 85% ratio covers the common case; could be added later
  from `usage.prompt_tokens` responses.

## Files changed by the port

- `config\Defaults.ps1` - settings (`$GEMMA_TOOL_OUTPUT_KEEP_COUNT/_KEEP_CHARS`,
  `$GEMMA_CONTEXT_TARGET_RATIO`), environment-block functions, prompt rules.
- `agent\Conversation.ps1` - `New-GemmaDroppedWorkSummary`,
  `Complete-GemmaCompactionNote`, `Get-GemmaHistoryNoteText`,
  `ConvertTo-GemmaBoundedToolOutputs`; `Limit-GemmaHistory` note insertion +
  carry-forward; `Invoke-GemmaHistoryCompaction` ratio + change detection.
- `agent\Turn.ps1` - per-request env sync; request-only bounded tool-output
  projection for all four payload builders.
