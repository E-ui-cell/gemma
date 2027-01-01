# Agent test guidance

- Never launch `gemma.ps1` without arguments. It enters the TUI and waits for
  input. Automated CLI tests must use `-p` and the loopback test seam.
- Do not use real provider credentials or live endpoints for offline tests.
- Run `pwsh -NoProfile -File tests/Invoke-GemmaTests.ps1` for the offline core;
  use Windows PowerShell 5.1 on Windows for the compatibility gate.
- Run `-Suite <name>` while iterating and `-Soak` only for the longer chat-loop
  scenario. Unknown suites and zero-assertion results are failures.
- `KNOWN_FAILURES` and `PARTIAL` are not passes. Do not remove assertions or
  add known-failure markers to obtain a green run.
- Review redacted artifacts under `tests/.artifacts/<host>/<run-id>/`. Keep
  generated artifacts out of commits.
- Use `git diff --check` and inspect the final diff before reporting.

See [`tests/README.md`](tests/README.md) for suite contracts and limitations.
