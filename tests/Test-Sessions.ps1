# Persistence and context accounting.
. (Join-Path $PSScriptRoot 'lib/Harness.ps1')
foreach ($module in Get-GemmaModulePaths) { . $module }

$png = 'QUJD' * 200000
$image = @{ role = 'user'; parts = @(@{ text = 'shot' }, @{ inline_data = @{ mime_type = 'image/png'; data = $png } }) }
$tokens = Get-GemmaTurnEstimatedTokens -Turn $image
Assert-True ($tokens -lt 5000) '800 KB image is not counted as text tokens' "tokens=$tokens"

$script:Contents = New-Object System.Collections.ArrayList
[void]$script:Contents.Add($image)
[void]$script:Contents.Add(@{ role = 'model'; parts = @(@{ text = 'secret thought'; thought = $true; thoughtSignature = 'SIG-MARK' }, @{ text = 'ANSWER-MARK' }); openaiOutputItems = @(@{ type = 'reasoning'; encrypted_content = 'ENC-MARK' }) })
$Contents = $script:Contents
$path = Save-GemmaSessionToDisk -Name 'roundtrip'
$saved = [IO.File]::ReadAllText($path)
[void](Save-Artifact 'session.json' $saved)
Assert-True ($path.StartsWith($script:Sandbox)) 'session is written inside the sandbox HOME' $path
Assert-True ($saved -match 'ANSWER-MARK') 'reply text is persisted'
Assert-True ($saved -notmatch 'SIG-MARK|ENC-MARK' -and $saved.Length -lt 20000) 'no signatures, encrypted reasoning or image bytes on disk' "length=$($saved.Length)"
Assert-True (@(Get-ChildItem -LiteralPath (Split-Path $path) -Filter '*.tmp-*').Count -eq 0) 'atomic write leaves no temp file'
[void]$script:Contents.Add(@{ role = 'user'; parts = @(@{ text = 'SECOND-SAVE-MARK' }) })
$why = ''; try { [void](Save-GemmaSessionToDisk -Name 'roundtrip') } catch { $why = $_.Exception.Message }
Assert-True ([IO.File]::ReadAllText($path) -match 'SECOND-SAVE-MARK') 'saving over an existing session updates the file' $why
$script:Contents = New-Object System.Collections.ArrayList
[void](Resume-GemmaSessionFromDisk -Name 'roundtrip')
Assert-True ($script:Contents.Count -ge 2 -and (ConvertTo-Json $script:Contents -Depth 20) -match 'ANSWER-MARK') 'resume restores the turns' "count=$($script:Contents.Count)"
foreach ($bad in @('../x', '..\x', 'a/b', '..')) {
    $threw = $false; try { [void](Get-GemmaSessionFilePath -Name $bad) } catch { $threw = $true }
    Assert-True $threw "session name '$bad' is rejected"
}
Complete-Suite
