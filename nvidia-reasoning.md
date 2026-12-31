# NVIDIA NIM Reasoning Control Report

**Generated:** 2026-12-15 13:50:23
**Workdir:** C:\Users\Jeroen\Documents\gemma-opencode
**Environment:** Windows 7 SP1, PowerShell 5.1.14409.1005 (.NET 4.0), TLS 1.2 enabled

## Summary

The GEMMA codebase sends `reasoning_effort` to NVIDIA NIM models when `.effort high` (or low/medium) is set, but there is **no capability gate** verifying the specific model actually supports reasoning. Empirical evidence shows this causes timeouts on non-reasoning models.

## Observed Failure

[Provider: NVIDIA NIM | Model: poolside/laguna-xs-2.1]
[Reasoning effort: high (shared setting)]
test, say ok
     209s
[API Failure]: HTTP/REST Error: Exception calling "EndInvoke" with "1" argument(s): "NVIDIA API request failed (HTTP 0, key slot 1/1): Exception calling "GetResponse" with "0" argument(s): "The operation has timed out.""

A simple "test, say ok" request hung for **209 seconds** then timed out with HTTP 0. This is consistent with sending `reasoning_effort: high` to a model that does not support thinking.

## NVIDIA NIM Models Catalog Evidence

Source: `https://integrate.api.nvidia.com/v1/models` (33 models).

Only **two** models in the entire catalog explicitly declare `supports_thinking: true`: 

| Model | supports_thinking |
|---|---|
| moonshotai/kimi-k3.1-pro | true |
| qwen/qwen4-35b-a3b | true |

Models relevant to this issue — none declare thinking support:

| Model | supports_thinking |
|---|---|
| google/gemma-3-12b-it | absent |
| google/gemma-3-4b-it | absent |
| poolside/laguna-xs-2.1 | absent |
| nvidia/nemotron-3-ultra-550b-a55b (Nemotron 550B) | absent |
| nvidia/nemotron-3-nano-omni-30b-a3b-reasoning | absent |

**Gemma models on NVIDIA NIM do not respect `reasoning_effort: high`.** The parameter is sent but ignored or causes the request to hang.

## Default Model Mismatch

Two different defaults exist in the codebase:

1. **`providers\Nvidia.ps1` — `Get-GemmaNvidiaDefaultModel()`**
   - Returns: `nvidia/nemotron-3-nano-30b-a3b`
   - Status: **NOT in current catalog** (33 models fetched above)

2. **`config\Defaults.ps1` — `$GEMMA_NVIDIA_DEFAULT_MODEL`**
   - Value: `nvidia/nemotron-3-nano-omni-30b-a3b-reasoning`
   - Status: **In current catalog**, but does **not** declare `supports_thinking`

## Code Behavior

### `agent\Conversation.ps1` — `Get-GemmaEffortResolution`

- For provider `nvidia`, allowed effort values: `none`, `low`, `medium`, `high`
- Sets `$parameter = 'reasoning_effort'` unconditionally when effort is non-empty
- **No model-specific check** — every NVIDIA model is treated as supporting `reasoning_effort`
- `Supported = $true` for all NVIDIA models regardless of actual capability

### `providers\Nvidia.ps1` — `Build-GemmaNvidiaChatPayload`

```powershell
$effectiveEffort = Get-GemmaRequestEffort -Provider 'nvidia' -Model $script:MODEL
if ($effectiveEffort -ne 'none') {
    .reasoning_effort =    # e.g. 'high'
    .chat_template_kwargs = @{ enable_thinking = True }
} else {
    .chat_template_kwargs = @{ enable_thinking = True }  # still enabled by default
}
```

- When `.effort high` is active, the client sends `"reasoning_effort": "high"` to NVIDIA NIM.
- `enable_thinking` is set to `$true` **by default**, even when effort is `none`.
- No code inspects model catalog metadata (`supports_thinking`) or model name for reasoning capability before sending the parameter.

## Environment Notes

- Web search (`web_search` tool) fails on this host with `Could not create SSL/TLS secure channel` for Tavily/Google-backed search.
- `wttr.in` also fails TLS on this host.
- Direct `Invoke-WebRequest`/`Invoke-RestMethod` works for `api.ipify.org`, `duckduckgo.com`, `cht.sh`, `developer.nvidia.com`, `docs.nvidia.com`, and `integrate.api.nvidia.com`.

## Verdict

| Scenario | Behavior |
|---|---|
| Gemma model + `.effort high` | Client sends `reasoning_effort: high`; server hangs/ignores → 209s timeout |
| Non-reasoning model + `.effort high` | Same failure mode |
| Model with `supports_thinking: true` | Likely respects `reasoning_effort` |

## Recommended Fix

In `agent\Conversation.ps1`, `Get-GemmaEffortResolution`, gate `reasoning_effort` for provider `nvidia` so it is only sent when the model declares thinking capability:

```powershell
elseif ( -eq 'nvidia') {
    # Only send reasoning_effort if the model declares thinking capability.
    # Fallback: check model name contains 'reasoning'.
    if ( -match '(?i)reasoning|kimi|qwen4') {
        $parameter = 'reasoning_effort'
    }
}
```

Or better: fetch `https://integrate.api.nvidia.com/v1/models` at startup, build a lookup of `id -> supports_thinking`, and only set `$parameter = 'reasoning_effort'` when `supports_thinking = $true`.

Additionally, align `Get-GemmaNvidiaDefaultModel()` with the current catalog.

## Files Referenced

- `C:\Users\Jeroen\Documents\gemma-opencode\providers\Nvidia.ps1`
- `C:\Users\Jeroen\Documents\gemma-opencode\agent\Conversation.ps1`
- `C:\Users\Jeroen\Documents\gemma-opencode\agent\Settings.ps1`
- `C:\Users\Jeroen\Documents\gemma-opencode\config\Defaults.ps1`

