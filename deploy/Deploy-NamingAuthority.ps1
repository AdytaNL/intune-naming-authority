#Requires -Version 7.2
<#
.SYNOPSIS
    Sets up the naming authority end to end: Azure resources, permissions, app settings,
    code, a smoke test, the filled-in client script and (optionally) the Intune platform
    script with its assignment.

.DESCRIPTION
    Run this once from an admin workstation. It is safe to run again: existing resources
    are reused and existing app settings that you do not pass are kept.

    What it does (the same steps as docs/SETUP.md, steps 1 to 10):
      1. Checks the tools (Azure CLI, Microsoft.Graph.Authentication module).
      2. Signs in to Azure (az login) and Microsoft Graph (Connect-MgGraph).
      3. Registers the needed resource providers and creates the resource group, the
         Storage Account and the tables DeviceNameClaims and NameReservations.
      4. Creates the Function App (Flex Consumption, PowerShell 7.6) with a system-assigned
         managed identity and Application Insights.
      5. Grants the managed identity:
           - Graph application permission DeviceManagementManagedDevices.Read.All
           - Storage Table Data Contributor on the Storage Account
      6. Sets the app settings (NAMING_STORAGE_ACCOUNT_NAME and the optional ones you pass).
      7. Deploys the function code from ..\function and checks that the host lists
         RenameComputer.
      8. Smoke test: a request with an invalid organization code must return HTTP 400 (the
         function runs, the key works, the app settings are valid). Then a request for a
         device that does not exist must return HTTP 503 DeviceNotInIntune (storage role and
         Graph permission work). Nothing is written to the tables.
      9. Writes a filled-in copy of the client script to -OutputFolder.
     10. With -AssignToGroupName: uploads that copy as an Intune platform script
         (SYSTEM, 64-bit), adds the group to its assignments, and deletes the local copy.

    Rights needed by the account that runs it:
      - Azure: Owner (or Contributor + User Access Administrator) on the subscription
        or resource group.
      - Entra ID: Privileged Role Administrator or Global Administrator (to grant the
        Graph application permission to the managed identity).
      - Intune: Intune Administrator (only with -AssignToGroupName).

    Tools: PowerShell 7.2+, Azure CLI 2.60+, module Microsoft.Graph.Authentication.
    When Graph asks for consent, consent for yourself only; do not tick
    "Consent on behalf of your organization".

.EXAMPLE
    .\Deploy-NamingAuthority.ps1 -TenantId <tenant-id> -SubscriptionId <subscription-id> -Organization ABCD

