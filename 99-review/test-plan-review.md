# Review of `gemma-arena` test designs and app

Reviewed `E-ui-cell/gemma-arena` on `master` (the repository currently has no
other remote branches). Its archived design variants contain two useful
directions: a detailed multi-suite contract in `arena-001` and a runnable
PowerShell test patch plus web workbench in `arena-1a`/`arena-2b`.

## Adopted

- Isolated PowerShell child processes with closed stdin and watchdog timeouts.
- A `TcpListener` bound to loopback for real HTTP request capture without
  `HttpListener` URLACL requirements.
- Assertions over serialized payload JSON, not only in-memory hashtables.
- Byte-split UTF-8/SSE fixtures, synthetic key canaries, and redacted artifacts.
- Direct coverage for the existing fix-pass and editor regressions.
- A longer deterministic chat-loop soak, kept out of the default fast gate.

## Corrections made before use

- Replaced dynamic `Test-*.ps1` discovery with an explicit suite manifest.
- Removed recursive deletion of `tests/.artifacts`; artifacts are unique by host
  and run and prior evidence is preserved.
- Treats known findings and platform skips as non-passing outcomes.
- Requires both explicit test mode and a loopback-only endpoint when routing
  provider requests to the mock.
- The soak directly invokes the scripted chat loop; it never starts
  `gemma.ps1` or the interactive TUI.
- Added a session overwrite assertion. It reproduced an atomic-save failure;
  passing `[NullString]::Value` to `File.Replace` fixes repeated autosaves.

## Web app assessment

The arena app is a separate Next.js/TypeScript workspace with PostgreSQL
sessions, a browser workbench, and a simplified OpenAI-compatible turn loop. It
is not a stronger replacement for the PowerShell CLI's provider adapters,
streaming, or local session format. Its web UI and database implementation were
not copied. The arena's suite design and loopback testing patterns were the
useful parts; app-specific code would add a second runtime and architecture.

## Current boundaries

The tests do not establish live provider acceptance, Windows 7 runtime behavior
from Linux, interactive terminal/clipboard behavior, or every retry and
context-overflow edge. The current branch's remaining known product findings
are recorded in [`../tests/KNOWN-ISSUES.md`](../tests/KNOWN-ISSUES.md); they
make the runner exit nonzero rather than being counted as passes.
