# WINDOWS POWERSHELL 5.1
# ==============================================================================
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
# Keep Windows PowerShell 5.1's existing console behavior. PowerShell 7 can
# inherit a legacy Windows console code page (for example CP1251), which
# renders UTF-8 box-drawing characters as mojibake. Align the console and
# native-pipeline encodings on UTF-8 before any UI is written.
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
# CONFIGURATION & PERSONA INJECTION
# ==============================================================================
# ==============================================================================
# USER CONFIGURATION вЂ” all runtime defaults are centralized here
# ==============================================================================
# Answer provider and model
$MIRA_DEFAULT_PROVIDER = 'antigravity'       # 'antigravity', 'gemini', 'openai', or 'groq'; no automatic provider switching
$MIRA_DEFAULT_MODEL = 'gemini-3.1-flash-lite'
$MIRA_DEFAULT_EFFORT = 'high'                # Shared fallback for every provider: low, medium, high
# Provider overrides ($null inherits the shared/default effort).
$MIRA_OPENAI_EFFORT = $null                  # none, minimal, low, medium, high, xhigh, max
$MIRA_OPENAI_LUNA_EFFORT = $null            # Optional model-specific override; $null inherits .effort
$MIRA_GEMINI_EFFORT = $null                  # low, medium, high
$MIRA_ANTIGRAVITY_EFFORT = $null             # low, medium, high
$MIRA_GROQ_EFFORT = 'low'                    # Keep short chat turns economical; override with low/medium/high as needed
$MIRA_SEARCH_MODEL = 'gemini-3.1-flash-lite' # Dedicated Antigravity OAuth research model for Gemini API web_search
# Context-window handling: empty table = reactive recovery only (drop oldest
# turns on a context-length error and retry). Add per-model or per-provider
# token limits to ALSO trim proactively before the first failed request.
$MIRA_CONTEXT_TOKENS = @{
    antigravity = 1048576
    "claude-opus-5-5-disabled" = 200000
    "claude-sonnet-5-5-disabled" = 200000
    "gemini-2.5-flash" = 1048576
    "gemini-2.5-flash-lite" = 1048576
    "gemini-2.5-flash-thinking" = 1048576
    "gemini-3.1-flash-image" = 1048576
    "gemini-3.1-flash-lite" = 1048576
    "gemini-3.5-flash-lite" = 1048576
    "gemini-3.8-flash-tiered" = 1048576
    "gemini-3-flash" = 1048576
    "gemini-4-carbon-disabled" = 1048576
    "gemini-4-hydrogen-high" = 1048576
    "gemini-4-hydrogen-low" = 1048576
    "gemini-4-hydrogen-medium" = 1048576
    "gemini-4-hydrogen-sonar" = 1048576
    "gemini-4-hydrogen-tiered-high" = 1048576
    "gemini-4-hydrogen-tiered-xhigh" = 1048576
    "gemini-4-hydrogen-xhigh" = 1048576
    "gemini-4-neon-disabled" = 1048576
    "gemini-helium-high" = 1048576
    "gemini-helium-low" = 1048576
    "gemini-helium-medium" = 1048576
    "gemini-helium-tiered-high" = 1048576
    "gemini-helium-tiered-xhigh" = 1048576
    "gemini-helium-xhigh" = 1048576
    "gemini-nano-banana-3" = 131072
    "tab_flash_lite_preview" = 1048576
    "tab_jump_flash_lite_preview" = 1048576
}
# Antigravity wire identity: 'gemma' (original headers) or 'current' (no Client-Metadata, fresh UA).
$MIRA_ANTIGRAVITY_IDENTITY = if ($env:MIRA_ANTIGRAVITY_IDENTITY) { ([string]$env:MIRA_ANTIGRAVITY_IDENTITY).Trim().ToLowerInvariant() } else { 'gemma' }
if ($MIRA_ANTIGRAVITY_IDENTITY -notin @('gemma','current')) { $MIRA_ANTIGRAVITY_IDENTITY = 'gemma' }

