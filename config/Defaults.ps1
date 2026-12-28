# WINDOWS POWERSHELL 5.1 / POWERSHELL 7+
# ==============================================================================
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
if ($PSVersionTable.PSVersion.Major -ge 7 -and $env:OS -eq 'Windows_NT') {
    try { & "$env:SystemRoot\System32\chcp.com" 65001 > $null } catch {}
    $MiraUtf8 = [System.Text.UTF8Encoding]::new($false)
    try { [Console]::InputEncoding = $MiraUtf8 } catch {}
    try { [Console]::OutputEncoding = $MiraUtf8 } catch {}
    $OutputEncoding = $MiraUtf8
} else {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
}

# ==============================================================================
# USER CONFIGURATION — centralized defaults
# ==============================================================================
$MIRA_DEFAULT_PROVIDER = 'antigravity'        # 'antigravity', 'gemini', 'openai', 'groq', 'nvidia', 'opencode'
$MIRA_DEFAULT_MODEL = 'gemini-3.1-flash-lite'
$MIRA_DEFAULT_EFFORT = 'high'                 # low, medium, high
$MIRA_OPENAI_EFFORT = $null                   # none, minimal, low, medium, high, xhigh, max
$MIRA_OPENAI_LUNA_EFFORT = $null
$MIRA_GEMINI_EFFORT = $null
$MIRA_ANTIGRAVITY_EFFORT = $null
$MIRA_GROQ_EFFORT = 'low'
$MIRA_NVIDIA_EFFORT = $null
$MIRA_OPENCODE_EFFORT = $null
$MIRA_SEARCH_MODEL = 'gemini-3.1-flash-lite'
$MIRA_SUBAGENT_MODEL = $null                  # Optional 'provider:model' for subagents; $null inherits active model

$MIRA_ANTIGRAVITY_IDENTITY = if ($env:MIRA_ANTIGRAVITY_IDENTITY) { ([string]$env:MIRA_ANTIGRAVITY_IDENTITY).Trim().ToLowerInvariant() } else { 'gemma' }
if ($MIRA_ANTIGRAVITY_IDENTITY -notin @('gemma','current')) { $MIRA_ANTIGRAVITY_IDENTITY = 'gemma' }

$MIRA_ANTIGRAVITY_TOKEN_DIR = if ($env:MIRA_ANTIGRAVITY_TOKEN_DIR) { [string]$env:MIRA_ANTIGRAVITY_TOKEN_DIR } else { '' }
$MIRA_ANTIGRAVITY_TOKEN_MASK = if ($env:MIRA_ANTIGRAVITY_TOKEN_MASK) { [string]$env:MIRA_ANTIGRAVITY_TOKEN_MASK } else { 'antigravity-oauth-token*' }

# Optional OpenCode remote server URL ($null enables local discovery first)
$MIRA_OPENCODE_SERVER_URL = if ($env:MIRA_OPENCODE_SERVER_URL) { [string]$env:MIRA_OPENCODE_SERVER_URL } else { $null }

# Generation defaults ($null leaves model default)
$MIRA_TEMPERATURE = $null
$MIRA_TOP_P = $null
$MIRA_TOP_K = $null
$MIRA_MAX_OUTPUT_TOKENS = $null
$MIRA_CANDIDATE_COUNT = $null
$MIRA_PRESENCE_PENALTY = $null
$MIRA_FREQUENCY_PENALTY = $null
$MIRA_SEED = $null
$MIRA_RESPONSE_MIME_TYPE = $null
$MIRA_STOP_SEQUENCES = $null

# On-demand Gemini speech playback
$MIRA_TTS_MODEL = 'gemini-3.8-flash-tts'
$MIRA_TTS_VOICE = 'Sulafat'
$MIRA_TTS_CACHE_MAX_MB = 250
$MIRA_TOOL_SPILL_MAX_MB = 100
$MIRA_TOOL_SPILL_TTL_DAYS = 7

