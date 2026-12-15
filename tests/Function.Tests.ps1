# Function tests: run.ps1 against mocked Graph and managed identity and the local Table emulation.
# Run with PowerShell 7: pwsh -File tests/Function.Tests.ps1
param([int]$Port = 10077)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Harness.ps1') -Port $Port

$script:Results = [System.Collections.Generic.List[object]]::new()
function Test-Case {
    param([string]$Id, [string]$Name, [scriptblock]$Body)
    Reset-Test
    $detail = ''
    try {
        $out = & $Body
        $ok = ($null -ne $out) -and (@($out) -notcontains $false)
        if (-not $ok) { $detail = 'assertion false' }
    }
    catch { $ok = $false; $detail = $_.Exception.Message }
    $script:Results.Add([pscustomobject]@{ Id = $Id; Test = $Name; Result = if ($ok) { 'PASS' } else { 'FAIL' }; Detail = $detail })
}
function Assert-Equal($Actual, $Expected, $What) {
    if ($Actual -cne $Expected) { throw "$What : expected '$Expected', got '$Actual'" }
    $true
}

$ym  = [DateTime]::UtcNow.ToString('yyMM', [Globalization.CultureInfo]::InvariantCulture)
$E1  = '11111111-1111-1111-1111-111111111111'
$E2  = '22222222-2222-2222-2222-222222222222'
$E3  = '33333333-3333-3333-3333-333333333333'
function Req($Serial, $Entra, $Org = 'ABCD', $Prefix = 'NB', $Macs = $null, $Hwid = $null) {
    $b = @{ organization = $Org; devicePrefix = $Prefix; serialNumber = $Serial; entraDeviceId = $Entra }
    if ($Macs) { $b.macAddresses = $Macs }
    if ($Hwid) { $b.hardwareId = $Hwid }
    $b
}

# ---------------------------------------------------------------- reviewer tests, updated
Test-Case 'T1' 'New device, then asks again: same name' {
    $global:GraphDevices = @(New-Dev 'SN-NEW-1' 'DESKTOP-AAA111' -Entra $E1)
    $a = Invoke-Fn (Req 'SN-NEW-1' $E1 'abcd' 'nb')
    $b = Invoke-Fn (Req 'SN-NEW-1' $E1)
    Assert-Equal $a.http 200 'first http'
    Assert-Equal $a.name "NB-ABCD-2612A" 'first name (enrollment 2026-12)'
    Assert-Equal $b.action 'ReuseExistingName' 'second action'
    Assert-Equal $b.name $a.name 'second name'
}

Test-Case 'T2' '10 different new devices at the same time (REST emulation, 30 ms latency): 10 unique names' {
    [TableEmulator]::DelayMs = 30
    $h = Join-Path $PSScriptRoot 'Harness.ps1'; $p = $Port
    $res = 1..10 | ForEach-Object -ThrottleLimit 10 -Parallel {
        . $using:h -Port $using:p
        $e = '{0:D8}-0000-0000-0000-000000000000' -f $_
        $global:GraphDevices = @(New-Dev "SN-PAR-$_" "DESKTOP-PAR$_" -Entra $e)
        $r = Invoke-Fn @{ organization = 'ABCD'; devicePrefix = 'NB'; serialNumber = "SN-PAR-$_"; entraDeviceId = $e }
        "$($r.http) $($r.name)"
    }
    $names = @($res | ForEach-Object { ($_ -split ' ')[1] })
    Assert-Equal (@($res | Where-Object { $_ -like '200 *' }).Count) 10 'http 200 count'
    Assert-Equal (@($names | Sort-Object -Unique).Count) 10 'unique names'
    Assert-Equal (@(Get-Rows NameReservations).Count) 10 'reservations'
    Assert-Equal (@(Get-Rows DeviceNameClaims).Count) 10 'claims'
}

Test-Case 'T3' 'Same device twice at the same time: both get the same name, no 500 (M2)' {
    [TableEmulator]::DelayMs = 30
    $h = Join-Path $PSScriptRoot 'Harness.ps1'; $p = $Port; $e = $E1
    $res = 1..2 | ForEach-Object -ThrottleLimit 2 -Parallel {
        . $using:h -Port $using:p
        $global:GraphDevices = @(New-Dev 'SN-SAME' 'DESKTOP-SAME' -Entra $using:e)
        $r = Invoke-Fn @{ organization = 'ABCD'; devicePrefix = 'NB'; serialNumber = 'SN-SAME'; entraDeviceId = $using:e }
        "$($r.http) $($r.name)"
    }
    Assert-Equal (@($res | Where-Object { $_ -like '200 *' }).Count) 2 'both 200'
    Assert-Equal (@($res | ForEach-Object { ($_ -split ' ')[1] } | Sort-Object -Unique).Count) 1 'one name'
    Assert-Equal (@(Get-Rows DeviceNameClaims).Count) 1 'one claim'
}

