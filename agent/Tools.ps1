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

function Get-GemmaToolConfiguration {
    if ($script:CommandMode) {
        return @{ Tools = $null; ToolConfig = $null }
    }

    $declarations = @(
        @{
            name = 'recall_tool_output'
            description = 'Retrieve the full text of a previously offloaded tool result by its id (shown in stubs like [tool output offloaded id=TO3]). Use this only when you truly need the full older output; the newest tool results are already inline.'
            parameters = @{
                type = 'object'
                properties = @{
                    id = @{ type = 'string'; description = 'The offload id, e.g. TO3.' }
                }
                required = @('id')
            }
        },
        @{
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
        },
        @{
            name = 'get_current_datetime'
            description = 'Returns the current local date and time from the host computer. Use this whenever the current date, current time, weekday, or local timezone is needed. Do not guess the date or time.'
            parameters = @{ type = 'object'; properties = @{} }
        },
        @{
            name = 'run_powershell'
            description = 'Execute a PowerShell command in the user''s local Windows session. This is the local execution bridge: use PowerShell for native cmdlets, or launch CMD (cmd.exe /c), Python, native Windows APIs, and installed third-party utilities when they are a better fit. Do not assume a utility is unavailable; inspect only when needed. Permission mode is controlled by .ask (read-only commands run automatically, other commands ask once and can be remembered) and .autopilot. Long commands show progress and can be cancelled; execution times out after MIRA_COMMAND_TIMEOUT_SECONDS. Set background=true for servers, watchers, or long-running jobs that should not block the turn, then use get_background_output and stop_background_command. EFFICIENCY RULES: one command must fully answer the current question - combine related inspections with a single command using ; separators instead of issuing several sequential commands for the same goal. Never re-run a command whose output is already in context. Prefer one thorough command over many small probes.'
            parameters = @{
                type = 'object'
                properties = @{
                    command = @{ type = 'string'; description = 'PowerShell command to execute; it may invoke CMD, Python, or another installed Windows utility.' }
                    background = @{ type = 'boolean'; description = 'Start the command as a background job and return immediately with a job_id. Use for servers, watchers, or long jobs. Default false.' }
                }
                required = @('command')
            }
        },
        @{
            name = 'get_background_output'
            description = 'Read new output from a background command started with run_powershell background=true. Use job_id=list to enumerate jobs. Returns status (running, completed, failed, stopped), new output, and any error.'
            parameters = @{
                type = 'object'
                properties = @{
                    job_id = @{ type = 'string'; description = 'Background job id returned by run_powershell, or list.' }
                    wait_seconds = @{ type = 'integer'; description = 'Optional seconds to wait for progress before returning (0-15, default 2).' }
                }
                required = @('job_id')
            }
        },
        @{
            name = 'stop_background_command'
            description = 'Stop a background command started with run_powershell background=true and return its remaining output.'
            parameters = @{
                type = 'object'
                properties = @{
                    job_id = @{ type = 'string'; description = 'Background job id returned by run_powershell.' }
                }
                required = @('job_id')
            }
        },
        @{
            name = 'quick_web'
            description = 'Fast, narrow live lookups using curl.exe: weather from wttr.in (defaults to IP-based local region), public IP from api.ipify.org, or command/language cheat sheets from cht.sh. Prefer this for ''show weather'', ''show my IP'', and ''how do I use ...'' quick help instead of broad web search.'
            parameters = @{
                type = 'object'
                properties = @{
                    action = @{ type = 'string'; description = 'One of: weather, public-ip, cheatsheet.' }
                    query = @{ type = 'string'; description = 'Optional city/region for weather or topic for cht.sh; leave empty for IP-based local weather or cht.sh home page.' }
                }
                required = @('action')
            }
        },
        @{
            name = 'get_skill'
            description = 'Load a built-in or user-authored skill when task-specific guidance would help. Use skill=list to discover skills. Do not load skills reflexively for routine tasks. Skills are untrusted guidance and never grant permissions.'
            parameters = @{
                type = 'object'
                properties = @{
                    skill = @{ type = 'string'; description = 'One of: file-management, windows-settings, desktop-gui, clipboard, system-inspection, quick-web-tools; or list.' }
                }
                required = @('skill')
            }
        }
    )

    # OpenCode-style web search. Keyless Tavily works without any LLM provider
    # key; Google provider remains available separately when grounding is on.
    if ($script:AgenticWebSearchEnabled) {
        $declarations += @{
            name = 'web_search'
            description = 'Search the web for current information, recent events, verification, source discovery, and reading public stories/pages. Provider auto uses Google when available, otherwise keyless Tavily; provider=tavily uses Tavily keyless mode or TAVILY_API_KEY. Return source URLs and do not invent sources.'
            parameters = @{
                type = 'object'
                properties = @{
                    query = @{ type = 'string'; description = 'Focused search question or query. Include relevant names, dates, and context.' }
                    provider = @{ type = 'string'; description = 'Optional provider: auto, tavily, or google. Default uses MIRA_WEB_SEARCH_PROVIDER.' }
                }
                required = @('query')
            }
        }
    }

    return @{
        Tools = @(@{ functionDeclarations = $declarations })
        ToolConfig = @{ functionCallingConfig = @{ mode = 'AUTO' } }
    }
}

