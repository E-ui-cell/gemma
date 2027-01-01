#requires -Version 5.1
# Shared test harness. Dot-source from a suite:
#   . (Join-Path $PSScriptRoot 'lib/Harness.ps1')
# Suites must be started by tests/Invoke-GemmaTests.ps1, which gives each one a
# throwaway HOME/TEMP, fake API keys and a hard timeout.

$ErrorActionPreference = 'Stop'
if (-not $env:GEMMA_TEST_SANDBOX) {
    throw 'Run suites through tests/Invoke-GemmaTests.ps1 (-Suite <name>). Running directly would touch your real HOME and keys.'
}
$script:GemmaRepo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$script:Sandbox = $env:GEMMA_TEST_SANDBOX
$script:Pass = 0; $script:Fail = 0; $script:Known = 0; $script:Skip = 0
$script:OnWindows = ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT)
$script:Utf8 = New-Object System.Text.UTF8Encoding($false)
$script:SuiteName = [IO.Path]::GetFileNameWithoutExtension((Get-PSCallStack)[1].ScriptName)
$script:TestCanaries = @([string]$env:GEMMA_TEST_CANARIES -split '\|' | Where-Object { -not [string]::IsNullOrEmpty($_) })

function Protect-GemmaTestText {
    param([AllowNull()][string]$Text)
    if ($null -eq $Text) { return '' }
    $safe = $Text
    for ($i = 0; $i -lt $script:TestCanaries.Count; $i++) {
        $safe = $safe.Replace([string]$script:TestCanaries[$i], ('[REDACTED_CANARY_{0}]' -f ($i + 1)))
    }
    $safe = [regex]::Replace($safe, '(?im)^\s*(authorization|proxy-authorization|x-api-key|x-goog-api-key|api-key|cookie|set-cookie)\s*:\s*[^\r\n]*', '$1: [REDACTED_HEADER]')
    return [regex]::Replace($safe, '(?i)([?&](?:key|api_key|access_token|access-token)=)[^&\s]+', '$1[REDACTED_QUERY]')
}

function Assert-True {
    # -KnownBug <id>: the assertion describes CORRECT behaviour that the product
    # does not have yet (see tests/KNOWN-ISSUES.md). Failing is reported as KNOWN
    # and keeps the run green. Passing fails the run, so the marker gets removed.
    param([bool]$Condition, [Parameter(Mandatory = $true)][string]$Name, [string]$Detail = '', [string]$KnownBug = '')
    if ($KnownBug) {
        if ($Condition) { $script:Fail++; Write-Host "  FAIL  $Name :: $KnownBug now passes; remove -KnownBug and update KNOWN-ISSUES.md" }
        else { $script:Known++; Write-Host "  KNOWN $Name ($KnownBug) $Detail" }
    } elseif ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; Write-Host "  FAIL  $Name :: $Detail" }
}
function Skip-Test { param([string]$Name, [string]$Why) $script:Skip++; Write-Host "  SKIP  $Name ($Why)" }
function Complete-Suite {
    Write-Host ("Result: {0} passed, {1} failed, {2} known, {3} skipped" -f $script:Pass, $script:Fail, $script:Known, $script:Skip)
    if ($script:Fail -gt 0) { exit 1 }
    exit 0
}

function Get-GemmaModulePaths {
    # Read the load order from gemma.ps1 itself so tests cannot drift from it.
    $entry = [IO.File]::ReadAllText((Join-Path $script:GemmaRepo 'gemma.ps1'))
    foreach ($m in [regex]::Matches($entry, "(?m)^\.\s+\(Resolve-GemmaModule '([^']+)'\)")) {
        Join-Path $script:GemmaRepo ($m.Groups[1].Value -replace '\\', '/')
    }
}

