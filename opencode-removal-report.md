# OpenCode Provider Removal Report

**Generated:** $(Get-Date -Format "yyyy-MM-dd HH:mm:ss")
**Workdir:** $workdir
**Branch:** gemma-opencode-next

## Summary

Remove the OpenCode provider completely from the GEMMA codebase. The OpenCode server at http://win-opencode:28895 is unreachable, and the provider adds unnecessary complexity, config entries, and slow model picker fetches.

## What will be removed (OpenCode provider only)

| File | Item |
|------|------|
| `providers/OpenCode.ps1` | Entire file (~700 lines) |
| `remote/Start-OpenCodeRemote.ps1` | Entire file |
| `gemma.ps1` line 20 | `. (Join-Path $PSScriptRoot 'providers\OpenCode.ps1')` |
| `Conversation.ps1` | `'opencode'` from ValidateSet in 3 functions + OpenCode effort branch |
| `Settings.ps1` | `'opencode'` from ValidateSet + OpenCode provider command section |
| `Defaults.ps1` | `$MIRA_OPENCODE_EFFORT`, `$MIRA_OPENCODE_DEFAULT_MODEL`, `$MIRA_OPENCODE_SERVER_URL`, `$MIRA_OPENCODE_SERVER_PASSWORD`, `$MIRA_OPENCODE_PASSWORD_URL` |
| `Turn.ps1` | OpenCode case in request building |
| `ModelPicker.ps1` | OpenCode provider header, parsing regex, explicit mapping |

## What will be KEPT (OpenCode-style features, NOT provider)

| File | Item | Reason |
|------|------|--------|
| `Antigravity.ps1` | Web search with Tavily | Search feature, not provider |
| `Tools.ps1` | "OpenCode-style web search" comment | Comment only |
| `Theme.ps1` | "OpenCode-inspired terminal presentation" | UI theme comment |
| `LineEditor.ps1` | "matching OpenCode" comment | Comment only |
| `ChatLoop.ps1` | "OpenCode-style slash commands" comment | UI comment |

## Providers after removal

1. `openai` — GPT-6 Luna
2. `gemini` — Google AI Studio API
3. `antigravity` — Antigravity OAuth (currently working)
4. `nvidia` — NVIDIA NIM (currently working)

## Testing

- `antigravity` + `gemini-3-flash`: works (37 thought lines)
- `nvidia` + `qwen/qwen4-35b-a3b`: works (1 line thought)

## Risk

Low. OpenCode is not the default provider (default is `nvidia`). Removing it only affects users who explicitly select `opencode` via `.model opencode`.