Test-Case 'T4' 'Taken-over Intune name is reserved; later devices do not get it (B1)' {
    $global:GraphDevices = @(
        (New-Dev 'SN-OLD-X' "NB-ABCD-${ym}C" -Entra $E1),
        (New-Dev 'SN-N1' 'DESKTOP-N1' (Get-Date).ToUniversalTime().ToString('o') -Entra $E2),
        (New-Dev 'SN-N2' 'DESKTOP-N2' (Get-Date).ToUniversalTime().ToString('o') -Entra $E3))
    $a = Invoke-Fn (Req 'SN-OLD-X' $E1)
    $r = Get-Row NameReservations 'ORG|ABCD' "NB-ABCD-${ym}C"
    $n1 = Invoke-Fn (Req 'SN-N1' $E2); $n2 = Invoke-Fn (Req 'SN-N2' $E3)
    Assert-Equal $a.action 'ReuseIntuneExistingName' 'take-over'
    Assert-Equal $r.DeviceKey 'SERIAL|SN-OLD-X' 'reservation owner'
    Assert-Equal $n1.name "NB-ABCD-${ym}A" 'n1'
    Assert-Equal $n2.name "NB-ABCD-${ym}B" 'n2'
    $n3 = Invoke-Fn (Req 'SN-N1' $E2)
    Assert-Equal $n3.name "NB-ABCD-${ym}A" 'n1 again'
}

Test-Case 'T4b' 'Series from enrollment date skips a name that exists in Intune but not in the register (B2)' {
    $global:GraphDevices = @(
        (New-Dev 'SN-MANUAL' 'NB-ABCD-2603A' '2026-03-02T09:00:00Z'),
        (New-Dev 'SN-Z' 'DESKTOP-Z' '2026-03-10T09:00:00Z' -Entra $E2))
    $r = Invoke-Fn (Req 'SN-Z' $E2)
    Assert-Equal $r.name 'NB-ABCD-2603B' 'name'
    ($r.log -match "NB-ABCD-2603A' is in use in Intune, skipped")
}

Test-Case 'T5' 'Name of 16 characters: error, nothing written (B3)' {
    $global:GraphDevices = @(New-Dev 'SN-LONG' 'DESKTOP-L' -Entra $E1)
    $a = Invoke-Fn (Req 'SN-LONG' $E1 'ABCDEFG')
    Assert-Equal $a.http 500 'http'
    Assert-Equal $a.msg 'Internal error' 'public message'
    Assert-Equal ([TableEmulator]::InsertCalls) 0 'inserts'
}

Test-Case 'T5b' 'Organization of 6: the 27th device (suffix AA, 16 characters) gets an error, nothing written' {
    foreach ($i in 1..26) { [void][TableEmulator]::Store.TryAdd("NameReservations`u{1}ORG|ABCDEF`u{1}NB-ABCDEF-$ym$([char](64 + $i))", '{}') }
    $global:GraphDevices = @(New-Dev 'SN-6' 'DESKTOP-6' (Get-Date).ToUniversalTime().ToString('o') -Entra $E1)
    $r = Invoke-Fn (Req 'SN-6' $E1 'ABCDEF')
    Assert-Equal $r.http 500 'http'
    Assert-Equal ([TableEmulator]::InsertCalls) 26 'only the 26 one-letter candidates tried'
    Assert-Equal (@(Get-Rows DeviceNameClaims).Count) 0 'claims'
}

Test-Case 'T6' 'Bad organization codes and serial numbers: 400, nothing written (B3)' {
    $global:GraphDevices = @(New-Dev 'SN-ORG' 'DESKTOP-O' -Entra $E1)
    $codes = foreach ($o in 'AB/CD', "A'B", 'X{date}', 'A B', 'AB*', 'ABCDEFGHIJK', '') { (Invoke-Fn (Req 'SN-ORG' $E1 $o)).http }
    $s1 = Invoke-Fn (Req 'PF/1234' $E1)
    $s2 = Invoke-Fn (Req ('S' * 2000) $E1)
    $s3 = Invoke-Fn (Req "SN`u{0007}X" $E1)
    Assert-Equal (($codes | Sort-Object -Unique) -join ',') '400' 'org codes'
    Assert-Equal "$($s1.http),$($s2.http),$($s3.http)" '400,400,400' 'serial codes'
    Assert-Equal ([TableEmulator]::InsertCalls + [TableEmulator]::ReadCalls) 0 'storage calls'
}

