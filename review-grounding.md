# Review: grounding, turn handling, and context management

Date: 2026-12-15
Scope: `C:\Users\Jeroen\Desktop\gemma.ps1` (standalone, patched) and `C:\Users\Jeroen\Documents\gemma-opencode\gemma.ps1` (modular, reviewed only - not modified).

---

## 1. The original problems (from Desktop\test.txt log)

1. **False grounding triggers.** `Test-GemmaSearchIntent` matched the word `live` (freshness regex) plus `show` (verb list), so the message "page show only text, no grid with playing streams: **Live** Streams Grid" was classified as a search request. Any message containing `latest`, `today`, `newest`, `live`, etc. plus a common verb would trigger a mandatory Google Search preflight.
2. **Hard failure on missing grounding metadata.** The preflight sent the search to the *currently selected* model (`gemini-2.5-flash-thinking`); when that model returned no `groundingMetadata`, the script threw and killed the entire turn: `[API Failure]: ... did not return Google Search grounding metadata.`
3. **`.grounding off` blocked instead of falling back.** With grounding off, a request classified as search-worthy threw `This request needs Google Search, but grounding is OFF` and aborted the turn. The only workaround was spacing out characters to break the regex.

## 2. How other coding agents do it

Universal pattern: **search is a tool, not a client-side decision.**

- **Gemini CLI**: `google_web_search` declared as a regular function alongside `run_shell_command`, `read_file`, etc. Model decides per turn; nothing forced by regex.
- **OpenAI (ChatGPT/Codex)**: `web_search` hosted tool; model emits search calls mid-task; results returned as tool results. No preflight classification.
- **Claude / Anthropic**: `web_search` server tool declared in `tools`; model calls it when it judges knowledge stale; results come back as tool-result blocks.
- **Gemini API directly**: `tools: [{googleSearch: {}}]` with `functionCallingConfig: AUTO` - model-driven; `groundingMetadata` attached when the model actually searched.

Client code only *gates* search (permissions, on/off switches); it never *triggers* it.

## 3. Changes applied to Desktop\gemma.ps1 (backup: gemma.ps1.bak)

### 3.1 Keyword triggers removed
- Deleted `Test-GemmaSearchIntent` and `Invoke-GemmaAntigravityGoogleSearchPreflight` entirely, plus the preflight call in the chat loop. No freshness/news regex classification remains.
- `web_search` is now declared as an ordinary tool for **both providers** (Gemini API and Antigravity), with a description instructing the model to search when it does not know something or needs current/fresh data (prices, versions, pools, databases).

### 3.2 `.grounding off` fallback engine
- New `Invoke-GemmaFallbackWebSearch`: scrapes Bing search results (no OAuth), unwraps the `/ck/a` redirect via the `u=a1<base64url>` parameter, returns up to 8 titled results.
- `web_search` handler: grounding ON -> Google Search via Antigravity OAuth (existing path); grounding OFF -> Bing fallback; fallback failure -> clean tool error so the turn survives and the model answers with an unverified caveat.
- Note: DuckDuckGo was the first fallback tested but both `html.duckduckgo.com` and `lite.duckduckgo.com` serve a bot-challenge page to this machine, hence Bing. Verified live: 10/10 results parsed with correct URL unwrapping.

### 3.3 Tool output memory (opencode/pi-style offload)
- `Save-GemmaToolOutput`: outputs over `MIRA_TOOL_MEMORY_MAX_BYTES` (200 KB) from `run_powershell`/`quick_web` are written to `%LocalAppData%\MiraToolMemory\` and replaced in context by a head (4 KB) + tail (2 KB) summary containing a memory id (`tm_N_timestamp`). Entries expire after 24 h.
- New `get_tool_output` tool: model pages through full output by id with `start`/`length` character offsets; response reports `total_chars` and `more` so the model can request the next chunk.

### 3.4 Context never stops working (first iteration)
- **Proactive**: when `usageMetadata.promptTokenCount` exceeds `MIRA_CONTEXT_TOKEN_BUDGET` (150k), `Invoke-GemmaContextCompaction` replaces large `functionResponse` payloads in old turns (>4 KB JSON) with short stubs; the 6 most recent turns are untouched. The round is dropped and re-issued with compacted history.
- **Reactive**: HTTP 400 responses matching token/context-limit phrasing trigger the same compaction + one retry instead of failing the turn.

## 4. Review of the modular version (gemma-opencode) - NOT modified

The modular turn machinery (`agent\Turn.ps1`, `agent\Conversation.ps1`) has a **better context-management design** than the Desktop patch:

1. **Cheap estimator**: `Get-GemmaTurnEstimatedTokens` - ~4 chars/token over text + functionCall/functionResponse JSON; images counted as 4096 tokens. No tokenizer dependency.
2. **Whole-turn dropping**: `Limit-GemmaHistory` removes *whole oldest turns* until under the limit - this can never break functionCall/functionResponse pairing, unlike stub-based compaction which rewrites parts in place.
3. **Configurable limit**: `$GEMMA_CONTEXT_TOKENS` table (per-model keys win over per-provider); empty = react-only. NVIDIA provider reads the advertised `context_window` from its catalog.
4. **Bounded reactive retry**: up to 3 retries; on context-length error force-trims to 4096 tokens and retries the round; `Test-GemmaContextOverflowError` matches a wide set of provider error phrasings across Gemini/OpenAI/NVIDIA.

### Known issues remaining in the modular version
- `agent\Turn.ps1:27-29` still calls `Test-GemmaSearchIntent` + `Invoke-GemmaAntigravityGoogleSearchPreflight` (same false-trigger bugs as the old Desktop script).
- `providers\Antigravity.ps1:449-450` still throws on `.grounding off` instead of falling back.
- No tool-output offload: only the 20 KB hard truncation (`Execution.ps1:529`), which silently loses data the model may need later.
- Nice touch worth copying: at `MIRA_MAX_TOOL_ROUNDS`, tools are revoked and the model is asked for a final answer instead of aborting the turn (`Turn.ps1:35-42`).

## 5. Recommended follow-ups

1. Port the modular estimator + whole-turn-drop pruning into Desktop\gemma.ps1 (replaces or supplements stub compaction; whole-turn drops are strictly safer for tool pairing).
2. Apply the grounding fixes (sections 3.1-3.2) to the modular version as well.
3. Add the tool-output offload (section 3.3) to the modular `Execution.ps1`.
4. Consider the tool-limit "ask for final answer" behavior from `Turn.ps1:35-42` for the Desktop script.
5. Verify Antigravity models actually execute the `web_search`/`get_tool_output` function calls (the `run_powershell` loop already works, so the mechanism should ride the same path).
6. Tune `MIRA_CONTEXT_TOKEN_BUDGET` to the real context windows in use (150k assumes large windows; lower to ~100k for 2.5-flash-heavy sessions).

## 6. Validation status

- Desktop\gemma.ps1: PowerShell AST parse - 0 errors; UTF-8 BOM preserved (required for Windows PowerShell 5.1 + box-drawing characters).
- Bing fallback: live-tested, parses correctly.
- Not yet live-tested end-to-end: web_search tool invocation on Antigravity provider, tool-memory offload, compaction paths.