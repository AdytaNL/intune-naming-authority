using namespace System.Net

param(
    $Request,
    $TriggerMetadata
)

. "$PSScriptRoot/../shared/Storage.ps1"
. "$PSScriptRoot/../shared/Graph.ps1"

# =========================
# Settings (app settings)
# =========================
# NAME_PATTERN          Tokens: {prefix} device type, {org} organization code,
#                       {date} date part, {suffix} sequence letters (A..Z, AA..ZZ).
#                       Default: {prefix}-{org}-{date}{suffix}  ->  NB-ABCD-2610A
# NAME_DATE_FORMAT      .NET date format for {date}, invariant culture. Default: yyMM
# NAME_DEVICE_PREFIXES  Comma-separated list of accepted device prefixes. Default: DT,NB
# NAME_TIME_ZONE        Time zone for {date} (Windows or IANA ID). Default: UTC
# INTUNE_PAIR_CHECK     true: issue a name only when the serial number and the Entra device ID
#                       of the request belong to one device in Intune. Default: true
# NAMING_STORAGE_ACCOUNT_NAME  Storage Account with the two tables (required)
$NamePattern    = if ($env:NAME_PATTERN)     { $env:NAME_PATTERN }     else { '{prefix}-{org}-{date}{suffix}' }
$NameDateFormat = if ($env:NAME_DATE_FORMAT) { $env:NAME_DATE_FORMAT } else { 'yyMM' }
$DevicePrefixes = if ($env:NAME_DEVICE_PREFIXES) {
    @($env:NAME_DEVICE_PREFIXES -split ',' | ForEach-Object { $_.Trim().ToUpperInvariant() } | Where-Object { $_ })
} else {
    @('DT', 'NB')
}
$TimeZoneId      = if ($env:NAME_TIME_ZONE) { $env:NAME_TIME_ZONE } else { 'UTC' }
$RequireIntunePair = -not ($env:INTUNE_PAIR_CHECK -and $env:INTUNE_PAIR_CHECK.Trim() -in @('false', '0', 'no', 'off'))

$ClaimsTable       = 'DeviceNameClaims'
$ReservationsTable = 'NameReservations'

# Graph retries on 429 and 5xx. Worst case 3 waits of 30 s, well inside the 230-second HTTP limit.
$GraphMaxAttempts        = 4
$GraphDefaultWaitSeconds = 10
$GraphMaxWaitSeconds     = 30

# Retry-After sent to the client when the device is not (yet) in the Intune list.
$NotInIntuneRetryAfterSeconds = 30

$KnownTokens       = @('{prefix}', '{org}', '{date}', '{suffix}')
$ComputerNameRegex = '^[A-Za-z0-9-]{1,15}$'
$OrganizationRegex = '^[A-Z0-9]{1,10}$'
$MaxSerialLength   = 128

$BadSerials = @(
    'default string', 'system serial number', 'to be filled by o.e.m.', 'to be filled by oem',
    'notapplicable', 'not applicable', 'not specified', 'none', 'n/a', 'na', '0', 'unknown',
    'invalid', 'oem'
)
# SMBIOS UUIDs that boards without a real UUID report; these do not tell devices apart.
$BadHardwareIds = @(
    '00000000-0000-0000-0000-000000000000', 'ffffffff-ffff-ffff-ffff-ffffffffffff',
    '03000200-0400-0500-0006-000700080009'
)

# =========================
# Logging and responses
# =========================
function Write-LogLine {
    param(
        [string]$Level,
        [string]$Message,
        [string]$CorrelationId = ''
    )
    $ts = [DateTime]::UtcNow.ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
    Write-Host "$ts UTC [$Level] [$CorrelationId] $Message"
}

function Send-Response {
    param(
        [int]$StatusCode,
        [hashtable]$Body,
        [hashtable]$ExtraHeaders = @{}
    )
    $headers = @{ 'Content-Type' = 'application/json' }
    foreach ($k in $ExtraHeaders.Keys) { $headers[$k] = $ExtraHeaders[$k] }
    Push-OutputBinding -Name Response -Value ([HttpResponseContext]@{
        StatusCode = $StatusCode
        Headers    = $headers
        Body       = ($Body | ConvertTo-Json -Compress -Depth 5)
    })
}

