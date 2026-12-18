# Session Goal: Context Economy for the Gemma CLIs

Date: 2026-12-18
Goal: stop image and tool-output bloat from exhausting LLM context, keep payloads small, nothing written to disk, no re-encoding bloat.

## Repos (all changes committed AND pushed)

| Repo | Shortcut | Branch @ commit |
|---|---|---|
| gemma-opencode | C:\Users\Jeroen\Desktop\gemma-opencode.lnk | https://github.com/E-ui-cell/gemma/tree/opencode-gemma @ 145e38b |
| gemma-lite | C:\Users\Jeroen\Desktop\gemma-lite.ps1.lnk | https://github.com/E-ui-cell/gemma-lite/tree/main @ 6588359 |
| gemma-thin | C:\Users\Jeroen\Desktop\gemma-thin.lnk | https://github.com/E-ui-cell/mira/tree/thin @ fe5e107 |

(gemma-thin git root is C:\Users\Jeroen\Documents\GitHub\gemma-thin\mira, branch "thin")

## What was fixed (all 3 repos unless noted)

### 1. Image context leak (gemma-opencode only, 7715170)
- OpenAI/NVIDIA payload builders never ran image trimming; only Gemini did.
  Every history image was re-sent as base64 on every request.
- Fix: Build-GemmaOpenAIChatPayload / Build-GemmaOpenAIResponsesPayload /
  Build-GemmaNvidiaChatPayload now take -CurrentTurnStart and run
  ConvertTo-GemmaRequestContents (current turn inline, older turns = text stubs).
- Overflow-retry Remove-GemmaConsumedImages calls use -FromIndex $turnStartCount.
- gemma-lite and gemma-thin were already wired correctly.

### 2. Removed JPEG re-encode bloat (b59fcc1 / 82cd3ef / da0957f)
- No GDI+ JPEG re-encode anywhere. No quality constants, no downscaling.
- Screenshots sent as raw PNG (lossless, smaller for UI captures).
- .file / .shot attachments: raw bytes as-is, original mime type.
- ConvertTo-GemmaInlineImagePart is now a 3-line base64 passthrough.
- MIRA_MEDIA_JPEG_QUALITY deleted from all configs.
- ! command output shown locally only; never enters the model payload.

### 3. Tool-output bounding (145e38b / 6588359 / fe5e107)
Why leack.json still had a 251 KB run_powershell output:
- gemma-opencode: bounding only checked the "result" key, but tool payloads
  live under "output"/"error" -> nothing ever truncated.
- gemma-lite: had NO request-time tool bounding at all (compaction only above
  250K-token prompt budget; offload only above 200 KB).
- Keep-window ran backwards (anchored at oldest end).
Fix:
- ConvertTo-GemmaBoundedToolOutputs scans output/result/error/research/chunk,
  keeps newest 6 responses verbatim, truncates older to 2 KB stub with omission
  note. cutFrom = total - keepCount (newest window).
- Constants: MIRA_TOOL_OUTPUT_KEEP_COUNT = 6, MIRA_TOOL_OUTPUT_KEEP_CHARS = 2000.
- Wired: opencode Turn.ps1 request projection; lite Build-GeminiPayload;
  thin all 4 builders (Gemini / OpenAI chat / OpenAI Responses / Groq).
- History never mutated; only the request projection. .exportsession keeps
  full fidelity.

## Image budgets (unchanged, request-time only)
- MIRA_MEDIA_TRIGGER_BYTES = 8 MB, TARGET = 6 MB, MAX_COUNT = 8.

## Status / caveats
- All 3 repos: 0 unpushed commits, clean trees.
- Running gemma processes (incl. the assistant session, PID 1400) keep old
  in-memory code until restarted; restart only when the user chooses.
- C:\Users\Jeroen\Desktop\leack.json is an old export; left untouched.
- Fallback: git revert / checkout previous commit in any repo.
