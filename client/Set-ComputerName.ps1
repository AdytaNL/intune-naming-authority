#Requires -Version 5.1
<#
.SYNOPSIS
    Thin client for the naming authority: asks the Azure Function for a computer
    name and applies it locally.

.DESCRIPTION
    Collects serial number, MAC addresses, Entra device ID and device type
    (desktop or notebook), posts them to the function and stages the returned
    name with Rename-Computer. The new name takes effect after the next restart.

    Deploy as an Intune platform script (run as SYSTEM, 64-bit) assigned to the
    device group of your Autopilot device preparation policy.

.NOTES
    Fill in the Settings block below. The script stops while placeholders are left.
    Keep the function key out of source control: paste it only into the script
    you upload to Intune.

    If every attempt fails, or the function rejects the request (4xx), the script
    changes nothing and exits with 1. Intune then reports the platform script as
    failed and retries it at its next check-ins.
#>

# -----------------------------------------------------------------------
# Settings
# -----------------------------------------------------------------------
$Organization       = '<organization-code>'   # e.g. ABCD; becomes {org} in the name
$NamingMode         = 'Standard'
$NamingAuthorityUrl = 'https://<your-function-app>.azurewebsites.net/api/RenameComputer'
$FunctionKey        = '<function-key>'
$DesktopPrefix      = 'DT'                     # must be listed in NAME_DEVICE_PREFIXES
$NotebookPrefix     = 'NB'                     # must be listed in NAME_DEVICE_PREFIXES
$MaxRetries         = 5                        # attempts in total
$RetryDelay         = 30                       # seconds between attempts
$RequestTimeoutSec  = 240                      # per attempt; the function answers within 230 s
# -----------------------------------------------------------------------
# Logging (Intune-aware: fixed log name when Intune runs the script under a GUID name)
# -----------------------------------------------------------------------
$FixedLogName = 'Set-ComputerName'

function Test-IsSystemContext {
    try {
        $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        return $identity.IsSystem
    } catch {
        return $false
    }
}

$IsSystem = Test-IsSystemContext

function Test-IsInteractiveSession {
    try {
        return (
            -not $IsSystem -and
            [Environment]::UserInteractive -and
            -not [Console]::IsOutputRedirected
        )
    } catch {
        return $false
    }
}

$IsInteractiveSession = Test-IsInteractiveSession

$ScriptName = if ($PSCommandPath) {
    [System.IO.Path]::GetFileNameWithoutExtension($PSCommandPath)
} elseif ($MyInvocation.ScriptName) {
    [System.IO.Path]::GetFileNameWithoutExtension($MyInvocation.ScriptName)
} else {
    'UnknownScript'
}

$GuidLikePattern          = '^(?:[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}|[0-9a-fA-F]{32})(?:_.+)?$'
$AllZeroGuidPrefixPattern = '^00000000-0000-0000-0000-000000000000_.+$'
$NumericIdPattern         = '^\d+$'

$IsGeneratedName = ($ScriptName -match $GuidLikePattern) -or
                   ($ScriptName -match $AllZeroGuidPrefixPattern) -or
                   ($ScriptName -match $NumericIdPattern)

$BadNames = @('detect','remediate','detection','remediation','install','uninstall','script')
if ($IsGeneratedName -or $ScriptName -eq 'UnknownScript' -or $ScriptName.ToLowerInvariant() -in $BadNames) {
    $ScriptName = $FixedLogName
}

