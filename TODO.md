# GEMMA TODO

## Deferred fixes

- [ ] **Gemini safety-filter / empty-candidates diagnostics:** Investigate `[API Failure]: No candidates returned` on prompts that may be blocked by a safety filter. Inspect Gemini response metadata to distinguish safety-filter blocks from malformed history or other no-candidate conditions. Preserve Google's finish reason, safety ratings, and prompt feedback in the diagnostic.
- [ ] **Non-blocking TTS playback:** Audio playback must not block the readline/text input loop. While a cached or newly generated WAV is playing, the user must still be able to type and interact with GEMMA; playback should stop cleanly when the session exits.
- [ ] **Gemini TTS model fallback pool:** Support an ordered fallback list containing all supported Gemini TTS models, rather than relying on a single `$MIRA_TTS_MODEL`. On model-specific quota/rate-limit failures, try another configured TTS model and preserve actionable diagnostics if all candidates fail.
- [x] **OpenAI API provider (initial Chat Completions implementation):** Added provider switching, model discovery/selection, configurable `OPENAI_API_KEY` / `OPENAI_API_KEYS`, conversation and image support, streaming, tool calls, retries, and request diagnostics.
