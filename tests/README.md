# GEMMA tests

The offline runner executes a fixed suite manifest in isolated, noninteractive
PowerShell child processes. Each suite gets temporary `HOME`, profile, temp, and
working directories; synthetic provider credentials; a watchdog timeout; and,
for HTTP cases, an ephemeral loopback `TcpListener`. It never uses live provider
credentials or sends test requests to public providers.

```powershell
# Windows PowerShell 5.1
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File .\tests\Invoke-GemmaTests.ps1

# PowerShell 7
pwsh -NoLogo -NoProfile -File .\tests\Invoke-GemmaTests.ps1

# Focused suites, comma-separated names are supported
pwsh -NoProfile -File .\tests\Invoke-GemmaTests.ps1 -Suite Cli,Payloads

# Optional longer run
pwsh -NoProfile -File .\tests\Invoke-GemmaTests.ps1 -Soak
```

`-List` prints the manifest. `-TimeoutSec N` overrides suite timeouts.
`-DumpPayloads` prints redacted request artifacts. Exit code `0` means every
selected suite passed; `1` means a failure, known product finding, timeout, or
platform skip; `2` means invalid selection. A `KNOWN_FAILURES` status is
deliberately not green.

| Suite | Coverage |
|---|---|
| `Cli` | Real `gemma.ps1 -p` one-shot flows against loopback mocks: NVIDIA streaming, UTF-8 byte splits, 401 key rotation, 429 retry, tool round trip, truncated stream, OpenAI Responses (including hidden reasoning summaries), Gemini, and Antigravity. |
| `Payloads` | Serialized provider builders, tool-call pairing, private-field filtering, history non-mutation, `/compact` request body and destination, loopback-only routing. |
| `Sessions` | Session snapshot content, media/signature omission, image token estimate, overwrite, resume, and traversal rejection. |
| `Static` | PowerShell parsing, PS7-only syntax, UTF-8 BOM checks for non-ASCII source, duplicate top-level functions. |
| `Tools` | File read/edit/write/grep behavior, executor routing, plan/ask permission behavior; OS-specific shell paths are explicitly skipped off Windows. |
| `FixPass`, `TuiFix` | Existing focused regression suites. |
| `Soak` | Optional 30-turn real chat-loop run with scripted input, `/copy`, `/paste`, `/cd`, tool calls, failure rollback, `/compact`, separated thought/answer deltas, payload-size and session-canary checks. The interactive editor and `gemma.ps1` entry point are not started. |

The production URL seam in `providers/Endpoints.ps1` is inert unless
`GEMMA_TEST_MODE=1`; it then requires an `http` loopback-only base URL. Tests run
in a child process with a temporary home and fake keys. Artifacts are redacted
and stored beneath `tests/.artifacts/<host>/<run-id>/`; prior run artifacts are
preserved. The generated directory is ignored by git.

## What these tests do not prove

- Provider acceptance of payloads or live authentication; mock servers accept
  structurally valid but provider-rejected requests.
- Windows PowerShell 5.1 / Windows 7 compatibility when run on Linux. That gate
  requires execution on an actual Windows host.
- Interactive terminal rendering, real keyboard timing, clipboard permissions,
  UAC, Windows `run_cmd`, background jobs, subagents, TTS, or arbitrary web
  search. These must not be inferred from a green offline run.
- Full byte-level transport behavior for every provider adapter, or every
  context-overflow and retry edge case.

Do not launch `gemma.ps1` without arguments as a test; that starts the TUI and
waits for input. Automated one-shot tests always pass `-p` and route their
requests to the loopback mock.
