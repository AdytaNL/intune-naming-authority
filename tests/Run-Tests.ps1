# Runs every check: parser (PowerShell 7 and Windows PowerShell 5.1), ASCII-only, function tests
# and client tests. Nothing reaches Azure. Run from PowerShell 7 on Windows:
#   pwsh -File tests/Run-Tests.ps1
param([string]$WorkDir = (Join-Path ([IO.Path]::GetTempPath()) "naming-tests-$PID"))

$root  = Split-Path -Parent $PSScriptRoot
$files = @(Get-ChildItem -Path $root -Recurse -Include *.ps1, *.cs, *.json, *.md | Where-Object { $_.FullName -notmatch '[\\/]\.git[\\/]' })
$fail  = 0

# Parser, PowerShell 7
foreach ($f in $files | Where-Object Extension -eq '.ps1') {
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$errors)
    if ($errors) { $fail++; "PARSE PS7 FAIL $($f.Name): $($errors[0].Message)" }
}
"Parser PowerShell 7: $(@($files | Where-Object Extension -eq '.ps1').Count) files checked"

# Parser, Windows PowerShell 5.1
$ps51 = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
$list = ($files | Where-Object Extension -eq '.ps1' | ForEach-Object { $_.FullName }) -join '|'
$cmd  = "`$n=0; foreach (`$p in '$list'.Split('|')) { `$e=`$null; [void][System.Management.Automation.Language.Parser]::ParseFile(`$p,[ref]`$null,[ref]`$e); if (`$e) { `$n++; 'PARSE PS51 FAIL ' + `$p + ': ' + `$e[0].Message } }; 'Parser Windows PowerShell 5.1 errors: ' + `$n"
$out51 = & $ps51 -NoProfile -Command $cmd
$out51
if ($out51 -match 'FAIL') { $fail++ }

# ASCII only
foreach ($f in $files) {
    $bytes = [IO.File]::ReadAllBytes($f.FullName)
    if (@($bytes | Where-Object { $_ -gt 127 }).Count) { $fail++; "NON-ASCII $($f.FullName)" }
}
"ASCII check: $($files.Count) files checked"

pwsh -NoProfile -File (Join-Path $PSScriptRoot 'Function.Tests.ps1')
if ($LASTEXITCODE) { $fail++ }
pwsh -NoProfile -File (Join-Path $PSScriptRoot 'Client.Tests.ps1') -WorkDir $WorkDir
if ($LASTEXITCODE) { $fail++ }

if ($fail) { "FAILED: $fail check(s)"; exit 1 }
'ALL CHECKS PASSED'
