# WINDOWS POWERSHELL 5.1 / POWERSHELL 7+
# OpenCode-style declarative agents (hydrogen-rev task 2):
# Markdown files with YAML frontmatter in agents/*.md. Zero dependencies.
# Project-local agents (.gemma/, .opencode/ in CWD) are untrusted: they may
# narrow tools/permissions but never escalate .ask into autopilot/auto-allow
# for mutating tools.

function ConvertTo-GemmaAgentScalar {
    param([string]$Value)
    $v = ([string]$Value).Trim()
    if ($v.Length -ge 2 -and (($v.StartsWith('"') -and $v.EndsWith('"')) -or ($v.StartsWith("'") -and $v.EndsWith("'")))) {
        $v = $v.Substring(1, $v.Length - 2)
    }
    if ($v -ieq 'true') { return $true }
    if ($v -ieq 'false') { return $false }
    $num = 0.0
    if ([double]::TryParse($v, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$num)) {
        if ($v -match '^\d+$') { return [int]$num }
        return $num
    }
    if ($v.StartsWith('[') -and $v.EndsWith(']')) {
        $inner = $v.Substring(1, $v.Length - 2).Trim()
        if (-not $inner) { return @() }
        return @($inner -split ',' | ForEach-Object { ([string]$_).Trim().Trim('"').Trim("'") })
    }
    return $v
}

function ConvertTo-GemmaAgentToolKey {
    param([string]$Name)
    switch (($Name.Trim().ToLowerInvariant())) {
        'read' { return @('read_file') }
        'glob' { return @('glob_files') }
        'grep' { return @('grep_files') }
        'edit' { return @('edit_file') }
        'write' { return @('write_file') }
        'bash' { return @('run_powershell', 'run_cmd') }
        'task' { return @('spawn_subagent') }
        'webfetch' { return @('web_search') }
        'websearch' { return @('web_search') }
        'web_search' { return @('web_search') }
        default { return @($Name.Trim().ToLowerInvariant()) }
    }
}

