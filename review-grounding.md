# Review: gemma-hydro - grounding, turns, context, and new subsystems

Date: 2026-12-15
Scope: `C:\Users\Jeroen\Desktop\gemma-hydro` (reviewed only - NOT modified).
Companion reviews: `gemma-opencode\review-grounding.md`, `gemma-thin\mira\gemma\review-grounding.md`.

Hydro is the most advanced of the four variants. It already implements the model-driven grounding direction ("hydrogen-rev step 1") and has the best tool-output management of any variant. The remaining problems are narrower than elsewhere: dead legacy code, keyword-gated declarations still controlling which search tool the model sees, and the complete absence of context-window overflow recovery.

---

## 1. Layout

- `gemma.ps1` launcher: adds `-Serve` (local proxy server mode), `-Model`, `-Help`; lazy TTS loading; startup profiling hook (`MIRA_PROFILE_STARTUP=1`).
- Providers: GeminiApi, OpenAI, Groq, Nvidia, **LocalProxy**, OpenCode, Antigravity, **Endpoints** (endpoint fallback for Antigravity).
- New subsystems vs other variants: **agents/** markdown agent definitions (airi, build, explore, plan, research, reviewer) + `agent\Agents.ps1` + `agent\Subagents.ps1` (spawn/poll/stop subagent jobs), **proxy\Server.ps1 + Translator.ps1** (OpenAI-compatible local HTTP proxy for external agents, `/v1/chat/completions` JSON+SSE), **tests\** (module + syntax test runners), `ui\FoldBlocks.ps1`, `agent\Sessions.ps1`.

## 2. Grounding - mostly fixed, with leftovers

### 2.1 The preflight is GONE from the live path (good)
- `agent\Turn.ps1:32-38` documents the new design explicitly: no mandatory `Test-GemmaSearchIntent` gate, no separate preflight round-trip.
- Two model-driven paths replace it (Turn.ps1:9, 93-101):
  - **No local tools + grounding ON**: native `googleSearch` attached directly to the answer request (`$attachNativeGrounding`), with `includeServerSideToolInvocations` on Antigravity.
  - **Local tools + grounding ON**: a callable `google_search` function tool (Tools.ps1:339-355) runs an isolated native-Search request via `Invoke-GemmaAntigravityGoogleSearchForQuery` when the model chooses.
- Grounding OFF: neither path attached nor declared - no turn kill. This is the correct industry pattern and matches the Desktop patch direction.

### 2.2 Leftover bugs
1. **Dead legacy code still in `providers\Antigravity.ps1`**: `Test-GemmaSearchIntent` (line 654) and `Invoke-GemmaAntigravityGoogleSearchPreflight` (line 708, still throws `grounding is OFF`). The preflight has no callers, but the intent regex *does* still run - see next point. Delete both functions.
2. **Keyword gating still decides search visibility** (`agent\Tools.ps1:83-88`): `$needsWebSearch = (Test-GemmaSearchIntent -Text $text) -or (follow-up with recent web_search)`. So the `web_search` declaration (and, indirectly, the Antigravity `google_search` declaration when it is the only tool candidate) is still gated by the old freshness regexes - the `live`+`show` class of false positives can still hide the search tool from the model. The follow-up-stickiness half is good; the regex half should go (declare unconditionally when grounding is ON, as the Desktop patch does).
3. **`.grounding off` has no fallback engine** (Tools.ps1:561-584): both `web_search` and `google_search` handlers return hard error hashtables. The Desktop patch's Bing scrape fallback does not exist here. Note `Invoke-GemmaWebSearchWithProvider` (Antigravity.ps1:966-992) already has a nice provider cascade (Antigravity native -> Tavily API key -> research model -> Gemini API key) - worth extending with the Bing scrape as the last resort instead of throwing.
4. **Search-capability policy instruction** (`Conversation.ps1:239-245`): the OFF-variant policy text is fine; the ON-variant text in other variants described host-managed preflight search and should be re-checked against the new model-driven design (the ON text here still says "host-managed" in thin/opencode; hydro's version at Conversation.ps1:242-245 needs a read-through for consistency with the two new paths).

## 3. Tool output management - best of all variants

Three cooperating mechanisms (this is the answer to "session filled with tool output"):

1. **Inline spill** (`Save-GemmaToolOutputSpill`, Conversation.ps1:412-435): outputs over `MIRA_TOOL_SPILL_THRESHOLD_CHARS` (8 KB) are written to `~/.gemma/tool-output/` and replaced in context by a 2 KB head + 1.5 KB tail preview with the file path. TTL/size cleanup (100 MB / 7 days).
2. **Retrieval tool** (`get_spilled_output`, Tools.ps1:201 + handler 636): model reads a spill file back by path; `Get-GemmaSpilledToolOutput` validates the path stays under `~/.gemma/tool-output` (path-traversal guard). Reads return the WHOLE file with no offset/length paging - large spills will re-blow the context when read back. The Desktop patch's `start`/`length`/`total_chars`/`more` paging is the fix to port here.
3. **Completed-turn stripping** (`Remove-GemmaCompletedTurnToolExchanges`, Conversation.ps1:476-513): in the default `exclude` mode, after the final answer of a turn, all functionCall/functionResponse exchanges of that turn are removed from context and archived to `$script:TurnArchive` (Turn.ps1:2247-2249). The model keeps only the final answer - maximum context savings. Modes: `exclude` (default) | `prune` (keep exchanges but spill/prune old outputs over a 40 KB recent-window budget, `Invoke-GemmaPruneHistoryToolOutputs`) | `keep`. Switchable via `.toolhistory`.

Plus per-turn budgets carried over from thin: 8 calls/response, 24 KB output/turn cap (`Limit-GemmaToolResultOutput`), 32 tool rounds. `MIRA_MAX_TOOL_CALLS_PER_TURN` is 9999 here vs 16 in thin - effectively uncapped per turn.

**Assessment:** this is the right architecture. One wrinkle: `exclude` mode strips exchanges *after* the final answer, so within a long tool chain the full outputs still accumulate during the turn - the per-turn 24 KB cap and spill are what bound that, which is fine.

## 4. Context window - THE remaining critical gap

- No token estimator, no proactive trimming, **no reactive trim-and-retry on context-length errors** anywhere in `agent\` (no `Get-GemmaContextTokenLimit`, `Limit-GemmaHistory`, `Test-GemmaContextOverflowError`, `Invoke-GemmaHistoryCompaction` equivalents).
- The only safety nets are the per-turn caps and the manual `.compact` command (Settings.ps1:523-544: archives oldest turns into `TurnArchive`, inserts a `[System notice...]` marker, keeps >= 20 turns and never splits the active turn).
- Net effect: a long session in `keep` or `prune` mode can still hit the model's context limit and stick, same failure mode as the original Desktop bug. gemma-opencode has the complete fix (estimator + whole-turn drops + bounded retry); none of it exists here.

## 5. Other observations

- **Tool-round overflow throws** (Turn.ps1:55-57) instead of gemma-opencode's "revoke tools, request final answer" fallback.
- **OpenCode provider is single-shot**: Turn.ps1:39-50 sends the prompt, gets a reply, no tools, no history accumulation beyond the reply text. Fine as a fallback backend; document it as such.
- **Proxy server** (proxy\Server.ps1): exposes GEMMA's models as an OpenAI-compatible endpoint for external coding agents; loopback by default, token required off-loopback, upstream keys never returned. `/v1/responses` returns 501 (not translated yet). The Translator (32 KB) handles Anthropic-style headers too - promising for hooking up external agents to Antigravity models.
- **Agents system**: markdown-defined agents with per-agent tool allow-lists (`Resolve-GemmaAgentToolAllowed`); `google_search` declaration correctly respects `web_search:false` on the active agent (Tools.ps1:337-343 - noted as a "3-review Step 1" fix). Plan mode strips execution tools (Tools.ps1:327-329).
- **Keyword tool-gating generally** (inherited from thin): `Tools.ps1` decides declarations via English+Ukrainian regexes (`$needsPowerShell`, `$needsCmd`, `$needsFileTools`, `$needsDateTime`, `$needsQuickWeb`, `$needsSkill`). Same risk as thin: model may be denied a tool it needs. The follow-up-stickiness heuristic is worth keeping; consider declaring the full set.
- `fuuck.json` (370 KB) at repo root looks like a stray session/debug dump - probably should not be committed.

## 6. Comparison across all four variants

| Feature | Desktop (patched) | opencode | thin | **hydro** |
|---|---|---|---|---|
| Preflight removed | yes | no | no | **yes (live path)** |
| Model-driven search tool | yes (web_search) | no | no | **yes (google_search + native attach)** |
| Keyword gating of search | removed | present | present | **present (leftover, Tools.ps1:83-88)** |
| `.grounding off` fallback | Bing scrape | none | none | none (but has provider cascade to extend) |
| Tool output offload | memory + paging | 20 KB truncation | 24 KB/turn cap | **spill to disk + retrieval + per-turn cap** |
| Retrieval paging | yes (start/length) | n/a | n/a | **no (whole-file reads)** |
| Completed-turn stripping | no | no | no | **yes (exclude/prune/keep modes)** |
| Context estimator + trimming | stub-compaction | **yes** | none | none |
| Reactive overflow retry | 1 retry | **3 bounded** | none | none |
| Tool-round overflow | throws | revoke + final answer | throws | throws |
| Agents/subagents | no | no | no | **yes** |
| Proxy server mode | no | no | no | **yes** |
| Test runners | no | no | no | **yes** |

## 7. Recommendations (in priority order)

1. **Add context-window recovery**: port gemma-opencode's estimator + whole-turn-drop `Limit-GemmaHistory` + bounded reactive retry into hydro's `Conversation.ps1`/`Turn.ps1`. With hydro's `exclude`/`prune` modes this becomes belt-and-braces; `keep` mode needs it most.
2. **Delete dead `Test-GemmaSearchIntent` + preflight from Antigravity.ps1** and **ungate the `web_search`/`google_search` declarations** (drop `Test-GemmaSearchIntent` from Tools.ps1:83-88; keep the follow-up heuristic).
3. **Add paging to `get_spilled_output`** (`start`/`length`, report `total_chars` + `more`) - port from the Desktop `get_tool_output` design. Without it, reading back a 500 KB spill re-fills the context.
4. **Add the Bing scrape fallback** to `Invoke-GemmaWebSearchWithProvider`'s cascade as the last resort when grounding is OFF (or when all configured engines fail).
5. **Tool-round overflow**: adopt gemma-opencode's revoke-tools-and-ask-for-final-answer instead of throwing.
6. Tidy: remove `fuuck.json`; reconcile the ON-variant search policy instruction with the new two-path design.