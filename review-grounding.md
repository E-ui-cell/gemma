# Review: gemma-thin (mira\gemma) - grounding, turns, and context handling

Date: 2026-12-15
Scope: `C:\Users\Jeroen\Documents\gemma-thin\mira\gemma` (reviewed only - NOT modified).
Companion review: `gemma-opencode\review-grounding.md` covers the Desktop\gemma.ps1 patches and the gemma-opencode modular version.

The thin tree is a third variant of the same codebase: modular like gemma-opencode, but with a **different and partly older** feature set. It has Groq + streaming + TTS that gemma-opencode lacks, but it is **missing** gemma-opencode's context-window management entirely.

---

## 1. Layout

- `gemma.ps1` (2.6 KB launcher) dot-sources config/, providers/ (GeminiApi, OpenAI, Antigravity, **Groq**), agent/ (ChatLoop, Turn, Conversation, Execution, Tools, Settings, Skills, **Tts**), ui/, windows/.
- `backups\gemma-desktop-old.ps1` is the 142 KB standalone Desktop script (same size as Desktop\gemma.ps1.bak).
- `TODO.md` (47 KB) documents the thin-rewrite plan and deferred fixes.

## 2. Grounding / search - SAME bugs as the other versions, plus one new twist

### 2.1 Keyword preflight still present
- `agent\Turn.ps1:29-33`: `Test-GemmaSearchIntent` + `Invoke-GemmaAntigravityGoogleSearchPreflight` for Antigravity, identical to gemma-opencode.
- `providers\Antigravity.ps1:500`: `Test-GemmaSearchIntent` with the same freshness-regex design (the `live`+`show` false-trigger class of bugs).
- `providers\Antigravity.ps1:583`: preflight still throws `This request needs Google Search, but grounding is OFF` - no fallback engine.

### 2.2 New: client-side tool gating by keyword analysis (agent\Tools.ps1)
This version does something neither other variant has: `Get-GemmaToolConfiguration` analyzes the user's input with large regex sets (English **and Ukrainian**) and decides *which tools to even declare*:
- `$needsDateTime`, `$needsPowerShell`, `$needsCmd`, `$needsQuickWeb`, `$needsSkill`, `$needsWebSearch` flags gate each `functionDeclaration` (Tools.ps1:56-77).
- Follow-up detection: if the last 8 history turns used a tool, that tool stays declared (`$recentToolNames`).

**Assessment:** this is the opposite direction from the industry pattern (Gemini CLI/Claude/OpenAI declare the full toolset and let the model choose). Keyword-gated declarations risk the model not seeing a tool it needs - the same false-negative class as the old grounding triggers, just inverted. The follow-up heuristic is reasonable; the keyword gating is not. If anything is ported anywhere, the follow-up idea is worth keeping; the regex gating should go.

### 2.3 New: grounding-policy system instruction
- `agent\Conversation.ps1:232-266` `Add-GemmaAntigravitySearchCapabilityInstruction`: appends a policy paragraph to the system instruction every Antigravity request ("Native Google Search is host-managed... Never claim it ran unless grounded results are attached"; or the OFF variant). This is a clean idea - honest about host-managed search - but it only makes sense with the preflight; with model-driven `web_search` it should be rewritten.

### 2.4 web_search handler (agent\Tools.ps1:224-232)
- Grounding OFF returns a hard error hashtable (no fallback engine - the Bing fallback added to Desktop\gemma.ps1 does not exist here).
- `web_search` declared only for the `gemini` provider (line 74), not Antigravity.

## 3. Turn handling - mixed bag vs gemma-opencode

### Better than gemma-opencode
- **Per-turn tool budgets** (`Turn.ps1:1895-1938`, Defaults.ps1:108-111):
  - `MIRA_MAX_TOOL_CALLS_PER_RESPONSE = 8`, `MIRA_MAX_TOOL_CALLS_PER_TURN = 16`, `MIRA_MAX_TOOL_ROUNDS = 32`.
  - `MIRA_MAX_TOOL_OUTPUT_CHARS_PER_TURN = 24000` - `Limit-GemmaToolResultOutput` (Conversation.ps1:269) caps cumulative tool-output chars per turn and marks truncated results with `output_truncated = $true`. An escape hatch `$MIRA_TOOL_LIMITS_UNLIMITED` exists.
  - This is the missing answer to "session filled with tool output": thin caps output *per turn*, though it truncates destructively (no offload/retrieval like the Desktop `get_tool_output` patch).
- **Batch cancellation semantics** (Turn.ps1:1914-1985): if the user denies one command in a parallel batch, earlier results are retained, remaining calls are marked `skipped`, and a retained note is added so the model does not repeat the batch. Clean design.
- **Parallel function-response batching** (Turn.ps1:1971-1974): all functionResponses for one model turn go into a single user Content object for Gemini, per protobuf requirements; OpenAI-compatible providers get one message per call. Correct protocol handling.
- **Streaming**: SSE streaming for Gemini/Antigravity/OpenAI/Groq with visible-prefix replay handling and bounded empty-stream retry (Turn.ps1 has 58 streaming references; `.streaming` command).
- **Groq provider** (providers\Groq.ps1): catalogue, Chat Completions, SSE, tool-call conversion, model-specific reasoning controls, 429 no-rotation safeguard.
- **TTS** (agent\Tts.ps1, lazy-loaded): `.speak`/`.replay`/`.stop`, Ctrl+Tab TTS model picker, 4-model fallback rotation, non-blocking playback.
- **Usage stats** (agent\Settings.ps1): per-provider input/output token accounting with `.usage`.

