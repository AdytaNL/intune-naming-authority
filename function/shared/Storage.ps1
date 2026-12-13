# Table Storage over REST with the managed identity of the Function App.
# Role on the Storage Account: Storage Table Data Contributor. No account key, no SDK.

function Get-StatusCodeFromException {
    param($Exception)

    if ($null -eq $Exception) {
        return $null
    }

    if ($Exception -is [Microsoft.PowerShell.Commands.HttpResponseException] -and $null -ne $Exception.Response) {
        return [int]$Exception.Response.StatusCode
    }

    if ($null -ne $Exception.Response -and $null -ne $Exception.Response.StatusCode) {
        return [int]$Exception.Response.StatusCode
    }

    if ($null -ne $Exception.InnerException) {
        return Get-StatusCodeFromException -Exception $Exception.InnerException
    }

    return $null
}

function Get-ManagedIdentityToken {
    param([string]$Resource)

    $endpoint = [string]$env:IDENTITY_ENDPOINT
    $header   = [string]$env:IDENTITY_HEADER
    if (-not $endpoint -or -not $header) {
        throw 'IDENTITY_ENDPOINT or IDENTITY_HEADER is not set. Is the managed identity turned on?'
    }

    $uri = $endpoint + "?resource=$Resource&api-version=2019-08-01"
    (Invoke-RestMethod -Method Get -Uri $uri -Headers @{ 'X-IDENTITY-HEADER' = $header } -ErrorAction Stop).access_token
}

function Get-TableHeaders {
    param([string]$CorrelationId)

    if (-not $script:StorageToken) {
        $script:StorageToken = Get-ManagedIdentityToken -Resource 'https://storage.azure.com/'
    }

    @{
        Authorization              = "Bearer $script:StorageToken"
        Accept                     = 'application/json;odata=nometadata'
        'x-ms-version'             = '2019-02-02'
        'x-ms-client-request-id'   = $CorrelationId
    }
}

function Get-TableBaseUri {
    "https://$($env:NAMING_STORAGE_ACCOUNT_NAME).table.core.windows.net"
}

# Insert one entity. Returns $true when inserted, $false when the key already exists (409).
# Any other status throws; the caller logs it and answers with a generic error.
function Add-TableEntity {
    param(
        [string]$Table,
        [hashtable]$Entity,
        [string]$CorrelationId
    )

    $headers = Get-TableHeaders -CorrelationId $CorrelationId
    $headers['Prefer'] = 'return-no-content'

    try {
        Invoke-RestMethod -Method Post -Uri "$(Get-TableBaseUri)/$Table" -Headers $headers `
            -Body ($Entity | ConvertTo-Json -Compress) -ContentType 'application/json' -ErrorAction Stop | Out-Null
        return $true
    }
    catch {
        $statusCode = Get-StatusCodeFromException -Exception $_.Exception
        if ($statusCode -eq 409) {
            return $false
        }
        throw "Storage insert into $Table failed (HTTP $statusCode): $($_.Exception.Message)"
    }
}

# Read one entity. Returns $null when it does not exist (404).
function Get-TableEntity {
    param(
        [string]$Table,
        [string]$PartitionKey,
        [string]$RowKey,
        [string]$CorrelationId
    )

    $pk  = [uri]::EscapeDataString($PartitionKey.Replace("'", "''"))
    $rk  = [uri]::EscapeDataString($RowKey.Replace("'", "''"))
    $uri = "$(Get-TableBaseUri)/$Table(PartitionKey='$pk',RowKey='$rk')"

    try {
        return Invoke-RestMethod -Method Get -Uri $uri -Headers (Get-TableHeaders -CorrelationId $CorrelationId) -ErrorAction Stop
    }
    catch {
        $statusCode = Get-StatusCodeFromException -Exception $_.Exception
        if ($statusCode -eq 404) {
            return $null
        }
        throw "Storage read from $Table failed (HTTP $statusCode): $($_.Exception.Message)"
    }
}
