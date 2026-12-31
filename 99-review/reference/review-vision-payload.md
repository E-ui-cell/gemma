# Review: Vision, Images, and Payload Bloat — all 3 gemma projects

Date: 2026-12-16
Scope (review/analysis only, NO code changed):
  - STANDALONE : C:\Users\Jeroen\Desktop\gemma.ps1
  - THIN       : C:\Users\Jeroen\Documents\gemma-thin\mira\gemma
  - OPENCODE   : C:\Users\Jeroen\Documents\gemma-opencode
Evidence session: C:\Users\Jeroen\Documents\gemma-opencode\vision.json

====================================================================
0. WHAT THE EVIDENCE SESSION SHOWS (vision.json, 14 turns)
====================================================================
1. User: "take screenshot and tell what you see"
   - Model has NO screen-capture tool. It reasons it "cannot view images"
     (turn 2 thought) and only saves a PNG via run_powershell.
2. User: "read it" -> model refuses: "I can't view or extract text from
   images - I don't have OCR or image-reading capability" (turn 6).
3. User pastes a screenshot and uses .shot -> the PNG is attached as
   inline_data (turn 7). The model CAN then see it (turn 8 describes it).
   => The vision path works ONLY for user-supplied .shot/.file images.
      The model itself can never produce an image to look at.
4. .lnk listing (turns 9-14): run_powershell returns 9 KB and 11 KB raw
   text straight into history - no offload, both burned into context.

Takeaway: the model is vision-blind by tooling, and every image/file/tool
output is persisted verbatim in history and re-sent every turn.

====================================================================
1. THE THREE CORE PROBLEMS (shared by all 3 projects)
====================================================================

PROBLEM A - The model cannot capture or "see" its own screen.
  - No project declares a screenshot/screen-capture TOOL. The only image
    tool is the human command .shot (clipboard) and .file (disk).
  - Tool sets:
      STANDALONE: get_current_datetime, run_powershell, quick_web,
                  get_skill, web_search, get_tool_output
      THIN      : + run_cmd, windows_action
      OPENCODE  : + get_background_output, stop_background_command
    None includes an image/vision tool.
  - "screenshot" strings found in THIN/OPENCODE are only in the
    desktop-gui SKILL prose and .shot handler - not a callable tool.
  - Result: model can run PowerShell to grab a screen but has no way to
    feed that image back to itself; it correctly reports it cannot see.

PROBLEM B - inline_data (images) is stored verbatim in history and
            re-sent every single turn.
  - .shot (ChatLoop.ps1) and .file binary branch build
        @{ inline_data = @{ mime_type=...; data = <full base64> } }
    and append it to $Contents. It is never compressed, referenced, or
    stripped. Every subsequent request re-uploads the entire base64.
  - A real 1080p clipboard screenshot is ~0.5-2 MB => ~0.7-2.7 M base64
    chars => enormous per-turn token burn until .clear.
  - Token estimator only pretends: Conversation.ps1:311 counts a flat
    4096 tokens for ANY inline_data regardless of real byte size, so the
    context guard under-counts images and trimming never triggers on them.

PROBLEM C - .file text and run_powershell output also persist verbatim.
  - .file (text branch) inlines the whole file as text into the user turn.
  - .exportsession (ChatLoop.ps1:226-230) serializes $Contents AS-IS with
    ConvertTo-Json -Depth 10, so inline_data base64 is written into the
    session file too (confirmed: vision.json turn 7 still carries the
    image). Reload re-injects it.
  - run_powershell results (9 KB, 11 KB in the evidence session) are kept
    full-length in THIN/OPENCODE; only STANDALONE has the tool-memory
    offload (get_tool_output) for >200 KB outputs.

====================================================================
2. PER-PROJECT DETAIL
====================================================================

--- STANDALONE (Desktop\gemma.ps1) ---
  - .shot at ~2077, .file binary at ~2002: same inline_data verbatim.
  - HAS the best output-management of the three: Save-GemmaToolOutput
    offloads >200 KB tool results to %LocalAppData%\MiraToolMemory and
    the model reads them back via get_tool_output (paged). This is the
    model to copy for problems B/C.
  - Still NO vision tool and NO image stripping from history.