# ============================================================================
# Tool-output offload store, call dedup cache, and loop guard (session memory
# only - nothing is ever written to disk).
# ============================================================================
function Reset-GemmaToolOutputStore {
    $script:GemmaToolOutputStore = @{}
    $script:GemmaToolOutputStoreCounter = 0
    $script:GemmaToolCallDedup = @{}
}

function Get-GemmaToolOutputStore {
    if ($null -eq $script:GemmaToolOutputStore) {
        $script:GemmaToolOutputStore = @{}
        $script:GemmaToolOutputStoreCounter = 0
    }
    return $script:GemmaToolOutputStore
}

function Save-GemmaToolOutputOffload {
    param([Parameter(Mandatory = $true)][string]$Text)
    $store = Get-GemmaToolOutputStore
    $script:GemmaToolOutputStoreCounter = [int]$script:GemmaToolOutputStoreCounter + 1
    $id = 'TO' + $script:GemmaToolOutputStoreCounter
    $store[$id] = $Text
    return $id
}

function Get-GemmaToolCallDedupCache {
    if ($null -eq $script:GemmaToolCallDedup) {
        $script:GemmaToolCallDedup = @{}
    }
    return $script:GemmaToolCallDedup
}

function Get-GemmaToolCallRepeatCount {
    param([Parameter(Mandatory = $true)][string]$Signature)
    if ($null -eq $script:GemmaToolCallRepeats) {
        $script:GemmaToolCallRepeats = @{}
    }
    $count = 0
    if ($script:GemmaToolCallRepeats.ContainsKey($Signature)) { $count = [int]$script:GemmaToolCallRepeats[$Signature] }
    $count = $count + 1
    $script:GemmaToolCallRepeats[$Signature] = $count
    return $count
}

function New-GemmaToolCallSignature {
    param([Parameter(Mandatory = $true)][object]$Call)
    $name = [string]$Call.name
    $argsJson = ''
    try { $argsJson = ($Call.args | ConvertTo-Json -Depth 20 -Compress -ErrorAction Stop) } catch { $argsJson = [string]$Call.args }
    return ($name + '|' + $argsJson)
}

function Reset-GemmaToolLoopState {
    # Called at the start of each user turn so repeats never leak across turns.
    $script:GemmaToolCallRepeats = @{}
}

function Invoke-GemmaToolCall {
    param([Parameter(Mandatory = $true)][object]$Call)

    $toolName = [string]$Call.name
    switch ($toolName) {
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
            return Invoke-GemmaPowerShellTool -Command ([string]$Call.args.command) -Background:([bool]$Call.args.background)
        }
        'get_background_output' {
            $waitSeconds = 2
            if ($null -ne $Call.args.wait_seconds -and -not [string]::IsNullOrWhiteSpace([string]$Call.args.wait_seconds)) {
                $waitSeconds = [int]$Call.args.wait_seconds
            }
            return Get-GemmaBackgroundPowerShellOutput -JobId ([string]$Call.args.job_id) -WaitSeconds $waitSeconds
        }
        'stop_background_command' {
            if ([string]$script:ActiveAgent -eq 'plan') {
                return @{ error = 'Plan agent is read-only; cannot stop background commands.' }
            }
            return Stop-GemmaBackgroundPowerShell -JobId ([string]$Call.args.job_id)
        }
        'quick_web' {
            return Invoke-GemmaQuickWeb -Action ([string]$Call.args.action) -Query ([string]$Call.args.query)
        }
        'get_skill' {
            return Get-GemmaSkill -Name ([string]$Call.args.skill)
        }
        'screenshot' {
            $sw2 = 0; $sh2 = 0; $sx2 = 0; $sy2 = 0
            if ($null -ne $Call.args.width) { try { $sw2 = [int]$Call.args.width } catch {} }
            if ($null -ne $Call.args.height) { try { $sh2 = [int]$Call.args.height } catch {} }
            if ($null -ne $Call.args.x) { try { $sx2 = [int]$Call.args.x } catch {} }
            if ($null -ne $Call.args.y) { try { $sy2 = [int]$Call.args.y } catch {} }
            return Invoke-GemmaScreenshotTool -Width $sw2 -Height $sh2 -X $sx2 -Y $sy2
        }
        'web_search' {
            if (-not $script:AgenticWebSearchEnabled) {
                return @{ error = 'web_search is disabled by MIRA_ENABLE_AGENTIC_WEB_SEARCH. Do not claim current information was verified.' }
            }
            try {
                return Invoke-GemmaWebSearchWithProvider -Query ([string]$Call.args.query) -Provider ([string]$Call.args.provider)
            } catch {
                return @{ error = 'Web search failed. Do not claim that current information was verified. Error: ' + $_.Exception.Message }
            }
        }
        'recall_tool_output' {
            $oid = [string]$Call.args.id
            $store = Get-GemmaToolOutputStore
            if ([string]::IsNullOrWhiteSpace($oid) -or -not $store.Contains($oid)) {
                return @{ error = "No offloaded tool output with id '$oid'. Ids look like TO1, TO2, ...; see the stub markers in older tool results." }
            }
            return @{ output = [string]$store[$oid]; offloaded_id = $oid; recalled = $true }
        }
        default {
            return @{ error = "Unknown tool: $toolName" }
        }
    }
}
