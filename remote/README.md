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

The client connects by **computer name** (Tailscale MagicDNS), not by IP. The
OpenCode API is password-protected and Tailscale encrypts the traffic, so plain
HTTP over the tailnet is enough. The Win7 machine needs no OpenCode, Node, or
Bun.

## Runner side (has OpenCode)

Interactive machine:

```powershell
.\remote\Start-OpenCodeRemote.ps1
```

It binds the server to the Tailscale address, prints the computer-name URL and
password, and keeps running in the background. Use `-Port`, `-BindAddress`, or
`-ClientHost` to change the endpoint.

GitHub Actions runner: use `.github/workflows/win-opencode.yml` from the runner
repository (a Linux job that installs OpenCode, joins Tailscale as
`win-opencode`, starts the server, and keeps it online). It needs the
repository secret `TAILSCALE_AUTHKEY` (an ephemeral key).

The free-model quota is tied to the runner's public IP, so restarting the
runner (usually a new IP) normally resets it.

## GEMMA side (Win7)

Set the endpoint before starting GEMMA:

```powershell
$env:OPENCODE_SERVER_URL = 'http://win-opencode:28895'
$env:OPENCODE_SERVER_PASSWORD = '<password printed by the helper>'
.\gemma.ps1
```

Or put the same values in `service.json` (GEMMA checks
`~/.local/state/opencode/service.json`, then `~/.config/opencode/service.json`):

```json
{
  "url": "http://win-opencode:28895",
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
$MIRA_OPENCODE_SERVER_URL = 'http://win-opencode:28895'
$MIRA_OPENCODE_SERVER_PASSWORD = '<password>'
```

## Notes

- Tailscale must be running on both machines, and MagicDNS must resolve the
  computer name on the GEMMA machine. The full name
  (`win-opencode.<tailnet>.ts.net`) always works; the short name needs
  MagicDNS search.
- Windows 7 has no `Get-NetTCPConnection`; GEMMA falls back to `netstat` when
  it has to discover a local server.
- For `https://` endpoints GEMMA enables TLS 1.2, which Win7 PowerShell 5.1
  does not use by default.
- Free models are text only through this provider: no tool calls and no
  token-by-token streaming.
