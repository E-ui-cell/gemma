# GEMMA TODO

## Product and compatibility checklist

### Baseline and architecture

- [ ] Keep the interactive coding-agent core small: input, turn lifecycle,
  provider adapter, tool execution/approval, session store, and terminal UI
  should have explicit responsibilities.
- [ ] Treat the divergent `gemma` and `gemma-lite` branches as behavior
  references; choose implementations based on simplicity, reliability, and
  compatibility rather than preserving their architecture.
- [ ] Keep Windows 7 SP1 + Windows PowerShell 5.1 as the compatibility floor
  where the OS/.NET/provider allow it; retain Windows 10/11 and PowerShell 7
  support.
- [ ] Audit runtime APIs and syntax for PowerShell 5.1 compatibility; keep
  optional newer-host features gated and explain their requirements.
- [ ] Add native C# only for measured speed or OS integration wins; compile
  against the supported Windows/.NET baseline, avoid mandatory external
  runtimes/packages, and provide a fallback where reasonable.
- [ ] Document provider TLS/runtime prerequisites and give clear errors when a
  provider or terminal capability is unavailable.

### Turn, payload, and session handling

- [ ] Define and test a provider-neutral turn lifecycle, including cancellation,
  retries, tool-call pairing, and rollback after failed requests.
- [ ] Keep payload projection separate from live conversation history; bound or
  offload old tool output, search results, files, and media before requests.
- [ ] Add provider capability checks for images, tools, streaming, and
  reasoning; explain unsupported combinations before sending a request.
- [ ] Verify save/resume round-trips, atomic replacement, and interrupted-write
  behavior on Windows PowerShell 5.1 and PowerShell 7.
- [ ] Make session selection and metadata useful without loading every large
  transcript; document local storage and provide a way to inspect/remove old
  sessions.
- [ ] Keep `/compact` user-invoked and LLM-backed; preserve a useful checkpoint
  and recent turns while avoiding provider-only reasoning/signature bloat in
  persisted sessions.

### Everyday interaction and slash commands

- [ ] Normalize common `/command` and existing `.command` spellings to the same
  handler; document aliases and show a useful hint for unknown commands.
- [x] `/help` — list commands and concise usage.
- [ ] `/exit` (alias `/quit`) — leave the interactive session cleanly.
- [ ] `/clear` and `/new` — start an empty conversation without deleting saved
  sessions; make the difference from `/resume` clear.
- [ ] `/model` and `/models` — inspect, switch, and discover provider models.
- [ ] `/session` — list, name, switch, and close in-memory session tabs.
- [x] `/resume [name]` — list saved sessions or resume one explicitly.
- [ ] `/save` and `/load` — save/export and import a session with clear path
  handling and backward compatibility.
- [x] `/compact [keep]` — summarize older context and retain recent turns.
- [ ] `/status` — show provider/model, session, mode, permissions, and relevant
  request/session limits.
- [ ] `/settings` — inspect/change user settings and show where they are stored.
- [ ] `/permissions` and `/mode` — inspect and change approval/autonomy behavior
  with clear, safe defaults.
- [ ] `/agent [name]` — select a focused agent profile and show the active one.
- [ ] `/skills` and `/skill <name>` — list and load reusable instructions.
- [ ] `/usage` — show available token/usage information without inventing
  metrics a provider did not return.
- [ ] `/diff [paths]` — inspect relevant workspace changes.
- [ ] `/file <path>` and `/text <path>` — attach file content with size limits,
  useful errors, and payload budgeting.
- [ ] `/shot [instruction]` — attach clipboard image bytes in memory only, and
  reject or explain models that cannot accept images.
- [ ] `/doctor` — diagnose host, PowerShell, TLS, provider configuration, and
  terminal capability issues without exposing credentials.
- [ ] `/init` — optionally create/update project-specific agent guidance with
  user confirmation and without overwriting existing instructions silently.
- [ ] Keep common editing behavior in the terminal: Tab completion, history,
  multiline input, Ctrl+C cancellation, Ctrl+V paste, and readable streaming.
  `/copy`, `/paste`, and `/cd` are implemented as familiar convenience commands.

