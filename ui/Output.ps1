function Save-GeminiCodeBlocks {
    param([string]$Text)

    $pattern = '(?s)```([a-zA-Z0-9_-]*)\r?\n(.*?)\r?\n\s*```'
    $matches = [System.Text.RegularExpressions.Regex]::Matches($Text, $pattern)

    if ($matches.Count -eq 0) {
        Write-Host "`n[No code blocks found in the response]" -ForegroundColor DarkYellow
        return
    }

    $index = 1
    foreach ($match in $matches) {
        $lang = $match.Groups[1].Value.ToLower().Trim()
        $code = $match.Groups[2].Value

        $ext = "txt"
        switch ($lang) {
            { $_ -in @('powershell', 'ps1') } { $ext = 'ps1' }
            { $_ -in @('python', 'py') }     { $ext = 'py' }
            { $_ -in @('javascript', 'js') } { $ext = 'js' }
            { $_ -in @('bash', 'sh') }       { $ext = 'sh' }
            { $_ -in @('batch', 'bat') }     { $ext = 'bat' }
            'json' { $ext = 'json' }
            default { if ($lang) { $ext = $lang } }
        }

        $fileName = "gemcode_$index.$ext"
        Set-Content -Path $fileName -Value $code -Encoding UTF8
        Write-Host "`n[Saved code block $index to: $fileName ($($code.Length) bytes)]" -ForegroundColor Green
        $index++
    }
}

function Get-GemmaSessionPartText {
    param([object]$Part)

    if ($null -eq $Part) { return '' }
    if ($Part -is [string]) { return [string]$Part }
    try {
        if ($Part -is [System.Collections.IDictionary]) {
            if ($Part.Contains('text') -and -not [string]::IsNullOrWhiteSpace([string]$Part['text'])) { return [string]$Part['text'] }
            return ''
        }
    } catch {}
    try {
        if ($Part.PSObject.Properties['text'] -and -not [string]::IsNullOrWhiteSpace([string]$Part.text)) {
            return [string]$Part.text
        }
    } catch {}
    return ''
}

function Show-GemmaSessionTranscript {
    param(
        [object[]]$Contents,
        [string]$Source = ''
    )

    $turns = @($Contents | Where-Object { $null -ne $_ })
    if ($turns.Count -eq 0) {
        Write-Host '  [Loaded session has no visible conversation.]' -ForegroundColor DarkGray
        return
    }

    $muted = if ($script:GemmaTheme -and $script:GemmaTheme.Muted) { $script:GemmaTheme.Muted } else { [ConsoleColor]::DarkGray }
    $accent = if ($script:GemmaTheme -and $script:GemmaTheme.Accent) { $script:GemmaTheme.Accent } else { [ConsoleColor]::Cyan }
    $strong = if ($script:GemmaTheme -and $script:GemmaTheme.TextStrong) { $script:GemmaTheme.TextStrong } else { [ConsoleColor]::White }

    Write-Host ''
    $title = if ([string]::IsNullOrWhiteSpace($Source)) { 'loaded session' } else { 'loaded session: ' + $Source }
    Write-Host ('  ' + $title + '  (' + $turns.Count + ' turn(s))') -ForegroundColor $accent

    foreach ($turn in $turns) {
        $role = 'user'
        try { if (-not [string]::IsNullOrWhiteSpace([string]$turn.role)) { $role = [string]$turn.role } } catch {}
        $label = if ($role -eq 'model' -or $role -eq 'assistant') { 'gemma' } else { 'you' }
        $labelColor = if ($label -eq 'gemma') { $strong } else { $muted }

        $parts = @()
        try { if ($null -ne $turn.parts) { $parts = @($turn.parts) } } catch {}
        if ($parts.Count -eq 0) {
            try { if ($null -ne $turn.text) { $parts = @(@{ text = [string]$turn.text }) } } catch {}
        }

        $textPieces = New-Object 'System.Collections.Generic.List[string]'
        $extras = New-Object 'System.Collections.Generic.List[string]'
        foreach ($part in $parts) {
            $text = Get-GemmaSessionPartText -Part $part
            if (-not [string]::IsNullOrWhiteSpace($text)) { [void]$textPieces.Add($text.TrimEnd()) }
            try {
                if ($part.functionCall) {
                    [void]$extras.Add('[tool call: ' + [string]$part.functionCall.name + ']')
                }
            } catch {}
            try {
                if ($part.functionResponse) {
                    [void]$extras.Add('[tool result: ' + [string]$part.functionResponse.name + ']')
                }
            } catch {}
        }

        Write-Host ''
        if ($textPieces.Count -gt 0) {
            Write-Host ('  ' + $label + ':') -ForegroundColor $labelColor
            Write-Host (($textPieces.ToArray() -join ([Environment]::NewLine)).TrimEnd())
        } elseif ($extras.Count -gt 0) {
            Write-Host ('  ' + $label + ': ' + ($extras.ToArray() -join ' ')) -ForegroundColor $muted
        } else {
            Write-Host ('  ' + $label + ': [no visible text]') -ForegroundColor $muted
        }
    }
    Write-Host ''
}

# Short interactive entry points: -p asks GEMMA; -e generates a command without running it.
if (-not $script:OneShot) {
    Show-GemmaHome
}

# ==============================================================================
# ==============================================================================
# MIRA RESPONSE NORMALIZATION
# Removes common machine-style filler and known moral-police phrasing.
# This only changes presentation; it does not bypass API safety controls.
# ==============================================================================

function Normalize-GemmaReply {
    param([string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return $Text
    }

    $Text = $Text.Trim()

    $patterns = @(
        '(?i)^Fair enough\.\s*',
        '(?i)^Got it\.\s*',
        '(?i)^Absolutely\.\s*',
        '(?i)^Exactly\.\s*',
        '(?i)^Understood\.\s*',
        '(?i)^You''re right\.\s*',
        '(?i)^That makes sense\.\s*',
        '(?i)^Message received\.\s*',
        '(?i)^Great point\.\s*',
        '(?i)^Indeed\.\s*',
        '(?i)^Let''s dive in\.\s*',
        "(?i)^That's just lazy and gross\.\s*"
    )

    foreach ($pattern in $patterns) {
        $Text = [regex]::Replace($Text, $pattern, '')
    }

    return $Text.Trim()
}
