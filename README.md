# Zabbix Agent 2 Auto-Deploy for Windows

[![CI](https://github.com/EddyBouchouareb/zabbix-agent2-autodeploy/actions/workflows/ci.yml/badge.svg)](https://github.com/<owner>/zabbix-agent2-autodeploy/actions/workflows/ci.yml)
![PowerShell](https://img.shields.io/badge/PowerShell-5.1%20%7C%207.x-5391FE?logo=powershell&logoColor=white)
![Zabbix](https://img.shields.io/badge/Zabbix-6.4%2B%20%7C%207.x-D40000?logo=zabbix&logoColor=white)
![Windows Server](https://img.shields.io/badge/Windows%20Server-2012%20R2%2B-0078D6?logo=windows&logoColor=white)
![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)

A single PowerShell script, run on the server to be monitored, that **installs Zabbix Agent 2** and **registers the host in Zabbix** with the right host group, template, tags and inventory. Every decision comes from a declarative configuration file: the networks of each site, the host naming convention and role rules (SQL Server, RDS, name patterns, services).

```powershell
.\Deploy-ZabbixAgent.ps1                  # Simulate (default): read-only checks and a summary
.\Deploy-ZabbixAgent.ps1 -Mode Install    # Apply: create the host, install and verify the agent
```

---

## Table of contents

- [Why this project](#why-this-project)
- [Features](#features)
- [How it works](#how-it-works)
- [Algorithm](#algorithm)
- [Design decisions](#design-decisions)
- [Requirements](#requirements)
- [Quick start](#quick-start)
- [Configuration reference](#configuration-reference)
- [Parameters](#parameters)
- [Example output](#example-output)
- [Exit codes](#exit-codes)
- [Deploying at scale](#deploying-at-scale)
- [Security](#security)
- [Troubleshooting](#troubleshooting)
- [Testing](#testing)
- [Project structure](#project-structure)
- [Roadmap](#roadmap)
- [Contributing](#contributing)
- [License](#license)

---

## Why this project

Adding a Windows server to Zabbix by hand takes about ten steps, and each one can be skipped or done wrong:

| Common mistake | Consequence |
|---|---|
| Agent `Hostname` differs from the Zabbix host name | Active checks never arrive, **with no error displayed** |
| Wrong host group | Wrong permissions, maintenance windows and alert recipients |
| Missing or duplicated template | Nothing is monitored, or everything twice |
| Misspelled tag | The host disappears from filters and dashboards |
| Port 10050 closed | Red ZBX availability icon |
| IP already used by an old host | Two hosts for one machine, split history |

Zabbix **autoregistration** does not solve everything: its conditions only use the host name, host metadata and proxy, **never the IP address**. Placing a host according to its subnet therefore needs logic on the client side.

This script inverts the approach: **the server describes itself**, applies the organisation's rules, then creates its own host through the API **before** the agent starts. There is no race between the agent and an autoregistration action, and no duplicate.

## Features

- **Site resolution from IP addresses**, with networks written as `10.10.1.0` (/24) or in CIDR notation (`10.10.128.0/17`). The most specific network wins.
- **Naming convention check**: the computer name must start with the site prefix (`PAR`, `LYO`, `LIL`...).
- **Unclassified group** (`ACME - <SITE> - UNCLASSIFIED`) when the name and the network disagree, instead of blocking.
- **Declarative role rules**, evaluated in priority order: SQL Server instance, name pattern, Windows feature, Windows service, default.
- **Exactly one template per host** (`ACME - <SITE> - <ROLE>`), with automatic fallback to the next role when a template does not exist on the site.
- **`-OnCall` switch** adding an on-call host group and tags.
- **Automatic inventory**, pre-filled with OS, architecture, vendor, model, serial number and site.
- **Duplicate protection**: an existing host with the same name is **never modified** (only reported), and an IP already used by another host stops the installation.
- **Silent installation** of the agent MSI with `Server`, `ServerActive`, `Hostname` and `ListenPort` set.
- **Migration** from the legacy Zabbix Agent (v1) with `-ReplaceLegacyAgent`.
- **Firewall rule** opening the agent port to the Zabbix server addresses **only**.
- **End-to-end verification**: waits until Zabbix reports the agent as available.
- **Safe by default**: Simulate mode, timestamped log file, meaningful exit codes.
- **No dependency**: Windows PowerShell 5.1 out of the box, PowerShell 7 supported.
- **Tested and linted** in CI on Windows PowerShell 5.1 and PowerShell 7 (Pester, PSScriptAnalyzer).

## How it works

```mermaid
flowchart LR
    subgraph SRV["Windows server to monitor"]
        S["Deploy-ZabbixAgent.ps1"]
        C[("config.psd1")]
        AG["Zabbix Agent 2"]
    end
    MSI[("MSI share<br/>or script folder")]
    subgraph ZBX["Zabbix server"]
        API["JSON-RPC API<br/>api_jsonrpc.php"]
        ZS["zabbix_server"]
    end

    C -->|"rules"| S
    S -->|"(1) read: groups, templates,<br/>hosts, interfaces"| API
    S -->|"(2) host.create: groups + template<br/>+ tags + inventory"| API
    MSI -->|"(3) local copy<br/>then msiexec /qn"| AG
    AG -->|"TCP 10051: active checks"| ZS
    ZS -->|"TCP 10050: passive checks"| AG
```

In Simulate mode the script only **reads** from Zabbix. The single write operation is `host.create`, in Install mode, and only when the host does not exist yet.

## Algorithm

### Steps

```mermaid
flowchart TD
    A(["Start"]) --> B["Step 0: load and validate config.psd1"]
    B --> C["Step 1: collect name, IPv4 addresses, SQL instances,<br/>features, services"]
    C --> D["Step 2: resolve the site from the networks"]
    D --> E["Step 3: check the host name prefix"]
    E --> F["Step 4: select host groups and tags"]
    F --> G["Step 5: evaluate role rules"]
    G --> H["Step 6: validate against the Zabbix API"]
    H --> I["Step 7: inspect the local agent and installer"]
    I --> J{"Mode"}
    J -->|"Simulate"| K(["Summary, no change"])
    J -->|"Install"| L["Step 8: create host, install agent,<br/>firewall, service, availability check"]
    L --> M(["Exit code"])
```

The decision logic (steps 2 to 5) is implemented as **pure functions** that receive the collected host information. They have no side effect and are covered by unit tests.

### Pseudocode

```text
validate configuration (sections, networks, duplicates, prefixes, role types)   else exit 8
NAME  <- computer name in upper case
ADDRS <- IPv4 addresses except 127.x and 169.254.x

MATCHES <- (address, network) pairs where address belongs to network
if MATCHES is not empty:
    (IP, SITE)   <- match with the longest prefix
    UNCLASSIFIED <- NAME does not start with SITE.HostPrefix
else if NAME starts with the HostPrefix of a site:
    SITE <- that site ; IP <- address of the interface holding the default gateway
    UNCLASSIFIED <- true
else:
    exit 2

GROUP <- -ForceGroup
      or UnclassifiedGroupFormat(SITE)            if UNCLASSIFIED
      or first SITE.GroupRules[i].Group           whose NameLike matches NAME
      or SITE.DefaultGroup
if -OnCall: GROUPS += OnCall.Group ; TAGS += OnCall.Tags

CANDIDATES <- role rules that match, in configuration order (or -ForceRole)
TEMPLATE   <- first TemplateFormat(SITE, ROLE) that exists in Zabbix              else exit 5

if a host named NAME exists:          change nothing, report differences
if IP is used by another host:        exit 3 (unless -AllowIPConflict)
if legacy agent v1 is installed:      exit 6 (unless -ReplaceLegacyAgent)

if Simulate: print summary, exit 0
host.create(NAME, IP, GROUPS, TEMPLATE, TAGS, inventory)
uninstall legacy agent if requested
install MSI (Server, ServerActive, Hostname = NAME, ListenPort)
allow TCP ListenPort from the Zabbix server addresses only
start the service, wait for availability
```

### Step 2: which network does the host belong to?

Each declared network is normalised to CIDR (`10.10.1.0` becomes `10.10.1.0/24`). Every host address is tested against every network with integer arithmetic only:

```text
number(a.b.c.d) = a * 2^24 + b * 2^16 + c * 2^8 + d
size            = 2^(32 - prefixLength)
start           = floor(number(networkAddress) / size) * size
address in network  <=>  start <= number(address) < start + size
```

Example with `10.10.130.25` and `10.10.128.0/17`:

| Computation | Value |
|---|---|
| number(10.10.128.0) | 168,460,288 |
| size = 2^(32 - 17) | 32,768 |
| start | 168,460,288 |
| end (exclusive) | 168,493,056 |
| number(10.10.130.25) | 168,460,825, **inside the network** |

**Longest prefix wins.** If LYON declared `10.10.0.0/16` and PARIS `10.10.1.0/24`, the address `10.10.1.20` belongs to PARIS. The other matches are reported as warnings. Overlapping networks are allowed; the same network declared twice is a configuration error.

### Steps 2 to 4: site and host group

```mermaid
flowchart TD
    A["Host IPv4 addresses"] --> B{"Address in a<br/>declared network?"}
    B -->|"yes"| C["SITE = site of the most<br/>specific network"]
    B -->|"no"| D{"Name starts with<br/>a known prefix?"}
    D -->|"no"| X["Exit code 2:<br/>site not found"]
    D -->|"yes"| E["SITE = site of the prefix<br/>IP = default route interface<br/>status: unclassified"]
    C --> F{"Name starts with<br/>the SITE prefix?"}
    F -->|"yes"| G["status: compliant"]
    F -->|"no"| H["status: unclassified"]
    E --> I{"-ForceGroup?"}
    G --> I
    H --> I
    I -->|"yes"| J["Forced group"]
    I -->|"no"| K{"Unclassified?"}
    K -->|"yes"| L["ACME - SITE - UNCLASSIFIED"]
    K -->|"no"| M{"A GroupRules<br/>pattern matches?"}
    M -->|"yes"| N["Group of the rule"]
    M -->|"no"| O["DefaultGroup of the site"]
    J --> P{"-OnCall?"}
    L --> P
    N --> P
    O --> P
    P -->|"yes"| Q["+ on-call group<br/>+ on-call tags"]
    P -->|"no"| R(["Final groups and tags"])
    Q --> R
```

Decision matrix with the example configuration:

| Address | Computer name | Site | Primary group |
|---|---|---|---|
| 10.10.1.20 (PARIS network) | `PARSRV01` | PARIS | `ACME - PARIS - SERVERS` |
| 10.10.1.21 (PARIS network) | `PARERPP01` | PARIS | `ACME - PARIS - ERP` (rule `PARERP*`) |
| 10.10.1.22 (PARIS network) | `LYOSRV07` | PARIS (the network wins) | `ACME - PARIS - UNCLASSIFIED` |
| 172.16.0.5 (no network) | `LILSRV02` | LILLE (from the name) | `ACME - LILLE - UNCLASSIFIED` |
| 172.16.0.6 (no network) | `SRV-TEST` | none | exit code 2 |

> The unclassified group does not prevent monitoring: the host still receives its template and reports immediately. Review these groups regularly in **Monitoring > Hosts** and move the hosts to their final group.

### Step 5: role and template

All rules are evaluated in order; every match becomes a candidate. The linked template is the one of the **first candidate whose template exists in Zabbix** for the site.

```mermaid
flowchart LR
    R1{"MSSQL<br/>SQL Server instance<br/>Express excluded"} -->|"no"| R2{"ERP PROD<br/>name like<br/>PREFIX + ERPP*"}
    R2 -->|"no"| R3{"ERP TEST<br/>name like<br/>PREFIX + ERPT*"}
    R3 -->|"no"| R4{"ARR<br/>name like *ARR*"}
    R4 -->|"no"| R5{"RDS<br/>feature<br/>RDS-RD-Server"}
    R5 -->|"no"| R6["WINDOWS<br/>Default rule"]
    R1 -->|"yes"| T{"Template<br/>ACME - SITE - ROLE<br/>exists?"}
    R2 -->|"yes"| T
    R3 -->|"yes"| T
    R4 -->|"yes"| T
    R5 -->|"yes"| T
    R6 --> T
    T -->|"yes"| OK(["Template linked"])
    T -->|"no: next candidate"| T
```

| Role | Rule (example configuration) | Template for PARIS |
|---|---|---|
| `MSSQL` | SQL Server instance registered, Express edition excluded | `ACME - PARIS - MSSQL` |
| `ERP PROD - WINDOWS` | Name like `{Prefix}ERPP*`, e.g. `PARERPP01` | `ACME - PARIS - ERP PROD - WINDOWS` |
| `ERP TEST - WINDOWS` | Name like `{Prefix}ERPT*` | `ACME - PARIS - ERP TEST - WINDOWS` |
| `ARR WINDOWS` | Name contains `ARR` | `ACME - PARIS - ARR WINDOWS` |
| `RDS WINDOWS` | Windows feature `RDS-RD-Server` installed | `ACME - PARIS - RDS WINDOWS` |
| `WINDOWS` | Default rule, always true | `ACME - PARIS - WINDOWS` |

### Step 6: checks against Zabbix

| Check | API method | When it fails |
|---|---|---|
| Host groups exist | `hostgroup.get` | Exit code 5 |
| Template exists | `template.get` | Next candidate, then exit code 5 |
| A host with the same name exists | `host.get` | **No change**; differences in groups, template and inventory mode are reported |
| The IP is used by another host | `hostinterface.get`, `host.get` | Exit code 3, or a warning with `-AllowIPConflict` |

### Steps 7 and 8: installation

```mermaid
sequenceDiagram
    autonumber
    participant S as Script
    participant Z as Zabbix API
    participant M as MSI share
    participant W as Windows
    S->>Z: host.create (groups, template, tags, inventory)
    Z-->>S: hostid
    opt Legacy agent v1 and -ReplaceLegacyAgent
        S->>W: msiexec /x or sc.exe delete
    end
    S->>M: find zabbix_agent2-*.msi (share, then script folder)
    M-->>S: copy to the working directory
    S->>W: msiexec /i /qn SERVER SERVERACTIVE HOSTNAME LISTENPORT
    S->>W: inbound rule on the agent port, Zabbix server addresses only
    S->>W: start service, startup type Automatic
    loop every 10 s until the timeout
        S->>Z: hostinterface.get (available)
        Z-->>S: 1 = available
    end
```

## Design decisions

| Decision | Rationale |
|---|---|
| Create the host through the API instead of autoregistration | Autoregistration cannot use the IP address, and creating the host first avoids races and duplicates |
| Exactly one template per host | Templates are self-contained (an MSSQL template already includes the Windows checks), so links stay predictable |
| Never modify an existing host | A deployment script must not overwrite a configuration made by hand; differences are reported instead |
| Simulate by default | Running the script without arguments is always harmless |
| Unclassified group instead of a hard stop | A misnamed server is still monitored, and the anomaly stays visible |
| Declarative configuration in a `.psd1` file | No code in the configuration, the script never changes between environments, and the file can be validated |

## Requirements

| Item | Requirement |
|---|---|
| Operating system | Windows Server 2012 R2 or later (uses `Get-NetIPAddress`, `Get-NetFirewallRule`) |
| PowerShell | Windows PowerShell 5.1 or PowerShell 7, **elevated** for Install mode |
| Zabbix | 6.4 or later: API token (`Bearer`) authentication and `selectHostGroups`. Designed on 7.4 |
| Agent installer | Official `zabbix_agent2-<version>-windows-amd64-openssl.msi`, **same major version as the server** |
| API account | Dedicated user and token, see [Security](#security) |
| Zabbix objects | Host groups (including the unclassified ones) and templates created with the exact configured names |

### Network flows

| Source | Destination | Port | Purpose | Required |
|---|---|---|---|---|
| Monitored server | Zabbix server | TCP 443 (or frontend port) | API, **during deployment only** | For this script |
| Monitored server | Zabbix server | TCP 10051 | Active checks | Yes |
| Zabbix server | Monitored server | TCP 10050 | Passive checks | Yes |
| Monitored server | MSI share | TCP 445 | Installer download | Unless the MSI sits next to the script |

## Quick start

1. **Download** the repository and the agent MSI from [cdn.zabbix.com](https://cdn.zabbix.com/zabbix/binaries/stable/).
2. **Configure**: copy `config\config.example.psd1` to `config\config.psd1` and adapt the sites, networks, groups and Zabbix URL.
3. **Prepare Zabbix**: create the referenced host groups and templates, and an API token (see [Security](#security)).
4. **Simulate** on a test server, in an elevated PowerShell console:

   ```powershell
   Unblock-File -Path .\Deploy-ZabbixAgent.ps1
   Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force
   .\Deploy-ZabbixAgent.ps1
   ```

5. **Install** once the simulation summary is correct:

   ```powershell
   .\Deploy-ZabbixAgent.ps1 -Mode Install
   ```

6. **Verify** in Zabbix: **Monitoring > Latest data** must show recent values. A green icon alone is not enough.

> Keep `.ps1` and `.psd1` files encoded in **UTF-8 with BOM** and CRLF line endings. `.editorconfig` and `.gitattributes` enforce this.

## Configuration reference

The configuration is a PowerShell data file: literal values only, no variables and no code. It is validated at startup and every problem is reported (exit code 8). See [`config/config.example.psd1`](config/config.example.psd1) for a complete, commented example.

### `Zabbix`

| Key | Description |
|---|---|
| `Server` | Address the agent connects to (`Server`, `ServerActive`). A DNS name avoids reconfiguring agents if the IP changes |
| `ApiUrl` | API endpoint, e.g. `https://zabbix.example.com/api_jsonrpc.php`. Keep the DNS name with HTTPS |
| `SkipCertificateCheck` | `$true` disables TLS certificate validation. Lab use only |

### `Naming`

| Key | Description | Example |
|---|---|---|
| `TemplateFormat` | Template name, `{0}` = site, `{1}` = role | `ACME - {0} - {1}` |
| `UnclassifiedGroupFormat` | Group for unclassified hosts, `{0}` = site | `ACME - {0} - UNCLASSIFIED` |

### `Sites`

| Key | Description | Example |
|---|---|---|
| `Name` | Site name, used in template and group names | `PARIS` |
| `HostPrefix` | Mandatory computer name prefix | `PAR` |
| `Networks` | Site networks, `/24` by default | `@('10.10.1.0', '10.10.128.0/17')` |
| `DefaultGroup` | Host group of compliant hosts | `ACME - PARIS - SERVERS` |
| `GroupRules` | Optional list of `@{ NameLike = '...'; Group = '...' }`, first match wins | `@{ NameLike = 'PARERP*'; Group = 'ACME - PARIS - ERP' }` |

### `Roles`

An ordered list. Each entry has a `Name` (used in the template name) and a `Type`:

| Type | Extra key | Matches when |
|---|---|---|
| `SqlServer` | `IncludeExpress` (default `$false`) | A SQL Server instance is registered |
| `NameLike` | `Pattern`, `{Prefix}` = site prefix | The computer name matches the pattern |
| `WindowsFeature` | `Feature` | The Windows Server feature is installed |
| `Service` | `ServiceName` | The Windows service exists |
| `Default` | none | Always; keep it last |

Adding a role requires no code, for example an IIS role:

```powershell
@{ Name = 'IIS WINDOWS'; Type = 'Service'; ServiceName = 'W3SVC' }
```

### `Tags`, `OnCall`, `Inventory`

| Key | Description | Example default |
|---|---|---|
| `Tags` | Tags applied to every created host | `type=server` |
| `OnCall.Group` | Host group added by `-OnCall` | `ACME - ON-CALL` |
| `OnCall.Tags` | Tags added by `-OnCall` | `oncall=yes` |
| `Inventory.Mode` | `Automatic`, `Manual` or `Disabled` | `Automatic` |

### `Agent`

| Key | Description | Example default |
|---|---|---|
| `InstallerSource` | Folder searched first for the MSI; the script folder is searched next. Environment variables are expanded | `\\files.corp.example.com\Software\Zabbix` |
| `InstallerPattern` | MSI file pattern; the newest file wins | `zabbix_agent2-*.msi` |
| `ListenPort` | Agent listen port | `10050` |
| `ServerActivePort` | Server port for active checks | `10051` |
| `FirewallRuleName` | Inbound rule created when missing | `Zabbix Agent 2 (TCP 10050)` |
| `WorkingDirectory` | Local MSI copy and msiexec log | `%WINDIR%\Temp` |
| `AvailabilityTimeoutSeconds` | Maximum wait for the agent to become available | `90` |

## Parameters

| Parameter | Description |
|---|---|
| `-ConfigPath <path>` | Configuration file. Default: `config\config.psd1` next to the script |
| `-Mode Simulate` | **Default.** Read-only checks and summary; nothing is changed |
| `-Mode Install` | Creates the host, installs the agent, configures the firewall and the service |
| `-ApiToken <SecureString>` | API token. Default: `ZABBIX_API_TOKEN`, then an interactive prompt |
| `-OnCall` | Adds the on-call group and tags |
| `-ReplaceLegacyAgent` | Uninstalls the legacy Zabbix Agent (v1) first |
| `-ForceGroup <name>` | Overrides the primary host group |
| `-ForceRole <role>` | Overrides role detection, e.g. `-ForceRole 'RDS WINDOWS'` |
| `-AllowIPConflict` | Continues when the IP is used by another Zabbix host |
| `-LogPath <path>` | Log file. Default: `%WINDIR%\Temp\Deploy-ZabbixAgent.log` |

Full help is built in: `Get-Help .\Deploy-ZabbixAgent.ps1 -Full`.

## Example output

Simulation on a SQL Server in PARIS (illustrative output):

```text
== Zabbix Agent 2 deployment 1.0.0, mode: Simulate
  [WARN] Simulate mode: nothing will be changed.

== Step 0 - Configuration
  [ OK ] Loaded C:\Deploy\config\config.psd1 (3 site(s), 6 role rule(s)).

== Step 1 - Host information
  [INFO] Computer name  : PARSQL01
  [INFO] IPv4 addresses : 10.10.1.20

== Step 2 - Site resolution
  [ OK ] Site PARIS (network 10.10.1.0/24), registered IP 10.10.1.20

== Step 3 - Host name check
  [ OK ] PARSQL01 starts with PAR

== Step 4 - Host groups and tags
  [ OK ] ACME - PARIS - SERVERS (default group of site PARIS)

== Step 5 - Role detection
  [INFO] SQL Server instance: MSSQLSERVER (Standard Edition (64-bit))
  [INFO] Matching roles, by priority: MSSQL > WINDOWS

== Step 6 - Zabbix checks
  [INFO] Zabbix server  : zabbix.example.com
  [ OK ] API reachable, host group(s) found: ACME - PARIS - SERVERS
  [ OK ] Role           : MSSQL (SQL Server instance (Express excluded))
  [ OK ] Template       : ACME - PARIS - MSSQL
  [ OK ] IP 10.10.1.20 is not used by any other Zabbix host.

== Step 7 - Local agent
  [ OK ] Installer      : \\files.corp.example.com\Software\Zabbix\zabbix_agent2-7.4.16-windows-amd64-openssl.msi
  [ OK ] TCP 10051 reachable on zabbix.example.com (active checks).

== Summary
  [INFO] Host      : PARSQL01
  [INFO] IP        : 10.10.1.20
  [INFO] Site      : PARIS
  [INFO] Groups    : ACME - PARIS - SERVERS
  [INFO] Template  : ACME - PARIS - MSSQL
  [INFO] Tags      : type=server
  [INFO] Inventory : Automatic
  [INFO] Zabbix    : to be created
  [INFO] Agent     : to be installed
  [WARN] Simulation complete. Run again with -Mode Install to apply.
  [INFO] Exit code 0. Log file: C:\Windows\Temp\Deploy-ZabbixAgent.log
```

## Exit codes

| Code | Name | Meaning |
|---|---|---|
| 0 | `Success` | Deployment or simulation completed |
| 1 | `NotAdministrator` | Install mode requires an elevated session |
| 2 | `SiteNotFound` | No address in a declared network and no known name prefix, or no IPv4 address |
| 3 | `IPConflict` | The IP address is used by another Zabbix host |
| 4 | `ApiError` | Missing token, unreachable API or rejected `host.create` |
| 5 | `ZabbixObjectMissing` | Host group or template missing in Zabbix, or no role matched |
| 6 | `LegacyAgentPresent` | Legacy agent found without `-ReplaceLegacyAgent`, or removal failed |
| 7 | `InstallationFailed` | Installer not found, msiexec error, or service missing or not starting |
| 8 | `InvalidConfiguration` | Configuration file missing, unreadable or invalid |
| 99 | `Unexpected` | Unexpected error, details in the log file |

## Deploying at scale

The API token is resolved in this order: `-ApiToken` (SecureString), the `ZABBIX_API_TOKEN` environment variable, then an interactive prompt. The token is never written to the console or to the log.

From an administration workstation, with PowerShell remoting:

```powershell
$token   = Read-Host -Prompt 'Zabbix API token' -AsSecureString
$servers = Get-Content -Path .\servers.txt
$staging = 'C:\Windows\Temp\ZabbixDeploy'

foreach ($server in $servers) {
    $session = New-PSSession -ComputerName $server
    try {
        Invoke-Command -Session $session -ScriptBlock { New-Item -ItemType Directory -Path $using:staging -Force | Out-Null }
        Copy-Item -Path .\Deploy-ZabbixAgent.ps1, .\config\config.psd1, .\zabbix_agent2-*.msi -Destination $staging -ToSession $session
        Invoke-Command -Session $session -ScriptBlock {
            $scriptPath = Join-Path -Path $using:staging -ChildPath 'Deploy-ZabbixAgent.ps1'
            $configPath = Join-Path -Path $using:staging -ChildPath 'config.psd1'
            & $scriptPath -Mode Install -ApiToken $using:token -ConfigPath $configPath
            "$env:COMPUTERNAME exit code: $LASTEXITCODE"
            Remove-Item -Path $using:staging -Recurse -Force
        }
    } finally {
        Remove-PSSession -Session $session
    }
}
```

The MSI is copied next to the script on purpose: in a remote session, access to a network share fails because of the **Kerberos double hop**. The script tries `Agent.InstallerSource` first, then its own folder.

**Group Policy startup scripts are not recommended**: the script would run as SYSTEM without a prompt, so the token would have to be readable from SYSVOL, which every authenticated domain user can read.

## Security

- **Never commit a token or your real configuration.** `config/config.psd1` is excluded by `.gitignore`; only the example is versioned.
- **Use a dedicated API user with least privilege:**
  - a user role whose API access is restricted by an allow list to `hostgroup.get`, `template.get`, `host.get`, `hostinterface.get` and `host.create`;
  - read-write permission on the target host groups only, read permission on the template groups;
  - a token with an **expiry date**, revoked at the end of the deployment campaign.
- **Never store the token in a shared location** such as SYSVOL or a script on a file share. Prefer `-ApiToken` with a SecureString or the environment variable of a single session.
- The firewall rule opens the agent port **only to the Zabbix server addresses**.
- `SkipCertificateCheck = $true` disables TLS validation. Use it in a lab only.
- Download the MSI from `cdn.zabbix.com` only and check its signature before publishing it on a share: `Get-AuthenticodeSignature -FilePath .\zabbix_agent2-*.msi`.
- Existing hosts are **never modified**: the script cannot overwrite a configuration made by hand.

To report a vulnerability, see [SECURITY.md](SECURITY.md).

## Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| Exit code 8 on the first run | `config.psd1` missing or invalid | Copy the example file; read the listed problems |
| `Cannot query the Zabbix API` and `Test-NetConnection` fails | API port filtered between the server and Zabbix | Open the flow, or create hosts from a workstation |
| `Cannot query the Zabbix API`, trust relationship error | Untrusted certificate, or IP address in `ApiUrl` with HTTPS | Use the DNS name, or deploy the issuing CA |
| `Not authorized` | Expired, revoked or truncated token | Create a new token |
| Exit code 5, host group not found | Name differs in Zabbix (case, plural, spaces) | Copy the exact name from Zabbix |
| Exit code 3 | An old host uses the IP (ICMP host, former name) | Delete or rename it, or use `-AllowIPConflict` |
| Red ZBX icon after installation | Agent port filtered upstream | Allow TCP 10050 from the Zabbix server |
| Green icon but no active data | Agent `Hostname` differs from the host name | Reported in step 7; fix `zabbix_agent2.conf` |
| Garbled characters in the console | File saved without BOM | Save as UTF-8 with BOM |
| msiexec returns 1603 | Previous installation damaged, permissions | Read `zabbix_agent2_install.log` in the working directory |

## Testing

```powershell
# Unit tests (Pester 5)
Install-Module -Name Pester -MinimumVersion 5.5.0 -Scope CurrentUser -Force -SkipPublisherCheck
Invoke-Pester -Path .\tests -Output Detailed

# Static analysis
Install-Module -Name PSScriptAnalyzer -Scope CurrentUser -Force
Invoke-ScriptAnalyzer -Path . -Recurse -Settings .\PSScriptAnalyzerSettings.psd1
```

The tests cover CIDR parsing and matching, configuration validation, site resolution, group selection and role evaluation. They dot-source the script; its entry-point guard prevents any deployment from running. The [CI workflow](.github/workflows/ci.yml) runs them on Windows PowerShell 5.1 and PowerShell 7 for every push and pull request.

## Project structure

```text
zabbix-agent2-autodeploy/
├── Deploy-ZabbixAgent.ps1            Deployment script
├── config/
│   └── config.example.psd1           Commented example configuration
├── tests/
│   └── Deploy-ZabbixAgent.Tests.ps1  Pester unit tests
├── .github/
│   ├── workflows/ci.yml              Lint and tests on Windows PowerShell 5.1 and PowerShell 7
│   ├── ISSUE_TEMPLATE/bug_report.md
│   └── pull_request_template.md
├── PSScriptAnalyzerSettings.psd1     Static analysis rules
├── CHANGELOG.md
├── CONTRIBUTING.md
├── SECURITY.md
├── LICENSE
├── .editorconfig                     UTF-8 with BOM and CRLF for PowerShell files
├── .gitattributes
└── .gitignore                        Excludes config.psd1, MSI files and logs
```

## Roadmap

- [x] Windows agent deployment with site, group, role and template rules
- [x] Simulate mode, duplicate protection, automatic inventory, on-call option
- [x] Unit tests and CI on Windows PowerShell 5.1 and PowerShell 7
- [ ] Linux version (bash) sharing the same configuration model
- [ ] PSK or certificate encryption between agent and server (`TLSConnect`, `TLSAccept`)
- [ ] Zabbix proxy per site
- [ ] Optional remediation of existing hosts (today: report only)
- [ ] JSON output for orchestration tools

Network devices (switches, routers) are out of scope: they belong to Zabbix native **SNMP network discovery**.

## Contributing

Contributions are welcome. Please read [CONTRIBUTING.md](CONTRIBUTING.md) before opening a pull request.

## License

Released under the [MIT License](LICENSE).

Zabbix is a trademark of Zabbix LLC. This project is independent and is not affiliated with or endorsed by Zabbix LLC.
