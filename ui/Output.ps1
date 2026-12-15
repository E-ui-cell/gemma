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

function Show-GemmaSessionTranscript {
    param([System.Collections.IList]$Contents)
    if ($null -eq $Contents -or $Contents.Count -eq 0) {
        Write-Host '[Session transcript is empty.]' -ForegroundColor Yellow
        return
    }
    Write-Host '[Session transcript]' -ForegroundColor Cyan
    $shown = 0
    foreach ($turn in $Contents) {
        if ($shown -ge 200) { Write-Host '  [... transcript truncated at 200 turns]' -ForegroundColor DarkGray; break }
        $shown++
        $roleLabel = if ([string]$turn.role -ieq 'model') { 'assistant' } else { [string]$turn.role }
        Write-Host ("[{0}]" -f $roleLabel) -ForegroundColor DarkGray
        foreach ($part in @($turn.parts)) {
            if ($null -ne $part.functionCall) {
                Write-Host ('  [tool call] ' + [string]$part.functionCall.name) -ForegroundColor DarkGray
            } elseif ($null -ne $part.functionResponse) {
                Write-Host ('  [tool result] ' + [string]$part.functionResponse.name) -ForegroundColor DarkGray
            } elseif ($part.text) {
                $preview = [string]$part.text
                if ($preview.Length -gt 2000) { $preview = $preview.Substring(0, 2000) + '... [truncated]' }
                Write-Host $preview -ForegroundColor Gray
            }
        }
    }
}

# Short interactive entry points: -p asks Mira; -e generates a command without running it.
if (-not $script:OneShot) {
    try { Clear-Host } catch {}
    $bannerPrefix = '.'
    if ([string]$script:CommandPrefixMode -eq 'slash') { $bannerPrefix = '/' }
    elseif ([string]$script:CommandPrefixMode -eq 'both') { $bannerPrefix = './' }
    Write-Host ("Commands ({0}): 'q' | 'clear' | 'save' | 'exportsession' | 'loadsession' | 'diff' | 'text' | 'file' | 'shot' | 'model provider:model' | 'sysprompt <name>' | 'agent <name>' | 'effort' | 'verbose' | 'oneshot' | 'streaming' | 'auth' | 'grounding' | 'ask' | 'autopilot' | 'settings' | 'chat' | 'cmdstyle' | 'toolhistory' | 'thinking' | 'tab' | 'expand' | 'compact' | 'tasks' | 'bg <cmd>' | 'skills' | 'skill <name>' | 'usage' | 'speak' | 'stop' | 'replay' | 'kill [last|all|PID]' | '!<cmd>' | '@agent <prompt>' | '-p <request>' | '-e <command request>'`n" -f $bannerPrefix) -ForegroundColor DarkGray
}

# ==============================================================================
# ==============================================================================
# MIRA RESPONSE NORMALIZATION
# Removes common machine-style filler and known moral-police phrasing.
# This only changes presentation; it does not bypass API safety controls.
# ==============================================================================

function Normalize-MiraReply {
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

    $trailingFiller = @(
        '(?i)\s*Let me know if you need anything else[!.]?\s*$',
        '(?i)\s*Hope this helps[!.]?\s*$',
        '(?i)\s*Feel free to ask if you need anything else[!.]?\s*$',
        '(?i)\s*Is there anything else I can help with[?.]?\s*$'
    )
    foreach ($pattern in $trailingFiller) {
        $Text = [regex]::Replace($Text, $pattern, '')
    }

    return $Text.Trim()
}