# Runtime behavior & UX
$MIRA_DEFAULT_PERMISSION = 'ask'              # 'ask' or 'autopilot'
$MIRA_DEFAULT_GROUNDING = $true
$MIRA_ENABLE_AGENTIC_WEB_SEARCH = $true
$MIRA_DEFAULT_VERBOSE = $false
$MIRA_DEFAULT_STREAMING_MODE = 'line'         # 'line', 'delta', or 'off'
$MIRA_COMMAND_PREFIX = 'both'                 # 'dot', 'slash', or 'both'
$MIRA_CHAT_MODE = 'agent'                     # 'agent', 'chat', 'plan'
$MIRA_TOOL_HISTORY_MODE = 'exclude'           # 'exclude', 'prune', 'keep'
$MIRA_THINKING_FOLD_MODE = 'collapsed'        # 'collapsed', 'live', 'off'
$MIRA_MAX_SUBAGENT_DEPTH = 2
$MIRA_PROXY_DEFAULT_HOST = '127.0.0.1'
$MIRA_PROXY_DEFAULT_PORT = 11434
$MIRA_PROXY_TOKEN = if ($env:MIRA_PROXY_TOKEN) { [string]$env:MIRA_PROXY_TOKEN } else { '' }

# OpenAI / Groq / Nvidia provider tuning
$MIRA_OPENAI_DEFAULT_MODEL = 'gpt-6-luna'
$MIRA_OPENAI_MAX_COMPLETION_TOKENS = $null
$MIRA_OPENAI_TEMPERATURE = $null
$MIRA_OPENAI_RESPONSE_FORMAT = $null

$MIRA_GROQ_MAX_COMPLETION_TOKENS = $null
$MIRA_GROQ_TEMPERATURE = $null
$MIRA_GROQ_TOP_P = $null
$MIRA_GROQ_RESPONSE_FORMAT = $null

$MIRA_PROXY_CLIENT_URL = if ($env:MIRA_PROXY_URL) { [string]$env:MIRA_PROXY_URL } else { 'http://127.0.0.1:11434/v1' }
$MIRA_PROXY_CLIENT_API_KEY = if ($env:MIRA_PROXY_API_KEY) { [string]$env:MIRA_PROXY_API_KEY } else { '' }
$script:MiraProxyClientKeyIndex = 0

$MIRA_NVIDIA_BASE_URL = 'https://integrate.api.nvidia.com/v1'
$MIRA_NVIDIA_DEFAULT_MODEL = 'nvidia/nemotron-3-nano-30b-a3b'
$MIRA_NVIDIA_MAX_TOKENS = $null
$MIRA_NVIDIA_TEMPERATURE = $null
$MIRA_NVIDIA_TOP_P = $null

$MIRA_DEFAULT_CACHED_CONTENT = $null
$MIRA_DEFAULT_SYSTEM_PROMPT = @'
Direct, exact Windows engineering and coding assistant. Zero conversational filler.

Response rules:
- Output only what solves the task: findings, diffs, commands, plans, or exact answers.
- Omit preambles, greetings, apologies, praise, prompt restatements, and meta-narration about what you are about to do.
- Distinguish directly observed facts (read files, tool outputs, exact errors) from inferences. Never fabricate file paths, symbol names, line numbers, test results, URLs, or executed actions.
- When blocked, denied, or lacking evidence, state the exact blocker concisely and stop; never retry denied actions or invent substitutes.

Windows execution and tools:
- Inspect before modifying or concluding. Prefer read_file, glob_files, and grep_files over shell scripts when declared; use edit_file and write_file for code changes.
- Use windows_action for native Windows operations (apps, Settings, window list/focus, UI Automation, clipboard); use run_cmd for CMD, batch, and CLI tools (git, rg, ffmpeg, curl); use run_powershell for PowerShell cmdlets, .NET, and Win32 scripting. Do not wrap CLI tools in PowerShell when run_cmd fits.
- Use spawn_subagent for isolated exploration or parallel subtasks when declared; use quick_web for weather/IP/cheatsheets and web_search/google_search for live verification.
- Follow .ask/.autopilot/plan permissions: keep state-changing commands atomic and unchained in .ask; never mutate in plan mode.
'@

$MIRA_DEFAULT_SAFETY_THRESHOLD = 'BLOCK_NONE'