function Save-Artifact {
    param([Parameter(Mandatory = $true)][string]$Name, [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text)
    $root = if (-not [string]::IsNullOrWhiteSpace([string]$env:GEMMA_TEST_ARTIFACT_ROOT)) {
        [string]$env:GEMMA_TEST_ARTIFACT_ROOT
    } else {
        Join-Path (Join-Path $script:GemmaRepo 'tests') '.artifacts'
    }
    $dir = Join-Path $root $script:SuiteName
    [void][IO.Directory]::CreateDirectory($dir)
    $path = Join-Path $dir ($Name -replace '[^A-Za-z0-9._-]', '_')
    $Text = Protect-GemmaTestText -Text $Text
    [IO.File]::WriteAllText($path, $Text, $script:Utf8)
    if ($env:GEMMA_TEST_DUMP_PAYLOADS -eq '1') { Write-Host "--- $Name ---"; Write-Host $Text }
    return $path
}

# --- Loopback mock: TcpListener (no URLACL needed on Windows 7) ----------------
# Queue replies with Add-MockReply. Each recorded request has Method, Host (the
# real provider the app meant to call), Path, Body and Key (which canary was
# sent, never the raw header). A CONNECT request means some code path tried to
# reach the internet without Resolve-GemmaRequestUrl.
function Start-MockServer {
    $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $state = [hashtable]::Synchronized(@{
        Requests = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
        Replies  = [System.Collections.Queue]::Synchronized((New-Object System.Collections.Queue))
        Errors   = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
        Stop     = $false
    })
    $loop = {
        param($Listener, $State)
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        while (-not $State.Stop) {
            if (-not $Listener.Pending()) { Start-Sleep -Milliseconds 10; continue }
            $client = $Listener.AcceptTcpClient()
            try {
                $client.NoDelay = $true; $client.ReceiveTimeout = 5000; $client.SendTimeout = 5000
                $stream = $client.GetStream()
                $head = New-Object System.Text.StringBuilder
                while ($head.Length -lt 65536) {
                    $b = $stream.ReadByte(); if ($b -lt 0) { break }
                    [void]$head.Append([char]$b)
                    if ($b -eq 10 -and $head.ToString().EndsWith("`r`n`r`n")) { break }
                }
                $lines = $head.ToString() -split "`r`n"
                if (-not $lines[0]) { continue }
                $method, $target = ($lines[0] -split ' ')[0, 1]
                $headers = @{}
                foreach ($line in $lines) { $i = $line.IndexOf(':'); if ($i -gt 0) { $headers[$line.Substring(0, $i).ToLowerInvariant()] = $line.Substring($i + 1).Trim() } }
                if ($headers['expect'] -match '100-continue') { $c = $utf8.GetBytes("HTTP/1.1 100 Continue`r`n`r`n"); $stream.Write($c, 0, $c.Length) }
                $body = New-Object System.IO.MemoryStream
                $length = 0; [void][int]::TryParse([string]$headers['content-length'], [ref]$length)
                $buffer = New-Object byte[] 8192
                if ($headers['transfer-encoding'] -match 'chunked') {
                    while ($true) {
                        $sizeLine = ''; while (-not $sizeLine.EndsWith("`n")) { $sizeLine += [char]$stream.ReadByte() }
                        $size = [Convert]::ToInt32(($sizeLine.Trim() -split ';')[0], 16)
                        if ($size -eq 0) { [void]$stream.ReadByte(); [void]$stream.ReadByte(); break }
                        $left = $size
                        while ($left -gt 0) { $n = $stream.Read($buffer, 0, [Math]::Min($left, $buffer.Length)); if ($n -le 0) { throw 'short chunk' }; $body.Write($buffer, 0, $n); $left -= $n }
                        [void]$stream.ReadByte(); [void]$stream.ReadByte()
                    }
                } else {
                    while ($body.Length -lt $length) { $n = $stream.Read($buffer, 0, [Math]::Min($length - $body.Length, $buffer.Length)); if ($n -le 0) { break }; $body.Write($buffer, 0, $n) }
                }
                $realHost = ''; $path = $target
                if ($method -eq 'CONNECT') { $realHost = $target }
                elseif ($target -match '^(?:https?://[^/]+)?/([^/]+)(/.*)?$') { $realHost = $matches[1]; $path = $matches[2] }
                $key = ''
                $auth = [string]$headers['authorization'] + ' ' + [string]$headers['x-goog-api-key']
                if ($auth -match '(CANARY[-_A-Za-z0-9]+)') { $key = $matches[1] -replace '^CANARY-', '' }
                [void]$State.Requests.Add([pscustomobject]@{ Method = $method; Host = $realHost; Path = $path; Body = $utf8.GetString($body.ToArray()); Bytes = [int]$body.Length; Key = $key })

                if ($method -eq 'CONNECT') { $reply = @{ Status = 403; Body = 'blocked by test mock' } }
                elseif ($method -eq 'GET') { $reply = @{ Status = 200; Body = '{"data":[],"models":[]}' } }
                elseif ($State.Replies.Count -gt 0) { $reply = $State.Replies.Dequeue() }
                else { $reply = @{ Status = 400; Body = '{"error":{"message":"TEST: no mock reply queued"}}' } }

                $sb = "HTTP/1.1 $($reply.Status) X`r`nConnection: close`r`n"
                if ($reply.Headers) { foreach ($k in $reply.Headers.Keys) { $sb += "${k}: $($reply.Headers[$k])`r`n" } }
                if ($reply.Chunks) {
                    $h = $utf8.GetBytes($sb + "Content-Type: text/event-stream`r`n`r`n"); $stream.Write($h, 0, $h.Length)
                    foreach ($chunk in $reply.Chunks) { $stream.Write($chunk, 0, $chunk.Length); $stream.Flush(); Start-Sleep -Milliseconds 15 }
                } else {
                    $bytes = $utf8.GetBytes([string]$reply.Body)
                    $h = $utf8.GetBytes($sb + "Content-Type: application/json`r`nContent-Length: $($bytes.Length)`r`n`r`n")
                    $stream.Write($h, 0, $h.Length); $stream.Write($bytes, 0, $bytes.Length)
                }
                $stream.Flush()
            } catch { [void]$State.Errors.Add([string]$_.Exception.Message) }
            finally { $client.Close() }
        }
    }
    $ps = [PowerShell]::Create()
    [void]$ps.AddScript($loop).AddArgument($listener).AddArgument($state)
    $handle = $ps.BeginInvoke()
    $url = 'http://127.0.0.1:{0}' -f ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
    # Child gemma processes inherit these. The proxy variables are a tripwire for
    # unwrapped URLs (honoured by PowerShell 7; NOT by Windows PowerShell 5.1).
    $env:GEMMA_TEST_BASE_URL = $url
    $env:GEMMA_TEST_MODE = '1'
    $env:HTTP_PROXY = $url; $env:HTTPS_PROXY = $url; $env:NO_PROXY = '127.0.0.1,localhost'
    [System.Net.WebRequest]::DefaultWebProxy = New-Object System.Net.WebProxy($url, $true)
    return [pscustomobject]@{ Url = $url; State = $state; Listener = $listener; PowerShell = $ps; Handle = $handle }
}
function Stop-MockServer {
    param($Server)
    $Server.State.Stop = $true
    try { [void]$Server.PowerShell.EndInvoke($Server.Handle) } finally { $Server.PowerShell.Dispose(); $Server.Listener.Stop() }
}
function Reset-Mock { param($Server) $Server.State.Requests.Clear(); $Server.State.Replies.Clear() }
function Add-MockReply {
    param($Server, [int]$Status = 200, [string]$Body = '', [byte[][]]$Chunks = $null, [hashtable]$Headers = $null)
    $Server.State.Replies.Enqueue(@{ Status = $Status; Body = $Body; Chunks = $Chunks; Headers = $Headers })
}
function ConvertTo-SseChunks {
    # Encode SSE events, then cut the BYTE stream every -Size bytes, so cuts land
    # inside lines and inside multi-byte UTF-8 characters.
    param([string[]]$Events, [int]$Size = 29)
    $bytes = $script:Utf8.GetBytes((($Events | ForEach-Object { "data: $_`n`n" }) -join ''))
    $out = New-Object 'System.Collections.Generic.List[byte[]]'
    for ($i = 0; $i -lt $bytes.Length; $i += $Size) {
        $n = [Math]::Min($Size, $bytes.Length - $i)
        $part = New-Object byte[] $n; [Array]::Copy($bytes, $i, $part, 0, $n); $out.Add($part)
    }
    return , $out.ToArray()
}

function Get-EnginePath { return (Get-Process -Id $PID).Path }

function Invoke-Engine {
    # Run a PowerShell script with no console input and a hard timeout.
    param([Parameter(Mandatory = $true)][string]$File, [string]$Arguments = '', [int]$TimeoutSec = 60, [string]$WorkDir = (Join-Path $script:Sandbox 'work'))
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = Get-EnginePath
    $psi.Arguments = "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$File`" $Arguments"
    $psi.WorkingDirectory = $WorkDir
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $script:Utf8
    $p = $null
    try {
        $p = [System.Diagnostics.Process]::Start($psi)
        $p.StandardInput.Close()
        $out = $p.StandardOutput.ReadToEndAsync()
        $err = $p.StandardError.ReadToEndAsync()
        $done = $p.WaitForExit($TimeoutSec * 1000)
        if (-not $done) {
            if ($script:OnWindows) {
                & taskkill.exe /T /F /PID $p.Id | Out-Null
            } else {
                $p.Kill($true)
            }
            [void]$p.WaitForExit(5000)
        } else {
            $p.WaitForExit()
        }
        $stdout = if ($out.Wait(5000)) { [string]$out.Result } else { '' }
        $stderr = if ($err.Wait(5000)) { [string]$err.Result } else { '' }
        $code = if ($p.HasExited) { [int]$p.ExitCode } else { -1 }
        return [pscustomobject]@{
            TimedOut = (-not $done)
            ExitCode = $code
            Output = $stdout + $stderr
            Stdout = $stdout
            Stderr = $stderr
        }
    } finally {
        if ($null -ne $p) { $p.Dispose() }
    }
}

function Invoke-GemmaPrompt {
    # The only approved way to start the real app: always with -p.
    param([Parameter(Mandatory = $true)][string]$Prompt, [Parameter(Mandatory = $true)][string]$Model, [int]$TimeoutSec = 60)
    return Invoke-Engine -File (Join-Path $script:GemmaRepo 'gemma.ps1') -Arguments "-p `"$Prompt`" -m $Model" -TimeoutSec $TimeoutSec
}
