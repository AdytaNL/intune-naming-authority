# Client tests for client/Set-ComputerName.ps1.
# Part A runs the client in this PowerShell 7 process with mocks (nothing is renamed).
# Part B runs it as a real Windows PowerShell 5.1 and PowerShell 7 process against the scripted
# stand-in on localhost; only error answers are used there, so Rename-Computer is never reached.
# The client reads serial, MACs, chassis and dsregcmd of this machine in part B (read only).
param(
    [int]$Port = 10078,
    [string]$WorkDir = (Join-Path ([IO.Path]::GetTempPath()) "naming-client-tests-$PID")
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Harness.ps1') -Port $Port
$client = Join-Path (Split-Path -Parent $PSScriptRoot) 'client/Set-ComputerName.ps1'
New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null

function New-ClientCopy {
    param([string]$Url, [int]$MaxRetries = 5, [int]$RetryDelay = 30)
    $text = Get-Content -Raw $client
    $text = $text -replace "(?m)^\`$Organization\s*=.*$", "`$Organization       = 'ABCD'"
    $text = $text -replace "(?m)^\`$NamingAuthorityUrl\s*=.*$", "`$NamingAuthorityUrl = '$Url'"
    $text = $text -replace "(?m)^\`$FunctionKey\s*=.*$", "`$FunctionKey        = 'test-key'"
    $text = $text -replace "(?m)^\`$MaxRetries\s*=.*$", "`$MaxRetries         = $MaxRetries"
    $text = $text -replace "(?m)^\`$RetryDelay\s*=.*$", "`$RetryDelay         = $RetryDelay"
    $dir = Join-Path $WorkDir ([guid]::NewGuid().Guid.Substring(0, 8))
    New-Item -ItemType Directory -Path $dir | Out-Null
    $path = Join-Path $dir 'Set-ComputerName.ps1'
    [IO.File]::WriteAllText($path, $text, [Text.UTF8Encoding]::new($false))
    $path
}

$script:Results = [System.Collections.Generic.List[object]]::new()
function Add-Result($Id, $Name, [bool]$Ok, $Detail = '') {
    $script:Results.Add([pscustomobject]@{ Id = $Id; Test = $Name; Result = if ($Ok) { 'PASS' } else { 'FAIL' }; Detail = $Detail })
}

# ------------------------------------------------------------------ part A: mocks
$copy = New-ClientCopy -Url 'https://func.test.invalid/api/RenameComputer'
$logFile = Join-Path $WorkDir 'Microsoft\IntuneManagementExtension\Logs\Set-ComputerName.log'

function global:Rename-Computer { param($NewName, [switch]$Force, $ErrorAction) $global:Renamed += $NewName; $global:Pending = $NewName }
function global:Get-ItemPropertyValue { param($Path, $Name, $ErrorAction) $global:Pending }
function global:Start-Sleep { param($Seconds) $global:Slept += $Seconds }
function global:Get-NetAdapter { param([switch]$Physical, $ErrorAction)
    $global:PhysicalUsed = $Physical.IsPresent
    @([pscustomobject]@{ MacAddress = 'AA-BB-CC-DD-EE-02' }, [pscustomobject]@{ MacAddress = 'AA-BB-CC-DD-EE-01' }) }
function global:Get-CimInstance { param($ClassName, $ErrorAction)
    if ($ClassName -eq 'Win32_BIOS') { [pscustomobject]@{ SerialNumber = ' SN-TEST-1 ' } } else { [pscustomobject]@{ ChassisTypes = @(10) } } }
function global:dsregcmd.exe { if ($global:DsregEmpty) { @() } else { @('   DeviceId : 11111111-1111-1111-1111-111111111111') } }
function global:Get-ChildItem { param($Path, $ErrorAction) [pscustomobject]@{ PSChildName = 'ABCDEF0123' } }
function global:Get-Item { param($Path, $ErrorAction) [pscustomobject]@{ Subject = 'CN=22222222-2222-2222-2222-222222222222' } }
function global:Invoke-RestMethod {
    param($Method, $Uri, $Headers, $Body, $TimeoutSec, $ErrorAction, $ContentType)
    $global:Calls += [pscustomobject]@{ Body = $Body; TimeoutSec = $TimeoutSec; Key = $Headers['x-functions-key'] }
    $next = $global:Script.Dequeue()
    if ($next -is [int]) {
        $ex = New-HttpError -Status $next
        $er = [System.Management.Automation.ErrorRecord]::new($ex, 'WebCmdletWebResponseException', 'InvalidOperation', $null)
        $er.ErrorDetails = [System.Management.Automation.ErrorDetails]::new("{`"status`":`"Error`",`"code`":`"Test$next`"}")
        throw $er
    }
    $next
}

$ok = [pscustomobject]@{ status = 'Success'; action = 'AssignNewName'; computerName = 'NB-ABCD-2612A'; deviceKey = 'ENTRA|x' }
function Invoke-Client {
    param([object[]]$Answers, [string]$Pending = $env:COMPUTERNAME, [switch]$DsregEmpty)
    $global:Script = [System.Collections.Queue]::new(); foreach ($a in $Answers) { $global:Script.Enqueue($a) }
    $global:Renamed = @(); $global:Slept = @(); $global:Calls = @(); $global:Pending = $Pending; $global:DsregEmpty = $DsregEmpty.IsPresent
    Remove-Item $logFile -ErrorAction SilentlyContinue
    $saved = $env:LOCALAPPDATA; $env:LOCALAPPDATA = $WorkDir
    try { & $copy *> $null; $code = $LASTEXITCODE } finally { $env:LOCALAPPDATA = $saved }
    [pscustomobject]@{ Exit = $code; Renamed = $global:Renamed; Slept = $global:Slept; Calls = $global:Calls; Log = (Get-Content -Raw $logFile -ErrorAction SilentlyContinue) }
}

$r = Invoke-Client @($ok)
$sent = $r.Calls[0].Body | ConvertFrom-Json
Add-Result 'C1' 'Name returned: staged with Rename-Computer, exit 0' ($r.Exit -eq 0 -and ($r.Renamed -join ',') -eq 'NB-ABCD-2612A') "exit $($r.Exit) renamed $($r.Renamed)"
Add-Result 'C2' 'Request carries entraDeviceId (M5), physical MACs sorted (M3), timeout (M1)' (
    $sent.entraDeviceId -eq '11111111-1111-1111-1111-111111111111' -and ($sent.macAddresses -join ',') -eq 'AABBCCDDEE01,AABBCCDDEE02' -and
    $global:PhysicalUsed -and $r.Calls[0].TimeoutSec -eq 240 -and $sent.serialNumber -eq 'SN-TEST-1') ($r.Calls[0].Body)

$r = Invoke-Client @($ok) -DsregEmpty
Add-Result 'C3' 'dsregcmd without DeviceId: Entra ID from the join certificate' ((($r.Calls[0].Body | ConvertFrom-Json).entraDeviceId) -eq '22222222-2222-2222-2222-222222222222')

$r = Invoke-Client @([pscustomobject]@{ status = 'Success'; action = 'AssignNewName'; computerName = 'NB-ABCDEFG-2612A' })
Add-Result 'C4' 'Name longer than 15: exit 1, no rename' ($r.Exit -eq 1 -and $r.Renamed.Count -eq 0)

$r = Invoke-Client @([pscustomobject]@{ status = 'Success'; action = 'AssignNewName'; computerName = "NB-ABCD-2612A`n" })
Add-Result 'C5' 'Name with trailing newline refused (\z, mag 5)' ($r.Exit -eq 1 -and $r.Renamed.Count -eq 0)

$r = Invoke-Client @(400)
Add-Result 'C6' '400: no retry, ErrorDetails body logged, exit 1 (M1)' (
    $r.Exit -eq 1 -and $r.Calls.Count -eq 1 -and $r.Slept.Count -eq 0 -and $r.Log -match 'HTTP 400 - request rejected, no retry. Body: .*Test400') "calls $($r.Calls.Count)"

$r = Invoke-Client @(500, 503, $ok)
Add-Result 'C7' '500, 503, then 200: 3 attempts, 2 waits of RetryDelay, renamed (M1)' (
    $r.Exit -eq 0 -and $r.Calls.Count -eq 3 -and ($r.Slept -join ',') -eq '30,30' -and $r.Log -match 'Response body: .*Test503') "calls $($r.Calls.Count) slept $($r.Slept)"

$r = Invoke-Client @(429, 408, $ok)
Add-Result 'C8' '429 and 408 are retried (M1)' ($r.Exit -eq 0 -and $r.Calls.Count -eq 3)

$r = Invoke-Client @(503, 503, 503, 503, 503)
Add-Result 'C9' 'Function unreachable for all attempts: 5 attempts, no rename, exit 1 (M1)' (
    $r.Exit -eq 1 -and $r.Calls.Count -eq 5 -and $r.Slept.Count -eq 4 -and $r.Renamed.Count -eq 0 -and $r.Log -match 'not reached after 5 attempt') "calls $($r.Calls.Count)"

$r = Invoke-Client @($ok) -Pending $env:COMPUTERNAME
$noWarn = $r.Log -notmatch 'different pending'
$r = Invoke-Client @($ok) -Pending 'OTHER-NAME'
Add-Result 'C10' 'Pending-name warning only when the pending name differs from the current name (mag 5)' ($noWarn -and $r.Log -match 'different pending')

$r = Invoke-Client @([pscustomobject]@{ status = 'Error'; action = 'Error'; computerName = 'NB-ABCD-2612A'; message = 'x' })
Add-Result 'C11' 'status Error in a 200 answer: exit 1, no rename' ($r.Exit -eq 1 -and $r.Renamed.Count -eq 0)

$saved = $env:LOCALAPPDATA; $env:LOCALAPPDATA = $WorkDir
& $client *> $null; $code = $LASTEXITCODE; $env:LOCALAPPDATA = $saved
Add-Result 'C12' 'Placeholders left in Settings: exit 1' ($code -eq 1)

foreach ($f in 'Rename-Computer', 'Get-ItemPropertyValue', 'Start-Sleep', 'Get-NetAdapter', 'Get-CimInstance', 'dsregcmd.exe', 'Get-ChildItem', 'Get-Item', 'Invoke-RestMethod') {
    Remove-Item "function:global:$f" -ErrorAction SilentlyContinue
}

# ------------------------------------------------------------------ part B: real processes
$hosts = @(
    @('PS51', (Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe')),
    @('PS7', (Get-Process -Id $PID).Path))
foreach ($h in $hosts) {
    foreach ($case in @(
            @('400', @('400||{"status":"Error","code":"InvalidRequest","message":"organization must be 1 to 10 letters or digits"}'), 1, 'request rejected, no retry. Body: .*organization must be'),
            @('503x3', @('503|30|{"status":"Error","code":"DeviceNotInIntune"}', '503|30|{"status":"Error","code":"DeviceNotInIntune"}', '503|30|{"status":"Error","code":"DeviceNotInIntune"}'), 3, 'not reached after 3 attempt'),
            @('429,400', @('429|1|{"status":"Error"}', '400||{"status":"Error","code":"InvalidRequest"}'), 2, 'HTTP 400 - request rejected'))) {
        [TableEmulator]::Reset()
        foreach ($s in $case[1]) { [TableEmulator]::FnScript.Enqueue($s) }
        $copyB = New-ClientCopy -Url "http://localhost:$Port/fn/RenameComputer" -MaxRetries 3 -RetryDelay 1
        $lad = Split-Path -Parent $copyB
        $p = Start-Process -FilePath $h[1] -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$copyB`"") `
            -Environment @{ LOCALAPPDATA = $lad } -PassThru -WindowStyle Hidden
        if (-not $p.WaitForExit(120000)) { $p.Kill(); Add-Result "R-$($h[0])-$($case[0])" 'timeout' $false; continue }
        $log = Get-Content -Raw (Join-Path $lad 'Microsoft\IntuneManagementExtension\Logs\Set-ComputerName.log') -ErrorAction SilentlyContinue
        $okB = $p.ExitCode -eq 1 -and [TableEmulator]::FnCalls -eq $case[2] -and $log -match $case[3]
        Add-Result "R-$($h[0])-$($case[0])" "$($h[0]) real HTTP: $($case[0]) -> $($case[2]) call(s), exit 1" $okB "exit $($p.ExitCode) calls $([TableEmulator]::FnCalls)"
    }
}

$script:Results | Format-Table -AutoSize -Wrap | Out-String -Width 220
$failed = @($script:Results | Where-Object Result -ne 'PASS').Count
"Client tests: $($script:Results.Count - $failed) passed, $failed failed"
if ($failed) { exit 1 }