if ($IsSystem -or [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
    $LogDir = Join-Path $env:ProgramData 'Microsoft\IntuneManagementExtension\Logs'
} else {
    $LogDir = Join-Path $env:LOCALAPPDATA 'Microsoft\IntuneManagementExtension\Logs'
}

if (-not (Test-Path -LiteralPath $LogDir)) {
    New-Item -Path $LogDir -ItemType Directory -Force | Out-Null
}

$LogFile = Join-Path $LogDir "$ScriptName.log"

function Write-Log {
    param(
        [Parameter(Mandatory)][ValidateSet('INFO','WARNING','ERROR')][string]$Level,
        [Parameter(Mandatory)][string]$Message
    )
    $Timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $Context = if ($IsSystem) { 'SYSTEM' } else { $env:USERNAME }
    $Line = "$Timestamp [$Level] [$Context] $Message"
    $Line | Out-File -FilePath $LogFile -Append -Encoding utf8
    if ($IsInteractiveSession) {
        switch ($Level) {
            'INFO'    { Write-Host $Line }
            'WARNING' { Write-Host $Line -ForegroundColor Yellow }
            'ERROR'   { Write-Host $Line -ForegroundColor Red }
        }
    }
}
function Log-Info    { param([string]$Message) Write-Log -Level 'INFO'    -Message $Message }
function Log-Warning { param([string]$Message) Write-Log -Level 'WARNING' -Message $Message }
function Log-Error   { param([string]$Message) Write-Log -Level 'ERROR'   -Message $Message }

# -----------------------------------------------------------------------
# 64-bit enforcement
# -----------------------------------------------------------------------
# Relaunch in 64-bit PowerShell so registry access never lands in WOW6432Node.
function Ensure-64Bit {
    # Existence check (no AMD64 comparison) covers both x64 and ARM64.
    if ($env:PROCESSOR_ARCHITEW6432) {
        Log-Info 'Detected 32-bit PowerShell on 64-bit OS - restarting in 64-bit host.'
        $argList = @('-NoProfile', '-NonInteractive', '-NoLogo', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath)
        try {
            # Direct call: waits for this process only, not for anything it starts.
            & "$env:WINDIR\SysNative\WindowsPowerShell\v1.0\PowerShell.exe" @argList
            exit $LASTEXITCODE
        } catch {
            Log-Error "Failed to restart in 64-bit PowerShell: $($_.Exception.Message)"
            exit 1
        }
    }
    Log-Info 'Running in 64-bit PowerShell process'
}

Ensure-64Bit

# -----------------------------------------------------------------------
# Local device data
# -----------------------------------------------------------------------
function Normalize-MacAddress {
    param([string]$MacAddress)

    if ([string]::IsNullOrWhiteSpace($MacAddress)) { return $null }

    $normalized = ($MacAddress -replace '[^0-9A-Fa-f]', '').ToUpperInvariant()
    if ($normalized -match '^[0-9A-F]{12}$') {
        return $normalized
    }

    return $null
}

function Get-LocalSerialNumber {
    try {
        $bios = Get-CimInstance -ClassName Win32_BIOS -ErrorAction Stop
        $serial = [string]$bios.SerialNumber
        if ([string]::IsNullOrWhiteSpace($serial)) { return $null }

        $serial = $serial.Trim()
        if (($serial -replace '\s', '') -eq 'NotApplicable') { return $null }
        return $serial
    } catch {
        Log-Warning "Unable to read serial number error $($_.Exception.Message)"
        return $null
    }
}

function Get-LocalHardwareId {
    # SMBIOS UUID: stays the same after a reset. The function uses it when the serial number is a placeholder.
    try {
        $uuid = [string](Get-CimInstance -ClassName Win32_ComputerSystemProduct -ErrorAction Stop).UUID
        if ([string]::IsNullOrWhiteSpace($uuid)) { return $null }
        return $uuid.Trim()
    } catch {
        Log-Warning "Unable to read hardware id error $($_.Exception.Message)"
        return $null
    }
}

function Get-LocalMacAddresses {
    $result = [System.Collections.Generic.List[string]]::new()

    try {
        # Physical adapters only (no VPN, Hyper-V or other virtual adapters), sorted for a stable list.
        $adapters = Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.MacAddress }
        foreach ($adapter in $adapters) {
            $normalized = Normalize-MacAddress -MacAddress $adapter.MacAddress
            if ($normalized -and -not $result.Contains($normalized)) {
                $result.Add($normalized)
            }
        }
    } catch {
        Log-Warning "Unable to read MAC addresses error $($_.Exception.Message)"
    }

    return @($result | Sort-Object)
}

function Get-DevicePrefix {
    try {
        $enclosure = Get-CimInstance -ClassName Win32_SystemEnclosure -ErrorAction Stop
        $chassisTypes = @($enclosure.ChassisTypes)
        $desktopTypes = @(3,4,5,6,7,13,15,16,17,30,35,36,37)

        if ($chassisTypes | Where-Object { $desktopTypes -contains $_ }) {
            Log-Info "Device classified as desktop based on chassis types $($chassisTypes -join ', ')"
            return $DesktopPrefix
        }

        Log-Info "Device classified as notebook based on chassis types $($chassisTypes -join ', ')"
        return $NotebookPrefix
    } catch {
        Log-Warning "Unable to determine chassis type defaulting to $NotebookPrefix error $($_.Exception.Message)"
        return $NotebookPrefix
    }
}