Test-Case 'T7' 'Series full (702 reserved): 500 SeriesFull with a generic message' {
    $letters = [char[]](65..90)
    foreach ($i in 0..701) {
        $s = if ($i -lt 26) { [string]$letters[$i] } else { "$($letters[[math]::Floor($i / 26) - 1])$($letters[$i % 26])" }
        [void][TableEmulator]::Store.TryAdd("NameReservations`u{1}ORG|ABCD`u{1}NB-ABCD-$ym$s", '{}')
    }
    $global:GraphDevices = @(New-Dev 'SN-FULL' 'DESKTOP-F' (Get-Date).ToUniversalTime().ToString('o') -Entra $E1)
    $r = Invoke-Fn (Req 'SN-FULL' $E1)
    Assert-Equal $r.http 500 'http'
    Assert-Equal $r.code 'SeriesFull' 'code'
    Assert-Equal $r.msg 'Internal error' 'message'
    Assert-Equal ([TableEmulator]::InsertCalls) 702 'inserts'
}

Test-Case 'T8' 'Graph paging over 3 pages, tenant with 1 and with 0 devices' {
    $global:GraphDevices = @(1..5 | ForEach-Object { New-Dev "SN-P$_" "DESKTOP-P$_" -Entra ('{0:D8}-0000-0000-0000-000000000000' -f $_) })
    $a = Invoke-Fn (Req 'SN-P5' '00000005-0000-0000-0000-000000000000')
    $pages = $global:GraphCalls
    Reset-Test
    $global:GraphDevices = @(New-Dev 'SN-ONLY' 'DESKTOP-ONLY' -Entra $E1)
    $b = Invoke-Fn (Req 'SN-ONLY' $E1)
    $env:INTUNE_PAIR_CHECK = 'false'
    $c = Invoke-Fn (Req 'SN-NONE' $null)
    Assert-Equal $pages 3 'pages'
    Assert-Equal "$($a.http) $($b.http) $($c.http)" '200 200 200' 'http'
}

Test-Case 'T8b' 'Graph 429 with Retry-After: waits and succeeds (M8)' {
    $global:GraphDevices = @(New-Dev 'SN-429' 'DESKTOP-429' -Entra $E1)
    $global:GraphFailQueue.Enqueue(429); $global:GraphFailQueue.Enqueue(503)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = Invoke-Fn (Req 'SN-429' $E1)
    Assert-Equal $r.http 200 'http'
    Assert-Equal $global:GraphCalls 3 'graph calls'
    ($sw.Elapsed.TotalSeconds -ge 2)
    ($r.log -match 'Graph returned HTTP 429 \(attempt 1 of 4\), waiting 1 s')
}

Test-Case 'T8c' 'Graph keeps failing: 500 after 4 attempts, nothing reserved, no Graph details to the client' {
    $global:GraphDevices = @(New-Dev 'SN-5XX' 'DESKTOP-5' -Entra $E1)
    1..4 | ForEach-Object { $global:GraphFailQueue.Enqueue(500) }
    $r = Invoke-Fn (Req 'SN-5XX' $E1)
    Assert-Equal $r.http 500 'http'
    Assert-Equal $global:GraphCalls 4 'graph calls'
    Assert-Equal ([TableEmulator]::InsertCalls) 0 'inserts'
    ($r.raw -notmatch 'Graph|HTTP 500')
    ($r.log -match 'Graph GET failed \(HTTP 500\) after 4 attempt')
}

Test-Case 'T9' 'NAME_PATTERN and NAME_DATE_FORMAT variants (B3)' {
    $global:GraphDevices = @(New-Dev 'SN-P' 'DESKTOP-P' '2026-12-05T10:00:00Z' -Entra $E1)
    $out = foreach ($case in @(
            @('{prefix}-{org}-{date}', $null, 500), @('{prefix}{org}{date}{suffix}', $null, 200),
            @('{Prefix}-{org}-{date}{suffix}', $null, 500), @('{prefix}-{serial}-{suffix}', $null, 500),
            @('{prefix}-{org}-{date}{suffix}', 'yy/MM', 500), @('{prefix}-{org}-{date}{suffix}', 'yyyyMMdd', 500),
            @('{prefix}-{org}-{date}{suffix}', 'MMM', 200))) {
        [TableEmulator]::Reset()
        $env:NAME_PATTERN = $case[0]; $env:NAME_DATE_FORMAT = $case[1]
        $r = Invoke-Fn (Req 'SN-P' $E1)
        if ($r.http -ne $case[2]) { throw "$($case[0]) $($case[1]): expected $($case[2]), got $($r.http)" }
        if ($r.http -eq 500 -and [TableEmulator]::InsertCalls -ne 0) { throw "$($case[0]) $($case[1]): wrote to storage" }
        $r.name
    }
    Assert-Equal (($out | Where-Object { $_ }) -join ',') 'NBABCD2612A,NB-ABCD-DecA' 'names'
}