### Reliability, safety, and usability

- [ ] Keep approval prompts understandable and consistent for shell, file
  writes, and other side effects; never turn a failed action into success-shaped
  output.
- [ ] Make cancellation stop the active request/tool work and leave the
  conversation in a resumable state.
- [ ] Add focused tests for command aliases, turn/tool pairing, payload
  projection, save/resume, compaction, and compatibility-sensitive helpers.
- [ ] Run syntax and focused behavior tests on Windows PowerShell 5.1 and
  PowerShell 7; record any platform-specific skips.
- [ ] Keep logs and session snapshots free of secrets, bulky media, and
  unnecessary provider-private reasoning data.

### Planned AI-runnable test scripts

All deterministic suites should run offline, avoid launching the interactive
TUI, use synthetic credentials, and fail with actionable context. Provider
tests must inspect the exact serialized request body at the HTTP boundary while
redacting authorization headers and secret values.

- [ ] `tests/Test-ScriptSyntax.ps1` — parse every PowerShell source/test file
  with Windows PowerShell 5.1 and PowerShell 7; flag PS 7-only syntax in the
  compatibility path.
- [ ] `tests/Test-CliArguments.ps1` — cover `-p`, `-e`, `-m`, `-Help`, `-Serve`,
  invalid combinations, startup early-exit, and prove no-argument invocation
  enters TUI mode rather than a test path.
- [ ] `tests/Test-Configuration.ps1` — verify `$GEMMA_*` defaults, script-scope
  initialization, environment-variable compatibility inputs, and config
  override precedence without exposing secrets.
- [ ] `tests/Test-ProviderPayloads.ps1` — build actual Gemini, Antigravity,
  OpenAI Chat Completions, OpenAI Responses, NVIDIA, Groq, and local-proxy
  requests; capture the serialized JSON immediately before transport and
  compare roles, tools, options, images, reasoning fields, and API endpoint
  shapes with safe fixtures.
- [ ] `tests/Test-PayloadEconomy.ps1` — assert byte/character budgets for
  images, prior tool output, search results, attached files, and media
  placeholders; verify the live history is not mutated and tool-call IDs stay
  paired with their responses.
- [ ] `tests/Test-HttpTransport.ps1` — replace HTTP calls with deterministic
  responders; inspect headers after redaction, request body, endpoint,
  timeout, retry/backoff, API-key rotation, non-2xx errors, and malformed
  responses without contacting a real provider.
- [ ] `tests/Test-Streaming.ps1` — feed saved SSE fixtures for delta, line, and
  disabled streaming; cover chunk boundaries, final usage, tool-call
  fragments, EOF, cancellation, and provider error events.
- [ ] `tests/Test-TurnLifecycle.ps1` — cover normal answers, multiple tool
  rounds, cancellation, failed requests, context overflow, retry, rollback,
  compaction, and one-shot cleanup.
- [ ] `tests/Test-ToolCalls.ps1` — verify provider-to-common tool schema
  conversion, argument parsing, response IDs/order, limits, and tool errors
  through mocked tool implementations (never launch arbitrary commands).
- [ ] `tests/Test-Permissions.ps1` — verify ask/autopilot decisions, denial,
  remembered approvals, and that destructive/write actions require the
  configured approval path.
- [ ] `tests/Test-Sessions.ps1` — cover autosave, atomic overwrite, interrupted
  writes, `/resume`, import/export, path traversal, array round-trips, redacted
  reasoning/signatures, and media/tool-output spill references.
- [ ] `tests/Test-Compaction.ps1` — mock the summary completion and verify
  request shape, preserved recent turns, failure non-mutation, and resulting
  session snapshot.
- [ ] `tests/Test-Commands.ps1` — exercise documented slash/dot aliases,
  argument parsing, completion, unknown-command hints, and expected command
  side effects with mocked dependencies.