function Get-EntraDeviceId {
    try {
        $dsregOutput = & dsregcmd.exe /status 2>$null
        foreach ($line in $dsregOutput) {
            if ($line -match '^\s*DeviceId\s*:\s*([0-9a-fA-F-]{36})\s*$') {
                $deviceId = $Matches[1].ToLowerInvariant()
                Log-Info "Entra device id detected $deviceId"
                return $deviceId
            }
        }

        Log-Warning 'No DeviceId found in dsregcmd output'
    } catch {
        Log-Warning "Unable to run dsregcmd error $($_.Exception.Message)"
    }

    # Fallback: the join certificate. Its thumbprint is the subkey of JoinInfo, its subject is CN=<device id>.
    try {
        $joinInfo = Get-ChildItem -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\CloudDomainJoin\JoinInfo' -ErrorAction Stop | Select-Object -First 1
        $cert = Get-Item -Path "Cert:\LocalMachine\My\$($joinInfo.PSChildName)" -ErrorAction Stop
        if ($cert.Subject -match 'CN=([0-9a-fA-F-]{36})') {
            $deviceId = $Matches[1].ToLowerInvariant()
            Log-Info "Entra device id from join certificate $deviceId"
            return $deviceId
        }
    } catch {
        Log-Warning "Unable to read Entra device id from the join certificate error $($_.Exception.Message)"
    }
    return $null
}

# -----------------------------------------------------------------------
# Naming authority client
# -----------------------------------------------------------------------
function New-CorrelationId {
    return ([guid]::NewGuid()).Guid
}

function Invoke-NamingAuthority {
    param(
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][string]$Organization,
        [Parameter(Mandatory)][string]$NamingMode,
        [Parameter(Mandatory)][string]$CurrentComputerName,
        [Parameter(Mandatory)][string]$DevicePrefix,
        [string]$SerialNumber,
        [string]$HardwareId,
        [string[]]$MacAddresses,
        [string]$EntraDeviceId,
        [Parameter(Mandatory)][string]$CorrelationId,
        [string]$FunctionKey
    )

    $payload = [ordered]@{
        organization        = $Organization
        namingMode          = $NamingMode
        currentComputerName = $CurrentComputerName
        serialNumber        = $SerialNumber
        hardwareId          = $HardwareId
        macAddresses        = @($MacAddresses)
        devicePrefix        = $DevicePrefix
        entraDeviceId       = $EntraDeviceId
        correlationId       = $CorrelationId
    }

    $headers = @{ 'Content-Type' = 'application/json' }
    if (-not [string]::IsNullOrWhiteSpace($FunctionKey)) {
        $headers['x-functions-key'] = $FunctionKey
    }

    $body = $payload | ConvertTo-Json -Depth 5 -Compress

    Log-Info "Calling naming authority correlation id $CorrelationId"
    Log-Info "Naming authority payload current name $CurrentComputerName serial $SerialNumber entra device id $EntraDeviceId device prefix $DevicePrefix MAC count $(@($MacAddresses).Count)"

    # Same retry rules as the registration client: no retry on 4xx except 408 and 429.
    $attempt = 0
    while ($attempt -lt $MaxRetries) {
        $attempt++
        Log-Info "Attempt $attempt of $MaxRetries"
        try {
            return Invoke-RestMethod -Method Post -Uri $Url -Headers $headers -Body $body -TimeoutSec $RequestTimeoutSec -ErrorAction Stop
        } catch {
            $statusCode = $null
            try { $statusCode = [int]$_.Exception.Response.StatusCode } catch { }
            # PowerShell 7 formats a JSON error body over several lines; keep it on one log line.
            $responseBody = if ($_.ErrorDetails) { ($_.ErrorDetails.Message -replace '\s*\r?\n\s*', ' ').Trim() } else { '' }

            if ($statusCode -ge 400 -and $statusCode -lt 500 -and $statusCode -notin 408, 429) {
                Log-Error "HTTP $statusCode - request rejected, no retry. Body: $responseBody"
                return $null
            }

            Log-Warning "Attempt $attempt failed (HTTP $statusCode): $($_.Exception.Message)"
            if ($responseBody) { Log-Warning "Response body: $responseBody" }

            if ($attempt -lt $MaxRetries) {
                Log-Info "Waiting $RetryDelay seconds before the next attempt"
                Start-Sleep -Seconds $RetryDelay
            }
        }
    }

    Log-Error "Naming authority not reached after $attempt attempt(s). The computer name is not changed."
    return $null
}

