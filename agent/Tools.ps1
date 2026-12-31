function Get-GemmaToolConfiguration {
    param(
        [string]$InputText = '',
        [object]$History = $null
    )

    if ($script:CommandMode) {
        return @{ Tools = $null; ToolConfig = $null }
    }
    if ([string]$script:ChatMode -eq 'chat') {
        return @{ Tools = $null; ToolConfig = $null }
    }

    $text = [string]$InputText
    $recentToolNames = @{}
    if ($null -ne $History) {
        $historyCount = 0
        try { $historyCount = [int]$History.Count } catch {}
        $historyStart = [Math]::Max(0,$historyCount - 8)
        for ($historyIndex = $historyStart; $historyIndex -lt $historyCount; $historyIndex++) {
            $historyTurn = $History[$historyIndex]
            foreach ($historyPart in @($historyTurn.parts)) {
                if ($null -ne $historyPart.functionCall) {
                    $priorName = [string]$historyPart.functionCall.name
                    if (-not [string]::IsNullOrWhiteSpace($priorName)) { $recentToolNames[$priorName] = $true }
                }
            }
        }
    }

    $followUp = $text -match '(?i)\b(it|them|those|these|that|there|same|again|now|next|continue|also|what about|це|їх|ці|те|там|знову|тепер|далі|також|а як щодо|ще)\b'
    $localAction = $text -match '(?i)\b(list|show|find|search|open|read|write|create|delete|remove|move|copy|rename|run|execute|launch|start|stop|kill|install|uninstall|configure|change|set|check|inspect|scan|capture|screenshot|restart|shutdown|enable|disable|download|upload|organize|clean up|cleanup|turn on|turn off|покажи|показати|знайди|знайти|пошукай|відкрий|відкрити|прочитай|прочитати|запиши|записати|створи|створити|видали|видалити|перемісти|перемістити|скопіюй|скопіювати|перейменуй|перейменувати|запусти|запустити|виконай|виконати|зупини|зупинити|встанови|встановити|налаштуй|налаштувати|зміни|змінити|перевір|перевірити|оглянь|оглянути|зроби\s+скриншот|перезапусти|перезапустити|вимкни|вимкнути|увімкни|увімкнути|завантаж|скачай|онови|оновити|закрий|закрити)\b'
    $localTarget = $text -match '(?i)\b(files?|folders?|directories|drives?|disks?|processes?|services?|registry|clipboard|desktop|windows?|settings|screens?|displays?|networks?|wi-?fi|bluetooth|powershell|cmd(?:\.exe)?|terminal|applications?|apps?|programs?|paths?|computer|pc|system|printers?|devices?|volume|sound|ip address|browser|notepad|explorer|cpu|memory|ram|battery|файл\w*|папк\w*|диск\w*|процес\w*|служб\w*|реєстр\w*|буфер\s+обміну|робоч(ий|ого)\s+стіл|вікн\w*|параметр\w*|налаштуван\w*|екран\w*|диспле\w*|мереж\w*|блютуз|термінал|застосунк\w*|додат\w*|програм\w*|шлях\w*|комп.?ютер\w*|систем\w*|принтер\w*|пристр\w*|гучн\w*|звук\w*|ip\s+адрес\w*|браузер\w*|блокнот|провідник|процесор\w*|пам.?ять|батаре\w*)\b'
    $explicitShellCommand = $text -match '(?i)\b(git|gh|npm|npx|node|python|py|pip|uv|cargo|rustc|go|dotnet|msbuild|cmake|make|wsl|ssh|scp|curl(?:\.exe)?|sox(?:\.exe)?|ffmpeg(?:\.exe)?|ffplay(?:\.exe)?|ffprobe(?:\.exe)?|magick(?:\.exe)?|adb(?:\.exe)?|fastboot(?:\.exe)?|7z|tar|robocopy|icacls|reg(?:\.exe)?|net(?:\.exe)?|tasklist|systeminfo|choco|winget|scoop|devenv|code|where(?:\.exe)?|whoami|hostname)\s+\S+'
    $explicitCmdRequest = $text -match '(?i)(\bnircmd(?:\.exe)?\b|\bcmd(?:\.exe)?\b|\bcommand\s+prompt\b|\bbatch\s+file\b|\.bat\b|\.cmd\b)'
    $needsCmd = $explicitShellCommand -or $explicitCmdRequest -or
        ($followUp -and $recentToolNames.ContainsKey('run_cmd'))
    $conceptualQuestion = ($text -match '(?i)^\s*(how|what|why|explain|describe|tell me|does|do)\b') -and
        ($text -notmatch '(?i)\b(run|execute|install|fix|write|create|open|launch)\s+(python|py|node|git|npm|npx|curl|ffmpeg|dotnet|cargo|go|pip|uv|powershell|cmd)\b')
    if ($conceptualQuestion -and -not $explicitCmdRequest) { $needsCmd = $false }
    $codingRequest = ($text -match '(?i)[\w./\\-]+\.(ps1|psm1|psd1|ps1xml|py|md|json|txt|log|csv|ini|cfg|conf|env|sql|js|ts|tsx|jsx|cs|cpp|c|h|java|go|rs|toml|yaml|yml|xml|html|css|sh|bat|cmd|csproj|sln)\b') -or
        ($text -match '(?i)[\w.-]+[\\/][\w./\\-]+') -or
        ($text -match '(?i)\b(fix|edit|debug|build|test|refactor|review|audit|update|change|inspect|check|read|open|show|list|search|grep|find|where)\b.{0,60}\b(code|codebase|workspace|project|repo|repository|source|script|bug|file|function|module|class|method|symbol|config|diff|commit|error|gemma\.ps1|readme)\b')
    $directAppLaunchRequest = (
        $localAction -and $text -match '(?i)\b(open|launch|start|відкрий|відкрити|запусти|запустити)\b' -and
        $text -notmatch '(?i)\b(files?|folders?|directories|documents?|settings|websites?|urls?|links?|services?|process(?:es)?|jobs?|tasks?|servers?|daemons?|administrator|as\s+admin|файл\w*|папк\w*|документ\w*|параметр\w*|налаштуван\w*|сайт\w*|посилан\w*|служб\w*|процес\w*|завдан\w*|сервер\w*|адміністратор)\b'
    )
    $directSettingsRequest = (
        $text -match '(?i)\b(open|launch|start|відкрий|відкрити|запусти|запустити)\b.{0,60}\b(settings|control\s+panel|параметр\w*|налаштуван\w*|панель\s+керування)\b'
    )
    $directWindowRequest = (
        $text -match '(?i)\b(list|show|find|enumerate|activate|focus|bring|покажи|показати|знайди|перелічи|активуй|перемкни|переключи)\b.{0,60}\b(windows?|window|вікн\w*)\b'
    )
    $directClipboardRequest = (
        $text -match '(?i)\b(read|show|display|get|copy|set|write|прочитай|покажи|відобрази|отримай|скопіюй|встанови|запиши)\b.{0,60}\b(?:clipboard|буфер\s+обміну)\b'
    )
    $needsWindowsAction = $directAppLaunchRequest -or $directSettingsRequest -or $directWindowRequest -or $directClipboardRequest -or (
        $text -match '(?i)\b(open|launch|start|activate|focus|bring|відкрий|відкрити|запусти|запустити)\b.{0,80}\b(app|application|program|notepad|explorer|calculator|calc|paint|mspaint|browser|settings|window|clipboard|блокнот|провідник|калькулятор|параметр\w*|налаштуван\w*|вікн\w*|буфер\s+обміну)\b'
    ) -or (
        $text -match '(?i)\b(open|launch|start|run|відкрий|відкрити|запусти|запустити)\s+(?:the\s+)?(?:notepad|explorer|calculator|calc|paint|mspaint|control\s+panel|task\s+manager|settings|cmd|powershell|блокнот|провідник|калькулятор|параметри|налаштування|панель\s+керування)\b'
    ) -or (
        $localAction -and $text -match '(?i)\b(settings|windows\s+settings|window|windows|gui|desktop|clipboard|ui\s+automation|параметр\w*|налаштуван\w*|вікн\w*|робочий\s+стіл|буфер\s+обміну|графічн\w*\s+інтерфейс)\b'
    ) -or (
        $localAction -and $text -match '(?i)\b(open|launch|start|відкрий|відкрити|запусти|запустити)\b' -and
        $text -notmatch '(?i)\b(files?|folders?|directories|documents?|websites?|urls?|links?|файл\w*|папк\w*|каталог\w*|тек\w*|документ\w*|сайт\w*|посилан\w*|вебсторінк\w*)\b'
    ) -or (
        $followUp -and $recentToolNames.ContainsKey('windows_action')
    )
    $nativeActionOnlyRequest = ($directAppLaunchRequest -or $directSettingsRequest -or $directWindowRequest -or $directClipboardRequest)
    $needsPowerShell = ($codingRequest -or ($localAction -and $localTarget) -or
        ($text -match '(?i)\b(is|are)\b.*\b(on|enabled|running|installed|connected|active)\b' -and $localTarget) -or
        ($text -match '(?i)\b(what|which)\s+(files?|folders?|directories|processes?|services?)\b') -or
        ($followUp -and $recentToolNames.ContainsKey('run_powershell'))) -and
        -not $needsCmd -and -not $nativeActionOnlyRequest
    $needsDateTime = ($text -match '(?i)\b(what time|current time|local time|what date|current date|today.s date|what day|weekday|time ?zone|timezone|how long until|tomorrow|tonight|this morning|this afternoon|right now|котра\s+година|яка\s+година|скільки\s+часу|яка\s+дата|який\s+сьогодні\s+день|сьогоднішня\s+дата|який\s+зараз\s+час)\b') -or
        ($text -match '(?i)\btoday\b' -and $text -match '(?i)\b(date|day|time|when)\b') -or
        ($followUp -and $recentToolNames.ContainsKey('get_current_datetime'))
    $needsQuickWeb = ($text -match '(?i)\b(weather|forecast|public ip|my ip|external ip|cheat.?sheet|command help|syntax for|how do i use|погод\w*|прогноз\s+погод\w*|моя\s+ip|зовнішня\s+ip|довідка\s+щодо\s+команд|синтаксис\s+команд)\b') -or
        ($followUp -and $recentToolNames.ContainsKey('quick_web'))
    $needsSkill = (($needsPowerShell -and $text -match '(?i)\b(organize|clean up|cleanup|bulk|multiple|many|automate|automation|gui|desktop|clipboard|settings|system|troubleshoot|diagnose|permissions|startup|registry|service|організуй|організувати|прибери|очисти|масово|автоматизуй|автоматизація|робочий\s+стіл|буфер\s+обміну|параметри|система|усунь\s+неполадки|діагностуй|дозволи|автозапуск|реєстр|служба)\b') -or
        ($followUp -and $recentToolNames.ContainsKey('get_skill')))
    # Source semantics: web_search is declared for every provider whenever
    # agentic web search is enabled (GEMMA_ENABLE_AGENTIC_WEB_SEARCH). The
    # keyless Tavily fallback in Invoke-GemmaWebSearchWithProvider keeps it
    # working even with .grounding off; the handler enforces the flag.
    $needsWebSearch = [bool]$script:AgenticWebSearchEnabled
    $needsFileTools = $codingRequest -or $needsPowerShell -or
        ($followUp -and ($recentToolNames.ContainsKey('read_file') -or $recentToolNames.ContainsKey('grep_files') -or $recentToolNames.ContainsKey('glob_files')))
    $needsSubagent = $codingRequest -or $needsPowerShell -or
        ($text -match '(?i)\b(subagent|delegate|research|review|audit|explore|analyze\s+(?:repo|codebase|project)|parallel)\b') -or
        ($followUp -and ($recentToolNames.ContainsKey('spawn_subagent') -or $recentToolNames.ContainsKey('get_subagent_status')))
    $hasBgJobs = ($null -ne $script:GemmaBackgroundJobs -and $script:GemmaBackgroundJobs.Count -gt 0)
    $needsBgControl = $needsPowerShell -or $needsCmd -or $hasBgJobs -or
        ($text -match '(?i)\b(background|bg\d+|job|poll|stop\s+job)\b')

    # Full toolset by default (opencode parity). The model can only call a
    # tool that is declared, so intent-gating declarations makes it print the
    # call as text whenever the keyword heuristics miss (a bare "ls" matched
    # no intent, run_powershell was withheld, and the model emitted the tool
    # call as plain text - the "glitching" symptom). Set
    # $GEMMA_INTENT_GATED_TOOLS = $true in Defaults.ps1 to restore the hydro
    # keyword gating; Antigravity is never intent-gated.
    $intentGatedTools = $false
    if ($null -ne $GEMMA_INTENT_GATED_TOOLS) { $intentGatedTools = [bool]$GEMMA_INTENT_GATED_TOOLS }
    if ($script:Provider -eq 'antigravity') { $intentGatedTools = $false }
    if (-not $intentGatedTools) {
        $needsDateTime = $true; $needsPowerShell = $true; $needsCmd = $true
        $needsWindowsAction = $true; $needsQuickWeb = $true; $needsSkill = $true
        $needsFileTools = $true; $needsSubagent = $true; $needsBgControl = $true
        $needsScreenshot = $true
    }

    $declarations = @()
    if ($needsDateTime) {
        $declarations += @{
            name = 'get_current_datetime'
            description = "Return the host computer's current local date, time, weekday, and timezone."
            parameters = @{ type = 'object'; properties = @{} }
        }
    }
    if ($needsPowerShell) {
        $declarations += @{
            name = 'run_powershell'
            description = 'Run PowerShell cmdlets, .NET code, or Windows scripting in the current session. Do not wrap CMD commands, NirCmd, or installed CLI utilities in PowerShell; use run_cmd for those. Use windows_action for supported native app, Settings, window, and UI Automation operations. Returns output, PowerShell error count, and native exit_code when available. Administrator commands require Windows UAC.'
            parameters = @{
                type = 'object'
                properties = @{
                    command = @{ type = 'string'; description = 'PowerShell command to execute.' }
                    elevated = @{ type = 'boolean'; description = 'Set true only when administrator rights are required; Windows UAC remains mandatory.' }
                    background = @{ type = 'boolean'; description = 'Set true to run detached and return a job id immediately; poll with get_background_output.' }
                }
                required = @('command')
            }
        }
    }
    if ($needsCmd) {
        $declarations += @{
            name = 'run_cmd'
            description = 'Execute a native Windows CMD command directly through cmd.exe. Use for CMD/batch syntax, NirCmd, and installed command-line utilities. Supply native CMD syntax, not PowerShell syntax; do not wrap it in a PowerShell command. The command uses the same ASK/AUTOPILOT policy and returns a native exit_code.'
            parameters = @{
                type = 'object'
                properties = @{
                    command = @{ type = 'string'; description = 'The command tail exactly as CMD should parse it, without a leading cmd.exe /c.' }
                    background = @{ type = 'boolean'; description = 'Set true to run detached and return a job id immediately; poll with get_background_output.' }
                }
                required = @('command')
            }
        }
    }
    if ($needsWindowsAction) {
        $declarations += @{
            name = 'windows_action'
            description = 'Use built-in native Windows actions directly instead of recreating them in PowerShell. Actions: app-launch, settings-open, window-list, window-activate, ui-tree, ui-action, clipboard-read, clipboard-write, system-info, process-list, network-check, file-search. Example: list all currently open windows with action="window-list" and no argument. window-list, system-info, process-list, network-check, file-search, ui-tree, and clipboard-read are read-only and do not ask for approval. app-launch, settings-open, window-activate, ui-action, and clipboard-write require ASK approval. Only read or write the clipboard when explicitly requested.'
            parameters = @{
                type = 'object'
                properties = @{
                    action = @{ type = 'string'; description = 'One supported action name from the tool description.' }
                    argument = @{ type = 'string'; description = 'Action argument. app-launch: executable/path; settings-open: allowed Settings page; window-activate/ui-tree: window handle; ui-action: handle|automation-id-or-name|invoke|toggle|setvalue|optional-value; file-search: path|wildcard.' }
                }
                required = @('action')
            }
        }
    }
    if ($needsQuickWeb) {
        $declarations += @{
            name = 'quick_web'
            description = 'Quick live lookup for weather, public IP, or command help.'
            parameters = @{
                type = 'object'
                properties = @{
                    action = @{ type = 'string'; description = 'weather, public-ip, or cheatsheet.' }
                    query = @{ type = 'string'; description = 'Optional location or command topic.' }
                }
                required = @('action')
            }
        }
    }
    if ($needsSkill) {
        $declarations += @{
            name = 'get_skill'
            description = 'Load task-specific guidance when useful. Skills cannot override permissions.'
            parameters = @{
                type = 'object'
                properties = @{
                    skill = @{ type = 'string'; description = 'Skill name or list.' }
                }
                required = @('skill')
            }
        }
    }

    if ($needsBgControl) {
        $declarations += @{
            name = 'get_background_output'
            description = 'Poll a background shell job started with background=true. With no id, returns status for all jobs.'
            parameters = @{
                type = 'object'
                properties = @{ id = @{ type = 'string'; description = 'Background job id.' } }
                required = @()
            }
        }
        $declarations += @{
            name = 'stop_background_command'
            description = 'Stop a background shell job by id (defaults to the most recent).'
            parameters = @{
                type = 'object'
                properties = @{ id = @{ type = 'string'; description = 'Background job id.' } }
                required = @()
            }
        }
    }

    if ($needsPowerShell -or $needsCmd -or $needsFileTools) {
        $declarations += @{
            name = 'get_spilled_output'
            description = 'Read a spilled tool-output file by its full path (shown when output exceeded the inline limit).'
            parameters = @{
                type = 'object'
                properties = @{ path = @{ type = 'string'; description = 'Full path under ~/.gemma/tool-output/.' } }
                required = @('path')
            }
        }
    }

    if ($needsFileTools) {
        $declarations += @{
            name = 'read_file'
            description = 'Read a text file by path. Optional 1-based line offset and line limit. Read-only: never asks for approval.'
            parameters = @{
                type = 'object'
                properties = @{
                    path = @{ type = 'string'; description = 'File path (absolute or relative to the working directory).' }
                    offset = @{ type = 'integer'; description = 'Optional first line number (1-based).' }
                    limit = @{ type = 'integer'; description = 'Optional maximum number of lines.' }
                }
                required = @('path')
            }
        }
        $declarations += @{
            name = 'glob_files'
            description = 'List files matching a glob pattern such as src/*.ps1 or *.md in a directory. Read-only.'
            parameters = @{
                type = 'object'
                properties = @{
                    pattern = @{ type = 'string'; description = 'Glob pattern, e.g. *.ps1 or subdir/*.md.' }
                    path = @{ type = 'string'; description = 'Optional base directory.' }
                }
                required = @('pattern')
            }
        }
        $declarations += @{
            name = 'grep_files'
            description = 'Search file contents with a regex pattern in a directory or single file. Returns up to 200 matches with file and line. Read-only.'
            parameters = @{
                type = 'object'
                properties = @{
                    pattern = @{ type = 'string'; description = 'Regex pattern to search for.' }
                    path = @{ type = 'string'; description = 'Optional directory or file path (default working directory).' }
                }
                required = @('pattern')
            }
        }
        if ([string]$script:ChatMode -ne 'plan') {
            $declarations += @{
                name = 'edit_file'
                description = 'Replace exactly one occurrence of old_string with new_string in a file. Requires ASK approval unless autopilot. The old_string must occur exactly once.'
                parameters = @{
                    type = 'object'
                    properties = @{
                        path = @{ type = 'string'; description = 'File path.' }
                        old_string = @{ type = 'string'; description = 'Exact text to replace (must occur exactly once).' }
                        new_string = @{ type = 'string'; description = 'Replacement text.' }
                    }
                    required = @('path', 'old_string', 'new_string')
                }
            }
            $declarations += @{
                name = 'write_file'
                description = 'Create or overwrite a text file with the given content. Requires ASK approval unless autopilot.'
                parameters = @{
                    type = 'object'
                    properties = @{
                        path = @{ type = 'string'; description = 'File path.' }
                        content = @{ type = 'string'; description = 'Full file content.' }
                    }
                    required = @('path', 'content')
                }
            }
        }
    }

    if ($needsSubagent -and (Get-Command Get-GemmaAgentRegistry -ErrorAction SilentlyContinue)) {
        $subagentLines = @()
        foreach ($agentName in @((Get-GemmaAgentRegistry).Keys | Sort-Object)) {
            $agentDef = (Get-GemmaAgentRegistry)[$agentName]
            if ($agentDef.Hidden -or $agentDef.Mode -eq 'primary') { continue }
            $subagentLines += ('- ' + $agentName + ': ' + $agentDef.Description)
        }
        if ($subagentLines.Count -gt 0) {
            $declarations += @{
                name = 'spawn_subagent'
                description = ("Delegate an isolated task to a specialized subagent. Available subagents:`n" + ($subagentLines -join "`n"))
                parameters = @{
                    type = 'object'
                    properties = @{
                        agent = @{ type = 'string'; description = 'Subagent name (see description).' }
                        prompt = @{ type = 'string'; description = 'Task prompt for the subagent.' }
                        background = @{ type = 'boolean'; description = 'Run in background and return a job id.' }
                    }
                    required = @('agent', 'prompt')
                }
            }
            $declarations += @{
                name = 'get_subagent_status'
                description = 'Poll a background subagent job by id.'
                parameters = @{ type = 'object'; properties = @{ id = @{ type = 'string'; description = 'Subagent job id.' } }; required = @() }
            }
            $declarations += @{
                name = 'stop_subagent'
                description = 'Stop a background subagent job by id.'
                parameters = @{ type = 'object'; properties = @{ id = @{ type = 'string'; description = 'Subagent job id.' } }; required = @() }
            }
        }
    }

    # Gemini Developer API exposes agentic web_search only for explicit research requests.
    if ($needsWebSearch) {
        $declarations += @{
            name = 'web_search'
            description = 'Search Google for current information and return source URLs.'
            parameters = @{
                type = 'object'
                properties = @{
                    query = @{ type = 'string'; description = 'Focused search query.' }
                }
                required = @('query')
            }
        }
    }

    if ([string]$script:ChatMode -eq 'plan') {
        $declarations = @($declarations | Where-Object { $_.name -notin @('run_powershell', 'run_cmd', 'edit_file', 'write_file') })
    }
    if ($null -ne $script:GemmaActiveAgent -and (Get-Command Resolve-GemmaAgentToolAllowed -ErrorAction SilentlyContinue)) {
        $declarations = @($declarations | Where-Object { Resolve-GemmaAgentToolAllowed -ToolName ([string]$_.name) })
    }

    # Antigravity grounding decision AFTER plan/agent filtering (3-review Step 1):
    # local tools present -> callable google_search (isolated native-Search call);
    # no local tools -> return Tools=$null so Turn attaches native googleSearch.
    # web_search:false on the active agent must also block google_search
    # (Resolve-GemmaAgentToolAllowed is permissive for unlisted names).
    if ($script:Provider -eq 'antigravity' -and $script:GoogleSearchGrounding -and -not $script:CommandMode -and $declarations.Count -gt 0) {
        $googleSearchAllowed = $true
        if (Get-Command Resolve-GemmaAgentToolAllowed -ErrorAction SilentlyContinue) {
            $googleSearchAllowed = (Resolve-GemmaAgentToolAllowed -ToolName 'google_search') -and (Resolve-GemmaAgentToolAllowed -ToolName 'web_search')
        }
        if ($googleSearchAllowed) {
            $declarations += @{
                name = 'google_search'
                description = 'Search Google for current information via Antigravity native Search and return a grounded research brief with source URLs. Call whenever the answer needs live/external facts; do not claim searched unless this tool ran.'
                parameters = @{
                    type = 'object'
                    properties = @{ query = @{ type = 'string'; description = 'Focused search query.' } }
                    required = @('query')
                }
            }
        }
    }

    # Screenshot is declared only on intent so that ordinary questions keep
    # Tools = $null and the Antigravity/Gemini native grounding path stays
    # available (hydro design; see tests: 'simple search on antigravity leaves Tools null').
    # Only recompute from intent when gating is active; the full-toolset
    # override above already set it, and this line used to clobber that.
    if ($intentGatedTools) {
        $needsScreenshot = ($text -match '(?i)\b(screenshot|screen\s?shot|screen\s?capture|capture\s+the\s+screen|\u0441\u043a\u0440\u0438\u043d\u0448\u043e\u0442|\u0437\u043d\u0456\u043c\u043e\u043a)\b') -or
            ($followUp -and $recentToolNames.ContainsKey('screenshot'))
    }
    if ($needsScreenshot) { $declarations += @{
        name = 'screenshot'
        description = 'Capture the screen and return the image so you can see it. Use this to verify that a compiled program, window, dialog, or UI actually renders and behaves correctly, or whenever you need to see the current display. Returns the screenshot inline for this step only; the image is not re-sent in later turns. Omit width/height/x/y to capture the full primary screen.'
        parameters = @{
            type = 'object'
            properties = @{
                width = @{ type = 'integer'; description = 'Capture width in pixels (0 or omitted = full screen).' }
                height = @{ type = 'integer'; description = 'Capture height in pixels (0 or omitted = full screen).' }
                x = @{ type = 'integer'; description = 'Left edge of the capture region in pixels.' }
                y = @{ type = 'integer'; description = 'Top edge of the capture region in pixels.' }
            }
            required = @()
        }
    } }

    if ($declarations.Count -eq 0) {
        return @{ Tools = $null; ToolConfig = $null }
    }

    return @{
        Tools = @(@{ functionDeclarations = $declarations })
        ToolConfig = @{ functionCallingConfig = @{ mode = 'AUTO' } }
    }
}