Test-Case 'T10' 'Convention on the full pattern, no -like wildcards (mag 2)' {
    $env:NAME_PATTERN = '{date}{suffix}-{prefix}{org}'
    $global:GraphDevices = @(New-Dev 'SN-D1' 'DESKTOP-7Q2K9LM' '2026-12-05T10:00:00Z' -Entra $E1)
    $a = Invoke-Fn (Req 'SN-D1' $E1)
    Reset-Test
    $global:GraphDevices = @(New-Dev 'SN-W2' 'NB-ABCD-OUDENAAM' '2026-12-05T10:00:00Z' -Entra $E1)
    $b = Invoke-Fn (Req 'SN-W2' $E1)
    Reset-Test
    $global:GraphDevices = @(New-Dev 'SN-W3' 'nb-abcd-2611q' '2026-11-05T10:00:00Z' -Entra $E1)
    $c = Invoke-Fn (Req 'SN-W3' $E1)
    Assert-Equal $a.name '2612A-NBABCD' 'pattern starting with {date}'
    Assert-Equal $b.name 'NB-ABCD-2612A' 'OUDENAAM does not fit'
    Assert-Equal $c.action 'ReuseIntuneExistingName' 'lower case Intune name fits'
}

Test-Case 'T11' 'Time zone setting with invariant culture (mag 1)' {
    $global:GraphDevices = @(New-Dev 'SN-TZ' 'DESKTOP-TZ' '2026-10-31T23:30:00Z' -Entra $E1)
    $utc = (Invoke-Fn (Req 'SN-TZ' $E1)).name
    [TableEmulator]::Reset(); $env:NAME_TIME_ZONE = 'W. Europe Standard Time'
    $win = (Invoke-Fn (Req 'SN-TZ' $E1)).name
    [TableEmulator]::Reset(); $env:NAME_TIME_ZONE = 'Europe/Amsterdam'
    $iana = (Invoke-Fn (Req 'SN-TZ' $E1)).name
    [TableEmulator]::Reset(); $env:NAME_TIME_ZONE = 'Mars/Olympus'
    $bad = Invoke-Fn (Req 'SN-TZ' $E1)
    Assert-Equal $utc 'NB-ABCD-2610A' 'UTC (default)'
    Assert-Equal $win 'NB-ABCD-2611A' 'Windows ID'
    Assert-Equal $iana 'NB-ABCD-2611A' 'IANA ID'
    Assert-Equal $bad.http 500 'invalid time zone'
    Assert-Equal ([TableEmulator]::InsertCalls + [TableEmulator]::ReadCalls) 0 'nothing touched with invalid time zone'
}

Test-Case 'T12' 'MAC key without serial and Entra ID: order of MACs does not matter (M3)' {
    $env:INTUNE_PAIR_CHECK = 'false'
    $a = Invoke-Fn (Req 'Default string' $null -Macs @('AABBCCDDEE01', 'AABBCCDDEE02'))
    $b = Invoke-Fn (Req 'Default string' $null -Macs @('aa-bb-cc-dd-ee-02', 'AABBCCDDEE01'))
    Assert-Equal $a.key 'MAC|AABBCCDDEE01_AABBCCDDEE02' 'key'
    Assert-Equal $b.key $a.key 'same key'
    Assert-Equal $b.name $a.name 'same name'
}

Test-Case 'T13' 'Shared dock MAC: a device with a serial number is never matched on MAC (M4)' {
    $env:INTUNE_PAIR_CHECK = 'false'
    $global:GraphDevices = @(
        (New-Dev 'SN-Y' 'NB-ABCD-2611D' '2026-11-03T09:00:00Z' $null 'DD-DD-DD-00-00-01'),
        (New-Dev 'SN-OTHER' 'DESKTOP-OTHER' '2026-12-02T09:00:00Z' $null 'DD-DD-DD-00-00-01'))
    $a = Invoke-Fn (Req 'SN-NEWX' $null -Macs @('112233445566', 'DDDDDD000001'))
    Assert-Equal $a.name 'NB-ABCD-2612A' 'name (no match: new device)'
    Assert-Equal $a.src 'NewNameCurrentDate' 'source'
}

