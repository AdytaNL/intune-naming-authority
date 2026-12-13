# Microsoft Graph, read only, with the managed identity of the Function App.
# Permission: DeviceManagementManagedDevices.Read.All (application).

# One GET with retries on 429 and 5xx. Waits as long as Retry-After says, at most
# $GraphMaxWaitSeconds per wait, so the request stays within the 230-second HTTP limit.
function Invoke-GraphGet {
    param(
        [string]$Uri,
        [string]$Token,
        [string]$CorrelationId
    )

    for ($attempt = 1; ; $attempt++) {
        try {
            return Invoke-RestMethod -Method Get -Uri $Uri -Headers @{
                Authorization       = "Bearer $Token"
                'client-request-id' = $CorrelationId
            } -ErrorAction Stop
        }
        catch {
            $statusCode = Get-StatusCodeFromException -Exception $_.Exception
            $retryable  = $statusCode -eq 429 -or ($statusCode -ge 500 -and $statusCode -le 599)
            if (-not $retryable -or $attempt -ge $GraphMaxAttempts) {
                throw "Graph GET failed (HTTP $statusCode) after $attempt attempt(s): $($_.Exception.Message)"
            }

            $wait = $GraphDefaultWaitSeconds
            try {
                $delta = $_.Exception.Response.Headers.RetryAfter.Delta
                if ($null -ne $delta) { $wait = [int][math]::Ceiling($delta.TotalSeconds) }
            } catch { }
            $wait = [math]::Min([math]::Max($wait, 1), $GraphMaxWaitSeconds)

            Write-LogLine 'WARNING' "Graph returned HTTP $statusCode (attempt $attempt of $GraphMaxAttempts), waiting $wait s" $CorrelationId
            Start-Sleep -Seconds $wait
        }
    }
}

function Get-AllManagedDevices {
    param(
        [string]$Token,
        [string]$CorrelationId
    )

    $devices = [System.Collections.Generic.List[object]]::new()
    $uri = 'https://graph.microsoft.com/v1.0/deviceManagement/managedDevices?' +
           '$select=id,deviceName,enrolledDateTime,wiFiMacAddress,ethernetMacAddress,serialNumber,azureADDeviceId'

    do {
        $response = Invoke-GraphGet -Uri $uri -Token $Token -CorrelationId $CorrelationId
        if ($response.value) { $devices.AddRange([object[]]@($response.value)) }
        $uri = $response.'@odata.nextLink'
    } while ($uri)

    Write-LogLine 'INFO' "Graph returned $($devices.Count) managed devices" $CorrelationId
    return , $devices
}