function Resolve-GemmaFileToolPath {
    param([Parameter(Mandatory = $true)][string]$Path)
    $candidate = $Path.Trim().Trim('"').Trim("'")
    if (-not [IO.Path]::IsPathRooted($candidate)) {
        $cwd = [Environment]::CurrentDirectory
        try { $cwd = [string](Get-Location).ProviderPath } catch {}
        $candidate = Join-Path $cwd $candidate
    }
    return [IO.Path]::GetFullPath($candidate)
}

function Test-GemmaFileHasUtf8Bom {
    param([Parameter(Mandatory = $true)][string]$FullPath)
    if (-not (Test-Path -LiteralPath $FullPath -PathType Leaf)) { return $false }
    $fs = [IO.File]::OpenRead($FullPath)
    try {
        if ($fs.Length -lt 3) { return $false }
        $b0 = $fs.ReadByte(); $b1 = $fs.ReadByte(); $b2 = $fs.ReadByte()
        return ($b0 -eq 0xEF -and $b1 -eq 0xBB -and $b2 -eq 0xBF)
    } finally { $fs.Dispose() }
}

function Invoke-GemmaReadFileTool {
    param([string]$Path, [object]$Offset = $null, [object]$Limit = $null)
    $fullPath = Resolve-GemmaFileToolPath -Path $Path
    if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) { throw "read_file: file not found: $fullPath" }
    $lines = @([IO.File]::ReadAllLines($fullPath, [Text.Encoding]::UTF8))
    $start = 0
    if ($null -ne $Offset) { $start = [Math]::Max(0, [int]$Offset - 1) }
    $count = $lines.Count - $start
    if ($null -ne $Limit -and [int]$Limit -gt 0) { $count = [Math]::Min($count, [int]$Limit) }
    $selected = @()
    if ($count -gt 0) { $selected = @($lines[$start..($start + $count - 1)]) }
    $text = [string]::Join("`n", $selected)
    if ($text.Length -gt 24000) {
        $spill = Save-GemmaToolOutputSpill -Text $text -ToolName 'read_file'
        $text = $spill.Text
    }
    $endLine = if ($selected.Count -gt 0) { $start + $selected.Count } else { $start }
    return @{ path = $fullPath; total_lines = $lines.Count; start_line = $start + 1; end_line = $endLine; content = $text }
}