Test-Case 'T13b' 'Shared dock MAC, no serial, other device owns the name in the register: new name + warning' {
    $env:INTUNE_PAIR_CHECK = 'false'
    [void][TableEmulator]::Store.TryAdd("NameReservations`u{1}ORG|ABCD`u{1}NB-ABCD-2611D", '{"DeviceKey":"SERIAL|SN-Y"}')
    $global:GraphDevices = @(New-Dev 'SN-Y' 'NB-ABCD-2611D' '2026-11-03T09:00:00Z' $null 'DD-DD-DD-00-00-01')
    $r = Invoke-Fn (Req 'To be filled by O.E.M.' $null -Macs @('112233445566', 'DDDDDD000001'))
    Assert-Equal $r.name 'NB-ABCD-2611A' 'new name'
    Assert-Equal $r.warning 'IntuneNameReservedForOtherDevice' 'warning'
}

Test-Case 'T14' 'Key holder with pair check on: wrong or unknown pair gets 503, nothing written (M5)' {
    $global:GraphDevices = @(New-Dev 'SN-VICTIM' 'NB-ABCD-2610F' '2026-10-01T09:00:00Z' -Entra $E1)
    $a = Invoke-Fn (Req 'SN-VICTIM' $E2)             # serial known, Entra ID guessed
    $b = Invoke-Fn (Req 'SN-FUTURE' $E3 -Prefix 'DT') # device not delivered yet
    $c = Invoke-Fn (Req $null $E1)                    # Entra ID known, serial left out
    Assert-Equal "$($a.http) $($b.http) $($c.http)" '503 503 503' 'http'
    Assert-Equal $a.headers['Retry-After'] '30' 'Retry-After'
    Assert-Equal ([TableEmulator]::InsertCalls) 0 'inserts'
}

Test-Case 'T14b' 'Pair check off: the same requests are answered (documented in README)' {
    $env:INTUNE_PAIR_CHECK = 'false'
    $global:GraphDevices = @(New-Dev 'SN-VICTIM' 'NB-ABCD-2610F' '2026-10-01T09:00:00Z' -Entra $E1)
    $a = Invoke-Fn (Req 'SN-VICTIM' $null)
    Assert-Equal $a.name 'NB-ABCD-2610F' 'name of the other device'
}

Test-Case 'T15' 'Missing body, text body, unknown prefix, missing Entra ID' {
    $global:LastResponse = $null
    & (Join-Path $RepoRoot 'function/RenameComputer/run.ps1') -Request ([pscustomobject]@{ Body = $null }) -TriggerMetadata $null 6> $null
    $a = $global:LastResponse.StatusCode
    & (Join-Path $RepoRoot 'function/RenameComputer/run.ps1') -Request ([pscustomobject]@{ Body = 'nonsense' }) -TriggerMetadata $null 6> $null
    $b = $global:LastResponse.StatusCode
    $c = (Invoke-Fn (Req 'SN-1' $E1 -Prefix 'XX')).http
    $d = (Invoke-Fn (Req 'SN-1' $null)).http
    Assert-Equal "$a $b $c $d" '400 400 400 400' 'http'
}

# ---------------------------------------------------------------- new tests per decision
Test-Case 'N1' 'Take-over: 409 from another device -> log line and a new name (B1)' {
    [void][TableEmulator]::Store.TryAdd("NameReservations`u{1}ORG|ABCD`u{1}NB-ABCD-2611C", '{"DeviceKey":"ENTRA|99999999-9999-9999-9999-999999999999"}')
    $global:GraphDevices = @(New-Dev 'SN-DUP' 'NB-ABCD-2611C' '2026-11-20T09:00:00Z' -Entra $E1)
    $r = Invoke-Fn (Req 'SN-DUP' $E1)
    Assert-Equal $r.name 'NB-ABCD-2611A' 'new name from enrollment date'
    Assert-Equal $r.warning 'IntuneNameReservedForOtherDevice' 'warning'
    ($r.log -match "Intune name 'NB-ABCD-2611C' is reserved for ENTRA\|9999")
}

Test-Case 'N1b' 'Take-over: 409 from the same device (earlier serial key) -> keeps the name (B1)' {
    [void][TableEmulator]::Store.TryAdd("NameReservations`u{1}ORG|ABCD`u{1}NB-ABCD-2611C", '{"DeviceKey":"SERIAL|SN-SAME"}')
    $global:GraphDevices = @(New-Dev 'SN-SAME' 'NB-ABCD-2611C' '2026-11-20T09:00:00Z' -Entra $E1)
    $r = Invoke-Fn (Req 'SN-SAME' $E1)
    Assert-Equal $r.action 'ReuseIntuneExistingName' 'action'
    Assert-Equal $r.name 'NB-ABCD-2611C' 'name'
}

