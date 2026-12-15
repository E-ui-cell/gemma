function Get-GemmaCliArgs {
    param([object[]]$RawArgs)

    $a = @($RawArgs | ForEach-Object { [string]$_ })
    if ($a.Count -ge 2 -and $a[0] -ieq '-Command') {
        $cmd = ([string]$a[1]).Replace(' ', '').Replace([string][char]9, '').Replace([string][char]13, '').Replace([string][char]10, '')
        $expected = 'if((Get-ExecutionPolicy)-neAllSigned){Set-ExecutionPolicy-ScopeProcessBypass}'
        if ($cmd -ieq $expected) {
            return @($a | Select-Object -Skip 2)
        }
    }

    return $a
}

function Show-GemmaCliHelp {
    Write-Host @"
GEMMA CLI - Windows PowerShell AI Coding & Systems Agent

Usage:
  gemma.ps1 [-p <prompt>] [-e <command request>] [-m <provider:model>]
            [-Serve] [-ProxyHost <ip>] [-ProxyPort <port>] [-Help]

Options:
  -Prompt, -p        Run a single prompt and exit.
  -ExplainCommand,-e Generate a Windows command without executing tools.
  -Model, -m         Select initial provider:model (e.g. antigravity:gemini-3.1-flash-lite).
  -Serve             Start the local OpenAI-compatible HTTP proxy server.
  -ProxyHost         Bind host for -Serve (default: 127.0.0.1).
  -ProxyPort         Bind port for -Serve (default: 11434).
  -Help, -h          Show this help message and exit.
"@ -ForegroundColor Cyan
}

function Initialize-GemmaCliMode {
    param(
        [string]$Prompt,
        [string]$ExplainCommand,
        [string]$Model = '',
        [switch]$Serve,
        [string]$ProxyHost = '127.0.0.1',
        [int]$ProxyPort = 11434,
        [switch]$Help,
        [object[]]$RemainingArgs
    )

    $script:RemainingCliArgs = @(Get-GemmaCliArgs -RawArgs $RemainingArgs)
    if ($Help) {
        Show-GemmaCliHelp
        $script:GemmaExitAfterInit = $true
        return $null
    }

    if ($script:RemainingCliArgs.Count -gt 0) {
        $unknown = @($script:RemainingCliArgs | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        if ($unknown.Count -gt 0) {
            throw ("Unknown CLI argument(s): " + ($unknown -join ' ') + ". Run with -Help for usage.")
        }
    }

    $script:GemmaExitAfterInit = $false
    $script:InitialRequestedModel = ([string]$Model).Trim()
    $script:ServeMode = [bool]$Serve
    $script:CliProxyHost = if ([string]::IsNullOrWhiteSpace($ProxyHost)) { '127.0.0.1' } else { $ProxyHost.Trim() }
    $script:CliProxyPort = if ($ProxyPort -gt 0 -and $ProxyPort -le 65535) { [int]$ProxyPort } else { 11434 }

    $script:OneShot = [bool](-not [string]::IsNullOrWhiteSpace($Prompt) -or
        -not [string]::IsNullOrWhiteSpace($ExplainCommand))
    $script:CommandMode = -not [string]::IsNullOrWhiteSpace($ExplainCommand)
    $script:OneShotCompleted = $false

    if ($script:CommandMode) { return $ExplainCommand }
    return $Prompt
}