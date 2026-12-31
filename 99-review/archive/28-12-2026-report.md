# 00-Report: NVIDIA NIM Multimodal API Failure (.shot + Nemotron 550B)

## Incident Summary
User executed `.shot` from the clipboard while the active provider was **NVIDIA NIM** and the active model was **Nemotron 550B (text-only)**. The agent captured a PNG image from the Windows clipboard and sent it as `inline_data` (`image/png`) to the NVIDIA NIM chat-completions endpoint. The NIM backend rejected the request because multimodal processing is not enabled on that model/server:

```
[API Failure]: HTTP/REST Error: Exception calling "EndInvoke" with "1" argument(s): "NVIDIA API
request failed (HTTP 0, key slot 1/1): NVIDIA stream failed: Received multimodal data but multimodal processing is not enabled. Use --enable-multimodal flag to enable multimodal processing."
```

**Root cause:** The NVIDIA NIM endpoint is text-only (no vision). The client sent multimodal payload anyway. The `--enable-multimodal` flag is a **server-side NIM deployment flag**; since the user connects to a remote NIM via API key, they cannot set it.

---

## Code Review Findings

### 1. `.shot` command — `agent\ChatLoop.ps1` (lines ~432–454)
- Captures image from Windows clipboard via `System.Windows.Forms.Clipboard::GetImage()`.
- Encodes it as PNG base64.
- Appends to `$userParts` as:
  ```powershell
  @{ inline_data = @{ mime_type = "image/png"; data = $base64 } },
  @{ text = $promptText }
  ```
- **No provider/model capability check** is performed before accepting the image. `.shot` works regardless of whether the active model supports vision.

### 2. NVIDIA NIM provider — `providers\Nvidia.ps1`
- `Build-GemmaNvidiaChatPayload` constructs an OpenAI-compatible chat payload.
- It passes `messages` through `ConvertTo-GemmaNvidiaMessages` (which reuses OpenAI normalization) but does **not** filter, strip, or reject `inline_data` / image parts.
- No vision-capability flag exists for NVIDIA models in this provider.
- Default model is `nvidia/nemotron-3-nano-30b-a3b` (text-only); user is on Nemotron 550B (also text-only).

### 3. Conversation / settings — `agent\Conversation.ps1`, `agent\Settings.ps1`
- Reasoning-effort resolution is provider- and model-aware.
- **No equivalent vision/multimodal capability resolution exists.** There is no `SupportsVision` or multimodal gate per provider/model.

### 4. Error surfacing — `agent\Turn.ps1` (line ~1927)
- API failures are written as `[API Failure]: <message>` in red, but the turn continues. No automatic fallback or retry with text-only payload.

---

## Possible Fixes (Client-Side Only)

Since the user cannot change the NVIDIA NIM server flag, fixes must be on the `gemma-opencode` client side:

### A. Guard `.shot` with a model-vision check (recommended)
In `ChatLoop.ps1`, before processing `.shot`, check whether the active provider + model supports vision. If not, print a clear warning and skip the API call:

```powershell
if (-not (Test-GemmaModelSupportsVision -Provider $script:Provider -Model $script:MODEL)) {
    Write-Host "`n[.shot blocked] Active model does not support vision/multimodal input. Use text only, or switch to a vision-capable model/provider." -ForegroundColor Yellow
    continue
}
```

### B. Add a vision-capability registry
Define a per-provider/model list of vision-capable models (e.g., OpenAI GPT-4o, Gemini 1.5/2.5 flash/pro, etc.) and mark NVIDIA Nemotron text-only models as `SupportsVision = $false`. Consult this in `.shot` and in any image-attachment path.

### C. Auto-downgrade image to text placeholder
If an image is attached but the model is text-only, replace the `inline_data` part with a text note like `[Image attached but model does not support vision]` so the turn still proceeds without a hard API failure.

### D. Prompt user to switch provider/model
When `.shot` is used with a non-vision model, suggest switching to:
- **Gemini** (`gemini-1.5-pro`, `gemini-2.5-flash`, etc.) — supports vision via API key.
- **OpenAI** (`gpt-4o`, `gpt-4o-mini`) — supports vision.
Then retry the `.shot`.

### E. Improve error message
Catch the specific NVIDIA "multimodal processing is not enabled" error and surface a user-friendly message explaining that the active NVIDIA NIM model is text-only and `.shot` cannot be used with it, rather than showing the raw `EndInvoke` / `HTTP 0` stack.

---

## Summary
The failure is **expected behavior**, not a bug: `.shot` unconditionally sends images, but the active NVIDIA NIM model (Nemotron 550B) is text-only. No client-side vision gate exists today. The fix is to add a multimodal-capability check in `ChatLoop.ps1` before `.shot` sends the image, or to switch to a vision-capable provider/model for image tasks.

**No code was changed.** This report is for review only.