Test-Case 'N2' 'Candidate in the Intune list (other case) is skipped (B2)' {
    $global:GraphDevices = @(
        (New-Dev 'SN-A' "nb-abcd-${ym}a"),
        (New-Dev 'SN-B' "NB-ABCD-${ym}B"),
        (New-Dev 'SN-NEW' 'DESKTOP-NEW' (Get-Date).ToUniversalTime().ToString('o') -Entra $E1))
    $r = Invoke-Fn (Req 'SN-NEW' $E1)
    Assert-Equal $r.name "NB-ABCD-${ym}C" 'name'
    Assert-Equal ([TableEmulator]::InsertCalls) 2 'inserts (1 reservation + 1 claim)'
}

Test-Case 'N3' 'Digits plus suffix is a valid name; an all-digit Intune name is not taken over (B3)' {
    $global:GraphDevices = @(New-Dev 'SN-D' 'DESKTOP-D' -Entra $E1)
    $env:NAME_PATTERN = '{org}{date}{suffix}'
    $r = Invoke-Fn (Req 'SN-D' $E1 '1234')
    Assert-Equal $r.http 200 'digits plus suffix letter is allowed'
    Reset-Test
    $global:GraphDevices = @(New-Dev 'SN-D' '123456' -Entra $E1)
    $env:NAME_PATTERN = '{date}{suffix}'
    $s = Invoke-Fn (Req 'SN-D' $E1)
    Assert-Equal $s.name '2612A' 'all-digit Intune name not taken over'
}

Test-Case 'N4' 'Stable key: serial before Entra ID before MAC; MAC order irrelevant (M3)' {
    $global:GraphDevices = @(New-Dev 'SN-K' 'DESKTOP-K' -Entra $E1)
    $a = Invoke-Fn (Req 'SN-K' $E1 -Macs @('AABBCCDDEE02', 'AABBCCDDEE01'))
    $b = Invoke-Fn (Req 'SN-K' $E1.ToUpperInvariant() -Macs @('AABBCCDDEE01'))
    Assert-Equal $a.key 'SERIAL|SN-K' 'key'
    Assert-Equal $b.name $a.name 'same name'
    $env:INTUNE_PAIR_CHECK = 'false'
    $c = Invoke-Fn (Req 'Default string' $E2 -Macs @('AABBCCDDEE01'))
    Assert-Equal $c.key "ENTRA|$E2" 'Entra ID when there is no usable serial'
    $d = Invoke-Fn (Req 'Default string' $null -Macs @('AABBCCDDEE01'))
    Assert-Equal $d.key 'MAC|AABBCCDDEE01' 'MAC last'
}

Test-Case 'N5' 'Pair check: on with matching pair, on without serial for a device without serial, off without Entra ID (M5)' {
    $global:GraphDevices = @(
        (New-Dev 'SN-OK' 'DESKTOP-OK' -Entra $E1),
        (New-Dev 'To be filled by O.E.M.' 'DESKTOP-WB' -Entra $E2))
    $a = Invoke-Fn (Req 'SN-OK' $E1)
    $b = Invoke-Fn (Req 'To be filled by O.E.M.' $E2)
    $env:INTUNE_PAIR_CHECK = 'false'
    $c = Invoke-Fn (Req 'SN-OK2' $null)
    Assert-Equal "$($a.http) $($b.http) $($c.http)" '200 200 200' 'http'
}

Test-Case 'N5b' 'Pair check: Intune stores serial numbers without spaces (Default string -> Defaultstring)' {
    $global:GraphDevices = @(
        (New-Dev 'Defaultstring' 'DESKTOP-DS' -Entra $E1),
        (New-Dev 'SN12345' 'DESKTOP-SP' -Entra $E2))
    $a = Invoke-Fn (Req 'Default string' $E1)
    $b = Invoke-Fn (Req 'SN 12345' $E2)
    Assert-Equal "$($a.http) $($b.http)" '200 200' 'http'
}

Test-Case 'N5c' 'Two devices both reporting Default string get their own name' {
    $global:GraphDevices = @(
        (New-Dev 'Defaultstring' 'DESKTOP-ONE' -Entra $E1),
        (New-Dev 'Defaultstring' 'DESKTOP-TWO' -Entra $E2))
    $a = Invoke-Fn (Req 'Default string' $E1 -Macs @('AABBCCDDEE01'))
    $b = Invoke-Fn (Req 'Default string' $E2 -Macs @('AABBCCDDEE02'))
    $a2 = Invoke-Fn (Req 'Default string' $E1 -Macs @('AABBCCDDEE01'))
    Assert-Equal "$($a.http) $($b.http)" '200 200' 'http'
    Assert-Equal ($a.name -ne $b.name) $true "different names ($($a.name), $($b.name))"
    Assert-Equal $a2.name $a.name 'first device asks again: same name'
}

