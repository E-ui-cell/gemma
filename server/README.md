# GEMMA local web server

Run this inside the interactive GEMMA CLI after selecting the OpenAI provider and model:

```powershell
.webserver start
.webserver status
.webserver stop
```

You can choose a local port, for example `.webserver start 9000`. The server binds only to `127.0.0.1`, requires a one-time bearer token printed at startup, and stops when the GEMMA process exits. It currently requires the OpenAI provider and forwards requests to OpenAI using the configured key candidates; the local token is not an upstream API key.

OpenAI-compatible routes:

- `GET /health` (local status endpoint; no authentication)
- `GET /v1/models`
- `POST /v1/chat/completions`
- `POST /v1/responses`

Configure a compatible client with base URL `http://127.0.0.1:8765/v1`, the selected GEMMA model ID, and the token printed when starting the server as its API key. Server requests use GEMMA's currently selected OpenAI model, regardless of the model name supplied by the client. `stream: true` is passed through to OpenAI and streamed to the client. Request bodies are limited to 10 MiB. The server does not expose GEMMA's local PowerShell tools.

On Windows, `HttpListener` may report that access to the URL is denied on systems without a URL ACL reservation. If that occurs, use an elevated terminal to reserve the exact loopback prefix for the current account, then retry:

```powershell
netsh http add urlacl url=http://127.0.0.1:8765/ user="$env:USERDOMAIN\$env:USERNAME"
```
