# Parses every *.ps1 under the gemma root (excluding backups/) with the
# current runtime's parser. Run under Windows PowerShell 5.1 AND pwsh 7+.
$ErrorActionPreference = 'Continue'
$root = (Get-Item $PSScriptRoot).Parent.FullName
$files = @(Get-ChildItem -LiteralPath $root -Recurse -Filter '*.ps1' -File | Where-Object { $_.FullName -notmatch '[\\/]backups[\\/]' })
$failures = 0
foreach ($file in $files) {
    $tokens = $null; $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
    if ($null -ne $errors -and @($errors).Count -gt 0) {
        $failures++
        Write-Output ("FAIL {0}" -f $file.FullName)
        foreach ($err in @($errors)) { Write-Output ("  line {0}: {1}" -f $err.Extent.StartLineNumber, $err.Message) }
    }
}
Write-Output ("Parsed {0} files, {1} failures (PS {2})" -f $files.Count, $failures, $PSVersionTable.PSVersion)
if ($failures -gt 0) { exit 1 }
exit 0