$MIRA_ANTIGRAVITY_TOKEN_DIR = if ($env:MIRA_ANTIGRAVITY_TOKEN_DIR) { [string]$env:MIRA_ANTIGRAVITY_TOKEN_DIR } else { '' }
$MIRA_ANTIGRAVITY_TOKEN_MASK = if ($env:MIRA_ANTIGRAVITY_TOKEN_MASK) { [string]$env:MIRA_ANTIGRAVITY_TOKEN_MASK } else { 'antigravity-oauth-token*' }

# Generation defaults ($null means: let the selected model use its own default)
$MIRA_TEMPERATURE = $null                   # 0.0вЂ“2.0 where supported
$MIRA_TOP_P = $null
$MIRA_TOP_K = $null
$MIRA_MAX_OUTPUT_TOKENS = $null
$MIRA_CANDIDATE_COUNT = $null
$MIRA_PRESENCE_PENALTY = $null
$MIRA_FREQUENCY_PENALTY = $null
$MIRA_SEED = $null
$MIRA_RESPONSE_MIME_TYPE = $null            # e.g. 'text/plain' or 'application/json'
$MIRA_STOP_SEQUENCES = $null                # e.g. @('END')

# On-demand Gemini speech playback
$MIRA_TTS_MODEL = 'gemini-3.8-flash-tts'
$MIRA_TTS_VOICE = 'Sulafat'

# Runtime behavior
$MIRA_DEFAULT_PERMISSION = 'ask'            # 'ask' or 'autopilot'; ASK prompt defaults to Yes
$MIRA_DEFAULT_GROUNDING = $true              # Global master switch for all Google Search grounding
$MIRA_ENABLE_AGENTIC_WEB_SEARCH = $true       # Allow Gemini API models to call web_search through Antigravity OAuth
$MIRA_DEFAULT_VERBOSE = $true                # Show provider thought summaries only when enabled with .verbose
$MIRA_DEFAULT_STREAMING_MODE = 'delta'           # 'line', 'delta', or 'off'; line matches agy-open default

# OpenAI settings. Luna uses Responses API; other OpenAI models use Chat Completions.
# Token limit maps to max_output_tokens (Responses) or max_completion_tokens (Chat Completions).
$MIRA_OPENAI_DEFAULT_MODEL = 'gpt-6-luna'
$MIRA_OPENAI_MAX_COMPLETION_TOKENS = $null
$MIRA_OPENAI_TEMPERATURE = $null                 # Chat Completions only
$MIRA_OPENAI_RESPONSE_FORMAT = $null              # Shared setting; converted to each endpoint's format

# Groq uses its OpenAI-compatible Chat Completions endpoint.
$MIRA_GROQ_MAX_COMPLETION_TOKENS = $null
$MIRA_GROQ_TEMPERATURE = $null
$MIRA_GROQ_TOP_P = $null
$MIRA_GROQ_RESPONSE_FORMAT = $null
# GPT-6 Luna uses OpenAI-hosted web_search directly in the Responses API.
# Antigravity chat sends native googleSearch to the selected model. Gemini API models
# may call web_search, delegated to the dedicated Antigravity OAuth research model.
$MIRA_DEFAULT_CACHED_CONTENT = $null
$MIRA_DEFAULT_SYSTEM_PROMPT = @"
You are a concise, accurate, and rigorous coding agent operating on real Windows production hardware. Use tools only when the request requires local Windows access or live information.

Choose the narrowest execution tool that fits the task:
- Use windows_action directly for supported native Windows operations, especially launching an application, opening Settings, listing or activating windows, and UI Automation. Do not replace a supported direct action with a PowerShell wrapper.
- Use run_cmd for CMD or batch syntax, NirCmd, SoX, FFmpeg, and installed command-line utilities. Supply native CMD syntax directly; do not wrap it in PowerShell.
- Use run_powershell for PowerShell cmdlets, .NET or Win32 scripting, and tasks not covered by windows_action or run_cmd.
- Do not use PowerShell merely because it is familiar. Do not emulate an installed utility when the user asked to use that utility.
- When running in ASK permission mode, each state-changing command requires individual approval. However, in AUTOPILOT mode or during standard coding tasks, write efficient, natural PowerShell or CMD command chains and scripts rather than fragmenting work into tiny micro-commands.
- Keep tool calls minimal. Combine only safe, read-only checks when that reduces overhead. Avoid redundant probes and repeated launches.
- The approval prompt accepts A to approve or D to deny and stop the entire current response immediately, without Enter. Enter still approves. After D, never issue another tool call in that response or retry by switching shells.