# $Message goes to the client; $Detail (storage, Graph, configuration) only to the log.
function Send-Error {
    param(
        [int]$StatusCode,
        [string]$Code,
        [string]$Message,
        [string]$Detail = '',
        [string]$CorrelationId = '',
        [hashtable]$ExtraHeaders = @{}
    )
    $level = if ($StatusCode -ge 500) { 'ERROR' } else { 'WARNING' }
    Write-LogLine $level ("$Code $Message $Detail".Trim()) $CorrelationId
    Send-Response -StatusCode $StatusCode -ExtraHeaders $ExtraHeaders -Body @{
        status        = 'Error'
        action        = 'Error'
        code          = $Code
        message       = $Message
        correlationId = $CorrelationId
    }
}

# =========================
# Names
# =========================
function Get-Suffix {
    param([int]$Index)
    $letters = [char[]](65..90)
    if ($Index -lt 26) { return [string]$letters[$Index] }
    return "$($letters[[math]::Floor($Index / 26) - 1])$($letters[$Index % 26])"
}

function Get-NameFromPattern {
    param([string]$Prefix, [string]$Org, [string]$DatePart, [string]$Suffix)
    $NamePattern.Replace('{prefix}', $Prefix).Replace('{org}', $Org).Replace('{date}', $DatePart).Replace('{suffix}', $Suffix)
}

function Test-ComputerName {
    param([string]$Name)
    return ($Name -match $ComputerNameRegex) -and ($Name -notmatch '^[0-9]+$')
}

# Regex for the full pattern with this prefix and organization. {date} becomes the shape of
# NAME_DATE_FORMAT (digit runs and letter runs), {suffix} one or two letters.
function Get-ConventionRegex {
    param([string]$Prefix, [string]$Org)
    $sample = [datetime]::new(2000, 1, 1).ToString($NameDateFormat, [Globalization.CultureInfo]::InvariantCulture)
    $dateRx = [regex]::Replace($sample, '\d+|[A-Za-z]+|[^A-Za-z\d]', {
        param($m)
        if ($m.Value -match '^\d') { '\d+' } elseif ($m.Value -match '^[A-Za-z]') { '[A-Za-z]+' } else { [regex]::Escape($m.Value) }
    })
    $parts = foreach ($part in [regex]::Split($NamePattern, '(\{[^}]*\})')) {
        switch -CaseSensitive ($part) {
            '{prefix}' { [regex]::Escape($Prefix) }
            '{org}'    { [regex]::Escape($Org) }
            '{date}'   { $dateRx }
            '{suffix}' { '[A-Za-z]{1,2}' }
            default    { [regex]::Escape($part) }
        }
    }
    return '^' + ($parts -join '') + '$'
}

function Get-NameDate {
    param([datetime]$Utc)
    $tz = [TimeZoneInfo]::FindSystemTimeZoneById($TimeZoneId)
    [TimeZoneInfo]::ConvertTimeFromUtc([datetime]::SpecifyKind($Utc, 'Utc'), $tz).ToString($NameDateFormat, [Globalization.CultureInfo]::InvariantCulture)
}

function Get-EnrollmentUtc {
    param([string]$EnrolledDateTime, [string]$CorrelationId)
    $parsed = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse($EnrolledDateTime, [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$parsed)) {
        return $parsed.UtcDateTime
    }
    Write-LogLine 'WARNING' "Could not parse enrolledDateTime '$EnrolledDateTime', using the current date" $CorrelationId
    return [DateTime]::UtcNow
}

# =========================
# Intune matching
# =========================
# Intune stores serial numbers without spaces ('Default string' becomes 'Defaultstring'),
# so serial numbers are compared without whitespace.
function Get-SerialKey {
    param([string]$Serial)
    return (([string]$Serial) -replace '\s', '').ToLowerInvariant()
}

function Test-UsableSerial {
    param([string]$Serial)
    $s = Get-SerialKey $Serial
    return $s.Length -ge 4 -and $s -notin ($BadSerials -replace '\s', '')
}