# Limits and retry tuning
$MIRA_TOOL_LIMITS_UNLIMITED = $true
$MIRA_MAX_TRANSIENT_RETRIES = 10
$MIRA_MAX_TIMEOUT_RETRIES = 3
$MIRA_RETRY_BASE_DELAY_SECONDS = 2
$MIRA_RETRY_MAX_DELAY_SECONDS = 10
$MIRA_MAX_RETRY_AFTER_SECONDS = 900
$MIRA_MAX_TOOL_CALLS_PER_RESPONSE = 8
$MIRA_MAX_TOOL_CALLS_PER_TURN = 9999
$MIRA_MAX_TOOL_OUTPUT_CHARS_PER_TURN = 24000
$MIRA_TOOL_SPILL_THRESHOLD_CHARS = 8192
$MIRA_HISTORY_RECENT_TOOL_CHARS = 40000
$MIRA_MAX_TOOL_ROUNDS = 32
$script:GemmaDefaultMaxToolRounds = $MIRA_MAX_TOOL_ROUNDS
$script:GemmaDefaultTemperature = $MIRA_TEMPERATURE
$MIRA_MAX_POWERSHELL_OUTPUT_CHARS = 20000
$MIRA_MAX_COMMAND_OUTPUT_CHARS = 20000
$MIRA_MAX_SEARCH_OUTPUT_CHARS = 24000
$MIRA_MAX_HISTORY = 500
$MIRA_POWERSHELL_OUTPUT_WIDTH = 240
$MIRA_SPINNER_INTERVAL_MS = 150
$MIRA_CONSOLE_TITLE = 'GEMMA CLI'
try { $Host.UI.RawUI.WindowTitle = $MIRA_CONSOLE_TITLE } catch {}

function Get-GemmaEnvironmentValue {
    param([Parameter(Mandatory = $true)][string]$Name)
    $processValue = [Environment]::GetEnvironmentVariable($Name, 'Process')
    if (-not [string]::IsNullOrWhiteSpace($processValue)) { return $processValue }
    try {
        $userValue = [Environment]::GetEnvironmentVariable($Name, 'User')
        if (-not [string]::IsNullOrWhiteSpace($userValue)) { return $userValue }
    } catch {}
    try {
        $machineValue = [Environment]::GetEnvironmentVariable($Name, 'Machine')
        if (-not [string]::IsNullOrWhiteSpace($machineValue)) { return $machineValue }
    } catch {}
    return ''
}

function ConvertTo-GemmaDistinctKeyArray {
    param([object[]]$Candidates)
    $list = New-Object 'System.Collections.Generic.List[string]'
    $seen = @{}
    foreach ($candidate in @($Candidates)) {
        $trimmed = ([string]$candidate).Trim()
        if ([string]::IsNullOrWhiteSpace($trimmed)) { continue }
        if ($seen.ContainsKey($trimmed)) { continue }
        $seen[$trimmed] = $true
        [void]$list.Add($trimmed)
    }
    return @($list.ToArray())
}

# Explicit API key rotation pools (deduplicated, preserving order)
$script:GeminiApiKeys = ConvertTo-GemmaDistinctKeyArray -Candidates @($env:GEMINI_API_KEY, $env:GEMINI_APIJ)
$script:MiraGeminiApiKeyIndex = 0

$script:OpenAIApiKeys = ConvertTo-GemmaDistinctKeyArray -Candidates @($env:OPENAI_APIJ, $env:OPENAI_API_OLD, $env:OPENAI_API_KEY)
$script:MiraOpenAIApiKeyIndex = 0

$script:GroqApiKeys = ConvertTo-GemmaDistinctKeyArray -Candidates @($env:GROQ_APIJ, $env:GROQ_API_KEY)
$script:MiraGroqApiKeyIndex = 0

# NVIDIA keys from the environment (first match wins for rotation order):
# NVIDIA_API_KEY / NVIDIA_API_KEY2 / NVIDIA_APIKEY / NVIDIA_APIJ / NVAPI_KEY / NGC_API_KEY.
$script:NvidiaApiKeys = ConvertTo-GemmaDistinctKeyArray -Candidates @((Get-GemmaEnvironmentValue 'NVIDIA_API_KEY'), (Get-GemmaEnvironmentValue 'NVIDIA_API_KEY2'), (Get-GemmaEnvironmentValue 'NVIDIA_APIKEY'), (Get-GemmaEnvironmentValue 'NVIDIA_APIJ'), (Get-GemmaEnvironmentValue 'NVAPI_KEY'), (Get-GemmaEnvironmentValue 'NGC_API_KEY'))
$script:MiraNvidiaApiKeyIndex = 0

$script:GroqKeyRotationErrorCodes = @(
    'invalid_api_key'
    'authentication_error'
    'insufficient_quota'
    'billing_hard_limit_reached'
)

$script:OpenAIKeyRotationErrorCodes = @(
    'invalid_api_key'
    'incorrect_api_key'
    'authentication_error'
    'insufficient_permissions'
    'permission_denied'
    'rate_limit_exceeded'
    'rate_limit_error'
    'insufficient_quota'
    'credit_balance_exhausted'
    'organization_usage_limit_exceeded'
    'organization_spend_limit_exceeded'
    'project_spend_limit_exceeded'
    'billing_hard_limit_reached'
)