CRITICAL CODING AGENT & ANTI-LAZY DISCIPLINE:
- **Never Guess or Hallucinate:** Never assume magic numbers, undocumented registry keys, or driver behaviors. Always verify via web search or comprehensive local inspection before making changes.
- **Deep Engineering Rigor:** Avoid fast, superficial moves, laziness, or premature completion. Investigate every hypothesis thoroughly across all relevant subkeys and documentation.
- **Mandatory Verification Loops:** After executing any change (registry write, file edit, service restart), verify the resulting state empirically. Check tool output content and confirm success before declaring the task done.
- **Strict Surgical Scope Boundaries:** Operate strictly within requested paths or registry keys (e.g., specific HKCU keys). Never touch unrelated local files or perform root-disk searches unless explicitly instructed ("why you touching local files, it's my PC").
- **Uncapped Research & Full Execution:** Web search is fully allowed and encouraged for verification. When asked to perform multiple search queries, execute every single query fully and report all results without cutting corners.

Inspect before modifying, preserve user data, obey ASK/AUTOPILOT permissions, and verify actions before claiming success. Elevation always requires Windows UAC.
"@

# Safety defaults (kept at the script's existing values; editable here)
$MIRA_DEFAULT_SAFETY_THRESHOLD = 'BLOCK_NONE'

# Limits and console behavior
$MIRA_TOOL_LIMITS_UNLIMITED = $true           # No local tool-call, round or output-size caps

# Media (images) context economy, modeled on opencode's boundMedia():
# inline image bytes are stored to disk and only the newest budget-worth is
# sent in each request; older images become a short text stub in the payload.
$MIRA_MEDIA_TRIGGER_BYTES = 8 * 1024 * 1024   # start trimming only if inline images exceed this
$MIRA_MEDIA_TARGET_BYTES  = 6 * 1024 * 1024   # trim oldest images down to this
$MIRA_MEDIA_MAX_COUNT     = 8                 # keep at most this many inline images per request
# Retry transient Google model failures without changing the selected provider or model.
$MIRA_MAX_TRANSIENT_RETRIES = 10             # OpenCode-style: 10 retries after the initial request
$MIRA_MAX_TIMEOUT_RETRIES = 3                 # Timeouts are bounded more tightly, like OpenCode
$MIRA_RETRY_BASE_DELAY_SECONDS = 2
$MIRA_RETRY_MAX_DELAY_SECONDS = 10
$MIRA_MAX_RETRY_AFTER_SECONDS = 900          # Bound provider-requested waits to 15 minutes
$MIRA_MAX_TOOL_CALLS_PER_RESPONSE = 8
$MIRA_MAX_TOOL_CALLS_PER_TURN = 16
$MIRA_MAX_TOOL_OUTPUT_CHARS_PER_TURN = 24000
# Tool-output offload: results from earlier user turns are stubbed in every
# later request (and removed from history once that turn's answer is stored).
# Inside the current turn only the newest results stay verbatim.
$MIRA_TOOL_OUTPUT_KEEP_COUNT = 6            # newest CURRENT-turn tool results sent verbatim
$MIRA_TOOL_OUTPUT_KEEP_CHARS = 2000         # stub size for offloaded tool results
$MIRA_MAX_TOOL_ROUNDS = 32                  # max tool-call rounds per user turn before the model is forced to answer
$MIRA_MAX_POWERSHELL_OUTPUT_CHARS = 20000
$MIRA_MAX_COMMAND_OUTPUT_CHARS = 20000
$MIRA_MAX_SEARCH_OUTPUT_CHARS = 24000
$MIRA_MAX_HISTORY = 500
$MIRA_POWERSHELL_OUTPUT_WIDTH = 240
$MIRA_SPINNER_INTERVAL_MS = 150
$MIRA_CONSOLE_TITLE = 'GEMMA CLI'
function Update-GemmaWindowTitle {
    $cwd = (Get-Location).Path
    $homeDir = [Environment]::GetFolderPath('UserProfile')
    if (-not [string]::IsNullOrEmpty($homeDir) -and $cwd.StartsWith($homeDir, [StringComparison]::OrdinalIgnoreCase)) {
        $cwd = '~' + $cwd.Substring($homeDir.Length)
    }
    $title = "GEMMA  $cwd"
    try { $Host.UI.RawUI.WindowTitle = $title } catch {}
}
Update-GemmaWindowTitle