function Test-NamingAuthorityResponse {
    param([Parameter(Mandatory)]$Response)

    if ($null -eq $Response) {
        Log-Error 'Naming authority returned no response'
        return $false
    }

    if ([string]::IsNullOrWhiteSpace([string]$Response.status)) {
        Log-Error 'Naming authority response missing status'
        return $false
    }

    if ([string]::IsNullOrWhiteSpace([string]$Response.action)) {
        Log-Error 'Naming authority response missing action'
        return $false
    }

    if ([string]::IsNullOrWhiteSpace([string]$Response.computerName)) {
        Log-Error 'Naming authority response missing computerName'
        return $false
    }

    if ([string]$Response.computerName -notmatch '\A[A-Za-z0-9-]{1,15}\z') {
        Log-Error "Naming authority returned invalid computer name $($Response.computerName)"
        return $false
    }

    return $true
}

function Set-ComputerNameIfNeeded {
    param([Parameter(Mandatory)][string]$NewName)

    $currentName = $env:COMPUTERNAME
    $pendingName = $null

    try {
        $pendingName = Get-ItemPropertyValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ComputerName' -Name 'ComputerName' -ErrorAction Stop
        Log-Info "Pending computer name in registry $pendingName"
    } catch {
        Log-Info 'No pending computer name found in registry'
    }

    if ($pendingName -eq $NewName) {
        Log-Info 'Desired computer name already pending in registry'
        return $true
    }

    if ($currentName -eq $NewName) {
        Log-Info 'Current computer name already equals desired computer name'
        return $true
    }

    if ($pendingName -and $pendingName -ne $currentName) {
        Log-Warning 'A different pending computer name exists and will be replaced'
    }

    try {
        Rename-Computer -NewName $NewName -Force -ErrorAction Stop
        $registryName = Get-ItemPropertyValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ComputerName' -Name 'ComputerName' -ErrorAction Stop
        if ($registryName -eq $NewName) {
            Log-Info "Computer rename successfully staged in registry $registryName"
            return $true
        }

        Log-Error 'Rename command completed but registry verification failed'
        return $false
    } catch {
        Log-Error "Rename-Computer failed error $($_.Exception.Message)"
        return $false
    }
}

# -----------------------------------------------------------------------
# Main
# -----------------------------------------------------------------------
if ($NamingMode -ne 'Standard') {
    Log-Error "Invalid NamingMode $NamingMode expected Standard"
    exit 1
}

foreach ($setting in @($Organization, $NamingAuthorityUrl, $FunctionKey, $DesktopPrefix, $NotebookPrefix)) {
    if ([string]::IsNullOrWhiteSpace($setting) -or $setting -match '<[^>]+>') {
        Log-Error 'Settings are not filled in. Edit the Settings block at the top of this script.'
        exit 1
    }
}

$serialNumber = Get-LocalSerialNumber
$hardwareId = Get-LocalHardwareId
$macAddresses = @(Get-LocalMacAddresses)
$devicePrefix = Get-DevicePrefix
$entraDeviceId = Get-EntraDeviceId
$correlationId = New-CorrelationId
$currentComputerName = $env:COMPUTERNAME

Log-Info "Starting thin client current name $currentComputerName naming mode $NamingMode"
Log-Info "Collected local device data serial $serialNumber hardware id $hardwareId entra device id $entraDeviceId MAC count $($macAddresses.Count) device prefix $devicePrefix"

$response = Invoke-NamingAuthority `
    -Url $NamingAuthorityUrl `
    -Organization $Organization `
    -NamingMode $NamingMode `
    -CurrentComputerName $currentComputerName `
    -DevicePrefix $devicePrefix `
    -SerialNumber $serialNumber `
    -HardwareId $hardwareId `
    -MacAddresses $macAddresses `
    -EntraDeviceId $entraDeviceId `
    -CorrelationId $correlationId `
    -FunctionKey $FunctionKey

if ($null -eq $response -or -not (Test-NamingAuthorityResponse -Response $response)) {
    exit 1
}

Log-Info "Naming authority response status $($response.status) action $($response.action) computer name $($response.computerName) device key $($response.deviceKey)"

if ($response.warning) {
    Log-Warning "Naming authority warning: $($response.warning) - see the function log for correlation id $correlationId"
}

switch ([string]$response.status) {
    'Error' {
        Log-Error "Naming authority returned error message $($response.message)"
        exit 1
    }
    'Warning' {
        Log-Warning "Naming authority returned warning message $($response.message)"
    }
    default {
        Log-Info "Naming authority returned message $($response.message)"
    }
}

$renameOk = Set-ComputerNameIfNeeded -NewName ([string]$response.computerName)
if (-not $renameOk) {
    exit 1
}

exit 0
