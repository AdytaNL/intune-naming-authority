# Setup

This guide sets up the naming authority in your own Azure subscription and deploys the client
script with Intune. There are two ways to do it. Both end in the same place.

- **Option A: one script.** Run `deploy/Deploy-NamingAuthority.ps1`. It creates and configures
  everything, tests it, and can upload the client script to Intune for you.
- **Option B: step by step.** Follow steps 1 to 11 if you want to see and control every step, or if
  your organization requires changes to go through its own tooling.

## Before you start (both options)

| You need | Why |
|---|---|
| An Azure subscription | For the Function App and the Storage Account |
| Owner (or Contributor + User Access Administrator) on that subscription | To register resource providers, create resources and assign the storage role |
| Privileged Role Administrator or Global Administrator in Entra ID | To grant a Graph application permission to the managed identity |
| Intune Administrator | To upload and assign the platform script |
| PowerShell 7.2 or later, [Azure CLI](https://learn.microsoft.com/cli/azure/install-azure-cli) 2.60 or later and the module `Microsoft.Graph.Authentication` | The tools the steps use |
| An Entra ID device group for the client script | Normally the device group of your Autopilot device preparation policy |

```powershell
winget install -e --id Microsoft.AzureCLI
Install-Module Microsoft.Graph.Authentication -Scope CurrentUser
```

Downloaded the repository as a zip? Unblock the files first, or Windows refuses to run the scripts:

```powershell
Get-ChildItem -Recurse | Unblock-File
```

---

# Option A: one script

1. Download or clone this repository.
2. Open PowerShell 7 in the `deploy` folder and run:

```powershell
.\Deploy-NamingAuthority.ps1 -TenantId <tenant-id> -SubscriptionId <subscription-id> -Organization ABCD `
    -NameTimeZone 'W. Europe Standard Time' -AssignToGroupName '<device group name>'
```

3. Sign in when asked, to Azure and to Microsoft Graph. An existing sign-in to the same tenant is
   reused. Consent to the listed permissions for yourself only; leave "Consent on behalf of your
   organization" unticked.
4. Wait for `=== Done ===`. The script has then:
   - registered the resource providers `Microsoft.Storage`, `Microsoft.Web`, `Microsoft.Insights`
     and `Microsoft.OperationalInsights` where they were not registered yet;
   - created the resource group, the Storage Account with the tables `DeviceNameClaims` and
     `NameReservations`, and the Function App (Flex Consumption, PowerShell 7.6) with its
     system-assigned managed identity;
   - granted the managed identity the Graph permission `DeviceManagementManagedDevices.Read.All` and
     the role Storage Table Data Contributor on the Storage Account;
   - set `NAMING_STORAGE_ACCOUNT_NAME` and the `NAME_*` settings you passed; app settings you did
     not pass stay as they are;
   - deployed the code from `function\` and checked that the host lists `RenameComputer`;
   - run two smoke tests (see below);
   - written a filled-in client script (`$Organization`, `$NamingAuthorityUrl`, `$FunctionKey`) to
     `%USERPROFILE%\NamingAuthority`;
   - with `-AssignToGroupName`: uploaded it to Intune as a platform script (SYSTEM, 64-bit,
     signature check off), added your group to its assignments (existing assignments stay), and
     deleted the local copy.

   At the end it shows the function URL, where the client script is, and the log file.
5. In your device preparation policy, select the platform script under the scripts allowed during
   deployment (step 10.4 below). The deploy script does not change the policy.

Leave out `-AssignToGroupName` if you prefer to upload the client script yourself (step 10 below).

| Parameter | Default | Meaning |
|---|---|---|
| `-Organization` | (required) | Organization code for the client script, 1 to 10 letters or digits, written in upper case |
| `-NamePattern`, `-NameDateFormat`, `-NameTimeZone`, `-NameDevicePrefixes` | not set | The app settings `NAME_PATTERN`, `NAME_DATE_FORMAT`, `NAME_TIME_ZONE` and `NAME_DEVICE_PREFIXES` (step 6). Not passed: the value already set, or the function default, applies |
| `-AssignToGroupName` | not set | Display name of the device group for the platform script; exactly one group must have that name |
| `-PlatformScriptName` | `Naming authority - Set computer name` | Display name of the platform script. A script with this name is updated, not added again |
| `-Location` | `westeurope` | Azure region |
| `-ResourceGroupName` | `rg-naming-authority` | Resource group |
| `-NamePrefix` | `naming` | Names become `func-naming-<hash>` and `stnaming<hash>`; the hash comes from the subscription and the resource group, so a second run finds the same resources |
| `-FunctionAppName`, `-StorageAccountName` | derived from the prefix | Your own names instead |
| `-OutputFolder` | `%USERPROFILE%\NamingAuthority` | Where the filled-in client script is written |

With `-NameDevicePrefixes`, set the same values in `$DesktopPrefix` and `$NotebookPrefix` of the
client script yourself; the script warns about it and does not change them. A `NAME_PATTERN` without
`{suffix}` or with an unknown token, or a time zone or date format that does not work, stops the
script at the first smoke test with HTTP 500 `ConfigurationError`. The script does not check the
length of the names; keep the longest name at 15 characters or less (step 6).

For a second organization, run the script again with the other `-Organization` and another
`-PlatformScriptName`. With the same `-PlatformScriptName`, the existing platform script would be
overwritten with the client script of the second organization.

**The smoke tests.** Neither test writes a row.

1. A request with an invalid organization code must return HTTP 400 `InvalidRequest`. That shows
   that the function runs, the key works and the app settings pass the configuration check.
2. A request for organization `TEST` with a random Entra device ID must return HTTP 503
   `DeviceNotInIntune`. That shows that the managed identity can read the register (storage role)
   and list the devices in Intune (Graph permission). New permissions can take time to become
   active (see step 9), so the script tries this test for about 5 minutes. If it has not passed by then,
   the script logs a warning and finishes the rest; repeat the test of step 9 later. With
   `INTUNE_PAIR_CHECK` set to `false` the script skips this test, because the function would then
   issue and write a name.

Running the script again is safe: it reuses what exists and updates the rest. The log is written to
`%LOCALAPPDATA%\Microsoft\IntuneManagementExtension\Logs\Deploy-NamingAuthority.log`.

The filled-in client script contains the function key. Keep it out of source control.

**What stays manual:**

- Select the platform script in the device preparation policy (step 10.4), and set **Minutes
  allowed before showing installation error** high enough (see step 10).
- Add the names of devices that are not in Intune to `NameReservations`
  ([Names that already exist before you start](#names-that-already-exist-before-you-start)).
- Test with a real device ([step 11](#11-on-a-device)).

---

# Option B: step by step

All names below are examples; use your own resource group, region and names. Run every block below
in the same PowerShell 7 window, signed in with `az login` to the right tenant and subscription:

```powershell
$rg       = 'rg-naming-authority'
$location = 'westeurope'
$storage  = 'stnamingauthority001'      # globally unique, lower case letters and digits
$app      = 'func-naming-authority-001' # globally unique, becomes part of the URL
```

## 1. Storage Account and tables

On a brand-new subscription the resource providers may not be registered yet; Azure then answers
for example `MissingSubscriptionRegistration`
([Microsoft Learn](https://learn.microsoft.com/azure/azure-resource-manager/troubleshooting/error-register-resource-provider)).
Register them first, as the deploy script does. On a subscription where they are registered already,
this changes nothing:

```powershell
foreach ($p in 'Microsoft.Storage','Microsoft.Web','Microsoft.Insights','Microsoft.OperationalInsights') {
    az provider register --namespace $p --wait
}
```

Then create the resource group, the Storage Account and the tables:

```powershell
az group create --name $rg --location $location
az storage account create --name $storage --resource-group $rg --location $location --sku Standard_LRS --min-tls-version TLS1_2
az storage table create --name DeviceNameClaims --account-name $storage --auth-mode key
az storage table create --name NameReservations --account-name $storage --auth-mode key
```

`NameReservations` holds one row per issued name, `DeviceNameClaims` one row per device. The table
names are fixed in the code. Creating the tables uses your own access once; the function itself never
uses an account key (step 5).

## 2. Function App

Create a Function App on the **Flex Consumption** plan with the **PowerShell 7.6** runtime.
Application Insights is created with it.

```powershell
az functionapp create --name $app --resource-group $rg --storage-account $storage `
    --flexconsumption-location $location --runtime powershell --runtime-version 7.6
```

The code has no module dependencies, so there is no `requirements.psd1` and no `profile.ps1`.

## 3. Managed identity

```powershell
az functionapp identity assign --name $app --resource-group $rg
$principalId = az functionapp identity show --name $app --resource-group $rg --query principalId -o tsv
```

## 4. Graph permission for the managed identity

The function lists Intune managed devices (`GET /deviceManagement/managedDevices`). The least
privileged application permission for that call is `DeviceManagementManagedDevices.Read.All`
([Microsoft Learn](https://learn.microsoft.com/graph/api/intune-devices-manageddevice-list)).

The portal cannot grant application permissions to a managed identity, so use Graph PowerShell,
signed in as a Global Administrator or Privileged Role Administrator. A new managed identity can take
a minute to appear in Entra ID; if the last command returns 404, wait and run it again.

```powershell
Connect-MgGraph -Scopes 'AppRoleAssignment.ReadWrite.All','Application.Read.All'

$graphSp = (Invoke-MgGraphRequest GET "/v1.0/servicePrincipals?`$filter=appId eq '00000003-0000-0000-c000-000000000000'").value[0]
$role    = $graphSp.appRoles | Where-Object { $_.value -eq 'DeviceManagementManagedDevices.Read.All' }

Invoke-MgGraphRequest POST "/v1.0/servicePrincipals/$principalId/appRoleAssignments" -Body @{
    principalId = $principalId
    resourceId  = $graphSp.id
    appRoleId   = $role.id
}
```

`00000003-0000-0000-c000-000000000000` is the well-known application ID of Microsoft Graph.

## 5. Storage permission for the managed identity

The function reaches Table Storage with an OAuth token of its managed identity, not with a key.

```powershell
$storageId = az storage account show --name $storage --resource-group $rg --query id -o tsv
az role assignment create --assignee-object-id $principalId --assignee-principal-type ServicePrincipal `
    --role 'Storage Table Data Contributor' --scope $storageId
```

## 6. App settings

```powershell
az functionapp config appsettings set --name $app --resource-group $rg --settings `
    "NAMING_STORAGE_ACCOUNT_NAME=$storage"
```

| Setting | Default | Meaning |
|---|---|---|
| `NAMING_STORAGE_ACCOUNT_NAME` | (required) | Storage Account with the two tables |
| `NAME_PATTERN` | `{prefix}-{org}-{date}{suffix}` | Name layout, see below |
| `NAME_DATE_FORMAT` | `yyMM` | .NET date format for `{date}` (invariant culture) |
| `NAME_TIME_ZONE` | `UTC` | Time zone for `{date}`, for example `W. Europe Standard Time` or `Europe/Amsterdam` |
| `NAME_DEVICE_PREFIXES` | `DT,NB` | Comma-separated device prefixes the function accepts |
| `INTUNE_PAIR_CHECK` | `true` | Issue a name only when the serial number and Entra device ID of the request belong to one Intune device. See the README, section Security. |

Add the optional settings to the same command, for example `"NAME_TIME_ZONE=W. Europe Standard Time"`.
No connection string is needed for the register.

### Name layout

`NAME_PATTERN` uses four tokens; any other `{...}` makes the function answer with a configuration
error:

| Token | Value |
|---|---|
| `{prefix}` | The device prefix sent by the client: `$DesktopPrefix` or `$NotebookPrefix` (default `DT` / `NB`) |
| `{org}` | The organization code from the client's `$Organization`, in upper case (1 to 10 letters or digits) |
| `{date}` | The current date (new device) or the Intune enrollment date, formatted with `NAME_DATE_FORMAT` in `NAME_TIME_ZONE` |
| `{suffix}` | Sequence letters: `A` to `Z`, then `AA` to `ZZ` (702 per series). Required. |

With the defaults, the second notebook of organization `ABCD` in October 2026 gets `NB-ABCD-2610B`.

Keep the longest possible name at 15 characters or less. A candidate that is not a valid computer
name stops the request with a configuration error before anything is written. Each organization code
is a separate series; if you leave `{org}` out of the pattern, two organizations can get the same name.

If you change `NAME_DEVICE_PREFIXES`, set the same values in `$DesktopPrefix` and `$NotebookPrefix`
in the client script.

## 7. Deploy

Run this from the root folder of the repository, in PowerShell 7. Windows PowerShell 5.1
`Compress-Archive` writes the paths in the zip with backslashes (`RenameComputer\function.json`).
The Linux host of Flex Consumption then finds no functions, and the URL returns 404. PowerShell 7
writes them with `/` (`RenameComputer/function.json`).

```powershell
Compress-Archive -Path .\function\* -DestinationPath .\function.zip -Force

# Check: every path in the zip uses /, none uses a backslash
$zip = [IO.Compression.ZipFile]::OpenRead((Resolve-Path .\function.zip))
$zip.Entries.FullName; $zip.Dispose()

az functionapp deployment source config-zip --name $app --resource-group $rg --src .\function.zip
az functionapp function list --name $app --resource-group $rg --query "[].name" -o tsv
```

The paths must look like `RenameComputer/function.json`, and the last command must list
`RenameComputer`. If it lists nothing, the host found no functions: build the zip again in
PowerShell 7 and deploy it again.

## 8. Function URL and key

```powershell
$appHost = az functionapp show --name $app --resource-group $rg --query "properties.defaultHostName || defaultHostName" -o tsv
$url   = "https://$appHost/api/RenameComputer"
$key   = az functionapp keys list --name $app --resource-group $rg --query functionKeys.default -o tsv
$url
```

`$url` must contain the host name, for example `https://<your-function-app>.azurewebsites.net/api/RenameComputer`.
Newer versions of the Azure CLI (for example 2.90) return the host name under
`properties.defaultHostName`, older versions at the top level as `defaultHostName`; the query
above takes whichever is there. A URL that starts with `https:///` means the host name was empty.

Anyone with the URL and the key can request computer names (see the README, section Security).
Share them only with the people who configure the client script.

## 9. Test without a device

With the pair check on, the function only answers for a device that is in Intune. Use the Entra
device ID and serial number of an enrolled test device (Intune admin center > Devices > the device >
Hardware), and a test organization code, so its rows are easy to find and delete.

```powershell
$body = @{
    organization  = 'TEST'
    namingMode    = 'Standard'
    devicePrefix  = 'NB'
    serialNumber  = '<serial-of-test-device>'
    entraDeviceId = '<entra-device-id-of-test-device>'
    macAddresses  = @()
    correlationId = 'setup-test-001'
} | ConvertTo-Json
Invoke-RestMethod -Method Post -Uri $url -Headers @{ 'x-functions-key' = $key } -ContentType 'application/json' -Body $body
```

Expected: `status` `Success`, `action` `AssignNewName`, a name such as `NB-TEST-2610A`. Run it again:
`ReuseExistingName` with the same name. With a serial number that does not belong to the device:
HTTP 503 `DeviceNotInIntune`, and nothing is written.

No enrolled device yet? Send any GUID as `entraDeviceId` and a test serial number such as
`TEST-0001`. The answer HTTP 503 `DeviceNotInIntune` shows that the key, the managed identity, the
read access of the storage role and the Graph permission work: the function has read the register
and listed the devices in Intune. Nothing is written. This is the second smoke test of the deploy
script. The full test then follows in step 11.

Delete the test rows afterwards (see [Daily management](#daily-management)): the row with
PartitionKey `ORG|TEST` in both tables.

Until the new permissions are active, the first call may return 500 `InternalError`. An Azure role
assignment, such as the storage role, can take up to 10 minutes to take effect
([Microsoft Learn](https://learn.microsoft.com/azure/role-based-access-control/troubleshooting)).
Managed identity tokens are cached for around 24 hours, so if the function fetched a token before a
permission was granted, it can take several hours before the function has that permission
([Microsoft Learn](https://learn.microsoft.com/entra/identity/managed-identities-azure-resources/managed-identity-best-practice-recommendations)).
Wait until this test passes before you test with a real device.

Changed an app setting just before the test? An instance that is still running can answer with the
old value for about 30 seconds. Run the test again before you look for another cause.

## 10. Client script in Intune

1. Copy `client/Set-ComputerName.ps1` to a folder of your own, outside the clone of this
   repository, and fill in the Settings block there. The function URL and key are secrets; this
   way they never end up in a commit:

```powershell
$Organization       = 'ABCD'
$NamingMode         = 'Standard'          # leave as is
$NamingAuthorityUrl = 'https://<your-function-app>.azurewebsites.net/api/RenameComputer'
$FunctionKey        = '<function-key>'
$DesktopPrefix      = 'DT'
$NotebookPrefix     = 'NB'
$MaxRetries         = 5                   # attempts in total
$RetryDelay         = 30                  # seconds between attempts
$RequestTimeoutSec  = 240                 # per attempt
```

   The URL ends at `/RenameComputer`; the key goes into `$FunctionKey`. The script stops with an
   error while placeholders are left. With the defaults the client keeps trying for about 2.5 minutes
   when the function answers, which covers a cold start of the Function App and a device that
   Intune does not list yet. When every request runs into its timeout, the client runs at most
   5 x 240 s + 4 x 30 s = 1,320 seconds, about 22 minutes, before it gives up. Platform scripts time
   out after 30 minutes
   ([Microsoft Learn](https://learn.microsoft.com/intune/device-management/tools/run-powershell-scripts-windows)).
2. Intune admin center > **Devices** > **Windows** > **Scripts and remediations** >
   **Platform scripts** > **Add** > **Windows 10 and later**:
   - Run this script using the logged on credentials: **No** (runs as SYSTEM)
   - Enforce script signature check: **No** (the script is not signed; with **Yes** it must be signed
     by a trusted publisher)
   - Run script in 64-bit PowerShell host: **Yes**
3. Assign it to the device group of your Autopilot device preparation policy.
4. In the device preparation policy, select the script under the scripts allowed during deployment.
   Only selected scripts run during the deployment; other scripts assigned to the device group run
   after it
   ([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/overview)).

No device group or device preparation policy yet? Create the device group as described in
[FULL-CHAIN-SETUP.md](https://github.com/AdytaNL/autopilot-overlay/blob/main/docs/FULL-CHAIN-SETUP.md#1-groups)
step 1 and the policy as in [step 12](https://github.com/AdytaNL/autopilot-overlay/blob/main/docs/FULL-CHAIN-SETUP.md#12-device-preparation-policy)
there, then do items 3 and 4 above.

**When the client gives up during the deployment.** After all attempts, or when the function rejects
the request, the client exits with 1. For a script selected in the device preparation policy that
means: "If a PowerShell script fails, then the deployment fails at this point"
([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/tutorial/user-driven/entra-join-workflow)).
Win32, Microsoft Store and Enterprise App Catalog apps selected in the policy are installed after
the scripts, so they are not installed either. The user sees the failure page with **Retry**. With
**Allow users to skip setup after multiple attempts** on **Yes** the page also has **Continue
anyway**, which lets the deployment fail, signs the user in and goes to the desktop
([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/tutorial/user-driven/entra-join-autopilot-policy)).

**Minutes allowed before showing installation error** in the device preparation policy applies to
the whole deployment, not to one script or app (15 to 720 minutes). The client can use up to about
22 minutes of it, so set the value high enough for the client and the selected apps together.
In the [full chain](https://github.com/AdytaNL/autopilot-overlay/blob/main/docs/FULL-CHAIN-SETUP.md),
the three platform scripts together can take up to about 46 minutes in the worst case: naming about
22 minutes, registration about 22 minutes and staging 1.5 minutes. Set **Minutes allowed before
showing installation error** to that plus the time of the apps selected in the policy.

One Function App can serve several organizations: use one client script per organization, each with
its own `$Organization`, and the same URL and key.

## 11. On a device

1. Provision a test device through your device preparation policy.
2. Open `C:\ProgramData\Microsoft\IntuneManagementExtension\Logs\Set-ComputerName.log`.
3. The log ends with a line like:

```
[INFO] [SYSTEM] Computer rename successfully staged in registry NB-ABCD-2610A
```

   When the script runs again on the same device, the response has `action` `ReuseExistingName`
   and the log ends with `Desired computer name already pending in registry` (before the restart)
   or `Current computer name already equals desired computer name` (after it).

4. After the next restart the new name is active.

---

# Run the tests

The repository has tests that run on any Windows machine with PowerShell 7, without Azure:

```powershell
pwsh -File .\tests\Run-Tests.ps1
```

They check the parser in PowerShell 7 and Windows PowerShell 5.1, run the function against a local
Table Storage emulation and Graph mocks, and run the client with mocks and as a real process against
a local stand-in. Part of the client tests reads the serial number, network adapters and
`dsregcmd /status` of the machine you run them on; nothing is changed on it.

---

# Daily management

### See which names are issued

Storage Account > **Storage browser** > **Tables** > **DeviceNameClaims**:

| PartitionKey | RowKey | ClaimedName | SerialNumber | CreatedUtc |
|---|---|---|---|---|
| `ORG\|ABCD` | `SERIAL\|SN-0001` | `NB-ABCD-2610A` | `SN-0001` | `2026-10-15T...` |

`NameReservations` has one row per issued or taken-over name (RowKey is the name in upper case), with
the device key.

### Names that already exist before you start

Names in Intune are skipped automatically. Names of devices that are not in Intune (for example
servers or devices outside Intune) are not known to the function: add them to `NameReservations`
(PartitionKey `ORG|<organization>`, RowKey the name in upper case, `DeviceKey` for example
`MANUAL`), so they are never issued.

### Give a device a new name

1. In **DeviceNameClaims**, delete the row of the device.
2. In **NameReservations**, open the row of the old name and set `DeviceKey` to a value that is not
   a device key, for example `RETIRED`. Do not delete the row: without a claim, the function looks
   the device up in Intune, and if its Intune name fits the convention, it reserves that name for
   the device again and the device keeps it.
3. Run the client script on the device again (as administrator).

The function now sees the old name as reserved for another device. It issues a new name, with the
Intune enrollment date as date part, and the response carries
`warning: IntuneNameReservedForOtherDevice`. The new name takes effect after the next restart. The
row with `RETIRED` keeps the old name from being issued again; delete it once the device shows its
new name in Intune if the old name may be issued again.

### Add an organization

Copy the client script, set `$Organization` to the new code, keep URL and key, and upload it in Intune
for that organization's devices. With the deploy script: run it again with the new `-Organization`
and another `-PlatformScriptName` (see [Option A](#option-a-one-script)).

---

# Troubleshooting

| What you see in the client log | Likely cause |
|---|---|
| `Settings are not filled in` | Placeholders left in the Settings block |
| A network error on every attempt | Function App stopped or not reachable, no internet on the device, or wrong URL |
| `HTTP 401` | Wrong function key |
| `HTTP 400` with `organization`, `devicePrefix` or `serialNumber` in the body | Organization code not 1 to 10 letters or digits, unknown device prefix (check `NAME_DEVICE_PREFIXES`), or a serial number with forbidden characters |
| `HTTP 400` with `entraDeviceId is required` | The client found no Entra device ID; the device is not Entra joined yet |
| `HTTP 503` `DeviceNotInIntune` on every attempt | Intune does not list this device with this serial number and Entra device ID yet, or several stale records exist; check the device in Intune |
| `HTTP 500` `ConfigurationError` | App settings: `NAMING_STORAGE_ACCOUNT_NAME` missing, `NAME_PATTERN` without `{suffix}` or with an unknown token, a name longer than 15 characters, or an unknown time zone. The function log names the setting. |
| `HTTP 500` `InternalError` | Storage role or Graph permission not active yet, or a storage or Graph outage. The function log has the details. |
| `HTTP 500` `SeriesFull` | All 702 names of this prefix, organization and month are taken |
| `warning: MultipleIntuneEnrollments` | Several Intune records match this device; remove the stale ones in Intune |
| `warning: IntuneNameReservedForOtherDevice` | The device's Intune name is reserved for another device; it got a new name |
| `Computer rename successfully staged`, but the old name after restart | Restart again; the name is set in the registry and applies after a restart |

The function logs every step with the correlation ID from the client log. In Application Insights:

```kusto
traces
| where timestamp > ago(1h)
| where message has "<correlation-id>"
| project timestamp, message
| order by timestamp asc
```

# Rotate the keys

There is no storage key to rotate: the function uses its managed identity.

- **Function key:** `az functionapp keys set --name <app> --resource-group <rg> --key-type functionKeys --key-name default`
  (a new value is generated), then upload the client script with the new key. Devices that run the
  old script in between get HTTP 401 and log it; they get a name on a later run.

# Remove everything

```powershell
az group delete --name <resource-group> --yes
```

Then delete the platform script in Intune. The managed identity is deleted with the Function App,
and its Graph permission with it. The storage role goes because its scope, the Storage Account, is
deleted with the resource group; Azure does not delete role assignments when it deletes a managed
identity
([Microsoft Learn](https://learn.microsoft.com/entra/identity/managed-identities-azure-resources/managed-identity-best-practice-recommendations)).
