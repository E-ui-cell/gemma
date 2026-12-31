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
`win-opencode`, starts the server, keeps it online, and publishes the endpoint).
It needs the repository secret `TAILSCALE_AUTHKEY` (an ephemeral key).

The free-model quota is tied to the runner's public IP, so restarting the
runner (usually a new IP) normally resets it.

## GEMMA side

`config/Defaults.ps1` already points at the runner:

```powershell
$GEMMA_OPENCODE_SERVER_URL = 'http://win-opencode:28895'
$GEMMA_OPENCODE_SERVER_PASSWORD = $null
$GEMMA_OPENCODE_PASSWORD_URL = 'http://win-opencode:28896/service.json'
```

When the password is not configured, GEMMA fetches it from the password
endpoint, which the runner publishes for the current run. Nothing has to be
copied between runs.

Overrides, highest priority first:

1. `OPENCODE_SERVER_URL` / `OPENCODE_SERVER_PASSWORD` /
   `OPENCODE_SERVER_PASSWORD_URL` environment variables
2. `$GEMMA_OPENCODE_SERVER_URL` / `$GEMMA_OPENCODE_SERVER_PASSWORD` /
   `$GEMMA_OPENCODE_PASSWORD_URL`
3. `service.json` (`~/.local/state/opencode/service.json`, then
   `~/.config/opencode/service.json`)
4. Automatic local port discovery

Other keys in `service.json` (such as an `env` block with API keys) are ignored.
When an explicit URL is configured, GEMMA never starts a local OpenCode server.

## Reasoning effort

The free models expose named variants (`low`, `high`, `max`, ...) that set the
upstream reasoning effort. GEMMA resolves `.effort` (or
`$GEMMA_OPENCODE_EFFORT`) and sends the closest variant the selected model has
on the session's model reference:

```
.effort high   →  variant "high"
.effort medium →  nearest available variant
.effort none   →  no variant (model default)
```

Models without variants ignore the setting. Effort is not sent as a separate
request field because the OpenCode API has no such field.

## Notes

- Tailscale must be running on both machines, and MagicDNS must resolve the
  computer name on the GEMMA machine. The full name
  (`win-opencode.<tailnet>.ts.net`) always works; the short name needs
  MagicDNS search.
- The password endpoint is only as private as the tailnet: any device on it can
  read the password. Restrict it with Tailscale ACLs if that matters.
- Windows 7 has no `Get-NetTCPConnection`; GEMMA falls back to `netstat` when
  it has to discover a local server.
- For `https://` endpoints GEMMA enables TLS 1.2, which Win7 PowerShell 5.1
  does not use by default.
- Free models are text only through this provider: no tool calls and no
  token-by-token streaming.
