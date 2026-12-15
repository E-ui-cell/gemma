# WINDOWS POWERSHELL 5.1 / POWERSHELL 7+
# Foldable thought/tool/subagent blocks (hydrogen-rev step 6).
# Pure helpers: split inline <think>...</think> streams and render numbered
# one-line summaries expandable with .expand [id|all].

if ($null -eq $script:GemmaFoldBlocks) { $script:GemmaFoldBlocks = New-Object 'System.Collections.Generic.List[object]' }
if ($null -eq $script:GemmaFoldSeq) { $script:GemmaFoldSeq = 0 }

function Split-GemmaThinkBlocks {
    param([string]$Text)
    $segments = New-Object 'System.Collections.Generic.List[object]'
    if ([string]::IsNullOrEmpty($Text)) { return @() }
    $rest = $Text
    while ($rest.Length -gt 0) {
        $open = $rest.IndexOf('<think>')
        $openAlt = $rest.IndexOf('<thinking>')
        if ($openAlt -ge 0 -and ($open -lt 0 -or $openAlt -lt $open)) { $open = $openAlt; $tagLen = 10 } else { $tagLen = 7 }
        if ($open -lt 0) {
            [void]$segments.Add([pscustomobject]@{ Type = 'text'; Text = $rest })
            break
        }
        if ($open -gt 0) { [void]$segments.Add([pscustomobject]@{ Type = 'text'; Text = $rest.Substring(0, $open) }) }
        $rest = $rest.Substring($open + $tagLen)
        $close = $rest.IndexOf('</think>')
        $closeAlt = $rest.IndexOf('</thinking>')
        if ($closeAlt -ge 0 -and ($close -lt 0 -or $closeAlt -lt $close)) { $close = $closeAlt; $closeLen = 11 } else { $closeLen = 8 }
        if ($close -lt 0) {
            [void]$segments.Add([pscustomobject]@{ Type = 'think'; Text = $rest })
            $rest = ''
        } else {
            [void]$segments.Add([pscustomobject]@{ Type = 'think'; Text = $rest.Substring(0, $close) })
            $rest = $rest.Substring($close + $closeLen)
        }
    }
    return @($segments.ToArray())
}

function ConvertTo-GemmaFoldSummaryText {
    param([string]$Text, [int]$MaxChars = 100)
    $oneLine = (([string]$Text) -replace '[\r\n]+', ' ' -replace '\s+', ' ').Trim()
    if ($oneLine.Length -gt $MaxChars) { $oneLine = $oneLine.Substring(0, $MaxChars) + '...' }
    return $oneLine
}

function New-GemmaFoldBlock {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('thought', 'tool', 'subagent', 'search')][string]$Kind,
        [string]$Title = '',
        [string]$Body = ''
    )
    $script:GemmaFoldSeq++
    $block = [pscustomobject]@{
        Id    = [int]$script:GemmaFoldSeq
        Kind  = $Kind
        Title = if ($Title) { $Title } else { $Kind }
        Body  = [string]$Body
    }
    [void]$script:GemmaFoldBlocks.Add($block)
    return $block
}

function Format-GemmaFoldBlockSummary {
    param([Parameter(Mandatory = $true)][object]$Block)
    $summary = ConvertTo-GemmaFoldSummaryText -Text $Block.Body
    return ('[#{0} {1}] {2} ({3} chars)' -f $Block.Id, $Block.Kind, $summary, ([string]$Block.Body).Length)
}

function Write-GemmaFoldBlock {
    param([Parameter(Mandatory = $true)][object]$Block, [switch]$Expanded)
    $mode = [string]$script:ThinkingFoldMode
    if ($Expanded -or $mode -eq 'live' -or $mode -eq 'off') {
        # 'off' means thoughts are not captured at all by callers; if one is
        # explicitly expanded/printed here, show the body.
        Write-Host (Format-GemmaFoldBlockSummary -Block $Block) -ForegroundColor DarkGray
        if ([string]$Block.Body) { Write-Host $Block.Body -ForegroundColor DarkGray }
    } else {
        Write-Host (Format-GemmaFoldBlockSummary -Block $Block) -ForegroundColor DarkGray
    }
}

function Expand-GemmaFoldBlocks {
    param([string]$Argument = 'all')
    $arg = ([string]$Argument).Trim()
    if (-not $arg) { $arg = 'all' }
    if ($script:GemmaFoldBlocks.Count -eq 0) { Write-Host '[No foldable blocks yet.]' -ForegroundColor Yellow; return }
    foreach ($block in @($script:GemmaFoldBlocks.ToArray())) {
        if ($arg -ieq 'all' -or ([string]$block.Id -eq $arg.TrimStart('#'))) {
            Write-GemmaFoldBlock -Block $block -Expanded
        }
    }
}

function Write-GemmaThinkText {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace([string]$Text)) { return }
    if ([string]$script:ThinkingFoldMode -eq 'off') { return }
    $block = New-GemmaFoldBlock -Kind 'thought' -Title 'thought' -Body ([string]$Text).Trim()
    Write-GemmaFoldBlock -Block $block
}