.EXAMPLE
    .\Deploy-NamingAuthority.ps1 -TenantId <tenant-id> -SubscriptionId <subscription-id> -Organization ABCD `
        -NameTimeZone 'W. Europe Standard Time' -AssignToGroupName 'Autopilot device preparation devices'
#>
param(
    [Parameter(Mandatory)][string]$TenantId,
    [Parameter(Mandatory)][string]$SubscriptionId,
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9]{1,10}$')][string]$Organization,

    [string]$Location           = 'westeurope',
    [string]$ResourceGroupName  = 'rg-naming-authority',
    [ValidatePattern('^[a-z0-9]{3,10}$')][string]$NamePrefix = 'naming',
    [string]$FunctionAppName    = '',
    [string]$StorageAccountName = '',

    # Optional app settings (docs/SETUP.md, step 6). Empty = not set, the function default applies.
    [string]$NamePattern        = '',
    [string]$NameDateFormat     = '',
    [string]$NameTimeZone       = '',
    [string]$NameDevicePrefixes = '',

    [string]$AssignToGroupName  = '',
    [string]$PlatformScriptName = 'Naming authority - Set computer name',
    [string]$OutputFolder       = (Join-Path $HOME 'NamingAuthority')
)

# -----------------------------------------------------------------------
# Variables
# -----------------------------------------------------------------------
$RepoRoot             = Split-Path -Parent $PSScriptRoot
$FunctionFolder       = Join-Path $RepoRoot 'function'
$ClientTemplate       = Join-Path $RepoRoot 'client\Set-ComputerName.ps1'
$FunctionName         = 'RenameComputer'
$TableNames           = @('DeviceNameClaims', 'NameReservations')
$GraphAppId           = '00000003-0000-0000-c000-000000000000'
$GraphAppRoleValue    = 'DeviceManagementManagedDevices.Read.All'
$StorageRoleName      = 'Storage Table Data Contributor'
$Runtime              = 'powershell'
$RuntimeVersion       = '7.6'
$PropagationWaitSec   = 180
$SmokeTestAttempts    = 12
$SmokeTestDelaySec    = 15
$PermissionAttempts   = 20      # x $SmokeTestDelaySec = 5 minutes for the storage role and Graph permission
$ConnectedGraph       = $false
$ResourceProviders    = @('Microsoft.Storage', 'Microsoft.Web', 'Microsoft.Insights', 'Microsoft.OperationalInsights')
$ProviderWaitSec      = 600

# Stable default names: prefix + short hash of the subscription and resource group, so a re-run finds them again.
$Suffix = ([System.BitConverter]::ToString(
    [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes("$SubscriptionId|$ResourceGroupName"))
) -replace '-', '').Substring(0, 6).ToLowerInvariant()
if (-not $FunctionAppName)    { $FunctionAppName    = "func-$NamePrefix-$Suffix" }
if (-not $StorageAccountName) { $StorageAccountName = "st$NamePrefix$Suffix" }

# -----------------------------------------------------------------------
# Logging
# -----------------------------------------------------------------------
$FixedLogName = 'Deploy-NamingAuthority'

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
# Helper functions
# -----------------------------------------------------------------------
function Invoke-Az {
    # Runs an Azure CLI command, stops on a non-zero exit code, returns parsed JSON (or $null).
    param([Parameter(Mandatory)][string[]]$Arguments, [switch]$AllowFailure)
    $output = & az @Arguments --only-show-errors 2>&1
    $exit   = $LASTEXITCODE
    $text   = ($output | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }) -join "`n"
    $err    = ($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] }) -join "`n"
    if ($exit -ne 0) {
        if ($AllowFailure) { return $null }
        throw "az $($Arguments[0..1] -join ' ') failed (exit $exit): $err"
    }
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    try { return $text | ConvertFrom-Json -Depth 20 } catch { return $text.Trim() }
}

function Invoke-GraphGetAll {
    # GET with paging; returns all items of a collection.
    param([Parameter(Mandatory)][string]$Uri)
    $items = @()
    $next  = $Uri
    while ($next) {
        $page   = Invoke-MgGraphRequest -Method GET -Uri $next -ErrorAction Stop
        $items += @($page.value)
        $next   = $page.'@odata.nextLink'
    }
    return $items
}

function Stop-Deployment {
    param([string]$Message)
    Log-Error $Message
    Log-Error "Log file: $LogFile"
    exit 1
}