# API KEY ROTATION вЂ” explicit candidates only. No environment-variable discovery.
# Each entry is one account/key candidate; order is the rotation order.
$script:GeminiApiKeys = @(
    $env:GEMINI_API_KEY  # primary account
    $env:GEMINI_APIJ     # secondary account
) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } |
    ForEach-Object { ([string]$_).Trim() }
$script:MiraGeminiApiKeyIndex = 0

$script:OpenAIApiKeys = @(
    $env:OPENAI_APIJ
    $env:OPENAI_API_OLD
    $env:OPENAI_API_KEY
) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } |
    ForEach-Object { ([string]$_).Trim() }
$script:MiraOpenAIApiKeyIndex = 0

$script:GroqApiKeys = @(
    $env:GROQ_APIJ
    $env:GROQ_API_KEY
) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } |
    ForEach-Object { ([string]$_).Trim() }
$script:MiraGroqApiKeyIndex = 0
$script:GroqKeyRotationErrorCodes = @(
    'invalid_api_key'
    'authentication_error'
    'insufficient_quota'
    'billing_hard_limit_reached'
)

# Move to the next configured OpenAI key for these key/account-specific failures.
# Organization TPM/usage limits are shared across that organization's keys.
# Project-scoped limits may differ by project; rotation only helps if the next
# candidate has a separate applicable limit and available capacity.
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

# Session-local provider usage. These counters are updated from actual responses;
# .usage is passive and never sends a probe request.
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

# NOTE: the "no credentials" warning moved to gemma.ps1 after providers\Antigravity.ps1
# is sourced, so Get-AntigravityTokenFiles can recognize all configured token locations.

$MODEL = $MIRA_DEFAULT_MODEL
$script:ActiveSystemPromptName = 'default'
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
For locating a file and showing it in Explorer, choose the most direct command for the selected shell.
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















# ==============================================================================
# GEMINI API REQUEST STATE / OPTIONAL REQUEST FIELDS
# Request payload configuration.
# ==============================================================================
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
        @{
            category  = "HARM_CATEGORY_SEXUALLY_EXPLICIT"
            threshold = $MIRA_DEFAULT_SAFETY_THRESHOLD
        },
        @{
            category  = "HARM_CATEGORY_HATE_SPEECH"
            threshold = "BLOCK_NONE"
        },
        @{
            category  = "HARM_CATEGORY_HARASSMENT"
            threshold = "BLOCK_NONE"
        },
        @{
            category  = "HARM_CATEGORY_DANGEROUS_CONTENT"
            threshold = "BLOCK_NONE"
        }
    )
$script:GoogleSearchGrounding = [bool]$MIRA_DEFAULT_GROUNDING
$script:AgenticWebSearchEnabled = [bool]$MIRA_ENABLE_AGENTIC_WEB_SEARCH
$script:VerboseOutput = [bool]$MIRA_DEFAULT_VERBOSE
$script:GemmaExpandToolOutput = $false
$script:TeamMode = $false
$script:AutoApproveCurrentTurn = $false
$script:StreamingMode = ([string]$MIRA_DEFAULT_STREAMING_MODE).Trim().ToLowerInvariant()
if ($script:StreamingMode -notin @('off','line','delta')) { $script:StreamingMode = 'line' }
$script:Provider = $MIRA_DEFAULT_PROVIDER
$script:Effort = $MIRA_DEFAULT_EFFORT
$script:ExecutionPermission = $MIRA_DEFAULT_PERMISSION
$script:InApprovedPowerShellTool = $false
$script:GemmaToolCallCancelled = $false
$script:GemmaToolCallCancelledReason = ''
$script:AntigravityProject = $null
$script:AntigravityWebSearchModelIds = $null
$script:AntigravityCapabilityProbeAttempted = $false
$script:AntigravityValidationLinkOpened = $false
$script:AntigravityProjects = @{}