$U1 = '4C4C4544-0042-3510-8051-B7C04F473332'
Test-Case 'N5d' 'Default string with a hardware ID: same name after a wipe (new Entra ID)' {
    $global:GraphDevices = @(New-Dev 'Defaultstring' 'DESKTOP-ONE' '2026-12-15T09:00:00Z' -Entra $E1)
    $a = Invoke-Fn (Req 'Default string' $E1 -Hwid $U1)
    # After the wipe the old record is gone; the device enrolls again with a new Entra ID.
    $global:GraphDevices = @(New-Dev 'Defaultstring' 'DESKTOP-AFTERWIPE' '2026-12-20T09:00:00Z' -Entra $E2)
    $b = Invoke-Fn (Req 'Default string' $E2 -Hwid $U1)
    Assert-Equal $a.key "HWID|$($U1.ToLowerInvariant())" 'key'
    Assert-Equal $b.name $a.name 'name after wipe'
    Assert-Equal $b.action 'ReuseExistingName' 'action'
}

Test-Case 'N5e' 'Two enrolled devices with the same hardware ID get their own name' {
    $global:GraphDevices = @(
        (New-Dev 'Defaultstring' 'DESKTOP-ONE' -Entra $E1),
        (New-Dev 'Defaultstring' 'DESKTOP-TWO' -Entra $E2))
    $a  = Invoke-Fn (Req 'Default string' $E1 -Hwid $U1)
    $b  = Invoke-Fn (Req 'Default string' $E2 -Hwid $U1)
    $b2 = Invoke-Fn (Req 'Default string' $E2 -Hwid $U1)
    $a2 = Invoke-Fn (Req 'Default string' $E1 -Hwid $U1)
    Assert-Equal ($a.name -ne $b.name) $true "different names ($($a.name), $($b.name))"
    Assert-Equal $b.key "ENTRA|$E2" 'second device key'
    Assert-Equal $b2.name $b.name 'second device asks again'
    Assert-Equal $a2.name $a.name 'first device asks again'
}

Test-Case 'N5f' 'Claim written before the hardware ID was sent is copied under the hardware ID and survives a wipe' {
    [void][TableEmulator]::Store.TryAdd("DeviceNameClaims`u{1}ORG|ABCD`u{1}ENTRA|$E1",
        (@{ PartitionKey = 'ORG|ABCD'; RowKey = "ENTRA|$E1"; ClaimedName = 'NB-ABCD-2612A'; SerialNumber = ''; EntraDeviceId = $E1 } | ConvertTo-Json -Compress))
    $global:GraphDevices = @(New-Dev 'Defaultstring' 'NB-ABCD-2612A' -Entra $E1)
    $a = Invoke-Fn (Req 'Default string' $E1 -Hwid $U1)
    $global:GraphDevices = @(New-Dev 'Defaultstring' 'DESKTOP-AFTERWIPE' -Entra $E2)
    $b = Invoke-Fn (Req 'Default string' $E2 -Hwid $U1)
    Assert-Equal $a.name 'NB-ABCD-2612A' 'existing name'
    Assert-Equal $b.name 'NB-ABCD-2612A' 'name after wipe'
}

Test-Case 'N5g' 'Placeholder hardware ID is ignored; a usable serial number keeps the serial key' {
    $global:GraphDevices = @(
        (New-Dev 'Defaultstring' 'DESKTOP-ONE' -Entra $E1),
        (New-Dev 'SN-HW-1' 'DESKTOP-TWO' -Entra $E2))
    $a = Invoke-Fn (Req 'Default string' $E1 -Hwid '03000200-0400-0500-0006-000700080009')
    $b = Invoke-Fn (Req 'SN-HW-1' $E2 -Hwid $U1)
    Assert-Equal $a.key "ENTRA|$E1" 'placeholder ignored'
    Assert-Equal $b.key 'SERIAL|SN-HW-1' 'serial first'
}

Test-Case 'N6' 'Pair check: existing claim is not handed out for another serial number (M5)' {
    $global:GraphDevices = @(New-Dev 'SN-REAL' 'DESKTOP-R' -Entra $E1)
    $a = Invoke-Fn (Req 'SN-REAL' $E1)
    $b = Invoke-Fn (Req 'SN-FAKE' $E1)
    Assert-Equal $a.http 200 'real'
    Assert-Equal $b.http 503 'other serial'
}

Test-Case 'N7' 'Storage error: generic message to the client, detail only in the log (mag 4)' {
    $global:GraphDevices = @(New-Dev 'SN-S' 'DESKTOP-S' -Entra $E1)
    [TableEmulator]::FailNext = 1
    $r = Invoke-Fn (Req 'SN-S' $E1)
    Assert-Equal $r.http 500 'http'
    Assert-Equal $r.msg 'Internal error' 'message'
    ($r.raw -notmatch 'Storage|HTTP|table')
    ($r.log -match 'Storage read from DeviceNameClaims failed \(HTTP 500\)')
}