function ConvertFrom-GemmaAgentMarkdown {
    param(
        [string]$Path = '',
        [string]$Text = '',
        [string]$Name = ''
    )
    $raw = $Text
    if (-not $raw -and $Path) { $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 }
    $raw = ([string]$raw).TrimStart([char]0xFEFF)
    if (-not $Name) {
        if ($Path) { $Name = [IO.Path]::GetFileNameWithoutExtension($Path) } else { $Name = 'agent' }
    }
    $data = @{ tools = @{}; permission = @{} }
    $body = ([string]$raw).Trim()
    $lines = @(([string]$raw) -split "`r?`n")
    if ($lines.Count -gt 0 -and $lines[0].Trim() -eq '---') {
        $end = -1
        for ($i = 1; $i -lt $lines.Count; $i++) { if ($lines[$i].Trim() -eq '---') { $end = $i; break } }
        if ($end -gt 0) {
            $currentMap = ''
            $currentList = ''
            for ($i = 1; $i -lt $end; $i++) {
                $line = $lines[$i]
                if ($line -match '^\s+-\s+(.*)$') {
                    if ($currentList) {
                        $existing = $data[$currentList]
                        $list = @()
                        if ($existing -is [System.Collections.IList]) { $list = @($existing) }
                        elseif ($null -ne $existing) { $list = @($existing) }
                        $data[$currentList] = @($list) + @((ConvertTo-GemmaAgentScalar -Value $matches[1]))
                    }
                    continue
                }
                if ($line -match '^(\s*)([^:\s][^:]*):\s*(.*)$') {
                    $indent = $matches[1].Length
                    $key = $matches[2].Trim().Trim('"').Trim("'")
                    $val = $matches[3].Trim()
                    if ($indent -eq 0) {
                        $currentList = ''
                        if ($val -eq '' -and $key -in @('tools', 'permission', 'permissions')) {
                            $currentMap = $key
                            if (-not $data.ContainsKey($currentMap)) { $data[$currentMap] = @{} }
                        } else {
                            $currentMap = ''
                            $data[$key] = ConvertTo-GemmaAgentScalar -Value $val
                            if ($val -eq '') { $currentList = $key; $data[$key] = @() }
                        }
                    } elseif ($currentMap) {
                        $subKey = $key
                        $subVal = ConvertTo-GemmaAgentScalar -Value $val
                        if ($currentMap -eq 'tools') {
                            foreach ($mapped in @(ConvertTo-GemmaAgentToolKey -Name $subKey)) { $data[$currentMap][$mapped] = $subVal }
                        } elseif ($currentMap -in @('permission', 'permissions')) {
                            # Command-pattern keys (any whitespace, e.g. "powershell " or
                            # "git status") stay literal so prefix matching and the
                            # untrusted-agent clamp can see them.
                            if ($subKey -match '\s') {
                                $data[$currentMap][$subKey] = $subVal
                            } elseif ($subKey -match '^[a-zA-Z_][a-zA-Z0-9_-]*$') {
                                foreach ($mapped in @(ConvertTo-GemmaAgentToolKey -Name $subKey)) { $data[$currentMap][$mapped] = $subVal }
                            } else { $data[$currentMap][$subKey] = $subVal }
                        } else { $data[$currentMap][$subKey] = $subVal }
                    }
                }
            }
            $body = [string]::Join("`n", @($lines[($end + 1)..($lines.Count - 1)])).Trim()
        }
    }
    if ($data.ContainsKey('permissions') -and -not $data.ContainsKey('permission')) { $data['permission'] = $data['permissions'] }
    $steps = $null
    foreach ($k in @('steps', 'maxSteps', 'max_steps')) { if ($data.ContainsKey($k)) { $steps = $data[$k]; break } }
    return [pscustomobject]@{
        Name        = $Name.ToLowerInvariant()
        Description = if ($data.ContainsKey('description')) { [string]$data['description'] } else { '' }
        Mode        = if ($data.ContainsKey('mode') -and [string]$data['mode']) { [string]$data['mode'] } else { 'all' }
        Model       = if ($data.ContainsKey('model')) { [string]$data['model'] } else { 'inherit' }
        Effort      = if ($data.ContainsKey('effort')) { [string]$data['effort'] } else { '' }
        Thinking    = if ($data.ContainsKey('thinking')) { [string]$data['thinking'] } else { '' }
        Temperature = if ($data.ContainsKey('temperature')) { $data['temperature'] } else { $null }
        Steps       = $steps
        Background  = if ($data.ContainsKey('background')) { [bool]$data['background'] } else { $false }
        Hidden      = if ($data.ContainsKey('hidden')) { [bool]$data['hidden'] } else { $false }
        Disable     = if ($data.ContainsKey('disable')) { [bool]$data['disable'] } else { $false }
        Color       = if ($data.ContainsKey('color')) { [string]$data['color'] } else { '' }
        Tools       = if ($data.ContainsKey('tools') -and $data['tools'] -is [hashtable]) { $data['tools'] } else { @{} }
        Permission  = if ($data.ContainsKey('permission') -and $data['permission'] -is [hashtable]) { $data['permission'] } else { @{} }
        Prompt      = $body
        Path        = $Path
        Trusted     = $true
        Scope       = 'bundled'
        Data        = $data
    }
}

function Get-GemmaAgentRoots {
    $cwd = [string](Get-Location).ProviderPath
    if (-not $cwd) { $cwd = [Environment]::CurrentDirectory }
    $roots = @(
        @{ Path = (Join-Path $cwd '.gemma\agents'); Trusted = $false; Scope = 'project-.gemma' },
        @{ Path = (Join-Path $cwd '.opencode\agents'); Trusted = $false; Scope = 'project-.opencode' },
        @{ Path = (Join-Path (Join-Path $HOME '.gemma') 'agents'); Trusted = $true; Scope = 'user-.gemma' },
        @{ Path = (Join-Path (Join-Path (Join-Path $HOME '.config') 'opencode') 'agents'); Trusted = $true; Scope = 'user-opencode' }
    )
    if ($script:GemmaRoot) {
        $roots += @{ Path = (Join-Path $script:GemmaRoot 'agents'); Trusted = $true; Scope = 'bundled' }
        $roots += @{ Path = (Join-Path $script:GemmaRoot 'prompts'); Trusted = $true; Scope = 'bundled-legacy' }
    }
    return $roots
}

