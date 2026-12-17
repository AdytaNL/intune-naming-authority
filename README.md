# Intune naming authority

> Part of **[Autopilot V2: from box to desk](https://github.com/AdytaNL/autopilot-v2)**, a chain of five small parts that takes a new Windows laptop from the box to the desk.

**A central service that gives each Windows device a unique, readable computer name during Windows
Autopilot device preparation, such as `NB-ABCD-2612A`, without Intune credentials on the device.**

In short: a small script on the device asks an Azure Function for a name. The Function looks the
device up in its own register and, when needed, checks it against Intune. It reserves a free name
and sends it back. The device sets that name, and it becomes active at the next restart. It runs in
production: I have used it many times, at a customer and on my own virtual machines.

**Jump to:** [Quick start](#quick-start) | [How it works](#how-it-works) |
[Security](#security) | [HTTP contract](#http-contract) | [Tests](#tests)

## The problem: two laptops, one "next free" name

You know the moment. A new laptop comes out of Autopilot, the user signs in, and the device has a
name that tells you nothing. It works. But nobody at the helpdesk can tell from that name what the
device is or how old it is.

I want names like `NB-ABCD-2612A`. Read it from left to right. `NB` means notebook; a desktop gets
`DT`. `ABCD` is the organization code (an example code here). `2612` is the year and the month:
December 2026. The final `A` means it was the first notebook of that month. The next one gets `B`,
then `C`. After `Z` comes `AA`. A colleague who sees such a name knows at a glance what the device
is and roughly how old it is.

Keeping such a running sequence sounds easy. Look up the last name, add one letter, done. But
picking a name is really two steps. Step one: find the next free name. Step two: write down that
you have taken it. Between those two steps there is a gap, however short.

Now picture ten laptops in OOBE at the same moment, all asking for "the next free name". Two of them
look at the same moment, both see that `A` is free, and both take it. You now have two devices with
the same name. A laptop cannot see what the other laptop is doing. So the decision has to be made in
one central place, and something has to turn "find a free name" and "write it down" into one step.

Microsoft does offer a name template in device preparation, and for many situations it is enough.
It works with device association, where you pre-associate devices by CSV upload
([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/device-association/overview)).
The template offers the serial number (`%SERIAL%`) and random digits (`%RAND:x%`), not a running
sequence. You can also give each associated device its own name by hand (**Associated device
name**), but nothing hands out the next free name for you.

When I looked for a ready-made way to hand out a running sequence during Autopilot device
preparation, I did not find one. So I built it.

## The idea: one desk that hands out names

Stop letting every laptop think up its own name. Instead, put one desk in Azure that hands out
names, and let every laptop ask that desk.

Picture a registry desk with one big book. The book has two parts. The first part is the list of
names: one line per name. The second part is the list of devices: one line per device, saying
"this device has this name". I call that second kind of line the **claim**.

A laptop walks up to the desk with its papers: its serial number, its Entra device ID and the MAC
addresses of its network adapters. It asks for a name. The clerk works in this order:

1. **Look in the book.** Has this laptop been here before, with the same papers? Then it gets the
   name in its claim straight away. No new name is reserved, and Intune is not asked.
2. **Check the papers with Intune.** Is the laptop new, or are its papers new (after a reset)? Then
   Intune must confirm that this serial number and this Entra device ID belong to one enrolled
   device. A reset laptop that is found in the book gets its old name back at this point.
3. **Write first, hand out second.** Is the laptop new? Then the clerk writes the next free name on
   its own line in the list of names, and only then hands it over. A line that is written cannot be
   written again by anyone else. That one rule makes the gap between "find" and "write" disappear:
   the clerk does not check whether `A` is free and then write it down. Writing the line *is* taking
   the name. If the line is already written, the clerk simply tries `B`.

In technical terms: the desk is an Azure Function, the book is a register in Azure Table Storage,
and the two parts of the book are the tables `NameReservations` and `DeviceNameClaims`.

What that gives you:

- **One answer per device.** A device that asks again gets the name it already has, so the script
  can run more than once.
- **More than a serial number.** A device is also recognized by its hardware ID, its Entra device ID
  or its network adapters, and placeholder serial numbers are ignored. Every rule is under
  [The function](#the-function).
- **Intune decides who qualifies, the register remembers.** With the pair check (on by default),
  Intune confirms that serial number and Entra device ID belong to one device before a new device
  gets a name or a reset device gets its old one back. If Intune already knows the device under a
  name that fits the convention, that name is kept, after it has been reserved for this device in
  the register.
- **No name is issued twice by the register.** See [What is guaranteed](#what-is-guaranteed).
- **No Intune rights on the device, no storage key anywhere.** The device holds the function URL and
  a function key. The Function reads Intune and Table Storage with its own managed identity: an
  identity that Azure manages for the Function itself, so there is no password or secret to store.

For engineers, the whole route of one request at a glance:

```
Device (Intune platform script, SYSTEM)
  reads Entra device ID (dsregcmd), serial (BIOS), MACs of physical adapters, chassis type
        |
        |  HTTPS POST /api/RenameComputer   (function key)
        v
Azure Function (PowerShell 7.6, system-assigned managed identity)
  1. validate configuration and input; nothing is written before this passes
  2. existing claim in DeviceNameClaims (any key of the device)? -> return that name
  3. list managed devices in Intune (Graph, read only)
  4. pair check: serial number and Entra device ID belong to one Intune device
  5. Intune name fits the convention and can be reserved?    -> use it
     otherwise reserve the first free candidate in NameReservations
  6. write the claim, return the name
        |
        v
Device: Rename-Computer, verified in the registry, active after restart
```

## Step by step: one laptop, from question to name

Let me walk one laptop up to the desk. For each step: what happens, why, and what you see when it
works. The full technical detail of every step follows further down, under
[How it works](#how-it-works).

### Step 1. The laptop asks

**What it is.** During device preparation, Intune runs a small PowerShell script on the laptop.
Intune calls this a platform script. You select it in the device preparation policy, so it runs
during OOBE, before the user reaches the desktop. It runs as SYSTEM. The script collects what the
laptop knows about itself: serial number, hardware ID, Entra device ID, MAC addresses and whether it
is a desktop or a notebook. It sends all of that to the Function and waits for a name.

**Why.** The laptop only asks. It never picks a name itself, so two laptops can never pick the same
one.

**What you see.** Nothing special: the laptop goes through OOBE as usual. On the device, the script
writes its own log to
`C:\ProgramData\Microsoft\IntuneManagementExtension\Logs\Set-ComputerName.log`.

### Step 2. The desk looks in the book

**What it is.** Before it opens the book, the Function checks its own settings and the question. Is
there a valid organization code? A known device type? At least one usable identifier for the device?
With the pair check on, that includes a valid Entra device ID. If anything is off, it refuses and
writes nothing. A missing serial number on its own is no reason to refuse. Some firmware holds
placeholder text instead, such as `To be filled by O.E.M.`; the Function ignores it and identifies the device by what it does have.

Then it looks for a claim under every identifier of the device: serial number (or hardware ID),
Entra device ID and MAC addresses. If the claim carries the same serial number and Entra device ID
as the question, the name comes straight back.

**Why.** A laptop that runs the script a second time gets the same name, without a single question
to Intune.

**What you see.** In the device log, the second run says `ReuseExistingName` with the same name as
the first.

### Step 3. The desk checks the papers with Intune

**What it is.** When the book has no claim for these exact papers, the **pair check** follows. It is
on by default. The Function asks Intune: is there one device with exactly this serial number and
exactly this Entra device ID? Both have to match, in one and the same device record.

This is also how a reset device gets its old name back. It usually has a new Entra device ID, but
the same serial number, so its claim is in the book. Once Intune confirms the new pair, the old name
comes back. And if the register does not know the device at all, but Intune does under a name that
fits the convention, the Function reserves that name for this device and returns it.

**Why.** Only a device that Intune really knows can get a name. A made-up serial number gets
nothing.

**What you see.** You reset a laptop, it goes through Autopilot again, and it comes back with the
same name as before. No list to keep, no renaming afterwards. Right after enrollment, Intune
sometimes does not list the device yet. Then the Function says, in effect, "not yet, try again in 30
seconds", and writes nothing. The laptop waits and asks again. (For engineers: that answer is an
HTTP 503 with `Retry-After: 30`.)

**Tip for devices without a usable serial number.** Such a device is recognized by its hardware ID.
With the pair check on (the default), it only gets its old name back once its old Intune record is
gone. So when you reset such a device, delete its old Intune record first, then run the script
again. Details under [Device key after a reset](#device-key-after-a-reset).

### Step 4. A new name is written before it is handed out

**What it is.** If the device is not recognized, it gets a new name. The Function builds the
candidates: prefix, organization, the month the device enrolled in Intune, and then a letter from
`A` to `ZZ`. That is 702 names per series. A candidate that is already a device name in Intune is
skipped straight away. Then the Function tries to write a line for the first candidate in the list
of names. If that line is already written, the name is taken, and it tries the next one.

**Why.** This is the desk's one rule in action. There is no counter, and there is no "is it free?"
question before the write. Table Storage accepts only one row per key, and the name is the key.
However many laptops in one series ask at the same moment, they all start at `A`. One of them wins
`A`; the others are told it is taken and move on to the next letter. Every laptop ends up with its own
name, no matter how many copies of the Function run at the same time. The tests show it with ten new
devices asking at once: ten different names. (For engineers: a second insert with the same key gets
409 Conflict.)

**What you see.** A name like `NB-ABCD-2612A` in the device log, and a line for it in both tables.

### Step 5. The laptop takes its name

**What it is.** The script accepts only a valid Windows computer name: 1 to 15 letters, digits and
hyphens. It sets the name with `Rename-Computer` and reads it back from the registry to check.

**Why.** Windows only applies a new computer name after a restart. The client does not restart the
device; leave that to your deployment, for example the restart at the end of the
[Autopilot overlay](https://github.com/AdytaNL/autopilot-overlay).

**What you see.** The device log ends with `Computer rename successfully staged in registry`. After
the next restart Windows uses the new name, and from then on Intune and Entra ID show it too.

### Step 6. When the desk cannot answer

**What it is.** A device never guesses its name. If the Function cannot answer, the name stays
unchanged and the deployment stops at the naming script. That last part holds when the script is
selected in the device preparation policy, as in this setup.

**Why.** A guessed name is exactly the duplicate you wanted to avoid. A stopped deployment is
visible and can be retried; a wrong name sits quietly in your inventory.

**What you see.** The script tries several times. If every attempt fails, Intune reports the script
as failed and the user sees the failure page of device preparation. The details, and what happens
when the script runs outside a deployment, are under [The client](#the-client).

## What is guaranteed

These four promises hold for every request, even when many devices ask at the same moment.

- **A name is reserved before it is issued, and a reservation is an insert that only one request can
  win.** `NameReservations` has one row per name (RowKey is the name in upper case). Table Storage
  refuses a second insert with the same key with 409 Conflict, so two requests can never reserve the
  same name, not even at the same moment. Checking first and writing later would leave a gap in
  which a second request picks the same name; the insert closes that gap, because writing the line
  is taking the name.
- **A name taken over from Intune is reserved too.** If the reservation already belongs to another
  device, the Function logs that and issues a new name instead.
- **A new name is never a name that is in the Intune list.** Every candidate that is already the
  `deviceName` of a managed device (case-insensitive) is skipped, even when it is not in the
  register.
- **One claim per device.** If two requests for the same device run at the same time, both get the
  name of the claim that was written first.

The register knows every name it issued and every name Intune listed at the time of a request. Do
you also have names that live outside both, for example servers, devices outside Intune or a device
that was removed from Intune but still exists? Add them to `NameReservations` once, and they are
never issued ([docs/SETUP.md](docs/SETUP.md#names-that-already-exist-before-you-start)). Do the same
for a name you set by hand outside this service.

## The full chain

This repository is one part of a zero-touch setup for Windows Autopilot device preparation. Each part
works on its own. Used together, this is what runs in each phase:

| Phase | What runs | How it reaches the device | What it calls |
|---|---|---|---|
| **1. OOBE** (device preparation, before the desktop) | `Register-CorporateIdentifier.ps1` ([autopilot-corporate-identifier-registration](https://github.com/AdytaNL/autopilot-corporate-identifier-registration)) | Platform script, **selected** in the device preparation policy | Azure Function: adds the device as a corporate identifier |
| | `Set-ComputerName.ps1` ([intune-naming-authority](https://github.com/AdytaNL/intune-naming-authority)) | Platform script, **selected** | Azure Function: claims a unique computer name. The new name takes effect at the restart in phase 3 |
| | `Invoke-SetStaging.ps1` ([intune-staging-category](https://github.com/AdytaNL/intune-staging-category)) | Platform script, **selected** | Automation runbook webhook, `Set`: the device gets the category `Staging` |
| | AutopilotOverlay ([autopilot-overlay](https://github.com/AdytaNL/autopilot-overlay)) and the apps that must be there before the first sign-in, for example Microsoft 365 Apps | Win32 apps, **selected** | |
| **2. First sign-in** | AutopilotOverlay: a full-screen status screen that starts straight after OOBE, without a second sign-in, and waits until every check in `overlay.ini` is green | Already installed in phase 1 | |
| | The apps the overlay waits for, for example a browser and TriggerWHfB ([trigger-whfb](https://github.com/AdytaNL/trigger-whfb)) | Assigned to the device group, **not selected**, and **without** the `Staging` filter | |
| **3. All checks green** | AutopilotOverlay | | Runbook webhook `Clear` (`[StagingWebhook]`): the category `Staging` is removed. Then one restart |
| | Apps that can wait | Assigned with the `Staging` filter in Exclude mode | Arrive at the next check-in after `Clear` |
| **4. After the restart** | TriggerWHfB starts the Windows Hello for Business setup as soon as the user has a PRT. The overlay has removed itself | | |

Only the apps and scripts that are selected in the device preparation policy run during OOBE. Other
apps and scripts assigned to the device group install after the deployment
([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/overview#enrollment-time-grouping)).
An app the overlay waits for must not get the `Staging` filter: it would only arrive after `Clear`,
and `Clear` is only sent once that app is there.

Set the parts up in this order: registration, naming authority, staging category, TriggerWHfB, and
the overlay last, because its `overlay.ini` needs the `Staging` webhook URL and the marker of
TriggerWHfB.

Step by step for the whole chain, including the groups, the assignments and the device preparation
policy: [FULL-CHAIN-SETUP.md](https://github.com/AdytaNL/autopilot-overlay/blob/main/docs/FULL-CHAIN-SETUP.md).

## How it works

This is the reference part: every rule the client and the Function follow, with the settings and
numbers you need to rebuild or tune it.

### The client

`client/Set-ComputerName.ps1` runs as an Intune platform script. It collects:

- **Entra device ID** from `dsregcmd /status`, or, if that gives none, from the subject of the
  device's join certificate (`HKLM\SYSTEM\CurrentControlSet\Control\CloudDomainJoin\JoinInfo`).
- **Serial number** from `Win32_BIOS` (`NotApplicable` is skipped).
- **MAC addresses** of physical network adapters only (`Get-NetAdapter -Physical`), normalized to 12
  upper-case hex digits and sorted.
- **Device prefix** from `Win32_SystemEnclosure` chassis types: desktop chassis types
  (3, 4, 5, 6, 7, 13, 15, 16, 17, 30, 35, 36, 37) give `$DesktopPrefix` (default `DT`), everything
  else, or an unreadable chassis type, gives `$NotebookPrefix` (default `NB`).
- **Organization code** and naming mode (`Standard`) from its Settings block.

**How patient it is.** The client keeps trying when the problem is on the Azure side, and stops at
once when the question itself is wrong. It posts with up to `$MaxRetries` attempts (default 5),
`$RetryDelay` seconds apart (default 30) and a timeout of `$RequestTimeoutSec` per attempt (default
240). It does not retry a 4xx answer, except 408 and 429: the request or the key is wrong and
another attempt gets the same answer. It retries 5xx answers (including 503 while the device is not
yet in the Intune list), 408, 429 and network errors, and logs the response body of every failed
attempt.

With the defaults the client gives up after at most 5 x 240 s + 4 x 30 s = 1,320 seconds, about
22 minutes. Platform scripts time out after 30 minutes
([Microsoft Learn](https://learn.microsoft.com/intune/device-management/tools/run-powershell-scripts-windows)).

**When every attempt fails** (see also [Step 6](#step-6-when-the-desk-cannot-answer)). If every
attempt fails, or the Function rejects the request, the client changes nothing and exits with 1.
The device keeps the name it has, and Intune reports the platform script as failed. What follows depends on
when the script runs:

- **Selected in the device preparation policy:** the whole deployment fails. Microsoft Learn: "If a
  PowerShell script fails, then the deployment fails at this point." Win32, Microsoft Store and
  Enterprise App Catalog apps selected in the policy come after the scripts, so they are not
  installed either
  ([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/tutorial/user-driven/entra-join-workflow)).
  The user sees the failure page with a **Retry** button. With **Allow users to skip setup after
  multiple attempts** on **Yes** there is also a **Continue anyway** button, which lets the
  deployment fail, signs the user in and goes to the desktop
  ([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/tutorial/user-driven/entra-join-autopilot-policy)).
- **Outside the deployment:** Intune runs the script again at the next three check-ins of the Intune
  management extension
  ([Microsoft Learn](https://learn.microsoft.com/intune/device-management/tools/run-powershell-scripts-windows)).

**Leave room in the policy.** The 22 minutes count toward **Minutes allowed before showing
installation error** in the device preparation policy. That limit is for the whole deployment, not
for one script or app (15 to 720 minutes), so leave room for the script next to the apps. In the
[full chain](https://github.com/AdytaNL/autopilot-overlay/blob/main/docs/FULL-CHAIN-SETUP.md), the
three platform scripts together can take up to about 46 minutes in the worst case: naming about 22
minutes, registration about 22 minutes and staging 1.5 minutes. Set **Minutes allowed before
showing installation error** to that plus the time of the apps selected in the policy.

**Setting the name.** It accepts only a returned name of 1 to 15 letters, digits and hyphens. If the
name is already active or already pending in
`HKLM\SYSTEM\CurrentControlSet\Control\ComputerName\ComputerName`, it does nothing; otherwise it
runs `Rename-Computer` and reads that registry value back. The client does not restart the device.

### The function

`function/RenameComputer/run.ps1` (HTTP trigger, `authLevel: function`) handles every request in
the ten steps below. Steps 1 to 4 are the desk checking the question and looking in the book,
steps 5 to 7 are checking the papers with Intune, and steps 8 to 10 are writing the name before
handing it out.

1. **Configuration.** `NAME_PATTERN` must contain `{suffix}` and no other tokens than `{prefix}`,
   `{org}`, `{date}` and `{suffix}`; `NAME_TIME_ZONE` and `NAME_DATE_FORMAT` must work;
   `NAMING_STORAGE_ACCOUNT_NAME` must be set. Otherwise: 500, nothing written.
2. **Input.** `organization` must be 1 to 10 letters or digits; `namingMode` must be `Standard`;
   `devicePrefix` must be in `NAME_DEVICE_PREFIXES`. A serial number with characters that Table
   Storage forbids in keys (`/ \ # ?` and control characters) or longer than 128 characters gives a
   400. A serial number shorter than 4 characters or a known placeholder (`Default string`,
   `To be filled by O.E.M.`, `None`, `N/A`, `0` and a few more) is ignored. Serial numbers are
   compared without spaces, because Intune lists them without spaces (`Default string` becomes
   `Defaultstring`). An Entra device ID that is not a GUID is ignored; with the pair check on, the
   request then gets a 400.
3. **Device key.** The device key is the identifier the claim is stored under. In this order:
   `SERIAL|<serial>` if there is a usable serial number, else `HWID|<uuid>` (the SMBIOS UUID the
   client sends as `hardwareId`), else `ENTRA|<device-id>`, else `MAC|<mac1>_<mac2>...` (sorted,
   physical adapters only). Serial number and hardware ID come first because they survive a reset;
   the Entra device ID usually does not. A hardware ID that is not a GUID, or a known placeholder
   (all zeros, all F's, `03000200-0400-0500-0006-000700080009`), is ignored.
4. **Existing claim.** A claim is stored under one key, but the Function searches under all of
   them. It looks in `DeviceNameClaims` under every key of the device, in the order serial number or
   hardware ID, Entra device ID, MAC; the first claim found wins, so a claim written under another
   key is found too. Its name is returned (`ReuseExistingName`). With the pair check on, this
   happens at once only when serial number and Entra device ID equal the ones stored with the claim;
   otherwise (for example after a reset, with a new Entra device ID) only after the pair check in
   step 6 has passed.
5. **Intune.** The Function lists all managed devices with Microsoft Graph, page by page. On 429 or
   5xx it waits as long as `Retry-After` says (at most 30 seconds per wait) and tries again, at most
   4 attempts per page.
6. **Pair check** (`INTUNE_PAIR_CHECK`, on by default). The device must be in the Intune list with
   this Entra device ID and this serial number. A request without a usable serial number passes
   only if the Intune device with this Entra device ID has no usable serial number either. If there
   is no such device, the answer is 503 with `Retry-After: 30`: right after enrollment the device can
   be missing from the list for a moment, and the client tries again.
7. **Which Intune device.** With the pair check: the device that passed it. Without: a unique match
   on Entra device ID, else on serial number, else (only when there is no usable serial number) on
   Wi-Fi or Ethernet MAC. Several matches count as *multiple enrollments*; the response then carries
   `warning: MultipleIntuneEnrollments`. Several devices with the same serial number are always
   logged as a warning.
8. **Name.**
   - The Intune name fits the full pattern (see [Name layout](#name-layout)) and is a valid computer
     name: the Function reserves it for this device. If the reservation already belongs to another
     device, it logs that, sets `warning: IntuneNameReservedForOtherDevice` and goes on as below.
   - Otherwise a new name, with the Intune enrollment date as date part.
   - No Intune device found, or multiple enrollments: a new name with the current date.
9. **Reservation.** Candidates run from `A` to `Z`, then `AA` to `ZZ`. A candidate that is in the
   Intune list is skipped. A candidate that is not a valid computer name (1 to 15 letters, digits and
   hyphens, not only digits) stops the request with a 500 before anything is written. Every other
   candidate is inserted into `NameReservations`; 409 means taken, so the next one is tried. The
   search starts at `A` every time: a taken name costs one insert, and a name whose reservation you
   deleted on purpose is issued again.
10. **Claim.** The name is written to `DeviceNameClaims` with serial number, prefix, Entra and Intune
    device IDs and a timestamp. If a parallel request for the same device wrote its claim first,
    the Function returns that claim; the name it reserved itself stays unused.

Both tables use `ORG|<organization>` as partition key, so each organization has its own series in
the same register. One Function App can serve several organizations.

Error answers carry `status`, `action`, `code`, `message` and `correlationId`. For 5xx the message
is `Internal error`; the details (storage, Graph, configuration) are only in the function log, under
the same correlation ID as the client log. The client creates a new correlation ID every
time it runs. So when a user calls about a strange name, you take the ID from the device log and
find the whole story in the function log.

### Name layout

The naming convention itself is the easy part. The layout is an app setting, so you can match your
own convention:

| App setting | Default | Meaning |
|---|---|---|
| `NAME_PATTERN` | `{prefix}-{org}-{date}{suffix}` | Tokens: `{prefix}` device type, `{org}` organization code, `{date}` date part, `{suffix}` sequence letters (required) |
| `NAME_DATE_FORMAT` | `yyMM` | .NET date format for `{date}`, invariant culture |
| `NAME_TIME_ZONE` | `UTC` | Time zone for `{date}`, Windows or IANA ID, for example `W. Europe Standard Time` or `Europe/Amsterdam` |
| `NAME_DEVICE_PREFIXES` | `DT,NB` | Device prefixes the Function accepts (letters and digits) |
| `INTUNE_PAIR_CHECK` | `true` | `false` turns the pair check off |

With the defaults, the first notebook of organization `ABCD` in December 2026 is `NB-ABCD-2612A`.
If you are not in UTC, set `NAME_TIME_ZONE`: it decides which month goes into the name.

An Intune name fits the convention when it matches the whole pattern for this prefix and
organization: `{date}` as digits (or letters, for a format such as `MMM`) and `{suffix}` as one or two
letters, case-insensitive. With the defaults: `NB-ABCD-` followed by digits and one or two letters.

Windows allows 15 characters for a computer name, so keep the longest possible name at 15 characters
or less. With the defaults, the organization code can be at most 5 characters for all 702 names of a
month (`NB-ABCDE-2612ZZ`), or 6 for the first 26.

### First run, second run

The first time a device asks, the register does not know it. The Function checks the pair in Intune
(if the device is not listed yet, it answers 503 and the client asks again 30 seconds later),
reserves a name, writes the claim under `SERIAL|<serial>` and answers `AssignNewName`. The client
stages that name with `Rename-Computer`.

The second time, the Function finds the claim and returns the same name with `ReuseExistingName`,
without reserving anything new. On a second run in the same deployment, serial number and Entra
device ID equal the ones stored with the claim, so the answer comes straight from the register,
without a call to Graph. After a reset the device usually comes back with a new Entra device ID, but
with the same serial number. The Function finds the claim under `SERIAL|<serial>`, lets Intune
confirm that the new Entra device ID and the serial number belong to one device, and only then
returns the old name. The serial number is what the device is recognized by, because it is the one
identifier a reset does not change.

This is what that looks like in practice, in the log of one desktop on one day. The client runs as
SYSTEM and writes to `C:\ProgramData\Microsoft\IntuneManagementExtension\Logs\Set-ComputerName.log`.
Times are in UTC; the serial number is replaced by `<serial>` and the organization code by `XYZ`:

```
2026-12-13 16:01:38 [INFO] [SYSTEM] Naming authority response status Success action AssignNewName computer name DT-XYZ-2612C device key SERIAL|<serial>
2026-12-13 16:01:39 [INFO] [SYSTEM] Computer rename successfully staged in registry DT-XYZ-2612C
2026-12-13 16:22:42 [INFO] [SYSTEM] Naming authority response status Success action ReuseExistingName computer name DT-XYZ-2612C device key SERIAL|<serial>
2026-12-13 16:22:42 [INFO] [SYSTEM] Desired computer name already pending in registry
2026-12-13 19:07:18 [INFO] [SYSTEM] Naming authority response status Success action ReuseIntuneExistingName computer name DT-XYZ-2612C device key SERIAL|<serial>
```

At 16:01:38 the register does not know the device yet, so it gets a new name (`AssignNewName`),
and a second later the client has staged it. Twenty minutes later the same script runs again. The
Function recognizes the device by its serial number and returns the same name
(`ReuseExistingName`); the client sees that name already pending and leaves it alone. No second
name, no new reservation.

The last line is from later that evening, after I had rebuilt the whole service with the deployment
script and empty tables. The register no longer knew the device, but Intune did, under a name that
fits the convention. The Function reserved that name for this device and handed it back
(`ReuseIntuneExistingName`). So after a rebuild with empty tables, enrolled devices get their own
names back from Intune, and new devices skip the names Intune already uses. Every request was
answered within four seconds.

### The name during device preparation

Windows gives the device a generated name during setup. The client stages the new name; Windows uses
it after the next restart, and only then do Intune and Entra ID show it. Until then the register is
the source of the name: a second run of the client gets the same name from its claim, and the
reserved name is never issued to another device, even though Intune still lists the old name.

Do not combine this with a device name template or an associated device name from device
association: both would set the name.

## Security

The device holds the Function's URL and its function key in plain text, inside the platform script.
So it is worth knowing exactly what that key can and cannot do. What someone can do with the
function URL and key (for example a local administrator who reads the platform script, or anyone
who can read platform scripts in Intune):

- **With the pair check on (default):** ask for the name of a device of which they know both the
  serial number and the Entra device ID, and thereby create the claim and reservation for that device
  if it has none yet. They get that device's name, nothing else. Requests for devices that are not in
  Intune, or with a serial number that does not belong to the Entra device ID, get a 503 and write
  nothing. The Entra device ID and the serial number are not secrets (they are visible on the device
  and to everyone who can read devices in Intune or Entra ID), so this check stops guessing, typos and
  claims for devices that are not enrolled, not someone who can read your device inventory.
- **With the pair check off:** also reserve names and write claims for any serial number, MAC
  address or Entra device ID, including devices that are not enrolled yet; such a claim would later
  give the real device a name with the wrong prefix or date.
- **In both cases:** no access to Intune, Entra ID or the storage account. Limit who can read
  platform scripts in Intune and rotate the key if it leaks
  ([docs/SETUP.md](docs/SETUP.md#rotate-the-keys)).

In Azure, the Function gets exactly the rights it needs:

- The managed identity has the Graph application permission `DeviceManagementManagedDevices.Read.All`,
  the least privileged permission for listing managed devices
  ([Microsoft Learn](https://learn.microsoft.com/graph/api/intune-devices-manageddevice-list)). It
  does not change anything in Intune.
- The same identity has the role **Storage Table Data Contributor** on the storage account and
  reaches Table Storage over REST with an OAuth token
  ([Microsoft Learn](https://learn.microsoft.com/rest/api/storageservices/authorize-with-azure-active-directory)).
  No account key or connection string is used for the register.

### Shared dock or USB network adapter

A USB network adapter or dock has its own MAC address, and `Get-NetAdapter -Physical` counts it as
physical. Two devices that used the same dock can therefore send the same MAC address. That is why
the MAC address is the last thing the Function looks at. It only matches on MAC when the request has
no usable serial number and its Entra device ID, if any, matches no Intune device. With the pair
check on (default) it never matches on MAC. If you turn the pair check off and have devices without
a usable serial number, a device can be matched to another device's Intune record through a shared
dock. The reservation check then gives it a new name if the other device's name is reserved in the
register, but not if that name came from outside the register.

### Device key after a reset

A device with a usable serial number gets its old name back after a reset, as described under
[First run, second run](#first-run-second-run).

A device without a usable serial number is keyed on its hardware ID (SMBIOS UUID), which also
survives a reset. Intune does not store the hardware ID, so the pair check confirms only the new
Entra device ID. With the pair check on, and to keep two devices that report the same hardware ID apart, the Function
hands out the name of a `HWID|` claim only when the Entra device ID stored with that claim is no
longer in Intune. If it is still there, the device is treated as a different device and keyed on its Entra
device ID. So when you reset such a device, delete its old Intune record first, then run the script
again; as long as the old record is there, the reset device gets a new name. A claim written under
the Entra device ID before the client sent a hardware ID is copied under the hardware ID on the next
request.

A device without a usable serial number and without a usable hardware ID is keyed on the Entra
device ID (or MAC) and gets a new name after a reset.

## Repository layout

```
function/                      Azure Function app (deploy this folder)
  host.json
  RenameComputer/              POST /api/RenameComputer (authLevel: function)
    function.json
    run.ps1
  shared/
    Storage.ps1                Table Storage over REST with the managed identity
    Graph.ps1                  Graph list with retries on 429 and 5xx
client/
  Set-ComputerName.ps1         device script (Intune platform script)
deploy/
  Deploy-NamingAuthority.ps1   one-script setup (Azure, permissions, code, smoke test, Intune)
tests/
  Run-Tests.ps1                parser, ASCII, function and client tests; nothing reaches Azure
  Function.Tests.ps1           function against a local Table Storage emulation and Graph mocks
  Client.Tests.ps1             client with mocks, and as a real 5.1 / 7 process against a stand-in
  Harness.ps1, TableEmulator.cs
docs/
  SETUP.md                     step-by-step setup
```

## Requirements

- Intune and an Azure subscription.
- Windows Autopilot device preparation (Autopilot V2), or any other way to run an Intune platform
  script as SYSTEM.
- Rights to create a Function App and a Storage Account, to assign an Azure role, and to grant a
  Graph application permission to a managed identity.

## Quick start

There are two ways to set it up. Both end in the same place.

**Option A: one script.** From PowerShell 7 in the `deploy` folder:

```powershell
.\Deploy-NamingAuthority.ps1 -TenantId <tenant-id> -SubscriptionId <subscription-id> -Organization ABCD `
    -AssignToGroupName '<device group name>'
```

It creates the Azure resources, grants the permissions, sets the app settings, deploys and tests the
function, fills in the client script, uploads it to Intune and assigns it to the group. The test
calls the Function it has just deployed: a request with an invalid organization code must get a 400,
and, with the pair check on, a request for a device that is not in Intune should get a 503, with
nothing written. If the new permissions are not active yet, the script warns, and you repeat that
test later. Then select the script in your device preparation policy. Details:
[docs/SETUP.md](docs/SETUP.md#option-a-one-script).

**Option B: step by step.** Every step with the commands:
[docs/SETUP.md](docs/SETUP.md#option-b-step-by-step). In short:

1. Create a Storage Account with the tables `DeviceNameClaims` and `NameReservations`.
2. Create a PowerShell 7.6 Function App on the Flex Consumption plan, turn on its system-assigned
   managed identity, grant it `DeviceManagementManagedDevices.Read.All` and the role
   Storage Table Data Contributor on the Storage Account.
3. Set `NAMING_STORAGE_ACCOUNT_NAME` (and, if you want, the `NAME_*` settings) and deploy the
   `function/` folder.
4. Fill in the Settings block of `client/Set-ComputerName.ps1`, upload it as a platform script
   (SYSTEM, 64-bit, signature check off) and select it in your device preparation policy.

Every step in detail: [docs/SETUP.md](docs/SETUP.md).

## Tests

You can run every test yourself, on any Windows machine with PowerShell 7, without Azure:

```powershell
pwsh -File tests/Run-Tests.ps1
```

They check the parser in PowerShell 7 and Windows PowerShell 5.1, check that every file is ASCII,
run the Function against a local Table Storage emulation and Graph mocks, and run the client with
mocks and as a real process against a local stand-in. The function tests include ten new devices
asking at the same time (ten different names), one device asking twice at once, a reset device, a
placeholder serial number, Graph throttling and storage errors. When everything passes, the run
ends with `ALL CHECKS PASSED`.

## HTTP contract

Request body (JSON): `organization`, `namingMode` (`Standard`), `devicePrefix`, `entraDeviceId`,
`serialNumber`, `hardwareId`, `macAddresses` (array), `currentComputerName`, `correlationId`.

| Situation | HTTP | `action` / `code` |
|---|---|---|
| Name from an earlier claim | 200 | `ReuseExistingName` |
| Name kept from Intune | 200 | `ReuseIntuneExistingName` |
| New name reserved | 200 | `AssignNewName` (with `nameSource`; `warning` on multiple enrollments or a taken Intune name) |
| Missing or invalid input | 400 | `InvalidRequest` |
| Pair check: no Intune device with this serial number and Entra device ID | 503 | `DeviceNotInIntune`, header `Retry-After` |
| Configuration error | 500 | `ConfigurationError` |
| All 702 names of the series taken | 500 | `SeriesFull` |
| Storage or Graph error | 500 | `InternalError` |

A successful response contains `status`, `action`, `computerName`, `deviceKey`, `usedExistingClaim`
and `correlationId`. The client sends its own correlation ID (letters, digits and hyphens), so the
client log and the function log share it.

## Good to know when you run it

A few things about how the service behaves day to day, so nothing surprises you.

- **Every request that is not answered straight from an existing claim lists all managed devices in
  Intune, page by page.** An HTTP request to Azure Functions gets at most 230 seconds to answer,
  whatever the function timeout is
  ([Microsoft Learn](https://learn.microsoft.com/azure/azure-functions/functions-scale)). Listing
  all devices must fit within that time; in a tenant where it takes longer, requests end with a
  timeout.
- **A series holds 702 names** (prefix, organization and date part): `A` to `Z`, then `AA` to `ZZ`.
- **Names are not reused.** Reservations stay in `NameReservations` until you delete them.
- **Two requests for the same device at the same moment each reserve a name.** The device gets the
  name of the claim that was written first; the other reservation stays in `NameReservations`
  unused. That is by design, and the Function logs it as a warning (`... was written by a parallel
  request: ... Reservation '<name>' stays unused.`). The Function never deletes rows, so the unused
  name is not issued again until you delete its row yourself. Such a row has the same `DeviceKey`
  as the claim of that device in `DeviceNameClaims`, but a different name.
- **After you change an app setting,** an instance that is still running can answer with the old
  value for about 30 seconds.
- **The rename takes effect after a restart.** The client does not restart the device; leave that to
  your deployment, for example the restart at the end of the
  [Autopilot overlay](https://github.com/AdytaNL/autopilot-overlay).

## What you can do now

Before, a readable running sequence like `NB-ABCD-2612A` was something a laptop could not keep safely
on its own. Two laptops in the same second could end up with the same name.

With this service, one desk in Azure keeps the sequence for every device, at any moment. It
recognizes devices that come back and gives them their old name. It never issues a name twice,
however many laptops ask at once. And its log tells you, under one correlation ID, why it chose each
name. Even after a rebuild with empty tables, enrolled devices get their own names back from Intune,
and new devices skip the names Intune already uses.

Setting it up in your own tenant takes one script: see [Quick start](#quick-start).

## License

MIT. See [LICENSE](LICENSE).
