# Starts an OpenCode server bound to a network address (for example the
# Tailscale IP) so a remote GEMMA can use the free models.
#
# Run this on the machine that has OpenCode installed (the runner), then point
# GEMMA on the other machine at the printed URL with the printed password.
#
#   .\Start-OpenCodeRemote.ps1
#   .\Start-OpenCodeRemote.ps1 -BindAddress 100.69.118.102 -Port 28895
#
# The server keeps running after this script exits. Stop it by PID from the
# printed output, or restart the machine.

[CmdletBinding()]
param(
    [string]$BindAddress = '',
    [int]$Port = 28895,
    [string]$OpenCodePath = ''
)

$ErrorActionPreference = 'Stop'

function Get-TailscaleAddress {
    $command = Get-Command 'tailscale' -ErrorAction SilentlyContinue
    $exe = if ($command) { $command.Source } else { 'C:\Program Files\Tailscale\tailscale.exe' }
    if (-not (Test-Path -LiteralPath $exe)) { return '' }
    try {
        $address = [string](& $exe ip -4 2>$null | Select-Object -First 1)
        return $address.Trim()
    } catch {
        return ''
    }
}

if ([string]::IsNullOrWhiteSpace($BindAddress)) {
    $BindAddress = Get-TailscaleAddress
    if ([string]::IsNullOrWhiteSpace($BindAddress)) {
        throw 'No Tailscale address found. Pass -BindAddress with the address the other machine can reach.'
    }
}

$openCodeCommand = $null
if ([string]::IsNullOrWhiteSpace($OpenCodePath)) {
    $openCodeCommand = Get-Command 'opencode' -ErrorAction SilentlyContinue
    if ($null -eq $openCodeCommand) { throw 'OpenCode is not installed or not on PATH. Pass -OpenCodePath.' }
    $OpenCodePath = $openCodeCommand.Source
}

$baseUrl = 'http://{0}:{1}' -f $BindAddress, $Port
$alreadyListening = $false
try {
    $listener = New-Object System.Net.Sockets.TcpClient
    $connect = $listener.BeginConnect($BindAddress, $Port, $null, $null)
    $alreadyListening = $connect.AsyncWaitHandle.WaitOne(500) -and $listener.Connected
    $listener.Close()
} catch {
    $alreadyListening = $false
}
if ($alreadyListening) { throw "Something is already listening on $baseUrl." }

$logPath = Join-Path $env:TEMP ('opencode-remote-' + [guid]::NewGuid().ToString('N') + '.log')
$errorPath = $logPath + '.err'
$arguments = @('serve', '--hostname', $BindAddress, '--port', [string]$Port, '--print-logs')
if ($null -ne $openCodeCommand -and $openCodeCommand.CommandType -eq 'ExternalScript') {
    # npm's opencode.ps1 shim: run it through the current PowerShell host.
    $shellPath = (Get-Process -Id $PID).Path
    $shellArguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $OpenCodePath) + $arguments
    $serverProcess = Start-Process -FilePath $shellPath -ArgumentList $shellArguments -RedirectStandardOutput $logPath -RedirectStandardError $errorPath -PassThru -WindowStyle Hidden
} else {
    $serverProcess = Start-Process -FilePath $OpenCodePath -ArgumentList $arguments -RedirectStandardOutput $logPath -RedirectStandardError $errorPath -PassThru -WindowStyle Hidden
}

$password = ''
$deadline = (Get-Date).AddSeconds(30)
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 300
    $logText = ''
    if (Test-Path -LiteralPath $logPath) {
        try { $logText = Get-Content -LiteralPath $logPath -Raw -ErrorAction Stop } catch { $logText = '' }
    }
    $match = [regex]::Match([string]$logText, 'server password (\S+)')
    if ($match.Success) { $password = $match.Groups[1].Value; break }
    try { $serverProcess.Refresh(); if ($serverProcess.HasExited) { break } } catch { break }
}

if ([string]::IsNullOrWhiteSpace($password)) {
    throw ("OpenCode did not start. Log: {0}" -f $logPath)
}

Write-Host ''
Write-Host 'OpenCode server ready' -ForegroundColor Green
Write-Host ("  URL:      {0}" -f $baseUrl)
Write-Host ("  Password: {0}" -f $password)
Write-Host ("  PID:      {0}" -f $serverProcess.Id)
Write-Host ("  Log:      {0}" -f $logPath)
Write-Host ''
Write-Host 'On the GEMMA machine, use one of these:' -ForegroundColor Cyan
Write-Host ("  `$env:OPENCODE_SERVER_URL = '{0}'" -f $baseUrl)
Write-Host ("  `$env:OPENCODE_SERVER_PASSWORD = '{0}'" -f $password)
Write-Host ''
Write-Host 'Or write this service.json next to GEMMA:' -ForegroundColor Cyan
Write-Host ((@{ url = $baseUrl; password = $password } | ConvertTo-Json) -replace "`n", "`n  ")
