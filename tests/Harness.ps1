# Test harness for function/RenameComputer/run.ps1 (PowerShell 7).
# Nothing here reaches Azure: the managed identity endpoint and Graph are mocked in PowerShell,
# Table Storage calls are sent to the local emulation in TableEmulator.cs.
param([int]$Port = 10077)

$script:RepoRoot = Split-Path -Parent $PSScriptRoot

if (-not ('TableEmulator' -as [type])) {
    Add-Type -TypeDefinition (Get-Content -Raw (Join-Path $PSScriptRoot 'TableEmulator.cs')) -ReferencedAssemblies @(
        'System.Net.HttpListener', 'System.Net.Primitives', 'System.Text.RegularExpressions',
        'System.Collections.Concurrent', 'System.Collections.NonGeneric', 'System.Runtime',
        'System.Threading', 'System.Threading.Thread', 'System.Threading.ThreadPool',
        'System.Private.CoreLib', 'netstandard', 'System.Collections.Specialized', 'System.Net.WebHeaderCollection')
}
[TableEmulator]::Start($Port)

$env:NAMING_STORAGE_ACCOUNT_NAME = 'stnamingtest'
$env:IDENTITY_ENDPOINT = 'http://mi.test.invalid/msi/token'
$env:IDENTITY_HEADER   = 'test-header'

$global:GraphDevices     = @()
$global:GraphPageSize    = 2
$global:GraphFailQueue   = [System.Collections.Queue]::new()   # status codes to return before success
$global:GraphRetryAfter  = 1
$global:GraphCalls       = 0
$global:TokenResources   = [System.Collections.Generic.List[string]]::new()
$global:EmulatorPort     = $Port

function global:New-HttpError {
    param([int]$Status, [int]$RetryAfter = 0)
    $resp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]$Status)
    if ($RetryAfter -gt 0) {
        $resp.Headers.RetryAfter = [System.Net.Http.Headers.RetryConditionHeaderValue]::new([timespan]::FromSeconds($RetryAfter))
    }
    [Microsoft.PowerShell.Commands.HttpResponseException]::new("Response status code does not indicate success: $Status", $resp)
}

function global:Invoke-RestMethod {
    [CmdletBinding()]
    param($Method = 'Get', $Uri, $Headers, $Body, $ContentType, $TimeoutSec)
    $u = [string]$Uri

    if ($u.StartsWith($env:IDENTITY_ENDPOINT)) {
        if ($Headers['X-IDENTITY-HEADER'] -ne $env:IDENTITY_HEADER) { throw 'MI call without X-IDENTITY-HEADER' }
        $res = [regex]::Match($u, 'resource=([^&]+)').Groups[1].Value
        $global:TokenResources.Add($res)
        return [pscustomobject]@{ access_token = "test-token-$res" }
    }

    if ($u -like 'https://graph.microsoft.com/*') {
        $global:GraphCalls++
        if ($global:GraphFailQueue.Count -gt 0) {
            throw (New-HttpError -Status ([int]$global:GraphFailQueue.Dequeue()) -RetryAfter $global:GraphRetryAfter)
        }
        $page = 0
        if ($u -match 'skiptoken=(\d+)') { $page = [int]$Matches[1] }
        $all   = @($global:GraphDevices)
        $slice = @($all | Select-Object -Skip ($page * $global:GraphPageSize) -First $global:GraphPageSize)
        $resp  = [ordered]@{ value = $slice }
        if ((($page + 1) * $global:GraphPageSize) -lt $all.Count) {
            $resp['@odata.nextLink'] = "https://graph.microsoft.com/v1.0/deviceManagement/managedDevices?`$skiptoken=$($page + 1)"
        }
        return ([pscustomobject]$resp | ConvertTo-Json -Depth 5 | ConvertFrom-Json)
    }

    if ($u -match '^https://([a-z0-9]+)\.table\.core\.windows\.net/(.*)$') {
        $p = @{ Method = $Method; Uri = "http://localhost:$global:EmulatorPort/$($Matches[1])/$($Matches[2])"; Headers = $Headers; ErrorAction = 'Stop' }
        if ($Body)        { $p.Body = $Body }
        if ($ContentType) { $p.ContentType = $ContentType }
        return Microsoft.PowerShell.Utility\Invoke-RestMethod @p
    }

    throw "Unexpected URI in test: $u"
}

function global:Push-OutputBinding { param($Name, $Value) $global:LastResponse = $Value }

# Runs the function once. Returns HTTP status, the parsed body, the headers and the log lines.
function global:Invoke-Fn {
    param($Body)
    $global:LastResponse = $null
    $req = [pscustomobject]@{ Body = $Body }
    $log = & (Join-Path $script:RepoRoot 'function/RenameComputer/run.ps1') -Request $req -TriggerMetadata $null 6>&1 | ForEach-Object { [string]$_ }
    $r = $global:LastResponse
    if (-not $r) { return [pscustomobject]@{ http = 'none'; log = $log } }
    $b = $r.Body | ConvertFrom-Json
    [pscustomobject]@{
        http = [int]$r.StatusCode; status = $b.status; action = $b.action; name = $b.computerName; code = $b.code
        msg = $b.message; src = $b.nameSource; warning = $b.warning; key = $b.deviceKey
        headers = $r.Headers; raw = $r.Body; log = ($log -join "`n")
    }
}

function global:New-Dev {
    param($Serial, $Name, $Enrolled = '2026-12-01T10:00:00Z', $Wifi = $null, $Eth = $null, $Entra = $null)
    [pscustomobject]@{
        id = [guid]::NewGuid().Guid; deviceName = $Name; serialNumber = $Serial; enrolledDateTime = $Enrolled
        wiFiMacAddress = $Wifi; ethernetMacAddress = $Eth; azureADDeviceId = $Entra
    }
}

function global:Get-Rows {
    param([string]$Table)
    @([TableEmulator]::Store.Keys | Where-Object { $_.StartsWith("$Table`u{1}") } | ForEach-Object { ($_ -split "`u{1}")[2] } | Sort-Object)
}

function global:Get-Row {
    param([string]$Table, [string]$Pk, [string]$Rk)
    $v = $null
    if ([TableEmulator]::Store.TryGetValue("$Table`u{1}$Pk`u{1}$Rk", [ref]$v)) { return $v | ConvertFrom-Json }
    return $null
}

function global:Reset-Test {
    [TableEmulator]::Reset()
    $global:GraphDevices = @()
    $global:GraphFailQueue.Clear()
    $global:GraphCalls = 0
    $global:TokenResources.Clear()
    foreach ($n in 'NAME_PATTERN', 'NAME_DATE_FORMAT', 'NAME_DEVICE_PREFIXES', 'NAME_TIME_ZONE', 'INTUNE_PAIR_CHECK') {
        Remove-Item "env:$n" -ErrorAction SilentlyContinue
    }
}
