# Parse-only checks for the Windows 7 / PowerShell 5.1 floor. Runs nothing.
. (Join-Path $PSScriptRoot 'lib/Harness.ps1')

$syntax = @(); $ps7 = @(); $encoding = @(); $functions = @{}
$files = @(Get-ChildItem -LiteralPath $script:GemmaRepo -Filter '*.ps1' -File -Recurse | Where-Object { $_.FullName -notmatch '[\\/]\.artifacts[\\/]' })
foreach ($file in $files) {
    $rel = $file.FullName.Substring($script:GemmaRepo.Length + 1) -replace '\\', '/'
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
    foreach ($e in @($errors)) { $syntax += "${rel}:$($e.Extent.StartLineNumber) $($e.Message)" }
    foreach ($t in $tokens) { if ([string]$t.Kind -match '^(QuestionQuestion|QuestionQuestionEquals|QuestionDot|QuestionLBracket|AndAnd|OrOr)$') { $ps7 += "${rel}:$($t.Extent.StartLineNumber) $($t.Text)" } }
    foreach ($n in $ast.FindAll({ $true }, $true)) {
        $type = $n.GetType().Name
        if ($type -in @('TernaryExpressionAst', 'PipelineChainAst')) { $ps7 += "${rel}:$($n.Extent.StartLineNumber) $type" }
        if ($type -eq 'CommandAst' -and [string]$n.GetCommandName() -match '^pscustomobject') { $ps7 += "${rel}:$($n.Extent.StartLineNumber) bare pscustomobject (missing [ ])" }
        if ($type -eq 'CommandAst' -and $n.GetCommandName() -in @('ForEach-Object', '%') -and @($n.CommandElements | Where-Object { $_.ParameterName -eq 'Parallel' }).Count) { $ps7 += "${rel}:$($n.Extent.StartLineNumber) -Parallel" }
    }
    # Top-level product functions only: a second definition silently wins.
    if ($rel -notmatch '^(tests|99-review)/' -and $rel -ne 'test_paste_fn.ps1' -and $ast.EndBlock) {
        foreach ($s in $ast.EndBlock.Statements) { if ($s.GetType().Name -eq 'FunctionDefinitionAst') { $functions[$s.Name] = @($functions[$s.Name]) + $rel | Where-Object { $_ } } }
    }
    # PS 5.1 reads a BOM-less file as ANSI, which corrupts non-ASCII literals.
    $bytes = [IO.File]::ReadAllBytes($file.FullName)
    $bom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
    if (-not $bom) {
        $bad = @($tokens | Where-Object { [string]$_.Kind -ne 'Comment' -and $_.Text -match '[^\x00-\x7F]' })
        if ($bad.Count) { $encoding += "${rel}:$($bad[0].Extent.StartLineNumber)" }
    }
}
Assert-True ($syntax.Count -eq 0) "parses cleanly ($($files.Count) files)" ($syntax -join ' | ')
Assert-True ($ps7.Count -eq 0) 'no PowerShell 7-only syntax' ($ps7 -join ' | ')
Assert-True ($encoding.Count -eq 0) 'non-ASCII code only in files with a UTF-8 BOM' ($encoding -join ' | ')
$dupes = @($functions.Keys | Where-Object { @($functions[$_]).Count -gt 1 } | ForEach-Object { "$_ ($(@($functions[$_]) -join ', '))" })
Assert-True ($dupes.Count -eq 0) 'no function is defined twice' ($dupes -join ' | ') -KnownBug 'K8'
Complete-Suite