--- THIN ---
  - .shot at ChatLoop.ps1:353, .file binary at :292: inline_data verbatim.
  - Context management WAS ported from OPENCODE (Limit-GemmaHistory,
    estimator, overflow retry) but the estimator has the same flat-4096
    image bug (Conversation.ps1:435).
  - Per-turn tool-output cap (24 KB) exists but truncates destructively;
    no offload/retrieval.
  - No vision tool.

--- OPENCODE ---
  - .shot at ChatLoop.ps1:458, .file binary at :396: inline_data verbatim.
  - Best context machinery (whole-turn drop, reactive retry) but again
    flat-4096 image estimate (Conversation.ps1:311) and no image handling.
  - run_powershell output kept full in history (evidence: 9 KB + 11 KB).
  - 00-report.md already flagged the sibling issue: .shot sends images to
    text-only models (NVIDIA Nemotron) with no vision gate -> hard 400.

====================================================================
3. WHY "THE MODEL CANNOT DO ANYTHING / TOOLS TOO LIMITED"
====================================================================
From the model's own turn-2 thought in vision.json: it lists its tools,
finds no image tool, and concludes it cannot see. That is accurate. The
gap is not model intelligence, it is the tool surface:
  - No "capture screen -> return image to model" tool.
  - No "read/OCR an image file" tool.
  - Image input exists only as a human .shot/.file affordance, not as a
    capability the agent can invoke on its own artifacts.

====================================================================
4. RECOMMENDED FIXES (ranked, NOT applied)
====================================================================

R1. Add a real screenshot tool (fixes Problem A).
    Declare e.g. `screenshot` that captures the primary screen (or a
    window) via System.Windows.Forms.Screen + Graphics.CopyFromScreen,
    saves PNG to a temp file, and returns it as inline_data for the
    CURRENT turn only (see R2 so it is not persisted). Gate it behind a
    vision-capability check (R4) so text-only models are not fed images.

R2. Never persist image bytes in history (fixes Problem B - biggest win).
    After the turn that consumes an image completes, replace every
    inline_data part in $Contents with a lightweight stub, e.g.
    @{ text = "[image: screenshot.png, 1920x1080, analyzed]" }.
    The model keeps the conclusion, drops the megabytes. Apply to .shot,
    .file binary, and any tool-returned image. This alone stops the
    per-turn token burn.

R3. Make the token estimator image-aware (fixes the blind spot).
    Replace the flat 4096 (Conversation.ps1:311 / :435) with a real
    estimate from base64 length (~ chars/4 * 1.33) or decoded pixel count,
    so context trimming actually accounts for images.

R4. Add a vision-capability gate (fixes the NVIDIA 400 from 00-report).
    A per-provider/model SupportsVision check before .shot/.file/screenshot
    attaches an image; warn + skip (or downgrade to a text placeholder)
    for text-only models instead of sending inline_data and failing.

R5. Offload large tool output in THIN/OPENCODE too (fixes Problem C).
    Port STANDALONE's Save-GemmaToolOutput + get_tool_output paging so
    9-11 KB (and larger) run_powershell results do not sit in context.

R6. Bound .file text inlining at runtime.
    Cap inlined file text (like the 24 KB/turn cap) or offload it the same
    way as tool output, instead of pasting whole files into the turn.

NOTE ON SESSION EXPORT (per user): .exportsession is intentionally left
    AS-IS. The objective is runtime context economy, not export size.
    Keep full fidelity (including images) in the saved .json; only the
    live $Contents payload sent to the model is trimmed (R2/R3/R5/R6).

====================================================================
5. EFFORT / RISK SUMMARY
====================================================================
  Fix                          Projects   Effort   Risk    Impact
  R2 image stub-after-turn     all 3      small    low     very high (kills token burn)
  R3 image-aware estimator     thin+oc    small    low     high (correct trimming)
  R1 screenshot tool           all 3      medium   med     high (model can see)
  R4 vision gate               oc(+thin)  small    low     med (stops 400s)
  R5 tool-output offload       thin+oc    medium   med     med
  R6 .file text runtime cap    all 3      small    low     low-med
  (session export)             all 3      --       --      left as-is by request

Recommended order: R2 + R3 first (cheapest, biggest token win), then R1 +
R4 (gives the model real eyes safely), then R5/R6/R7 as hygiene.