### Worse / missing vs gemma-opencode
- **No context-window management at all.** `Conversation.ps1` has no `Get-GemmaContextTokenLimit`, `Get-GemmaTurnEstimatedTokens`, `Limit-GemmaHistory`, `Test-GemmaContextOverflowError`, or `Invoke-GemmaHistoryCompaction`. There is no proactive trimming and no reactive trim-and-retry. A long session with big tool outputs will hit the context limit and the session sticks (only `.clear` or manual `.exportsession`/`.loadsession` helps). This is exactly the failure mode reported for the old Desktop script - gemma-opencode fixed it; thin never got the fix.
- **Tool-round overflow aborts the turn** (Turn.ps1:37-39) instead of gemma-opencode's "revoke tools and ask for a final answer" fallback (gemma-opencode Turn.ps1:35-42).
- `MIRA_MAX_TOOL_ROUNDS = 32` here vs `9932` in the other variants - reasonable, but combined with the hard throw it means long tool chains die mid-work.

## 4. Comparison table

| Feature | Desktop\gemma.ps1 (patched) | gemma-opencode | gemma-thin\mira\gemma |
|---|---|---|---|
| Keyword search triggers | removed | present (bug) | present (bug) + tool-declaration gating |
| `.grounding off` fallback | Bing scrape | none (throws) | none (throws) |
| web_search for Antigravity | yes (tool) | no (preflight only) | no (preflight only) |
| Tool output offload + retrieval | yes (`get_tool_output`) | no (20 KB truncation) | no (24 KB/turn cumulative cap + flag) |
| Proactive context trimming | stub-compaction (150k budget) | estimator + whole-turn drops | **none** |
| Reactive overflow retry | compaction + 1 retry | bounded 3 retries, force-trim to 4096 | **none** |
| Tool-round overflow behavior | throws | revoke tools, ask for final answer | throws |
| Streaming | no | yes | yes |
| Providers | gemini, antigravity | + openai, nvidia, opencode | + openai, groq |
| TTS | no | no | yes |
| Batch-cancel semantics | no | no | yes |

## 5. Recommendations

1. **Port context management into thin**: the gemma-opencode `Conversation.ps1` block (`Get-GemmaContextTokenLimit` / estimator / `Limit-GemmaHistory` / `Test-GemmaContextOverflowError` / `Invoke-GemmaHistoryCompaction`) plus the `Turn.ps1:48` pre-request call and `Turn.ps1:1544` reactive retry. Thin's `Conversation.ps1` is structured the same way, so this is a near-direct copy.
2. **Remove the keyword tool-gating in `Tools.ps1`** (keep the follow-up-stickiness heuristic if desired). Declare the full toolset and let the model choose, matching the Desktop patch direction.
3. **Apply the grounding fixes** (delete preflight + intent regex; `web_search` as a tool for both providers; Bing fallback when grounding OFF) - identical to the Desktop patch.
4. **Combine the best output-management ideas**: thin's per-turn cumulative cap (24 KB) prevents single-turn blowups; the Desktop tool-memory offload preserves data across turns. Both together: cap per turn, offload to disk, allow retrieval via `get_tool_output`.
5. **Adopt gemma-opencode's tool-limit fallback** (revoke tools, request final answer) instead of thin's hard throw.
6. Keep thin's batch-cancel semantics and parallel-response batching - they are the most protocol-correct implementations of the three variants.

## 6. Notes

- `TODO.md` confirms known deferred items (input editor regressions, startup latency, Groq live validation) - grounding/context work is not on its list, which is why these reviews matter.
- `backups\gemma-desktop-old.ps1` equals the pre-patch Desktop script; the patched Desktop version with grounding fixes lives only at `C:\Users\Jeroen\Desktop\gemma.ps1`.

---

## 8. Fix status (2026-12-15, post-review patch)

Applied to this tree (backup: `backups\pre-grounding-fix-20261215204448.zip`):

1. **Preflight removed**: `Test-GemmaSearchIntent` + `Invoke-GemmaAntigravityGoogleSearchPreflight` deleted from `providers\Antigravity.ps1`; the preflight call removed from `agent\Turn.ps1`. No keyword-triggered search remains.
2. **`web_search` ungated**: always declared (`agent\Tools.ps1`); the handler now falls back to the new `Invoke-GemmaFallbackWebSearch` (Bing scrape, ported from the Desktop patch) when grounding is OFF, no OAuth backend exists, or Google Search fails. No turn kill in any path.
3. **Context management ported** from gemma-opencode into `agent\Conversation.ps1`: `Get-GemmaContextTokenLimit` (with new `$MIRA_CONTEXT_TOKENS` config in `Defaults.ps1`, empty = reactive-only), `Get-GemmaTurnEstimatedTokens` (~4 chars/token estimator), `Limit-GemmaHistory` (whole-turn drops, pairing-safe), `Test-GemmaContextOverflowError`, `Invoke-GemmaHistoryCompaction`. Wired into `Turn.ps1`: proactive compaction before every request; reactive trim-to-4096 + retry (bounded to 3) on context-length errors.
4. **Tool-round overflow**: now revokes tools and requests a final answer instead of throwing (gemma-opencode behavior).

Verified: full-tree parse 0 errors; context functions smoke-tested (estimator, drops, overflow detection, config lookup); Bing fallback live-tested earlier (8/8 results).

Still open (not done): spill/paging output offload (thin has no spill system at all - only the 24 KB per-turn cap), ON-variant policy text reconciliation, `fuuck.json`-style tidy-up (n/a here), interactive live test.