Test-Case 'N8' 'Several Intune devices with the same serial: warning in the log (mag 6)' {
    $env:INTUNE_PAIR_CHECK = 'false'
    $global:GraphDevices = @((New-Dev 'SN-TWICE' 'DESKTOP-1'), (New-Dev 'SN-TWICE' 'DESKTOP-2'))
    $r = Invoke-Fn (Req 'SN-TWICE' $null)
    Assert-Equal $r.warning 'MultipleIntuneEnrollments' 'warning'
    ($r.log -match "2 Intune devices have serial 'SN-TWICE'")
}

Test-Case 'N9' 'Storage only with a managed identity token (no account key) (M7)' {
    $global:GraphDevices = @(New-Dev 'SN-T' 'DESKTOP-T' -Entra $E1)
    $r = Invoke-Fn (Req 'SN-T' $E1)
    Assert-Equal $r.http 200 'http'
    Assert-Equal ($global:TokenResources -join ',') 'https://storage.azure.com/,https://graph.microsoft.com/' 'token resources'
    $code = Get-Content -Raw (Join-Path $RepoRoot 'function/shared/Storage.ps1'), (Join-Path $RepoRoot 'function/RenameComputer/run.ps1')
    ($code -notmatch 'AccountKey|ConnectionString|SharedKey|Add-Type')
}

Test-Case 'N10' 'Unsafe correlation ID from the client is replaced' {
    $global:GraphDevices = @(New-Dev 'SN-C' 'DESKTOP-C' -Entra $E1)
    $b = Req 'SN-C' $E1; $b.correlationId = "abc`nFAKE LOG LINE"
    $r = Invoke-Fn $b
    ($r.raw -notmatch 'FAKE') -and ($r.log -notmatch 'FAKE LOG')
}

Test-Case 'N11' 'Reset device (new Entra ID, same serial number) gets the same name' {
    $global:GraphDevices = @(New-Dev 'SN-RESET' 'DESKTOP-FIRST' '2026-11-10T09:00:00Z' -Entra $E1)
    $a = Invoke-Fn (Req 'SN-RESET' $E1)
    # After the reset: old record with the new name, new enrollment with a new Entra ID.
    $global:GraphDevices = @(
        (New-Dev 'SN-RESET' $a.name '2026-11-10T09:00:00Z' -Entra $E1),
        (New-Dev 'SN-RESET' 'DESKTOP-AFTERRESET' '2026-12-12T09:00:00Z' -Entra $E2))
    $inserts = [TableEmulator]::InsertCalls
    $b = Invoke-Fn (Req 'SN-RESET' $E2)
    Assert-Equal $a.name 'NB-ABCD-2611A' 'first name'
    Assert-Equal $b.name $a.name 'name after reset'
    Assert-Equal $b.action 'ReuseExistingName' 'action'
    Assert-Equal ([TableEmulator]::InsertCalls) $inserts 'nothing new written'
    $global:GraphCalls -ge 1
}

Test-Case 'N12' 'Claim under an old key (ENTRA|) is found; a fake serial still goes through the pair check' {
    [void][TableEmulator]::Store.TryAdd("DeviceNameClaims`u{1}ORG|ABCD`u{1}ENTRA|$E1",
        (@{ PartitionKey = 'ORG|ABCD'; RowKey = "ENTRA|$E1"; ClaimedName = 'NB-ABCD-2611Z'; SerialNumber = 'SN-OLDKEY'; EntraDeviceId = $E1 } | ConvertTo-Json -Compress))
    $global:GraphDevices = @(New-Dev 'SN-OLDKEY' 'NB-ABCD-2611Z' '2026-11-10T09:00:00Z' -Entra $E1)
    $a = Invoke-Fn (Req 'SN-OLDKEY' $E1)
    $graphAfterA = $global:GraphCalls
    $b = Invoke-Fn (Req 'SN-FAKE' $E1)
    Assert-Equal $a.name 'NB-ABCD-2611Z' 'name from the old claim'
    Assert-Equal $a.key "ENTRA|$E1" 'found under'
    Assert-Equal $graphAfterA 0 'no Graph call when serial and Entra ID equal the claim'
    Assert-Equal $b.http 503 'fake serial with a known Entra ID'
}

$script:Results | Format-Table -AutoSize -Wrap | Out-String -Width 220
$failed = @($script:Results | Where-Object Result -ne 'PASS').Count
"Function tests: $($script:Results.Count - $failed) passed, $failed failed"
if ($failed) { exit 1 }
