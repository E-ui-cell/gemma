[CmdletBinding()]
param(
    [Alias('p')][string]$Prompt,
    [Alias('e')][string]$ExplainCommand,
    [Alias('m')][string]$Model = '',
    [switch]$Serve,
    [string]$ProxyHost = '127.0.0.1',
    [int]$ProxyPort = 11434,
    [Alias('h')][switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$RemainingArgs
)

$script:GemmaStartupProfile = ([string]$env:MIRA_PROFILE_STARTUP -eq '1')
if ($script:GemmaStartupProfile) {
    $script:GemmaStartupStopwatch = [Diagnostics.Stopwatch]::StartNew()
}

# Explorer's legacy "Run with PowerShell" association can append an
# execution-policy wrapper after -File. Capture and remove only that exact
# suffix before Gemma processes any remaining CLI arguments.
. (Join-Path $PSScriptRoot 'config\Cli.ps1')
$Prompt = Initialize-GemmaCliMode -Prompt $Prompt -ExplainCommand $ExplainCommand -Model $Model -Serve:$Serve -ProxyHost $ProxyHost -ProxyPort $ProxyPort -Help:$Help -RemainingArgs $RemainingArgs
if ($script:GemmaExitAfterInit) { return }
$script:GemmaRoot = $PSScriptRoot
. (Join-Path $PSScriptRoot 'config\Defaults.ps1')
$script:GemmaTtsLoaded = $false
function Initialize-GemmaTts {
    if (-not $script:GemmaTtsLoaded) {
        . (Join-Path $script:GemmaRoot 'agent\Tts.ps1')
        $script:GemmaTtsLoaded = $true
    }
}
$script:GemmaPromptDirectory = Join-Path $PSScriptRoot 'prompts'

. (Join-Path $PSScriptRoot 'providers\Endpoints.ps1')
. (Join-Path $PSScriptRoot 'providers\GeminiApi.ps1')
. (Join-Path $PSScriptRoot 'providers\OpenAI.ps1')
. (Join-Path $PSScriptRoot 'providers\Groq.ps1')
. (Join-Path $PSScriptRoot 'providers\Nvidia.ps1')
. (Join-Path $PSScriptRoot 'providers\LocalProxy.ps1')
. (Join-Path $PSScriptRoot 'providers\OpenCode.ps1')
. (Join-Path $PSScriptRoot 'providers\Antigravity.ps1')
. (Join-Path $PSScriptRoot 'ui\ModelPicker.ps1')
. (Join-Path $PSScriptRoot 'agent\Execution.ps1')
. (Join-Path $PSScriptRoot 'agent\Skills.ps1')
. (Join-Path $PSScriptRoot 'agent\Agents.ps1')
. (Join-Path $PSScriptRoot 'agent\Tools.ps1')
. (Join-Path $PSScriptRoot 'windows\Native.ps1')

. (Join-Path $PSScriptRoot 'agent\Settings.ps1')
. (Join-Path $PSScriptRoot 'agent\Conversation.ps1')
. (Join-Path $PSScriptRoot 'ui\Output.ps1')
. (Join-Path $PSScriptRoot 'ui\FoldBlocks.ps1')
. (Join-Path $PSScriptRoot 'agent\Sessions.ps1')
. (Join-Path $PSScriptRoot 'agent\Subagents.ps1')
. (Join-Path $PSScriptRoot 'proxy\Translator.ps1')
. (Join-Path $PSScriptRoot 'proxy\Server.ps1')

$Contents = [System.Collections.ArrayList]::new()
$script:NoSession = $false

# Interactive input state
$script:MiraInputHistory = [System.Collections.Generic.List[string]]::new()
$script:MiraHistoryIndex = -1
$script:MiraHistoryDraft = ''
$script:MiraHistoryMax = $MIRA_MAX_HISTORY
$script:GemCommands = @('.q','.clear','.diff','.file','.text','.save','.exportsession','.loadsession','.shot','.model','.sysprompt','.effort','.verbose','.oneshot','.streaming','.auth','.grounding','.ask','.autopilot','.skills','.skill','.usage','.speak','.stop','.replay','.kill','.agent','.cmdstyle','.settings','.chat','.toolhistory','.thinking','.tab','.bg','.tasks','.expand','.compact','.proxy','.ttsmodel')

. (Join-Path $PSScriptRoot 'ui\Tui.ps1')
. (Join-Path $PSScriptRoot 'ui\LineEditor.ps1')

. (Join-Path $PSScriptRoot 'agent\ChatLoop.ps1')
if ($script:GemmaStartupProfile) {
    $script:GemmaStartupStopwatch.Stop()
    Write-Host (('[GEMMA startup] Module load: {0} ms' -f $script:GemmaStartupStopwatch.ElapsedMilliseconds)) -ForegroundColor DarkGray
}
try { [void](Set-GemmaActiveAgent -Name 'build' -Quiet) } catch {}
if ($script:InitialRequestedModel) {
    Invoke-GemmaModelPicker -RequestedModel ([string]$script:InitialRequestedModel)
}
if ($script:ServeMode) {
    Start-GemmaProxyServer -HostAddress ([string]$script:CliProxyHost) -Port ([int]$script:CliProxyPort)
    return
}
Start-GemmaChatLoop