function Invoke-GemmaGlobFilesTool {
    param([string]$Pattern, [string]$Path = '')
    $baseDirectory = if ($Path) { Resolve-GemmaFileToolPath -Path $Path } else { [string](Get-Location).ProviderPath }
    if (-not (Test-Path -LiteralPath $baseDirectory -PathType Container)) { throw "glob_files: directory not found: $baseDirectory" }

    $normPattern = ([string]$Pattern).Trim() -replace '/', '\'
    if ([string]::IsNullOrWhiteSpace($normPattern)) { $normPattern = '*' }

    # Separate the static prefix without calling GetFullPath on wildcards
    # (throws on .NET Framework / PS 5.1 for '*' in paths).
    $searchRoot = $baseDirectory
    $relPattern = $normPattern
    $segments = @($normPattern -split '\\')
    $staticPrefix = New-Object 'System.Collections.Generic.List[string]'
    $wildcardStart = $segments.Count
    for ($i = 0; $i -lt $segments.Count; $i++) {
        if ($segments[$i] -match '[\*\?\[]') { $wildcardStart = $i; break }
        [void]$staticPrefix.Add($segments[$i])
    }
    if ($wildcardStart -gt 0 -and $staticPrefix.Count -gt 0) {
        $prefixPath = [string]::Join('\', @($staticPrefix.ToArray()))
        if ([IO.Path]::IsPathRooted($prefixPath)) {
            $candidateRoot = [IO.Path]::GetFullPath($prefixPath)
        } else {
            $candidateRoot = [IO.Path]::GetFullPath((Join-Path $baseDirectory $prefixPath))
        }
        if (Test-Path -LiteralPath $candidateRoot -PathType Container) {
            $searchRoot = $candidateRoot
            if ($wildcardStart -lt $segments.Count) {
                $relPattern = [string]::Join('\', @($segments[$wildcardStart..($segments.Count - 1)]))
            } else {
                $relPattern = '*'
            }
        }
    }

    $recursive = ($relPattern -match '\*\*' -or $relPattern.Contains('\'))
    $escaped = [regex]::Escape($relPattern)
    $regexBody = $escaped.Replace('\*\*\\', '(?:.+\\)?').Replace('\*\*', '.*').Replace('\*', '[^\\]*').Replace('\?', '[^\\]')
    $matcher = [regex]::new(('^' + $regexBody + '$'), [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)

    $rootTrimmed = $searchRoot.TrimEnd('\', '/')
    $matched = New-Object 'System.Collections.Generic.List[string]'
    foreach ($f in @(Get-ChildItem -LiteralPath $searchRoot -File -Recurse:$recursive -ErrorAction SilentlyContinue)) {
        $rel = if ($f.FullName.Length -gt $rootTrimmed.Length + 1) { $f.FullName.Substring($rootTrimmed.Length + 1) } else { $f.Name }
        if ($matcher.IsMatch($rel)) {
            [void]$matched.Add($f.FullName)
            if ($matched.Count -ge 500) { break }
        }
    }
    return @{ root = $searchRoot; pattern = $Pattern; files = @($matched.ToArray()) }
}

function Invoke-GemmaGrepFilesTool {
    param([string]$Pattern, [string]$Path = '')
    $target = if ($Path) { Resolve-GemmaFileToolPath -Path $Path } else { [string](Get-Location).ProviderPath }
    $files = @()
    if (Test-Path -LiteralPath $target -PathType Leaf) { $files = @(Get-Item -LiteralPath $target) }
    else { $files = @(Get-ChildItem -LiteralPath $target -File -Recurse -ErrorAction SilentlyContinue | Where-Object { $_.Length -lt 2MB } | Select-Object -First 2000) }
    $matches = New-Object 'System.Collections.Generic.List[object]'
    foreach ($file in $files) {
        if ($matches.Count -ge 200) { break }
        try {
            $found = @(Select-String -LiteralPath $file.FullName -Pattern $Pattern -ErrorAction Stop)
            foreach ($hit in $found) {
                if ($matches.Count -ge 200) { break }
                [void]$matches.Add(@{ file = $file.FullName; line = $hit.LineNumber; text = ([string]$hit.Line).Trim() })
            }
        } catch {}
    }
    return @{ pattern = $Pattern; path = $target; match_count = $matches.Count; matches = @($matches.ToArray()) }
}

function Assert-GemmaFileMutationAllowed {
    param([string]$ToolName, [string]$Path)
    if ([string]$script:ChatMode -eq 'plan') { throw "$ToolName denied in plan mode." }
    $agentPermission = $null
    if (Get-Command Resolve-GemmaAgentPermission -ErrorAction SilentlyContinue) {
        $agentPermission = Resolve-GemmaAgentPermission -ToolName $ToolName
    }
    if ($agentPermission -eq 'deny') { throw "Active agent permission denies $ToolName." }
    if ($agentPermission -eq 'allow') { return }
    if ($script:ExecutionPermission -eq 'autopilot') { return }
    $rememberPatternKey = $ToolName + ':' + $Path
    if ($null -ne $script:ApprovedCommandPatterns -and $script:ApprovedCommandPatterns.ContainsKey($rememberPatternKey)) { return }
    if ([bool]$script:GemmaNoInteractivePrompts) { throw "DEFERRED (non-interactive): $ToolName requires approval for $Path" }
    $decision = Get-GemmaApprovalDecision -Prompt "$ToolName : $Path"
    if (-not $decision.approved) {
        $script:GemmaToolCallCancelled = $true
        $script:GemmaToolCallCancelledReason = [string]$decision.output
        throw [string]$decision.output
    }
    if ($decision.ContainsKey('remember') -and $decision['remember']) {
        if ($null -eq $script:ApprovedCommandPatterns) { $script:ApprovedCommandPatterns = @{} }
        $script:ApprovedCommandPatterns[$rememberPatternKey] = $true
    }
}

function Invoke-GemmaToolCall {
    param([Parameter(Mandatory = $true)][object]$Call)

    $toolName = [string]$Call.name
    $script:GemmaToolCallCancelled = $false
    $script:GemmaToolCallCancelledReason = ''
    try {
        switch ($toolName) {
            'screenshot' {
                $sw2 = $null; $sh2 = $null; $sx2 = $null; $sy2 = $null
                try { if ($null -ne $Call.args.width -and [string]$Call.args.width -ne '') { $sw2 = [int]$Call.args.width } } catch {}
                try { if ($null -ne $Call.args.height -and [string]$Call.args.height -ne '') { $sh2 = [int]$Call.args.height } } catch {}
                try { if ($null -ne $Call.args.x -and [string]$Call.args.x -ne '') { $sx2 = [int]$Call.args.x } } catch {}
                try { if ($null -ne $Call.args.y -and [string]$Call.args.y -ne '') { $sy2 = [int]$Call.args.y } } catch {}
                return Invoke-GemmaScreenshotTool -Width $sw2 -Height $sh2 -X $sx2 -Y $sy2
            }
            'get_current_datetime' {
                $now = [DateTimeOffset]::Now
                return @{
                    iso8601        = $now.ToString('o')
                    local_datetime = $now.ToString('yyyy-MM-dd HH:mm:ss')
                    day_of_week    = $now.DayOfWeek.ToString()
                    utc_offset     = $now.ToString('zzz')
                    timezone_id    = [TimeZoneInfo]::Local.Id
                }
            }
            'run_powershell' {
                if ([bool]$Call.args.background) {
                    if ([bool]$Call.args.elevated) { return @{ error = 'elevated=true cannot be combined with background=true.' } }
                    $bgAuth = Resolve-GemmaShellAuthorization -ToolName 'run_powershell' -Command ([string]$Call.args.command)
                    if (-not $bgAuth.approved) { return $bgAuth }
                    return Start-GemmaBackgroundCommand -Command ([string]$Call.args.command) -Kind 'powershell'
                }
                $result = Invoke-GemmaPowerShellTool -Command ([string]$Call.args.command) -Elevated ([bool]$Call.args.elevated)
                if ($null -ne $result -and $result -is [System.Collections.IDictionary] -and
                    $result.Contains('cancelled') -and $result['cancelled'] -eq $true) {
                    $result['gemma_user_cancelled'] = $true
                }
                return $result
            }
            'run_cmd' {
                if ([bool]$Call.args.background) {
                    $bgCmdAuth = Resolve-GemmaShellAuthorization -ToolName 'run_cmd' -Command ([string]$Call.args.command)
                    if (-not $bgCmdAuth.approved) { return $bgCmdAuth }
                    return Start-GemmaBackgroundCommand -Command ([string]$Call.args.command) -Kind 'cmd'
                }
                $result = Invoke-GemmaCmdTool -Command ([string]$Call.args.command)
                if ($null -ne $result -and $result -is [System.Collections.IDictionary] -and
                    $result.Contains('cancelled') -and $result['cancelled'] -eq $true) {
                    $result['gemma_user_cancelled'] = $true
                }
                return $result
            }
            'windows_action' {
                return Invoke-GemmaDirectCommand -Name ([string]$Call.args.action) -Argument ([string]$Call.args.argument)
            }
            'quick_web' {
                return Invoke-GemmaQuickWeb -Action ([string]$Call.args.action) -Query ([string]$Call.args.query)
            }
            'get_skill' {
                return Get-GemmaSkill -Name ([string]$Call.args.skill)
            }
            'web_search' {
                if (-not $script:AgenticWebSearchEnabled) {
                    return @{ error = 'web_search is disabled by GEMMA_ENABLE_AGENTIC_WEB_SEARCH. Do not claim current information was verified.' }
                }
                try {
                    $searchText = Invoke-GemmaWebSearchWithProvider -Query ([string]$Call.args.query)
                    return @{ query = [string]$Call.args.query; result = [string]$searchText }
                } catch {
                    return @{ error = 'Web search failed. Do not claim that current information was verified. Error: ' + $_.Exception.Message }
                }
            }
            'google_search' {
                if (-not $script:GoogleSearchGrounding) {
                    return @{ error = 'Google Search grounding is disabled by .grounding off. Do not search or claim current information was verified.' }
                }
                if ($script:Provider -ne 'antigravity') {
                    return @{ error = 'google_search (native Antigravity) is available only on the antigravity provider; use web_search.' }
                }
                try {
                    $googleText = Invoke-GemmaAntigravityGoogleSearchForQuery -Query ([string]$Call.args.query)
                    return @{ query = [string]$Call.args.query; result = [string]$googleText }
                } catch {
                    return @{ error = 'Google Search failed. Do not claim that current information was verified. Error: ' + $_.Exception.Message }
                }
            }
            'read_file' {
                return Invoke-GemmaReadFileTool -Path ([string]$Call.args.path) -Offset $Call.args.offset -Limit $Call.args.limit
            }
            'glob_files' {
                return Invoke-GemmaGlobFilesTool -Pattern ([string]$Call.args.pattern) -Path ([string]$Call.args.path)
            }
            'grep_files' {
                return Invoke-GemmaGrepFilesTool -Pattern ([string]$Call.args.pattern) -Path ([string]$Call.args.path)
            }
            'write_file' {
                $writePath = Resolve-GemmaFileToolPath -Path ([string]$Call.args.path)
                Assert-GemmaFileMutationAllowed -ToolName 'write_file' -Path $writePath
                $keepBom = Test-GemmaFileHasUtf8Bom -FullPath $writePath
                $parentDir = [IO.Path]::GetDirectoryName($writePath)
                if ($parentDir) { [void][IO.Directory]::CreateDirectory($parentDir) }
                [IO.File]::WriteAllText($writePath, [string]$Call.args.content, [Text.UTF8Encoding]::new($keepBom))
                return @{ written = $true; path = $writePath; characters = ([string]$Call.args.content).Length }
            }
            'edit_file' {
                $editPath = Resolve-GemmaFileToolPath -Path ([string]$Call.args.path)
                if (-not (Test-Path -LiteralPath $editPath -PathType Leaf)) { throw "edit_file: file not found: $editPath" }
                $oldText = [string]$Call.args.old_string
                if (-not $oldText -and $Call.args.old) { $oldText = [string]$Call.args.old }
                $newText = [string]$Call.args.new_string
                if (-not $newText -and $Call.args.new) { $newText = [string]$Call.args.new }
                if (-not $oldText) { throw 'edit_file requires a non-empty old_string.' }
                $keepBom = Test-GemmaFileHasUtf8Bom -FullPath $editPath
                $currentContent = [IO.File]::ReadAllText($editPath, [Text.Encoding]::UTF8)
                $occurrences = ([regex]::Matches($currentContent, [regex]::Escape($oldText))).Count
                if ($occurrences -eq 0 -and $currentContent.Contains("`r`n") -and -not $oldText.Contains("`r`n") -and $oldText.Contains("`n")) {
                    $crlfOld = $oldText.Replace("`n", "`r`n")
                    $crlfOccurrences = ([regex]::Matches($currentContent, [regex]::Escape($crlfOld))).Count
                    if ($crlfOccurrences -eq 1) {
                        $oldText = $crlfOld
                        $newText = $newText.Replace("`r`n", "`n").Replace("`n", "`r`n")
                        $occurrences = 1
                    }
                }
                if ($occurrences -ne 1) { throw "edit_file requires old_string to occur exactly once (found $occurrences)." }
                Assert-GemmaFileMutationAllowed -ToolName 'edit_file' -Path $editPath
                $updatedContent = $currentContent.Replace($oldText, $newText)
                [IO.File]::WriteAllText($editPath, $updatedContent, [Text.UTF8Encoding]::new($keepBom))
                return @{ edited = $true; path = $editPath }
            }
            'get_background_output' {
                return Get-GemmaBackgroundOutput -Id ([string]$Call.args.id)
            }
            'stop_background_command' {
                return Stop-GemmaBackgroundCommand -Id ([string]$Call.args.id)
            }
            'get_spilled_output' {
                return @{ path = [string]$Call.args.path; content = (Get-GemmaSpilledToolOutput -Path ([string]$Call.args.path)) }
            }
            'spawn_subagent' {
                if (-not (Get-Command Invoke-GemmaSubagent -ErrorAction SilentlyContinue)) {
                    return @{ error = 'Subagent runtime is not loaded.' }
                }
                return Invoke-GemmaSubagent -Agent ([string]$Call.args.agent) -Prompt ([string]$Call.args.prompt) -Background ([bool]$Call.args.background)
            }
            'get_subagent_status' {
                if (-not (Get-Command Get-GemmaSubagentStatus -ErrorAction SilentlyContinue)) { return @{ error = 'Subagent runtime is not loaded.' } }
                return Get-GemmaSubagentStatus -Id ([string]$Call.args.id)
            }
            'stop_subagent' {
                if (-not (Get-Command Stop-GemmaSubagent -ErrorAction SilentlyContinue)) { return @{ error = 'Subagent runtime is not loaded.' } }
                return Stop-GemmaSubagent -Id ([string]$Call.args.id)
            }
            default {
                return @{ error = "Unknown tool: $toolName" }
            }
        }
    } catch {
        $message = [string]$_.Exception.Message
        if ([string]::IsNullOrWhiteSpace($message)) { $message = [string]$_ }
        if ($script:GemmaToolCallCancelled) {
            $cancelMessage = [string]$script:GemmaToolCallCancelledReason
            if ([string]::IsNullOrWhiteSpace($cancelMessage)) { $cancelMessage = 'User cancelled the requested Windows action.' }
            return @{ approved=$false; cancelled=$true; gemma_user_cancelled=$true; output=$cancelMessage; tool=$toolName }
        }
        return @{ error = $message; tool = $toolName }
    } finally {
        $script:GemmaToolCallCancelled = $false
        $script:GemmaToolCallCancelledReason = ''
    }
}

function Invoke-GemmaScreenshotTool {
    param([int]$Width = 0, [int]$Height = 0, [int]$X = 0, [int]$Y = 0)
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        Add-Type -AssemblyName System.Drawing -ErrorAction Stop
        $bounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
        $capX = $X; $capY = $Y; $capW = $Width; $capH = $Height
        if ($capW -le 0 -or $capH -le 0) { $capX = $bounds.X; $capY = $bounds.Y; $capW = $bounds.Width; $capH = $bounds.Height }
        $bmp = New-Object System.Drawing.Bitmap($capW, $capH)
        $gfx = [System.Drawing.Graphics]::FromImage($bmp)
        $gfx.CopyFromScreen($capX, $capY, 0, 0, $bmp.Size)
        $gfx.Dispose()
        $outW = $bmp.Width; $outH = $bmp.Height

        # Encode as PNG (lossless, best for screenshots). No re-encoding.
        $ms = New-Object System.IO.MemoryStream
        $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
        $bmp.Dispose()
        $bytes = $ms.ToArray(); $ms.Dispose()
        $base64 = [Convert]::ToBase64String($bytes)
        Write-Host "`n[Screen capture: ${outW}x${outH} ($($bytes.Length) bytes), inline only]" -ForegroundColor DarkYellow
        return @{ image = @{ mime_type = 'image/png'; data = $base64 }; bytes = $bytes.Length; width = $outW; height = $outH }
    } catch {
        return @{ error = "Screen capture failed: $($_.Exception.Message)" }
    }
}
