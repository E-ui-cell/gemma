# GEMMA TUI THEME
# OpenCode-inspired terminal presentation: wordmark, framed input, compact
# status footer, slash-command help. Windows PowerShell 5.1 compatible.
# This file only changes presentation; it does not alter agent behavior.

$script:GemmaTheme = @{
    Accent      = [ConsoleColor]::Cyan
    AccentMuted = [ConsoleColor]::DarkCyan
    Text        = [ConsoleColor]::Gray
    TextStrong  = [ConsoleColor]::White
    Assistant   = [ConsoleColor]::White
    Muted       = [ConsoleColor]::DarkGray
    Success     = [ConsoleColor]::Green
    Warning     = [ConsoleColor]::Yellow
    Error       = [ConsoleColor]::Red
}

# The opencode-style input gutter. Kept as a character code so the file stays
# readable in editors that do not treat source files as UTF-8.
$script:GemmaPromptText = '> '
$script:GemmaPromptPlaceholder = 'Ask anything...   / commands   ! shell'
$script:GemmaSkipNextStatus = $false

function Get-GemmaConsoleWidth {
    param([int]$Fallback = 80)
    try {
        $width = [Console]::WindowWidth
        if ($width -gt 0) { return [int]$width }
    } catch {}
    try {
        $width = $Host.UI.RawUI.WindowSize.Width
        if ($width -gt 0) { return [int]$width }
    } catch {}
    return $Fallback
}

function Get-GemmaPromptText {
    return [string]$script:GemmaPromptText
}

function Write-GemmaPromptPlaceholder {
    param(
        [int]$Column,
        [int]$Row,
        [int]$MaxWidth
    )

    if ($MaxWidth -le 0 -or [string]::IsNullOrEmpty($script:GemmaPromptPlaceholder)) { return }

    $text = [string]$script:GemmaPromptPlaceholder
    if ($text.Length -gt $MaxWidth) { $text = $text.Substring(0,$MaxWidth) }

    $oldForeground = [Console]::ForegroundColor
    try {
        [Console]::SetCursorPosition($Column,$Row)
        [Console]::ForegroundColor = $script:GemmaTheme.Muted
        [Console]::Write($text)
        [Console]::SetCursorPosition($Column,$Row)
    } finally {
        [Console]::ForegroundColor = $oldForeground
    }
}

function Get-GemmaStatusLine {
    $width = [Math]::Max(40,((Get-GemmaConsoleWidth) - 1))
    $provider = [string]$script:Provider
    $model = [string]$script:MODEL
    $mode = [string]$script:ExecutionPermission
    $cwd = (Get-Location).Path

    $marker = ([string][char]0x2503) + ' '
    $agent = if ([string]$script:ActiveAgent) { [string]$script:ActiveAgent } else { 'default' }
    $left = '  ' + $marker + $agent + ' ' + $provider + '/' + $model
    $right = $mode + '  ' + $cwd

    $budget = $width - $left.Length - $mode.Length - 4
    if ($budget -lt 12) { $budget = 12 }
    if ($right.Length - $mode.Length - 2 -gt $budget) {
        $visible = [Math]::Max(4,$budget - 3)
        $cwd = '...' + $cwd.Substring([Math]::Max(0,$cwd.Length - $visible))
        $right = $mode + '  ' + $cwd
    }

    $gap = $width - $left.Length - $right.Length - 1
    if ($gap -lt 1) { $gap = 1 }
    $line = $left + (' ' * $gap) + $right
    if ($line.Length -gt $width) { $line = $line.Substring(0,$width) }
    return $line
}

function Write-GemmaStatusLine {
    Write-Host (Get-GemmaStatusLine) -ForegroundColor $script:GemmaTheme.Muted
}

