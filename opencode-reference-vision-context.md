# opencode Reference: How It Handles Screenshots, Images & Context Economy

Source reviewed: C:\Users\Jeroen\Documents\GitHub\opencode-dev (extracted from opencode-dev.zip)
Purpose: pattern reference for porting into the 3 gemma PowerShell projects.
Key files cited by path + line.

====================================================================
1. THE CORE INSIGHT — images live in STORAGE, not in the prompt
====================================================================
opencode never keeps raw image bytes sitting in the conversation getting
re-sent. Two cooperating mechanisms:

  (a) Attachments are stored as FILES / blobs on disk. The message history
      references them by path; the runner re-loads them only when building a
      request, and the same files are named every turn so the provider prompt
      cache stays warm.
        - core/src/session/context.ts:82-86  attachmentPaths()
        - core/src/session/context.ts:277-282 (media_blob flag)
      Comment: "Every request built from the same history names the same
      files, so the runner, compaction and generate share a cacheable prefix."

  (b) Before each request, media is BOUNDED to a byte/count budget; older
      media is replaced by a short text note, newest kept.
        - core/src/session/model-request.ts: boundMedia() / bound()

This is the exact opposite of the current gemma behavior, where .shot/.file
inline the full base64 into $Contents and re-send it verbatim forever.

====================================================================
2. boundMedia() — the anti-token-burn algorithm  (THE key port)
====================================================================
model-request.ts:401-433. Simplified:

    budgets: images  trigger 25 MiB / target 15 MiB   (line 53-54)
             audio/video trigger 60 MiB & 4 items / target 30 MiB & 2 (57-58)
             plus learned per-provider caps (MediaLimit service)

    const bound = (messages, matches, trigger, target) => {
      sizes = [byte size of each matching media part, in order]
      cut = 0; kept = 0
      for index over sizes:
        kept += sizes[index]
        if kept <= trigger.bytes and (index+1-cut) <= trigger.count: continue
        while kept > target.bytes or (index+1-cut) > target.count:
          kept -= sizes[cut++]          // drop OLDEST until under target
      // replace every media part at position < cut with a text note
    }

Design details worth copying:
  - Hysteresis: it only cuts down to TARGET when TRIGGER is exceeded, so the
    cut moves rarely and the replaced prefix (and prompt cache) stays stable
    between cuts. (comment line 412-414)
  - Newest media is always kept; oldest is sacrificed.
  - Removed media is replaced by an explicit note, NOT silently deleted:
      IMAGE_REMOVED (line 59-60):
      "[This image was removed to reduce the request size and is no longer
       visible. Do not make claims about its contents from memory. If needed,
       retrieve it again with an available tool or ask the user to attach it
       again.]"
    This is critical: the model is told the image is gone and must not
    hallucinate about it, and is pointed at a way to re-fetch it.

====================================================================
3. MediaLimit — learns the provider's real caps  (adaptive)
====================================================================
core/src/session/media-limit.ts.
  - KINDS = image, pdf, video, audio.
  - When a provider rejects with "too many images / max N / payload too
    large", it PARSES the message (parseMediaCountLimit, KIND_PATTERNS,
    MAX_COUNT_PATTERNS) and LEARNS a per-route + per-session cap.
  - recordCountFailure() returns true => retry sending fewer items.
  - recordPayloadFailure() tightens the inline byte budget after a
    payload-too-large rejection.
  - toWindow() keeps ~25% headroom under a learned count cap so the prompt
    cache stays warm.
  - clearSession() resets learned caps after compaction shrinks history.
Takeaway for gemma: don't hardcode one image size; detect provider rejects
and adapt, with headroom.

====================================================================
4. How a screenshot is actually produced & returned
====================================================================
The browser screenshot tool (plugin-browser/src/rpc.ts:485-497):
  - operation "screenshot": captures tab viewport / full page / element.
  - Returns "an image AND server-local path" (see `saved` schema = tab + files,
    rpc.ts:155-157; FileInfo has id/name/mime/bytes/PATH, rpc.ts:140-147).
  - Limits stated in the tool description: 16 MP, 16384 px/edge after scaling.
  - "Pixels are untrusted." (treats screenshot content as untrusted input)
So a capture yields BOTH a viewable image (for the current turn) and a stable
path the model can re-read later — it is not forced to keep bytes in context.

image-generate tool (core/src/tool/plugin/image-generate.ts): same pattern —
generated images are saved and referenced, MAX_INPUT_BYTES = 20 MiB cap.

====================================================================
5. Unsupported / invalid media is turned into text, never sent raw
====================================================================
model-request.ts unsupportedMedia() (164-235):
  - empty / non-base64 image  -> "ERROR: Cannot read ... Inform the user."
  - wrong format for provider (e.g. xAI only png/jpeg/webp, line 155) ->
    a text ERROR note instead of a guaranteed-failing request.
  - password-protected PDF -> text note asking for an unlocked file.
Takeaway: validate before sending; degrade to text, don't 400 the whole turn.

====================================================================
6. Mapping to the gemma projects (what to port)
====================================================================
GEMMA PROBLEM                      OPENCODE PATTERN              PORT
--------------------------------------------------------------------
 .shot/.file inline base64 stays   store to temp file, reference   R2': store image to
 in $Contents forever              by path; bound per request       disk; keep only newest
                                                                       N images, stub rest
 Flat 4096-token image estimate    measureMedia() sums real bytes   R3: estimate from
 (Conversation.ps1:311/:435)       (model-request.ts:350-361)        base64 length
 No re-fetch path after trim       IMAGE_REMOVED note points to     R2'': stub note should
                                   "retrieve again with a tool"      say how to re-attach
 No screenshot tool                browser "screenshot" op returns   R1: add screenshot tool
                                   image + path                      returning image+path
 Text-only model gets image -> 400 unsupportedMedia() degrades to    R4: vision gate + text
                                   text                              degradation
 Provider image-count/payload      MediaLimit learns caps + retry   Optional: adapt to
 rejections kill the turn          with fewer items                  provider rejects

Minimal viable port (biggest win, lowest risk):
  1. Store .shot/.file image bytes to a temp file; put a PATH + small stub in
     $Contents instead of inline_data. (mirrors attachmentPaths)
  2. Add boundMedia-equivalent: keep only the newest image(s) under a byte
     budget, replace older with the IMAGE_REMOVED-style note.
  3. Fix the estimator to count real image bytes.
  4. Add a screenshot tool that returns image + temp path (current turn only).

====================================================================
7. Key file index (for implementation)
====================================================================
  packages/core/src/session/model-request.ts   boundMedia/bound, IMAGE_REMOVED,
                                               unsupportedMedia, measureMedia
  packages/core/src/session/media-limit.ts     adaptive per-provider caps
  packages/core/src/session/context.ts         attachmentPaths (media_blob)
  packages/core/src/session/blob.ts            blob storage for attachments
  packages/plugin-browser/src/rpc.ts           screenshot operation + FileInfo.path
  packages/core/src/tool/plugin/image-generate.ts  saved-image pattern, 20 MiB cap
