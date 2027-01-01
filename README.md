# GEMMA

GEMMA is a small, practical coding-agent assistant for the terminal. The goal
is a familiar workflow with dependable tool turns, economical model requests,
and sessions that can be continued later. The `gemma` and `gemma-lite`
repositories and branches are references for useful behavior, not architecture
constraints.

## Project goals

- Keep the everyday coding-agent loop clear: prompt, stream a response, inspect
  or edit files, run tools with understandable permission controls, and
  continue work from a saved session.
- Use standard, recognizable slash commands where practical. Existing dot-form
  commands remain compatible; common slash aliases exist today, with broader
  alias consistency tracked in `TODO.md`.
- Keep provider-specific API details behind small adapters and build bounded
  request payloads without corrupting the conversation used for session
  history.
- Store sessions locally, support explicit resume and on-demand compaction,
  and avoid persisting bulky media or provider-only reasoning/signature data
  that is not needed to continue.
- Prefer a simple, maintainable implementation over copying the current
  `gemma.ps1` module layout. PowerShell remains the host; small Windows-native
  C# helpers are an option for measured hot paths or OS integration.

## Compatibility and scope

- **Compatibility floor:** Windows 7 SP1 with Windows Management Framework
  5.1 / Windows PowerShell 5.1, subject to the installed .NET Framework and
  provider TLS requirements. Windows 10/11 and PowerShell 7 should continue to
  work.
- Keep the base install lightweight: do not require a separate native runtime
  or third-party package just to start the assistant. Provider credentials and
  network access are required only for the selected provider.
- Use PowerShell 5.1-compatible syntax and APIs in the main program. Avoid
  PowerShell 7-only syntax and APIs unless isolated behind an optional,
  documented path.
- Any C# helper must compile with the Windows/.NET tooling available to the
  supported host, have a PowerShell fallback when reasonable, and avoid APIs
  newer than the compatibility floor.
- Internal script settings and state use the `$GEMMA_*` / `$script:Gemma*`
  names. Existing `MIRA_*` environment-variable inputs remain accepted for
  compatibility; they are external configuration, not internal state.
- “Windows 7 compatible” is a goal, not a promise that every provider or
  terminal supports every feature there. Clipboard, terminal rendering,
  TLS, and model capabilities vary; report unsupported features clearly.
- Preserve familiar existing workflows where possible, but do not add
  unnecessary proprietary command names. `/copy`, `/paste`, and `/cd` are
  provided for familiar clipboard and working-directory workflows.

## Current shape

The current implementation is PowerShell, with `gemma.ps1` as its entry point.
Provider adapters live in `providers/`; turn, conversation, tool, settings,
and session behavior is in `agent/`; terminal interaction is in `ui/`; and
Windows-specific integration is in `windows/`. This organization describes
today's code, not a requirement for the final architecture.

Implemented foundations include provider streaming and tool calls, interactive
completion and paste handling, `/copy`, `/paste`, `/cd`, `/shot` from clipboard
memory, bounded request-time output/media projection, automatic local session
snapshots, `/resume`, and LLM-backed `/compact`. See [`TODO.md`](TODO.md) for
the compatibility and feature checklist, including unfinished work.

`/cd` updates PowerShell's current location, the process working directory used
by child processes, and the terminal title. It does not sandbox the agent:
absolute paths and arbitrary PowerShell commands can still access locations
outside the current directory.

## API key configuration

GEMMA reads `%USERPROFILE%\.gemma\round-robin.json` (or `$HOME/.gemma/round-robin.json`)
using the same `providers` and `indices` structure as `opencode-gemma`. A
non-empty provider list for `openai`, `nvidia`, `gemini`, or `groq` takes
precedence over that provider's environment keys; otherwise GEMMA uses the
existing environment-key fallback. The `indices` object stores each provider's
next key slot and is updated after requests. This file contains plaintext API
keys, so protect it with appropriate user-account file permissions.

## Development

`gemma.ps1` is the interactive TUI application, not a test harness. Do not
launch it with no arguments to run a test: that starts the interactive editor
and waits for input. Run the scripts under `tests/` for deterministic checks.
For a manual non-interactive CLI smoke test, pass a prompt explicitly:

```powershell
.\gemma.ps1 -p "test prompt req"
```

That command can make a real provider request; use stubbed providers in
automated tests rather than relying on live credentials or network services.
Run the offline test kit with Windows PowerShell 5.1 or PowerShell 7. It uses
synthetic credentials and loopback HTTP mocks; live provider credentials are
never required:

```powershell
.\tests\Invoke-GemmaTests.ps1
```

For a focused or longer run, use `-Suite Cli,Payloads` or `-Soak`. The runner
preserves per-host artifacts under `tests/.artifacts/`; a known product finding
or platform skip is reported as non-passing. See [`tests/README.md`](tests/README.md)
for suite coverage, safety boundaries, and unsupported checks.

## Tests for AI agents

See [AGENTS.md](AGENTS.md). One command: `tests/Invoke-GemmaTests.ps1`.
