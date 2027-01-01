# Known product findings pinned by regression tests

A `KNOWN` assertion means the correct behavior is not present yet. The runner
reports it as `KNOWN_FAILURES` and exits nonzero; it is not a pass. When fixed,
remove its `-KnownBug` marker and this row. Do not add markers to hide failures.

Ordered by severity. Fix one per commit.

| Id | Bug | Where | Suggested fix |
|----|-----|-------|---------------|
| K12 | Every foreground `run_powershell` call from the model takes the elevated (UAC) path. `-Elevated ([bool]$false)` sets a switch to true. | `agent/Tools.ps1` (`Invoke-GemmaPowerShellTool` call) | `-Elevated:([bool]$Call.args.elevated)`. **Fix K3, K4, K5 in the same change**, see below. |
| K3 | `.chat plan` + autopilot does not block a mutating PowerShell command (hidden today by K12). | `Resolve-GemmaCommandPermission`, `agent/Execution.ps1` | Deny non-read-only commands when `$script:ChatMode -eq 'plan'`. |
| K4 | `.agent plan` + autopilot does not block either: the function reads `$script:ActiveAgent`, but the variable set elsewhere is `$script:ActiveAgentName`. | `agent/Execution.ps1` | Use `ActiveAgentName` at every `ActiveAgent` read. |
| K5 | Subagent + `ask` mode calls `Read-Host` instead of returning `deferred` (hidden today by K12). | `Resolve-GemmaCommandPermission` | Honour `$script:GemmaNoInteractivePrompts`. |
| K6 | `/compact` on Antigravity sends the transcript to the Gemini Developer API with a Gemini key. | `Invoke-GemmaSimpleCompletion` | Add an Antigravity branch. |
| K7 | `/compact` on Gemini adds `stream` and `max_tokens` to the body; these are not `generateContent` fields, so expect HTTP 400 from the real API (not verified live). | same | Set `generationConfig.maxOutputTokens` instead. |
| K2 | PowerShell 7: Antigravity project lookup fails on `User-Agent` header validation. | `Invoke-AntigravityPost` | Pass `-UserAgent`, or `-SkipHeaderValidation` on PS 6+ only. |
| K10 | `write_file` creates new `.ps1` files without a BOM; PowerShell 5.1 then misreads non-ASCII text. | `agent/Tools.ps1` | Keep BOM, or add it when the extension is `.ps1`. |
| K1 | `gemma.ps1 -p` exits 0 after `[API Failure]`. | `agent/ChatLoop.ps1` / `gemma.ps1` | `exit 1` when a one-shot turn fails. |
| K9 | `grep_files` searches `node_modules`. | `Invoke-GemmaGrepFilesTool` | Skip `node_modules` and `.git`. |
| K8 | `Resolve-GemmaRetryAfterSeconds` is defined twice; the later one silently wins. | `providers/Endpoints.ps1`, `agent/Conversation.ps1` | Keep one. |
