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
    param(
        [string]$InputText = '',
        [object]$History = $null
    )

    # Command-generation mode must not offer tools at all.
    if ($script:CommandMode) {
        return @{ Tools = $null; ToolConfig = $null }
    }

    # Declare the full toolset in normal mode. The model selects tools from
    # their descriptions and the system instructions instead of brittle
    # keyword heuristics (review-grounding.md recommendation #2).
    $declarations = @(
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
        }
        @{
            name = 'get_current_datetime'
            description = "Return the host computer's current local date, time, weekday, and timezone."
            parameters = @{ type = 'object'; properties = @{} }
        }
        @{
            name = 'run_powershell'
            description = 'Run PowerShell cmdlets, .NET code, or Windows scripting in the current session. Do not wrap CMD commands, NirCmd, or installed CLI utilities in PowerShell; use run_cmd for those. Use windows_action for supported native app, Settings, window, and UI Automation operations. Returns output, PowerShell error count, and native exit_code when available. Administrator commands require Windows UAC. EFFICIENCY RULES: one command must fully answer the current question - combine related inspections with '';'' into a single command instead of issuing several sequential commands for the same goal. Never re-run a command whose output is already in context. Prefer one thorough command over many small probes.'
            parameters = @{
                type = 'object'
                properties = @{
                    command = @{ type = 'string'; description = 'PowerShell command to execute.' }
                    elevated = @{ type = 'boolean'; description = 'Set true only when administrator rights are required; Windows UAC remains mandatory.' }
                }
                required = @('command')
            }
        }
        @{
            name = 'run_cmd'
            description = 'Execute a native Windows CMD command directly through cmd.exe. Use for CMD/batch syntax, NirCmd, and installed command-line utilities. Supply native CMD syntax, not PowerShell syntax; do not wrap it in a PowerShell command. The command uses the same ASK/AUTOPILOT policy and returns a native exit_code.'
            parameters = @{
                type = 'object'
                properties = @{
                    command = @{ type = 'string'; description = 'The command tail exactly as CMD should parse it, without a leading cmd.exe /c.' }
                }
                required = @('command')
            }
        }
        @{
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
        @{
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
        @{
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
        @{
            name = 'web_search'
            description = 'Search the web. Use when you do not know something, need current/fresh information (news, prices, versions, live data, databases), or want to verify facts with sources. Returns findings with source URLs.'
            parameters = @{
                type = 'object'
                properties = @{
                    query = @{ type = 'string'; description = 'Focused search query.' }
                }
                required = @('query')
            }
        }
    )

    return @{
        Tools = @(@{ functionDeclarations = $declarations })
        ToolConfig = @{ functionCallingConfig = @{ mode = 'AUTO' } }
    }
}

function Invoke-GemmaToolCall {
    param([Parameter(Mandatory = $true)][object]$Call)

    $toolName = [string]$Call.name
    $script:GemmaToolCallCancelled = $false
    $script:GemmaToolCallCancelledReason = ''
    try {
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
                $result = Invoke-GemmaPowerShellTool -Command ([string]$Call.args.command) -Elevated ([bool]$Call.args.elevated)
                if ($null -ne $result -and $result -is [System.Collections.IDictionary] -and
                    $result.Contains('cancelled') -and $result['cancelled'] -eq $true) {
                    $result['gemma_user_cancelled'] = $true
                }
                return $result
            }
            'run_cmd' {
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
            'screenshot' {
                $sw2 = 0; $sh2 = 0; $sx2 = 0; $sy2 = 0
                if ($null -ne $Call.args.width) { try { $sw2 = [int]$Call.args.width } catch {} }
                if ($null -ne $Call.args.height) { try { $sh2 = [int]$Call.args.height } catch {} }
                if ($null -ne $Call.args.x) { try { $sx2 = [int]$Call.args.x } catch {} }
                if ($null -ne $Call.args.y) { try { $sy2 = [int]$Call.args.y } catch {} }
                return Invoke-GemmaScreenshotTool -Width $sw2 -Height $sh2 -X $sx2 -Y $sy2
            }
            'web_search' {
                if (-not $script:GoogleSearchGrounding) {
                    # Grounding OFF: Google Search is disabled, but the model
                    # still needs a search path. Fall back to Bing scraping.
                    try {
                        return Invoke-GemmaFallbackWebSearch -Query ([string]$Call.args.query)
                    } catch {
                        return @{ error = 'Google Search is disabled (.grounding off) and the fallback search engine also failed: ' + $_.Exception.Message + '. Answer from your own knowledge and say it was not verified live.' }
                    }
                }
                if (-not $script:AgenticWebSearchEnabled) {
                    return @{ error = 'Agentic web search is disabled (MIRA_ENABLE_AGENTIC_WEB_SEARCH).' }
                }
                if (-not (Test-AntigravityAuthenticated)) {
                    # No Google Search backend: use the fallback engine.
                    try {
                        return Invoke-GemmaFallbackWebSearch -Query ([string]$Call.args.query)
                    } catch {
                        return @{ error = 'web_search has no Google Search backend (run .auth login) and the fallback engine also failed: ' + $_.Exception.Message }
                    }
                }
                try {
                    # Antigravity grounds with its own chat model; other providers
                    # delegate to the dedicated search model.
                    $searchModelArg = if ($script:Provider -eq 'antigravity') { $script:MODEL } else { $MIRA_SEARCH_MODEL }
                    return Invoke-GemmaWebSearch -Query ([string]$Call.args.query) -SearchModel $searchModelArg
                } catch {
                    # Google Search failed; try the fallback engine before giving up.
                    try {
                        return Invoke-GemmaFallbackWebSearch -Query ([string]$Call.args.query)
                    } catch {
                        return @{ error = 'Google Search failed and the fallback engine also failed. Do not claim that current information was verified. Error: ' + $_.Exception.Message }
                    }
                }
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