function Invoke-NamingRequest {
    # Posts a request to the function; returns the HTTP status code and the error code from the body.
    param([string]$Url, [string]$Key, [hashtable]$Body)
    try {
        Invoke-RestMethod -Method Post -Uri $Url -Headers @{ 'x-functions-key' = $Key } -ContentType 'application/json' `
            -Body ($Body | ConvertTo-Json -Compress) -TimeoutSec 120 -ErrorAction Stop | Out-Null
        return [pscustomobject]@{ Status = 200; Code = '' }
    } catch {
        $status = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
        $code   = ''
        try { $code = [string](($_.ErrorDetails.Message | ConvertFrom-Json -ErrorAction Stop).code) } catch { }
        return [pscustomobject]@{ Status = $status; Code = $code }
    }
}

# -----------------------------------------------------------------------
# 1. Tools
# -----------------------------------------------------------------------
Log-Info "=== Deploy-NamingAuthority started ==="
Log-Info "Resource group : $ResourceGroupName ($Location)"
Log-Info "Function App   : $FunctionAppName"
Log-Info "Storage Account: $StorageAccountName (tables $($TableNames -join ', '))"

if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    Stop-Deployment "Azure CLI not found. Install it first: winget install -e --id Microsoft.AzureCLI"
}
if (-not (Get-Module -ListAvailable -Name Microsoft.Graph.Authentication)) {
    Stop-Deployment "Module Microsoft.Graph.Authentication not found. Install it first: Install-Module Microsoft.Graph.Authentication -Scope CurrentUser"
}
foreach ($path in @($FunctionFolder, $ClientTemplate)) {
    if (-not (Test-Path -LiteralPath $path)) { Stop-Deployment "Not found: $path. Run the script from the deploy folder of the repository." }
}

try {
    # -------------------------------------------------------------------
    # 2. Sign in
    # -------------------------------------------------------------------
    $account = Invoke-Az -Arguments @('account', 'show', '-o', 'json') -AllowFailure
    if (-not $account -or $account.tenantId -ne $TenantId) {
        Log-Info "Signing in to Azure (tenant $TenantId)..."
        # Run az login directly (not captured) so its browser prompt and messages stay visible,
        # and skip the interactive subscription picker: the subscription is set below.
        $env:AZURE_CORE_LOGIN_EXPERIENCE_V2 = 'off'
        & az login --tenant $TenantId --only-show-errors -o none
        if ($LASTEXITCODE -ne 0) { Stop-Deployment "Azure sign-in failed." }
    }
    Invoke-Az -Arguments @('account', 'set', '--subscription', $SubscriptionId) | Out-Null
    Log-Info "Azure subscription set: $SubscriptionId"

    $graphScopes = @('AppRoleAssignment.ReadWrite.All', 'Application.Read.All')
    if ($AssignToGroupName) { $graphScopes += @('Group.Read.All', 'DeviceManagementScripts.ReadWrite.All') }
    # Reuse an existing Graph session for this tenant; only a session this script opened
    # is closed again at the end.
    $mgContext = Get-MgContext
    # A ReadWrite permission includes its Read counterpart; app-only sessions list their application permissions here too.
    $missingScopes = @($graphScopes | Where-Object { $mgContext -and $mgContext.Scopes -notcontains $_ -and $mgContext.Scopes -notcontains ($_ -replace '\.Read\.', '.ReadWrite.') })
    if (-not $mgContext -or $mgContext.TenantId -ne $TenantId -or $missingScopes) {
        Log-Info "Signing in to Microsoft Graph (scopes: $($graphScopes -join ', '))..."
        Connect-MgGraph -TenantId $TenantId -Scopes $graphScopes -NoWelcome -ErrorAction Stop
        $script:ConnectedGraph = $true
    } else {
        Log-Info "Using the existing Microsoft Graph session ($(if ($mgContext.Account) { $mgContext.Account } else { "app $($mgContext.AppName)" }))."
    }

    # -------------------------------------------------------------------
    # 3. Resource group, Storage Account, tables (SETUP step 1)
    # -------------------------------------------------------------------
    foreach ($provider in $ResourceProviders) {
        $state = Invoke-Az -Arguments @('provider', 'show', '--namespace', $provider, '--query', 'registrationState', '-o', 'tsv')
        if ($state -ne 'Registered') {
            Log-Info "Registering resource provider $provider (state: $state)..."
            Invoke-Az -Arguments @('provider', 'register', '--namespace', $provider, '-o', 'none') | Out-Null
        }
    }
    $deadline = (Get-Date).AddSeconds($ProviderWaitSec)
    do {
        $pending = @($ResourceProviders | Where-Object {
            (Invoke-Az -Arguments @('provider', 'show', '--namespace', $_, '--query', 'registrationState', '-o', 'tsv')) -ne 'Registered'
        })
        if ($pending.Count -gt 0) {
            if ((Get-Date) -gt $deadline) { Stop-Deployment "Resource providers still not registered after $ProviderWaitSec seconds: $($pending -join ', '). Run the script again later." }
            Log-Info "Waiting for resource providers: $($pending -join ', ')"
            Start-Sleep -Seconds 15
        }
    } while ($pending.Count -gt 0)
    Log-Info "Resource providers registered."

    if ((Invoke-Az -Arguments @('group', 'exists', '--name', $ResourceGroupName)) -ne $true) {
        Invoke-Az -Arguments @('group', 'create', '--name', $ResourceGroupName, '--location', $Location, '-o', 'none') | Out-Null
    }
    Log-Info "Resource group ready."

    $storage = Invoke-Az -Arguments @('storage', 'account', 'show', '--name', $StorageAccountName, '--resource-group', $ResourceGroupName, '-o', 'json') -AllowFailure
    if (-not $storage) {
        $nameCheck = Invoke-Az -Arguments @('storage', 'account', 'check-name', '--name', $StorageAccountName, '-o', 'json')
        if (-not $nameCheck.nameAvailable) {
            Stop-Deployment "Storage account name '$StorageAccountName' is not available ($($nameCheck.reason)). Pass -StorageAccountName with another name."
        }
        Log-Info "Creating Storage Account..."
        $storage = Invoke-Az -Arguments @('storage', 'account', 'create', '--name', $StorageAccountName, '--resource-group', $ResourceGroupName,
            '--location', $Location, '--sku', 'Standard_LRS', '--kind', 'StorageV2', '--min-tls-version', 'TLS1_2',
            '--allow-blob-public-access', 'false', '-o', 'json')
    }
    Log-Info "Storage Account ready."

    foreach ($table in $TableNames) {
        Invoke-Az -Arguments @('storage', 'table', 'create', '--name', $table, '--account-name', $StorageAccountName, '--auth-mode', 'key', '-o', 'none') | Out-Null
        Log-Info "Table '$table' ready."
    }

    # -------------------------------------------------------------------
    # 4. Function App with managed identity (SETUP steps 2 and 3)
    # -------------------------------------------------------------------
    $app = Invoke-Az -Arguments @('functionapp', 'show', '--name', $FunctionAppName, '--resource-group', $ResourceGroupName, '-o', 'json') -AllowFailure
    if (-not $app) {
        Log-Info "Creating Function App (Flex Consumption, $Runtime $RuntimeVersion)..."
        Invoke-Az -Arguments @('functionapp', 'create', '--name', $FunctionAppName, '--resource-group', $ResourceGroupName,
            '--storage-account', $StorageAccountName, '--flexconsumption-location', $Location,
            '--runtime', $Runtime, '--runtime-version', $RuntimeVersion, '-o', 'none') | Out-Null
        $app = Invoke-Az -Arguments @('functionapp', 'show', '--name', $FunctionAppName, '--resource-group', $ResourceGroupName, '-o', 'json')
    }
    # Flex Consumption apps return the host name under properties; other plans at the top level.
    $hostName = if ($app.defaultHostName) { $app.defaultHostName } else { $app.properties.defaultHostName }
    if (-not $hostName) { Stop-Deployment "Could not read the host name of Function App '$FunctionAppName'." }
    Log-Info "Function App ready: $hostName"

    $identity = Invoke-Az -Arguments @('functionapp', 'identity', 'assign', '--name', $FunctionAppName, '--resource-group', $ResourceGroupName, '-o', 'json')
    $principalId = $identity.principalId
    if (-not $principalId) { Stop-Deployment "No managed identity principal ID returned." }
    Log-Info "Managed identity: $principalId"

    # -------------------------------------------------------------------
    # 5. Permissions for the managed identity (SETUP steps 4 and 5)
    # -------------------------------------------------------------------
    Log-Info "Waiting until the managed identity is visible in Entra ID..."
    $deadline = (Get-Date).AddSeconds($PropagationWaitSec)
    $miSp = $null
    while (-not $miSp -and (Get-Date) -lt $deadline) {
        try { $miSp = Invoke-MgGraphRequest -Method GET -Uri "/v1.0/servicePrincipals/$principalId" -ErrorAction Stop } catch { Start-Sleep -Seconds 10 }
    }
    if (-not $miSp) { Stop-Deployment "Managed identity not visible in Entra ID after $PropagationWaitSec seconds. Run the script again in a few minutes." }

    $graphSp = (Invoke-MgGraphRequest -Method GET -Uri "/v1.0/servicePrincipals?`$filter=appId eq '$GraphAppId'" -ErrorAction Stop).value | Select-Object -First 1
    $role    = $graphSp.appRoles | Where-Object { $_.value -eq $GraphAppRoleValue -and $_.allowedMemberTypes -contains 'Application' }
    if (-not $role) { Stop-Deployment "Graph app role $GraphAppRoleValue not found." }

    $existing = (Invoke-MgGraphRequest -Method GET -Uri "/v1.0/servicePrincipals/$principalId/appRoleAssignments" -ErrorAction Stop).value |
        Where-Object { $_.appRoleId -eq $role.id -and $_.resourceId -eq $graphSp.id }
    if ($existing) {
        Log-Info "Graph permission $GraphAppRoleValue already granted."
    } else {
        Invoke-MgGraphRequest -Method POST -Uri "/v1.0/servicePrincipals/$principalId/appRoleAssignments" -Body @{
            principalId = $principalId
            resourceId  = $graphSp.id
            appRoleId   = $role.id
        } -ErrorAction Stop | Out-Null
        Log-Info "Graph permission $GraphAppRoleValue granted."
    }

    $storageId = $storage.id
    $roleAssignments = # --assignee looks the identity up in Entra ID, which can lag behind; filter on the principal ID instead.
    Invoke-Az -Arguments @('role', 'assignment', 'list', '--scope', $storageId, '--role', $StorageRoleName, '--query', "[?principalId=='$principalId']", '-o', 'json')
    if ($roleAssignments -and @($roleAssignments).Count -gt 0) {
        Log-Info "Role '$StorageRoleName' already assigned."
    } else {
        Invoke-Az -Arguments @('role', 'assignment', 'create', '--assignee-object-id', $principalId, '--assignee-principal-type', 'ServicePrincipal',
            '--role', $StorageRoleName, '--scope', $storageId, '-o', 'none') | Out-Null
        Log-Info "Role '$StorageRoleName' assigned on the Storage Account."
    }

    # -------------------------------------------------------------------
    # 6. App settings (SETUP step 6); settings you do not pass stay as they are
    # -------------------------------------------------------------------
    $appSettings = [ordered]@{ NAMING_STORAGE_ACCOUNT_NAME = $StorageAccountName }
    if ($NamePattern)        { $appSettings['NAME_PATTERN']         = $NamePattern }
    if ($NameDateFormat)     { $appSettings['NAME_DATE_FORMAT']     = $NameDateFormat }
    if ($NameTimeZone)       { $appSettings['NAME_TIME_ZONE']       = $NameTimeZone }
    if ($NameDevicePrefixes) { $appSettings['NAME_DEVICE_PREFIXES'] = $NameDevicePrefixes }
    # Pass the settings through a temporary file, so values with spaces survive the command line.
    $settingsFile = Join-Path ([System.IO.Path]::GetTempPath()) "naming-settings-$([guid]::NewGuid().Guid).json"
    try {
        $appSettings | ConvertTo-Json | Set-Content -LiteralPath $settingsFile -Encoding utf8
        Invoke-Az -Arguments @('functionapp', 'config', 'appsettings', 'set', '--name', $FunctionAppName, '--resource-group', $ResourceGroupName,
            '--settings', "@$settingsFile", '-o', 'none') | Out-Null
    } finally {
        Remove-Item -LiteralPath $settingsFile -Force -ErrorAction SilentlyContinue
    }
    Log-Info "App settings set: $($appSettings.Keys -join ', ')"
    $current   = Invoke-Az -Arguments @('functionapp', 'config', 'appsettings', 'list', '--name', $FunctionAppName, '--resource-group', $ResourceGroupName, '-o', 'json')
    $pairCheck = [string]($current | Where-Object { $_.name -eq 'INTUNE_PAIR_CHECK' }).value
    $pairCheckOff = $pairCheck -and $pairCheck.Trim() -in @('false', '0', 'no', 'off')

    # -------------------------------------------------------------------
    # 7. Deploy the code (SETUP step 7)
    # -------------------------------------------------------------------
    # PowerShell 7 writes the paths in the zip with '/'. The Linux host of Flex Consumption finds no
    # functions in a zip with '\' paths (Windows PowerShell 5.1), so check before deploying.
    $zip = Join-Path ([System.IO.Path]::GetTempPath()) "naming-authority-$([guid]::NewGuid().Guid).zip"
    Compress-Archive -Path (Join-Path $FunctionFolder '*') -DestinationPath $zip -Force
    try {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $archive = [System.IO.Compression.ZipFile]::OpenRead($zip)
        try { $badEntries = @($archive.Entries.FullName | Where-Object { $_.Contains('\') }) } finally { $archive.Dispose() }
        if ($badEntries.Count -gt 0) { Stop-Deployment "The zip contains paths with a backslash ($($badEntries[0])). Run the script in PowerShell 7." }
        Log-Info "Deploying function code..."
        Invoke-Az -Arguments @('functionapp', 'deployment', 'source', 'config-zip', '--name', $FunctionAppName, '--resource-group', $ResourceGroupName, '--src', $zip, '-o', 'none') | Out-Null
    } finally {
        Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
    }

    $listed = $false
    for ($i = 1; $i -le $SmokeTestAttempts -and -not $listed; $i++) {
        $names = @(Invoke-Az -Arguments @('functionapp', 'function', 'list', '--name', $FunctionAppName, '--resource-group', $ResourceGroupName, '--query', '[].name', '-o', 'json') -AllowFailure)
        $listed = [bool]($names | Where-Object { $_ -match "(^|/)$FunctionName$" })
        if (-not $listed) {
            Log-Info "Function $FunctionName not listed yet (attempt $i of $SmokeTestAttempts). Waiting $SmokeTestDelaySec seconds."
            Start-Sleep -Seconds $SmokeTestDelaySec
        }
    }
    if (-not $listed) { Stop-Deployment "The host lists no function $FunctionName after the deployment. Check the zip and the Log stream of the Function App." }
    Log-Info "Code deployed; the host lists $FunctionName."

    # -------------------------------------------------------------------
    # 8. URL, key and smoke test (SETUP steps 8 and 9)
    # -------------------------------------------------------------------
    $functionKey = $null
    for ($i = 1; $i -le $SmokeTestAttempts -and -not $functionKey; $i++) {
        $functionKey = Invoke-Az -Arguments @('functionapp', 'keys', 'list', '--name', $FunctionAppName, '--resource-group', $ResourceGroupName, '--query', 'functionKeys.default', '-o', 'tsv') -AllowFailure
        if (-not $functionKey) {
            Log-Info "Function key not available yet (attempt $i of $SmokeTestAttempts). Waiting $SmokeTestDelaySec seconds."
            Start-Sleep -Seconds $SmokeTestDelaySec
        }
    }
    if (-not $functionKey) { Stop-Deployment "Could not read the default function key." }
    $functionUrl = "https://$hostName/api/$FunctionName"

    # 8a. Invalid organization code: HTTP 400 InvalidRequest proves that the function runs, the key
    #     works and the app settings are valid (a configuration problem answers 500 first).
    $smokeOk = $false
    for ($i = 1; $i -le $SmokeTestAttempts -and -not $smokeOk; $i++) {
        $r = Invoke-NamingRequest -Url $functionUrl -Key $functionKey -Body @{
            organization = 'INVALID-ORG!'; namingMode = 'Standard'; devicePrefix = 'NB'; serialNumber = 'SMOKETEST-0001'
            entraDeviceId = [guid]::NewGuid().Guid; macAddresses = @(); correlationId = 'deploy-smoke-400'
        }
        if ($r.Status -eq 400 -and $r.Code -eq 'InvalidRequest') {
            $smokeOk = $true
            Log-Info "Smoke test 1 passed: HTTP 400 InvalidRequest (function runs, key and app settings are valid)."
        } elseif ($r.Status -eq 500 -and $r.Code -eq 'ConfigurationError') {
            Stop-Deployment "Smoke test 1: HTTP 500 ConfigurationError. Check the app settings (docs/SETUP.md, step 6)."
        } else {
            Log-Info "Smoke test 1 attempt $i of $SmokeTestAttempts : HTTP $($r.Status) $($r.Code). Waiting $SmokeTestDelaySec seconds (the app may still be starting)."
            Start-Sleep -Seconds $SmokeTestDelaySec
        }
    }
    if (-not $smokeOk) { Stop-Deployment "Smoke test 1 did not pass. Check the function in the Azure portal (Log stream / Application Insights)." }

    $testPrefix = if ($NameDevicePrefixes) { ($NameDevicePrefixes -split ',')[0].Trim().ToUpperInvariant() } else { 'NB' }

    # 8b. Unknown device: HTTP 503 DeviceNotInIntune proves that the storage role and the Graph
    #     permission work (the function read the register and listed Intune). Nothing is written.
    #     With INTUNE_PAIR_CHECK off the function would issue a name and write it, so skip the test then.
    $permissionsOk = $false
    if ($pairCheckOff) {
        $permissionsOk = $true
        Log-Warning "INTUNE_PAIR_CHECK is off: smoke test 2 skipped, because it would write a name. Test with a real device (docs/SETUP.md, step 11)."
    }
    for ($i = 1; $i -le $PermissionAttempts -and -not $permissionsOk; $i++) {
        $r = Invoke-NamingRequest -Url $functionUrl -Key $functionKey -Body @{
            organization = 'TEST'; namingMode = 'Standard'; devicePrefix = $testPrefix; serialNumber = 'SMOKETEST-0001'
            entraDeviceId = [guid]::NewGuid().Guid; macAddresses = @(); correlationId = 'deploy-smoke-503'
        }
        if ($r.Status -eq 503 -and $r.Code -eq 'DeviceNotInIntune') {
            $permissionsOk = $true
            Log-Info "Smoke test 2 passed: HTTP 503 DeviceNotInIntune (storage role and Graph permission work, nothing written)."
        } else {
            Log-Info "Smoke test 2 attempt $i of $PermissionAttempts : HTTP $($r.Status) $($r.Code). Waiting $SmokeTestDelaySec seconds (new permissions take time)."
            Start-Sleep -Seconds $SmokeTestDelaySec
        }
    }
    if (-not $permissionsOk) {
        Log-Warning "Smoke test 2 did not pass yet. The storage role can take up to 10 minutes and the Graph permission up to several hours to become active. Repeat the test of docs/SETUP.md, step 9, later; the rest of the setup is done."
    }

    # -------------------------------------------------------------------
    # 9. Client script with the settings filled in (SETUP step 10.1)
    # -------------------------------------------------------------------
    if (-not (Test-Path -LiteralPath $OutputFolder)) { New-Item -Path $OutputFolder -ItemType Directory -Force | Out-Null }
    $client = Get-Content -LiteralPath $ClientTemplate -Raw
    $values = [ordered]@{ Organization = $Organization.ToUpperInvariant(); NamingAuthorityUrl = $functionUrl; FunctionKey = $functionKey }
    foreach ($name in $values.Keys) {
        $pattern = "(?m)^(\`$$name\s*=\s*)'[^']*'"
        if ($client -notmatch $pattern) { Stop-Deployment "Setting `$$name not found in the client template." }
        $escaped = $values[$name].Replace("'", "''")
        $client = [regex]::Replace($client, $pattern, { param($m) $m.Groups[1].Value + "'" + $escaped + "'" })
    }
    if ($NameDevicePrefixes) {
        Log-Warning "You changed NAME_DEVICE_PREFIXES: set the same values in `$DesktopPrefix and `$NotebookPrefix of the client script."
    }
    $clientPath = Join-Path $OutputFolder 'Set-ComputerName.ps1'
    [System.IO.File]::WriteAllText($clientPath, $client, [System.Text.UTF8Encoding]::new($false))
    Log-Info "Client script written: $clientPath"
    Log-Warning "That file contains the function key. Keep it out of source control."

    # -------------------------------------------------------------------
    # 10. Intune platform script (optional, SETUP step 10.2 and 10.3)
    # -------------------------------------------------------------------
    if ($AssignToGroupName) {
        $groupFilter = [uri]::EscapeDataString("displayName eq '$($AssignToGroupName.Replace("'", "''"))'")
        $groups = @((Invoke-MgGraphRequest -Method GET -Uri "/v1.0/groups?`$filter=$groupFilter&`$select=id,displayName").value)
        if ($groups.Count -ne 1) { Stop-Deployment "Expected exactly one group named '$AssignToGroupName', found $($groups.Count)." }
        $groupId = $groups[0].id

        $scriptBody = @{
            '@odata.type'         = '#microsoft.graph.deviceManagementScript'
            displayName           = $PlatformScriptName
            description           = 'Gets a unique computer name from the naming authority and stages the rename.'
            scriptContent         = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($clientPath))
            runAsAccount          = 'system'
            enforceSignatureCheck = $false
            fileName              = 'Set-ComputerName.ps1'
            runAs32Bit            = $false
        }
        # Match on the exact display name here; never rely on a server-side filter,
        # because a PATCH on the wrong script would overwrite someone else's script.
        $sameName = @(Invoke-GraphGetAll -Uri '/beta/deviceManagement/deviceManagementScripts?$select=id,displayName' |
            Where-Object { $_.displayName -ceq $PlatformScriptName })
        if ($sameName.Count -gt 1) { Stop-Deployment "More than one platform script is named '$PlatformScriptName'. Pass -PlatformScriptName with a unique name." }
        $existingScript = $sameName | Select-Object -First 1
        if ($existingScript) {
            Invoke-MgGraphRequest -Method PATCH -Uri "/beta/deviceManagement/deviceManagementScripts/$($existingScript.id)" -Body $scriptBody -ErrorAction Stop | Out-Null
            $scriptId = $existingScript.id
            Log-Info "Platform script updated: $PlatformScriptName"
        } else {
            $created  = Invoke-MgGraphRequest -Method POST -Uri '/beta/deviceManagement/deviceManagementScripts' -Body $scriptBody -ErrorAction Stop
            $scriptId = $created.id
            Log-Info "Platform script created: $PlatformScriptName"
        }

        # /assign replaces all assignments: keep the existing ones and add the group if missing.
        $assignments = @(Invoke-GraphGetAll -Uri "/beta/deviceManagement/deviceManagementScripts/$scriptId/assignments")
        if ($assignments | Where-Object { $_.target.groupId -eq $groupId -and $_.target.'@odata.type' -eq '#microsoft.graph.groupAssignmentTarget' }) {
            Log-Info "Platform script already assigned to group '$AssignToGroupName'."
        } else {
            $targets = @($assignments | ForEach-Object {
                @{ '@odata.type' = '#microsoft.graph.deviceManagementScriptAssignment'; target = $_.target }
            })
            $targets += @{
                '@odata.type' = '#microsoft.graph.deviceManagementScriptAssignment'
                target        = @{ '@odata.type' = '#microsoft.graph.groupAssignmentTarget'; groupId = $groupId }
            }
            Invoke-MgGraphRequest -Method POST -Uri "/beta/deviceManagement/deviceManagementScripts/$scriptId/assign" -Body @{
                deviceManagementScriptAssignments = $targets
            } -ErrorAction Stop | Out-Null
            Log-Info "Platform script assigned to group '$AssignToGroupName'."
        }

        Remove-Item -LiteralPath $clientPath -Force
        Log-Info "Local copy of the client script deleted; it now lives only in Intune."
        Log-Info "Next: select '$PlatformScriptName' in your device preparation policy (docs/SETUP.md, step 10.4)."
        $clientPath = "(in Intune: $PlatformScriptName)"
    } else {
        Log-Info "No -AssignToGroupName given: upload $clientPath yourself as a platform script (docs/SETUP.md, step 10)."
    }
}
catch {
    Stop-Deployment "Deployment stopped: $($_.Exception.Message)"
}
finally {
    if ($script:ConnectedGraph) { Disconnect-MgGraph -ErrorAction SilentlyContinue | Out-Null }
}

Log-Info "=== Done ==="
Log-Info "Function URL : $functionUrl"
Log-Info "Client script: $clientPath"
Log-Info "Log file     : $LogFile"
exit 0