function Get-SerialMatches {
    param($Devices, [string]$Serial)
    @($Devices | Where-Object { $_.serialNumber -and (Get-SerialKey $_.serialNumber) -eq (Get-SerialKey $Serial) })
}

# Order: Entra device ID, serial number, MAC. MAC only when there is no usable serial number:
# a shared dock or USB adapter would otherwise make two devices look like one.
function Find-DeviceMatch {
    param($Devices, [string]$Serial, [string[]]$Macs, [string]$EntraDeviceId, [string]$CorrelationId)

    $steps = @()
    if ($EntraDeviceId) {
        $steps += , @('EntraDeviceId', @($Devices | Where-Object { $_.azureADDeviceId -and $_.azureADDeviceId.ToLowerInvariant() -eq $EntraDeviceId }))
    }
    if ($Serial) {
        $steps += , @('serial', (Get-SerialMatches -Devices $Devices -Serial $Serial))
    }
    elseif ($Macs.Count -gt 0) {
        $steps += , @('MAC', @($Devices | Where-Object {
            foreach ($field in @($_.wiFiMacAddress, $_.ethernetMacAddress)) {
                if ($field -and ($Macs -contains ($field -replace '[^A-Fa-f0-9]', '').ToUpperInvariant())) { return $true }
            }
            $false
        }))
    }

    foreach ($step in $steps) {
        $hits = @($step[1] | Sort-Object -Property id -Unique)
        if ($hits.Count -eq 1) {
            Write-LogLine 'INFO' "Unique match on $($step[0]), Intune name '$($hits[0].deviceName)'" $CorrelationId
            return $hits[0]
        }
        if ($hits.Count -gt 1) {
            Write-LogLine 'WARNING' "$($hits.Count) Intune devices match on $($step[0])" $CorrelationId
            return 'MULTIPLE'
        }
        Write-LogLine 'INFO' "No match on $($step[0])" $CorrelationId
    }
    return $null
}

# =========================
# Start: parse request body
# =========================
$correlationId = [guid]::NewGuid().Guid

$rawBody = $Request.Body
if (-not $rawBody) {
    Send-Error -StatusCode 400 -Code 'InvalidRequest' -Message 'Missing request body' -CorrelationId $correlationId
    return
}

try {
    if ($rawBody -is [string]) {
        $data = $rawBody.Trim() | ConvertFrom-Json -ErrorAction Stop
    }
    else {
        $data = $rawBody
    }
}
catch {
    Send-Error -StatusCode 400 -Code 'InvalidRequest' -Message 'Request body is not valid JSON' -CorrelationId $correlationId
    return
}

# The client's correlation ID ties the client log to this log; only a safe format is accepted.
if ([string]$data.correlationId -match '^[A-Za-z0-9-]{1,64}$') { $correlationId = [string]$data.correlationId }
Write-LogLine 'INFO' 'Request received' $correlationId

# =========================
# Configuration check
# =========================
$configProblem = $null
$unknownTokens = @([regex]::Matches($NamePattern, '\{[^}]*\}') | ForEach-Object { $_.Value } | Where-Object { $_ -cnotin $KnownTokens })
if (-not $NamePattern.Contains('{suffix}'))          { $configProblem = "NAME_PATTERN '$NamePattern' must contain {suffix}" }
elseif ($unknownTokens.Count -gt 0)                   { $configProblem = "NAME_PATTERN '$NamePattern' has unknown tokens: $($unknownTokens -join ' ')" }
elseif (@($DevicePrefixes | Where-Object { $_ -notmatch '^[A-Z0-9]{1,10}$' }).Count -gt 0) { $configProblem = "NAME_DEVICE_PREFIXES '$($DevicePrefixes -join ',')' may only hold letters and digits" }
elseif (-not $env:NAMING_STORAGE_ACCOUNT_NAME)        { $configProblem = 'NAMING_STORAGE_ACCOUNT_NAME is not set' }
else {
    try { [void](Get-NameDate -Utc ([DateTime]::UtcNow)) }
    catch { $configProblem = "NAME_TIME_ZONE '$TimeZoneId' or NAME_DATE_FORMAT '$NameDateFormat' is not valid: $($_.Exception.Message)" }
}
if ($configProblem) {
    Send-Error -StatusCode 500 -Code 'ConfigurationError' -Message 'Internal error' -Detail $configProblem -CorrelationId $correlationId
    return
}