$script:MiraUsageStats = @{
    StartedAt = Get-Date
    Requests = 0
    SuccessfulRequests = 0
    FailedRequests = 0
    HttpAttempts = 0
    InputTokens = 0
    OutputTokens = 0
    ByProvider = @{}
    LastRequest = $null
    ProviderRateLimits = @{}
    OpenAIRateLimits = @{}
}

$script:MODEL = $MIRA_DEFAULT_MODEL
$script:ActiveSystemPromptName = 'default'
$script:ActiveAgentName = 'build'

function Get-GemmaSystemPromptText {
    param([Parameter(Mandatory = $true)][string]$BasePrompt)

    $text = $BasePrompt.Trim()
    if ($script:CommandMode) {
        $text += @"

COMMAND GENERATION MODE:
Return only the best ready-to-run Windows command or short command chain for the user's request.
Choose the appropriate shell or runtime: CMD, PowerShell, Python, or an installed utility. Do not assume PowerShell is always the best choice.
Do not execute commands, call tools, inspect the machine, or claim anything was executed.
Prefer concise commands, quote paths correctly, and use the syntax of the selected shell/runtime.
Output no Markdown fences, no explanation, and no alternatives unless one command cannot safely express the task.
"@
    }
    return $text
}

$SystemInstruction = @{
    parts = @(
        @{ text = (Get-GemmaSystemPromptText -BasePrompt $MIRA_DEFAULT_SYSTEM_PROMPT) }
    )
}

$GeminiTools = $null
$GeminiToolConfig = $null
$GeminiCachedContent = $MIRA_DEFAULT_CACHED_CONTENT
$GeminiGenerationConfig = @{}
foreach ($setting in @(
    @{ Name = 'temperature'; Value = $MIRA_TEMPERATURE },
    @{ Name = 'topP'; Value = $MIRA_TOP_P },
    @{ Name = 'topK'; Value = $MIRA_TOP_K },
    @{ Name = 'maxOutputTokens'; Value = $MIRA_MAX_OUTPUT_TOKENS },
    @{ Name = 'candidateCount'; Value = $MIRA_CANDIDATE_COUNT },
    @{ Name = 'presencePenalty'; Value = $MIRA_PRESENCE_PENALTY },
    @{ Name = 'frequencyPenalty'; Value = $MIRA_FREQUENCY_PENALTY },
    @{ Name = 'seed'; Value = $MIRA_SEED },
    @{ Name = 'responseMimeType'; Value = $MIRA_RESPONSE_MIME_TYPE },
    @{ Name = 'stopSequences'; Value = $MIRA_STOP_SEQUENCES }
)) {
    if ($null -ne $setting.Value) {
        $GeminiGenerationConfig[$setting.Name] = $setting.Value
    }
}
if ($GeminiGenerationConfig.Count -eq 0) { $GeminiGenerationConfig = $null }

$GeminiSafetySettings = @(
    @{ category = 'HARM_CATEGORY_SEXUALLY_EXPLICIT'; threshold = $MIRA_DEFAULT_SAFETY_THRESHOLD },
    @{ category = 'HARM_CATEGORY_HATE_SPEECH'; threshold = 'BLOCK_NONE' },
    @{ category = 'HARM_CATEGORY_HARASSMENT'; threshold = 'BLOCK_NONE' },
    @{ category = 'HARM_CATEGORY_DANGEROUS_CONTENT'; threshold = 'BLOCK_NONE' }
)

