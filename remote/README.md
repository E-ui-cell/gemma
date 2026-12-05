# Remote OpenCode server

GEMMA can use OpenCode's free models through an OpenCode server on another
machine. This is the only working setup when GEMMA runs somewhere OpenCode
cannot run (for example Windows 7), because the free-model gateway only
accepts requests from the OpenCode runtime itself.

```
GEMMA machine (Win7, PowerShell 5.1)
  └─ HTTP + Basic auth ──► Tailscale ──► OpenCode server (runner)
                                           └─ HTTPS ──► opencode.ai free models
```

The OpenCode API is password-protected and Tailscale encrypts the traffic, so
plain HTTP over the tailnet is enough. The Win7 machine needs no OpenCode,
Node, or Bun.

## Runner side (has OpenCode)

```powershell
.\remote\Start-OpenCodeRemote.ps1
```

It binds the server to the Tailscale IP, prints the URL and password, and keeps
running in the background. Use `-Port` or `-BindAddress` to change the
endpoint. The free-model quota is tied to the runner's public IP, so a runner
restart with a new IP usually resets it.

## GEMMA side (Win7)

Set the endpoint before starting GEMMA:

```powershell
$env:OPENCODE_SERVER_URL = 'http://100.69.118.102:28895'
$env:OPENCODE_SERVER_PASSWORD = '<password printed by the helper>'
.\gemma.ps1
```

Or put the same values in `service.json` (GEMMA checks
`~/.local/state/opencode/service.json`, then `~/.config/opencode/service.json`):

```json
{
  "url": "http://100.69.118.102:28895",
  "password": "<password>"
}
```

Other keys in `service.json` (such as an `env` block with API keys) are ignored.

Environment variables win over `service.json`, and `service.json` wins over
automatic port discovery. When an explicit URL is configured, GEMMA never
starts a local OpenCode server.

Config defaults can also hold the endpoint:

```powershell
# config/Defaults.ps1
$MIRA_OPENCODE_SERVER_URL = 'http://100.69.118.102:28895'
$MIRA_OPENCODE_SERVER_PASSWORD = '<password>'
```

## Notes

- Windows 7 has no `Get-NetTCPConnection`; GEMMA falls back to `netstat` when
  it has to discover a local server.
- For `https://` endpoints GEMMA enables TLS 1.2, which Win7 PowerShell 5.1
  does not use by default.
- Free models are text only through this provider: no tool calls and no
  token-by-token streaming.