# =========================
# Input validation (nothing is written before this passes)
# =========================
$org = ([string]$data.organization).Trim().ToUpperInvariant()
if ($org -notmatch $OrganizationRegex) {
    Send-Error -StatusCode 400 -Code 'InvalidRequest' -Message 'organization must be 1 to 10 letters or digits' -CorrelationId $correlationId
    return
}

$namingMode = if ($data.namingMode) { ([string]$data.namingMode).Trim() } else { 'Standard' }
if ($namingMode -ne 'Standard') {
    Send-Error -StatusCode 400 -Code 'InvalidRequest' -Message 'namingMode must be Standard' -CorrelationId $correlationId
    return
}

$prefix = ([string]$data.devicePrefix).Trim().ToUpperInvariant()
if ($prefix -notin $DevicePrefixes) {
    Send-Error -StatusCode 400 -Code 'InvalidRequest' -Message "devicePrefix must be one of: $($DevicePrefixes -join ', ')" -CorrelationId $correlationId
    return
}

# Characters that Table Storage forbids in keys, or an oversized value: reject, write nothing.
$serial = ([string]$data.serialNumber).Trim()
if ($serial -match '[/\\#?\u0000-\u001F\u007F-\u009F]' -or $serial.Length -gt $MaxSerialLength) {
    Send-Error -StatusCode 400 -Code 'InvalidRequest' -Message "serialNumber has forbidden characters or is longer than $MaxSerialLength characters" -CorrelationId $correlationId
    return
}
if (-not (Test-UsableSerial $serial)) {
    if ($serial) { Write-LogLine 'WARNING' "Serial '$serial' is a placeholder or too short, ignored" $correlationId }
    $serial = $null
}

$macs = @($data.macAddresses | ForEach-Object { ([string]$_ -replace '[^A-Fa-f0-9]', '').ToUpperInvariant() } |
          Where-Object { $_ -match '^[0-9A-F]{12}$' } | Sort-Object -Unique)

# SMBIOS UUID: used only when there is no usable serial number, because it survives a reset too.
$hwid = ([string]$data.hardwareId).Trim().ToLowerInvariant()
if ($hwid -notmatch '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' -or $hwid -in $BadHardwareIds) {
    if ($hwid) { Write-LogLine 'WARNING' "HardwareId '$hwid' is not a GUID or is a placeholder, ignored" $correlationId }
    $hwid = $null
}

$entra = ([string]$data.entraDeviceId).Trim().ToLowerInvariant()
if ($entra -notmatch '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') {
    if ($entra) { Write-LogLine 'WARNING' "EntraDeviceId '$entra' is not a GUID, ignored" $correlationId }
    $entra = $null
}

if ($RequireIntunePair -and -not $entra) {
    Send-Error -StatusCode 400 -Code 'InvalidRequest' -Message 'entraDeviceId is required (INTUNE_PAIR_CHECK is on)' -CorrelationId $correlationId
    return
}

# Key: serial number, else hardware ID, else Entra device ID, else the sorted MAC addresses. Serial
# number and hardware ID come first because they survive a reset; the Entra device ID usually does not.
$deviceKeys = @()
if ($serial)           { $deviceKeys += "SERIAL|$serial" }
elseif ($hwid)         { $deviceKeys += "HWID|$hwid" }
if ($entra)            { $deviceKeys += "ENTRA|$entra" }
if ($macs.Count -gt 0) { $deviceKeys += "MAC|$($macs -join '_')" }
if ($deviceKeys.Count -eq 0) {
    Send-Error -StatusCode 400 -Code 'InvalidRequest' -Message 'No usable entraDeviceId, serialNumber or MAC address' -CorrelationId $correlationId
    return
}
$deviceKey = $deviceKeys[0]
$pk = "ORG|$org"