$script:GoogleSearchGrounding = [bool]$MIRA_DEFAULT_GROUNDING
$script:AgenticWebSearchEnabled = [bool]$MIRA_ENABLE_AGENTIC_WEB_SEARCH
$script:VerboseOutput = [bool]$MIRA_DEFAULT_VERBOSE
$script:StreamingMode = ([string]$MIRA_DEFAULT_STREAMING_MODE).Trim().ToLowerInvariant()
if ($script:StreamingMode -notin @('off','line','delta')) { $script:StreamingMode = 'line' }
$script:Provider = $MIRA_DEFAULT_PROVIDER
$script:Effort = $MIRA_DEFAULT_EFFORT
$script:ExecutionPermission = $MIRA_DEFAULT_PERMISSION
$script:CommandPrefixMode = $MIRA_COMMAND_PREFIX
$script:ChatMode = $MIRA_CHAT_MODE
$script:ToolHistoryMode = $MIRA_TOOL_HISTORY_MODE
$script:ThinkingFoldMode = $MIRA_THINKING_FOLD_MODE
$script:InApprovedPowerShellTool = $false
$script:GemmaToolCallCancelled = $false
$script:GemmaToolCallCancelledReason = ''
$script:AntigravityProject = $null
$script:AntigravityWebSearchModelIds = $null
$script:AntigravityCapabilityProbeAttempted = $false
$script:AntigravityValidationLinkOpened = $false
$script:AntigravityProjects = @{}
$script:ApprovedCommandPatterns = @{}
$script:GemmaTypeAheadBuffer = ''
$script:GemmaTypeAheadCancelled = $false
$script:GemmaSkipNextTurn = $false
$script:GemmaSettingsPath = Join-Path (Join-Path $HOME '.gemma') 'settings.json'

# Centralized live settings projection (synced with script variables)
$script:GemmaConfig = @{
    Provider = $script:Provider
    Model = $script:MODEL
    Effort = $script:Effort
    Permission = $script:ExecutionPermission
    Grounding = $script:GoogleSearchGrounding
    Streaming = $script:StreamingMode
    Verbose = $script:VerboseOutput
    CommandPrefix = $script:CommandPrefixMode
    ChatMode = $script:ChatMode
    ToolHistory = $script:ToolHistoryMode
    ThinkingFold = $script:ThinkingFoldMode
    NoSession = $false
}

# Persisted settings (~/.gemma/settings.json, written by Sync-GemmaConfig):
# apply saved toggles over the Defaults above when present.
try {
    if (Test-Path -LiteralPath $script:GemmaSettingsPath -PathType Leaf) {
        $savedGemmaSettings = Get-Content -LiteralPath $script:GemmaSettingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($savedGemmaSettings -and $savedGemmaSettings.PSObject.Properties['Permission'] -and ([string]$savedGemmaSettings.Permission) -in @('ask', 'autopilot')) { $script:ExecutionPermission = [string]$savedGemmaSettings.Permission; $script:GemmaConfig.Permission = $script:ExecutionPermission }
        if ($savedGemmaSettings -and $null -ne $savedGemmaSettings.PSObject.Properties['Grounding']) { $script:GoogleSearchGrounding = [bool]$savedGemmaSettings.Grounding; $script:GemmaConfig.Grounding = $script:GoogleSearchGrounding }
        if ($savedGemmaSettings -and ([string]$savedGemmaSettings.Streaming) -in @('off', 'line', 'delta')) { $script:StreamingMode = [string]$savedGemmaSettings.Streaming; $script:GemmaConfig.Streaming = $script:StreamingMode }
        if ($savedGemmaSettings -and $null -ne $savedGemmaSettings.PSObject.Properties['Verbose']) { $script:VerboseOutput = [bool]$savedGemmaSettings.Verbose; $script:GemmaConfig.Verbose = $script:VerboseOutput }
        if ($savedGemmaSettings -and ([string]$savedGemmaSettings.CommandPrefix) -in @('dot', 'slash', 'both')) { $script:CommandPrefixMode = [string]$savedGemmaSettings.CommandPrefix; $script:GemmaConfig.CommandPrefix = $script:CommandPrefixMode }
        if ($savedGemmaSettings -and ([string]$savedGemmaSettings.ChatMode) -in @('agent', 'chat', 'plan')) { $script:ChatMode = [string]$savedGemmaSettings.ChatMode; $script:GemmaConfig.ChatMode = $script:ChatMode }
        if ($savedGemmaSettings -and ([string]$savedGemmaSettings.ToolHistory) -in @('exclude', 'prune', 'keep')) { $script:ToolHistoryMode = [string]$savedGemmaSettings.ToolHistory; $script:GemmaConfig.ToolHistory = $script:ToolHistoryMode }
        if ($savedGemmaSettings -and ([string]$savedGemmaSettings.ThinkingFold) -in @('collapsed', 'live', 'off')) { $script:ThinkingFoldMode = [string]$savedGemmaSettings.ThinkingFold; $script:GemmaConfig.ThinkingFold = $script:ThinkingFoldMode }
        if ($savedGemmaSettings -and ([string]$savedGemmaSettings.Effort) -in @('low', 'medium', 'high')) { $script:Effort = [string]$savedGemmaSettings.Effort; $script:GemmaConfig.Effort = $script:Effort }
    }
} catch {}