function Show-GemmaHelp {
    $accent = $script:GemmaTheme.Accent
    $strong = $script:GemmaTheme.TextStrong
    $muted = $script:GemmaTheme.Muted

    $commands = @(
        @('/help',                   'Show this command list'),
        @('/model',                  'Choose provider and model'),
        @('/clear, /new',            'Start a fresh conversation'),
        @('/exit',                   'Quit GEMMA'),
        @('/file <path>',            'Attach a text or binary file'),
        @('/text <path>',            'Attach a text file'),
        @('/diff <left> <right>',    'Compare two files'),
        @('/copy',                  'Copy the latest assistant reply to the clipboard'),
        @('/paste',                 'Send clipboard text as the next prompt'),
        @('/cd [path|-]',           'Show or change the working directory'),
        @('/shot [instruction]',     'Attach a clipboard screenshot in memory; no image file is written'),
        @('/save',                   'Save code blocks from the last reply'),
        @('/exportsession [name]',   'Write the conversation to JSON'),
        @('/loadsession <name>',     'Load a conversation from JSON'),
        @('/resume [name]',          'List or resume an automatically saved session'),
        @('/agent [name]',           'Switch agent profile (default/airi/plan)'),
        @('/sysprompt [name]',       'Show or switch the system prompt'),
        @('/effort [low|medium|high]','Show or set request effort'),
        @('/streaming [line|delta|off]','Show or set response streaming'),
        @('/verbose [on|off]',       'Toggle provider thought summaries'),
        @('/auth [login|status]',    'Manage provider authentication'),
        @('/grounding [on|off]',     'Show or set Google Search grounding'),
        @('/ask, /autopilot',        'Set local command permission mode'),
        @('/skills, /skill <name>',  'List or load a skill'),
        @('/usage',                  'Show token usage'),
        @('/replay',                 'Replay the latest reply'),
        @('/oneshot [on|off]',       'Toggle one-shot session mode'),
        @('!<command>',              'Run a local shell command'),
        @('Tab',                     'Complete commands and paths'),
        @('Shift+Tab',               'Cycle agent (default/airi/plan)'),
        @('Ctrl+J',                  'Insert a newline (multiline input)'),
        @('paste / Ctrl+V',           'Paste text; newlines are kept, Enter still submits')
    )

    Write-Host ''
    Write-Host '  Commands' -ForegroundColor $accent
    foreach ($item in $commands) {
        $name = [string]$item[0]
        $description = [string]$item[1]
        Write-Host ('  ' + $name.PadRight(30)) -NoNewline -ForegroundColor $strong
        Write-Host $description -ForegroundColor $muted
    }
    Write-Host ''
    Write-Host '  Both /command and .command are accepted.' -ForegroundColor $muted
    Write-Host ''
}

function Show-GemmaHome {
    try { Clear-Host } catch {}

    $accent = $script:GemmaTheme.Accent
    $strong = $script:GemmaTheme.TextStrong
    $muted = $script:GemmaTheme.Muted
    $width = Get-GemmaConsoleWidth

    # A compact block wordmark keeps the opencode home-screen feel without
    # depending on an external font or an ANSI-capable terminal.
    $block = [string][char]0x2588
    $glyphs = @{
        G = @((($block * 5)), (($block).PadRight(5)), (($block + ' ' + ($block * 3)).PadRight(5)), (($block + '   ' + $block).PadRight(5)), (($block * 5)))
        E = @((($block * 5)), (($block).PadRight(5)), (($block * 4).PadRight(5)), (($block).PadRight(5)), (($block * 5)))
        M = @(($block + '   ' + $block), ($block + $block + ' ' + $block + $block), ($block + ' ' + $block + ' ' + $block), ($block + '   ' + $block), ($block + '   ' + $block))
        A = @((($block * 5)), ($block + '   ' + $block), (($block * 5)), ($block + '   ' + $block), ($block + '   ' + $block))
    }

    Write-Host ''
    for ($row = 0; $row -lt 5; $row++) {
        $line = $glyphs.G[$row] + ' ' + $glyphs.E[$row] + ' ' + $glyphs.M[$row] + ' ' + $glyphs.M[$row] + ' ' + $glyphs.A[$row]
        $indent = [Math]::Max(0,[int](($width - $line.Length) / 2))
        Write-Host ((' ' * $indent) + $line) -ForegroundColor $accent
    }

    $tagline = 'terminal assistant'
    $tagIndent = [Math]::Max(0,[int](($width - $tagline.Length) / 2))
    Write-Host ''
    Write-Host ((' ' * $tagIndent) + $tagline) -ForegroundColor $muted
    Write-Host ''

    $fields = @(
        @{ Label = 'agent';      Value = [string]$script:ActiveAgent },
        @{ Label = 'provider';   Value = [string]$script:Provider },
        @{ Label = 'model';      Value = [string]$script:MODEL },
        @{ Label = 'permission'; Value = [string]$script:ExecutionPermission },
        @{ Label = 'directory';  Value = (Get-Location).Path }
    )
    foreach ($field in $fields) {
        Write-Host ('  ' + ([string]$field.Label).PadRight(12)) -NoNewline -ForegroundColor $muted
        Write-Host ([string]$field.Value) -ForegroundColor $strong
    }

    Write-Host ''
    Write-Host '  Get started' -ForegroundColor $accent
    $tips = @(
        @('/help',        'show every command'),
        @('/model',       'switch provider and model'),
        @('!<command>',   'run a local shell command'),
        @('.file <path>', 'attach a file to your prompt')
    )
    foreach ($tip in $tips) {
        Write-Host ('  ' + ([string]$tip[0]).PadRight(16)) -NoNewline -ForegroundColor $strong
        Write-Host ([string]$tip[1]) -ForegroundColor $muted
    }
    Write-Host ''

    $script:GemmaSkipNextStatus = $true
}