function Get-GemmaAgentRegistry {
    param([switch]$Refresh)
    if (-not $Refresh -and $null -ne $script:GemmaAgentRegistryCache) { return $script:GemmaAgentRegistryCache }
    $registry = @{}
    foreach ($root in @(Get-GemmaAgentRoots)) {
        if (-not (Test-Path -LiteralPath $root.Path -PathType Container)) { continue }
        foreach ($file in @(Get-ChildItem -LiteralPath $root.Path -Filter '*.md' -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
            try {
                $agent = ConvertFrom-GemmaAgentMarkdown -Path $file.FullName
                if ($agent.Disable) { continue }
                if ($registry.ContainsKey($agent.Name)) { continue }
                $agent.Trusted = [bool]$root.Trusted
                $agent.Scope = [string]$root.Scope
                $registry[$agent.Name] = $agent
            } catch {}
        }
    }
    $script:GemmaAgentRegistryCache = $registry
    return $registry
}

function Get-GemmaAgent {
    param([Parameter(Mandatory = $true)][string]$Name)
    $registry = Get-GemmaAgentRegistry
    $key = $Name.Trim().ToLowerInvariant()
    if ($registry.ContainsKey($key)) { return $registry[$key] }
    return $null
}

function Get-GemmaPrimaryAgentNames {
    $names = @()
    foreach ($key in @((Get-GemmaAgentRegistry).Keys | Sort-Object)) {
        $a = (Get-GemmaAgentRegistry)[$key]
        if (-not $a.Hidden -and $a.Mode -in @('primary', 'all')) { $names += $a.Name }
    }
    return $names
}

function Resolve-GemmaAgentToolAllowed {
    param([Parameter(Mandatory = $true)][string]$ToolName)
    $agent = $script:GemmaActiveAgent
    if ($null -eq $agent) { return $true }
    $tools = $agent.Tools
    if ($null -eq $tools -or $tools.Count -eq 0) { return $true }
    $key = $ToolName.ToLowerInvariant()
    if ($tools.ContainsKey($key)) { return [bool]$tools[$key] }
    if ($tools.ContainsKey('*')) { return [bool]$tools['*'] }
    return $true
}

function Resolve-GemmaAgentPermission {
    param([string]$ToolName = '', [string]$Command = '')
    $agent = $script:GemmaActiveAgent
    if ($null -eq $agent -or $null -eq $agent.Permission -or $agent.Permission.Count -eq 0) { return $null }
    $perm = $agent.Permission
    if ($Command) {
        $best = $null; $bestLen = -1
        foreach ($k in $perm.Keys) {
            if ($k -in @('*') -or $k -notmatch '\s') { continue }
            if ($Command.StartsWith([string]$k, [StringComparison]::OrdinalIgnoreCase) -and ([string]$k).Length -gt $bestLen) {
                $best = $perm[$k]; $bestLen = ([string]$k).Length
            }
        }
        if ($null -ne $best) { return [string]$best }
    }
    if ($ToolName -and $perm.ContainsKey($ToolName.ToLowerInvariant())) { return [string]$perm[$ToolName.ToLowerInvariant()] }
    if ($perm.ContainsKey('*')) { return [string]$perm['*'] }
    return $null
}

function Set-GemmaActiveAgent {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [switch]$Quiet
    )
    $agent = Get-GemmaAgent -Name $Name
    if ($null -eq $agent) {
        if (-not $Quiet) { Write-Host ("[Unknown agent '{0}'. Available: {1}]" -f $Name, ((Get-GemmaAgentRegistry).Keys -join ', ')) -ForegroundColor Yellow }
        return $false
    }
    if (-not $agent.Trusted) {
        # Permission ceiling: project-local agents cannot auto-allow mutating
        # tools OR command-pattern rules (keys containing whitespace).
        $mutating = @('run_powershell', 'run_cmd', 'edit_file', 'write_file', 'windows_action', 'spawn_subagent')
        foreach ($k in @($agent.Permission.Keys)) {
            if (($k -in $mutating -or $k -eq '*' -or $k -match '\s') -and [string]$agent.Permission[$k] -ieq 'allow') {
                $agent.Permission[$k] = 'ask'
            }
        }
        if (-not $Quiet) {
            Write-Host ("[Warning: loaded untrusted project agent '{0}' ({1}); auto-allow permissions clamped to ask.]" -f $agent.Name, $agent.Scope) -ForegroundColor Yellow
        }
    }
    $script:GemmaActiveAgent = $agent
    $script:ActiveAgentName = $agent.Name
    if ($agent.Effort) { $script:Effort = $agent.Effort.ToLowerInvariant() } else { $script:Effort = [string]$GEMMA_DEFAULT_EFFORT }
    if ($agent.Thinking) { $script:ThinkingFoldMode = $agent.Thinking.ToLowerInvariant() } else { $script:ThinkingFoldMode = [string]$GEMMA_THINKING_FOLD_MODE }
    if ($null -ne $agent.Temperature) { $GEMMA_TEMPERATURE = $agent.Temperature }
    elseif ($null -ne $script:GemmaDefaultTemperature) { $GEMMA_TEMPERATURE = $script:GemmaDefaultTemperature }
    $script:GemmaActiveAgentSteps = $agent.Steps
    if ($null -ne $agent.Steps -and [int]$agent.Steps -gt 0) {
        $GEMMA_MAX_TOOL_ROUNDS = [int]$agent.Steps
    } elseif ($null -ne $script:GemmaDefaultMaxToolRounds) {
        $GEMMA_MAX_TOOL_ROUNDS = [int]$script:GemmaDefaultMaxToolRounds
    }
    if ($null -ne $SystemInstruction -and $null -ne $SystemInstruction.parts -and @($SystemInstruction.parts).Count -gt 0) {
        if (-not [string]::IsNullOrWhiteSpace($agent.Prompt)) {
            $text = $agent.Prompt
            if (Get-Command Get-GemmaSystemPromptText -ErrorAction SilentlyContinue) { $text = Get-GemmaSystemPromptText -BasePrompt $text }
            $SystemInstruction.parts[0].text = $text
        } else {
            $defaultPromptText = [string]$GEMMA_DEFAULT_SYSTEM_PROMPT
            if (Get-Command Get-GemmaSystemPromptText -ErrorAction SilentlyContinue) { $defaultPromptText = Get-GemmaSystemPromptText -BasePrompt $defaultPromptText }
            $SystemInstruction.parts[0].text = $defaultPromptText
        }
    }
    if ($agent.Model -and $agent.Model -ne 'inherit') {
        $qualifiedAgentModel = $null
        if (Get-Command Split-GemmaQualifiedModel -ErrorAction SilentlyContinue) {
            $qualifiedAgentModel = Split-GemmaQualifiedModel -Value $agent.Model
        }
        if ($null -ne $qualifiedAgentModel) {
            if (Get-Command Set-GemmaActiveModel -ErrorAction SilentlyContinue) {
                [void](Set-GemmaActiveModel -Provider ([string]$qualifiedAgentModel.Provider) -Model ([string]$qualifiedAgentModel.Model))
            } else {
                $script:Provider = [string]$qualifiedAgentModel.Provider; $script:MODEL = [string]$qualifiedAgentModel.Model
            }
        }
    }
    if (-not $Quiet) { Write-Host ("[Agent: {0} ({1}){2}]" -f $agent.Name, $agent.Mode, $(if ($agent.Description) { ' - ' + $agent.Description } else { '' })) -ForegroundColor Green }
    return $true
}

function Get-GemmaActiveAgentBadge {
    if ($script:ActiveAgentName) { return [string]$script:ActiveAgentName }
    return 'build'
}