- [ ] `tests/Test-LineEditor.ps1` — cover history, Tab completion, multiline
  input, bracketed and legacy paste, Ctrl+C, and redraw behavior using a fake
  console where possible.
- [ ] `tests/Test-WindowsNative.ps1` — run clipboard/window/UI integration
  checks only on supported Windows hosts, with disposable fixtures and clear
  skips elsewhere.
- [ ] `tests/Test-SecretRedaction.ps1` — seed fake credentials and assert they
  never appear in logs, exported sessions, payload snapshots, or test output.
- [ ] `tests/Test-ProviderIntegration.ps1` — opt-in live-provider smoke tests
  requiring explicit environment configuration; never run by default or in
  the offline suite, and report provider/model/capability skips clearly.

## Deferred fixes

- [ ] **Gemini safety-filter / empty-candidates diagnostics:** Investigate `[API Failure]: No candidates returned` on prompts that may be blocked by a safety filter. Inspect Gemini response metadata (including prompt-level block reasons and candidate finish reasons) and distinguish safety blocks from malformed request/context or other empty-response cases. Show a useful, specific diagnostic instead of the generic error; do not silently retry or alter the user's prompt.
- [ ] **Non-blocking TTS playback:** Audio playback must not block the readline/text input loop. While a cached or newly generated WAV is playing, the user must still be able to type and interact with GEMMA. Decouple playback from the input loop and define clean stop/replay behavior; keep compatibility with Windows PowerShell 5.1.
- [ ] **Gemini TTS model fallback pool:** Support an ordered fallback list containing all supported Gemini TTS models, rather than relying on a single `$GEMMA_TTS_MODEL`. On model-specific quota/rate-limit exhaustion or temporary model unavailability, move to the next eligible model and continue until one succeeds or the pool is exhausted. Handle transient 503 errors with bounded backoff before switching models. Do not rotate models for safety blocks, authentication/permission failures, malformed requests, or other non-retryable errors. Log which model succeeded and include the model in the audio-cache key so cached WAVs are never confused across models. Keep the preferred model configurable and preserve Windows PowerShell 5.1 compatibility.
- [ ] **OpenCode provider: GEMMA tools are unavailable:** `POST /api/session/{id}/generate` accepts only `{prompt}` and returns text, so the model never receives GEMMA's function declarations and cannot call the local PowerShell tools (shell, read, write, edit, grep, ...). The model runs inside the OpenCode server's own agent loop on the remote machine. Possible plan: run a small MCP server on the GEMMA side that exposes GEMMA's tools over the tailnet, connect the OpenCode session on the runner to it, and forward tool calls/results. Until then OpenCode models are chat-only; use Gemini/NVIDIA/OpenAI when tools are needed.
- [x] **OpenAI API provider (initial Chat Completions implementation):** Added provider switching, model discovery/selection, configurable `OPENAI_API_KEY` / `OPENAI_API_KEYS`, conversation and image-message conversion, function/tool calls, usage reporting, bounded retries, and API-key rotation. Remaining provider-specific work: validate supported model parameters and add OpenAI-native reasoning controls if needed.

## Unified build backlog (from gemma-lite-3-steer editor port)

- [ ] **Message queue (steering):** port `$script:GemmaMessageQueue` + Add/Pop/Remove/Set/Reorder helpers and the auto-run pause from `extras/gemma-lite/gemma-lite-3-steer.ps1` into the core. ChatLoop must drain queued prompts after each turn completes (steer mode prepends a `@steer` turn), and the empty-buffer Up/Down keys must navigate the queue; Tab loads a queued item back into the editor, Delete removes it. The prompt status line already renders the `Q:<n>(paused)` tag.
- [ ] **Editor row prefixes + bottom status bar:** the core `Read-GemLineConsole` renders continuation rows without the `> ` / `  ` prefixes and has no dedicated bottom status bar (cwd | model | permission | effort | sse | queue). Evaluate adopting lite-3-steer's `Get-GemmaEditorLayout` + `RedrawEditor` (viewport-scrolled, scrollback-safe) once a Windows test pass is possible.