Write-LogLine 'INFO' "Input validated. Org: $org | Prefix: $prefix | DeviceKey: $deviceKey | Pair check: $RequireIntunePair" $correlationId

try {
    # =========================
    # Existing claim
    # =========================
    # Every key of the device, in key order; the first claim found wins. This also finds a claim
    # written under another key (for example the Entra device ID).
    $claim = $null; $claimKey = $null
    foreach ($k in $deviceKeys) {
        $claim = Get-TableEntity -Table $ClaimsTable -PartitionKey $pk -RowKey $k -CorrelationId $correlationId
        if ($claim) { $claimKey = $k; break }
    }
    # With the pair check on, a claim is handed out without Graph only when serial number and Entra
    # device ID equal the ones stored with the claim (checked against Intune when it was written).
    # Otherwise, for example after a reset (new Entra device ID), Intune must confirm the pair first.
    $claimVerified = $claim -and (-not $RequireIntunePair -or
        (([string]$claim.SerialNumber -ieq [string]$serial) -and ([string]$claim.EntraDeviceId -ieq [string]$entra)))
    if ($claimVerified) {
        Write-LogLine 'INFO' "Existing claim '$($claim.ClaimedName)' for $claimKey" $correlationId
        # A claim written before the hardware ID was sent: also write it under the hardware ID, so a reset finds it.
        if ($deviceKeys[0] -like 'HWID|*' -and $claimKey -ne $deviceKeys[0]) {
            $copy = @{}; foreach ($p in $claim.PSObject.Properties) { if ($p.Name -notlike 'odata.*' -and $p.Name -ne 'Timestamp') { $copy[$p.Name] = $p.Value } }
            $copy.RowKey = $deviceKeys[0]; $copy.HardwareId = $hwid
            if (Add-TableEntity -Table $ClaimsTable -Entity $copy -CorrelationId $correlationId) {
                Write-LogLine 'INFO' "Claim '$($claim.ClaimedName)' also written under $($deviceKeys[0])" $correlationId
            }
        }
        Send-Response -StatusCode 200 -Body @{
            status = 'Success'; action = 'ReuseExistingName'; computerName = [string]$claim.ClaimedName
            deviceKey = $claimKey; usedExistingClaim = $true; correlationId = $correlationId
        }
        return
    }
    if ($claim) {
        Write-LogLine 'INFO' "Claim '$($claim.ClaimedName)' for $claimKey has other identifiers than the request; checking Intune" $correlationId
    }

    # =========================
    # Intune
    # =========================
    $graphToken = Get-ManagedIdentityToken -Resource 'https://graph.microsoft.com/'
    $allDevices = Get-AllManagedDevices -Token $graphToken -CorrelationId $correlationId
    $intuneNames = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($d in $allDevices) { if ($d.deviceName) { [void]$intuneNames.Add([string]$d.deviceName) } }

    if ($serial) {
        $serialCount = @(Get-SerialMatches -Devices $allDevices -Serial $serial).Count
        if ($serialCount -gt 1) {
            Write-LogLine 'WARNING' "$serialCount Intune devices have serial '$serial'; remove stale records in Intune" $correlationId
        }
    }

    if ($RequireIntunePair) {
        $pair = @($allDevices | Where-Object {
            $_.azureADDeviceId -and $_.azureADDeviceId.ToLowerInvariant() -eq $entra -and
            ($(if ($serial) { $_.serialNumber -and (Get-SerialKey $_.serialNumber) -eq (Get-SerialKey $serial) } else { -not (Test-UsableSerial $_.serialNumber) }))
        })
        if ($pair.Count -eq 0) {
            Send-Error -StatusCode 503 -Code 'DeviceNotInIntune' -Message 'No Intune device with this serial number and Entra device ID (yet)' `
                -CorrelationId $correlationId -ExtraHeaders @{ 'Retry-After' = [string]$NotInIntuneRetryAfterSeconds }
            return
        }
        $matchedDevice = if ($pair.Count -eq 1) { $pair[0] } else { 'MULTIPLE' }

        # A hardware ID is not in Intune. If the device that wrote the claim is still enrolled, another
        # device reports the same hardware ID: the claim is not this device's, look under the other keys.
        if ($claimKey -like 'HWID|*' -and $claim.EntraDeviceId -and
            @($allDevices | Where-Object { $_.azureADDeviceId -and $_.azureADDeviceId.ToLowerInvariant() -eq ([string]$claim.EntraDeviceId).ToLowerInvariant() }).Count -gt 0) {
            Write-LogLine 'WARNING' "Hardware ID of $claimKey belongs to Entra device $($claim.EntraDeviceId), which is still in Intune; not reusing '$($claim.ClaimedName)'" $correlationId
            $deviceKeys = @($deviceKeys | Where-Object { $_ -ne $claimKey }); $deviceKey = $deviceKeys[0]
            $claim = $null
            foreach ($k in $deviceKeys) {
                $claim = Get-TableEntity -Table $ClaimsTable -PartitionKey $pk -RowKey $k -CorrelationId $correlationId
                if ($claim) { $claimKey = $k; break }
            }
        }
        if ($claim) {
            Write-LogLine 'INFO' "Intune confirms the pair; existing claim '$($claim.ClaimedName)' for $claimKey" $correlationId
            Send-Response -StatusCode 200 -Body @{
                status = 'Success'; action = 'ReuseExistingName'; computerName = [string]$claim.ClaimedName
                deviceKey = $claimKey; usedExistingClaim = $true; correlationId = $correlationId
            }
            return
        }
    }
    else {
        $matchedDevice = Find-DeviceMatch -Devices $allDevices -Serial $serial -Macs $macs -EntraDeviceId $entra -CorrelationId $correlationId
    }

    # =========================
    # Determine the name
    # =========================
    $nameAssigned   = $null
    $intuneDeviceId = $null
    $warning        = $null
    $nameDateUtc    = [DateTime]::UtcNow
    $nameSource     = 'NewNameCurrentDate'

    if ($matchedDevice -eq 'MULTIPLE') {
        $warning = 'MultipleIntuneEnrollments'
    }
    elseif ($matchedDevice) {
        $intuneDeviceId = $matchedDevice.id
        $intuneName     = [string]$matchedDevice.deviceName
        $conventionRx   = Get-ConventionRegex -Prefix $prefix -Org $org
        $nameDateUtc    = Get-EnrollmentUtc -EnrolledDateTime $matchedDevice.enrolledDateTime -CorrelationId $correlationId
        $nameSource     = 'NewNameFromEnrollmentDate'

        if ((Test-ComputerName $intuneName) -and [regex]::IsMatch($intuneName, $conventionRx, 'IgnoreCase')) {
            # Take the Intune name over only when the register agrees: reserve it for this device.
            $reserved = Add-TableEntity -Table $ReservationsTable -CorrelationId $correlationId -Entity @{
                PartitionKey = $pk; RowKey = $intuneName.ToUpperInvariant(); DeviceKey = $deviceKey
                CreatedUtc = [DateTime]::UtcNow.ToString('o'); 'CreatedUtc@odata.type' = 'Edm.DateTime'
            }
            $owner = if ($reserved) { $deviceKey } else {
                [string](Get-TableEntity -Table $ReservationsTable -PartitionKey $pk -RowKey $intuneName.ToUpperInvariant() -CorrelationId $correlationId).DeviceKey
            }
            if ($owner -in $deviceKeys) {
                Write-LogLine 'INFO' "Intune name '$intuneName' fits the convention and is reserved for this device" $correlationId
                $nameAssigned = $intuneName
                $nameSource   = 'IntuneExistingName'
            }
            else {
                Write-LogLine 'WARNING' "Intune name '$intuneName' is reserved for $owner, not for $deviceKey. Issuing a new name." $correlationId
                $warning = 'IntuneNameReservedForOtherDevice'
            }
        }
        else {
            Write-LogLine 'WARNING' "Intune name '$intuneName' does not fit $conventionRx. Issuing a new name." $correlationId
        }
    }
    else {
        Write-LogLine 'INFO' 'No Intune match. Issuing a name with the current date.' $correlationId
    }

    # =========================
    # Reserve a new name
    # =========================
    # Candidates start at A every time. Taken names cost one 409 each (Intune names are skipped
    # without a call), and a name whose reservation an administrator deleted is issued again.
    if (-not $nameAssigned) {
        $datePart = Get-NameDate -Utc $nameDateUtc
        for ($i = 0; $i -lt 702 -and -not $nameAssigned; $i++) {
            $candidate = Get-NameFromPattern -Prefix $prefix -Org $org -DatePart $datePart -Suffix (Get-Suffix $i)
            if ($intuneNames.Contains($candidate)) {
                Write-LogLine 'INFO' "Name '$candidate' is in use in Intune, skipped" $correlationId
                continue
            }
            if (-not (Test-ComputerName $candidate)) {
                Send-Error -StatusCode 500 -Code 'ConfigurationError' -Message 'Internal error' -CorrelationId $correlationId `
                    -Detail "Candidate '$candidate' is not a valid computer name (1-15 letters, digits, hyphens, not only digits). Check NAME_PATTERN and NAME_DATE_FORMAT."
                return
            }
            $inserted = Add-TableEntity -Table $ReservationsTable -CorrelationId $correlationId -Entity @{
                PartitionKey = $pk; RowKey = $candidate.ToUpperInvariant(); DeviceKey = $deviceKey
                CreatedUtc = [DateTime]::UtcNow.ToString('o'); 'CreatedUtc@odata.type' = 'Edm.DateTime'
            }
            if ($inserted) { $nameAssigned = $candidate }
            else { Write-LogLine 'INFO' "Name '$candidate' already reserved, trying next" $correlationId }
        }
        if (-not $nameAssigned) {
            Send-Error -StatusCode 500 -Code 'SeriesFull' -Message 'Internal error' -Detail "All 702 names for $prefix/$org/$datePart are taken" -CorrelationId $correlationId
            return
        }
        Write-LogLine 'INFO' "Reserved '$nameAssigned'" $correlationId
    }

    # =========================
    # Claim (one per device; a parallel request for the same device may have won)
    # =========================
    $claimEntity = @{
        PartitionKey = $pk; RowKey = $deviceKey; ClaimedName = $nameAssigned
        SerialNumber = [string]$serial; HardwareId = [string]$hwid; DevicePrefix = $prefix; NamingMode = $namingMode
        EntraDeviceId = [string]$entra; IntuneDeviceId = [string]$intuneDeviceId
        CreatedUtc = [DateTime]::UtcNow.ToString('o'); 'CreatedUtc@odata.type' = 'Edm.DateTime'
    }
    if (-not (Add-TableEntity -Table $ClaimsTable -Entity $claimEntity -CorrelationId $correlationId)) {
        $existing = Get-TableEntity -Table $ClaimsTable -PartitionKey $pk -RowKey $deviceKey -CorrelationId $correlationId
        if (-not $existing) { throw "Claim for $deviceKey returned 409 but cannot be read" }
        Write-LogLine 'WARNING' "Claim for $deviceKey was written by a parallel request: '$($existing.ClaimedName)'. Reservation '$nameAssigned' stays unused." $correlationId
        Send-Response -StatusCode 200 -Body @{
            status = 'Success'; action = 'ReuseExistingName'; computerName = [string]$existing.ClaimedName
            deviceKey = $deviceKey; usedExistingClaim = $true; correlationId = $correlationId
        }
        return
    }
}
catch {
    Send-Error -StatusCode 500 -Code 'InternalError' -Message 'Internal error' -Detail $_.Exception.Message -CorrelationId $correlationId
    return
}

Write-LogLine 'INFO' "Name '$nameAssigned' assigned via $nameSource to $deviceKey" $correlationId

$body = @{
    status            = 'Success'
    action            = if ($nameSource -eq 'IntuneExistingName') { 'ReuseIntuneExistingName' } else { 'AssignNewName' }
    computerName      = $nameAssigned
    deviceKey         = $deviceKey
    usedExistingClaim = $false
    nameSource        = $nameSource
    correlationId     = $correlationId
}
if ($warning) { $body['warning'] = $warning }
Send-Response -StatusCode 200 -Body $body
