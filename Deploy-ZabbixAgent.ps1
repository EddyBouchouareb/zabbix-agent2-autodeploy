#Requires -Version 5.1
<#
.SYNOPSIS
    Installs Zabbix Agent 2 on a Windows server and registers the host in Zabbix through the API.

.DESCRIPTION
    Deploy-ZabbixAgent.ps1 runs on the server to be monitored and:

      1. collects the computer name, IPv4 addresses and role indicators;
      2. resolves the site from the declared networks (longest prefix wins);
      3. checks that the computer name starts with the site prefix;
      4. selects the host groups (name rule, site default or "unclassified", plus on-call);
      5. selects exactly one template from ordered, declarative role rules;
      6. validates everything against the Zabbix API (groups, template, duplicates);
      7. creates the host (groups, template, tags, automatic inventory) before the agent starts;
      8. installs Zabbix Agent 2 silently, opens the agent port to the Zabbix server only,
         starts the service and waits until Zabbix reports the agent as available.

    The script runs in Simulate mode by default and changes nothing until -Mode Install is used.
    Site-specific settings live in a PowerShell data file (config\config.psd1 by default).

.PARAMETER ConfigPath
    Path to the configuration file. Defaults to config\config.psd1 next to the script.

.PARAMETER Mode
    Simulate (default): read-only checks and a summary. Install: apply the changes.

.PARAMETER ApiToken
    Zabbix API token as a SecureString. When omitted, the ZABBIX_API_TOKEN environment
    variable is used, then an interactive prompt.

.PARAMETER OnCall
    Adds the on-call host group and tags defined in the OnCall section of the configuration.

.PARAMETER ReplaceLegacyAgent
    Uninstalls the legacy "Zabbix Agent" (v1) before installing Zabbix Agent 2.

.PARAMETER ForceGroup
    Overrides the primary host group.

.PARAMETER ForceRole
    Overrides role detection, for example 'RDS WINDOWS'.

.PARAMETER AllowIPConflict
    Continues when the host IP address is already used by another Zabbix host.

.PARAMETER LogPath
    Log file path. Defaults to %WINDIR%\Temp\Deploy-ZabbixAgent.log.

.EXAMPLE
    .\Deploy-ZabbixAgent.ps1

    Simulates the deployment with config\config.psd1 and prints a summary. Nothing is changed.

.EXAMPLE
    .\Deploy-ZabbixAgent.ps1 -Mode Install -OnCall

    Creates the host in Zabbix with the on-call group and tags, then installs the agent.

.EXAMPLE
    $env:ZABBIX_API_TOKEN = $token
    .\Deploy-ZabbixAgent.ps1 -Mode Install -ConfigPath 'D:\Deploy\config.psd1' -ReplaceLegacyAgent

    Non-interactive installation that replaces a legacy Zabbix Agent (v1).

.INPUTS
    None.

.OUTPUTS
    None. The process exit code reports the result (see README.md, section "Exit codes").

.NOTES
    Version      : 1.0.0
    License      : MIT
    Requirements : Windows Server 2012 R2 or later, Windows PowerShell 5.1 or PowerShell 7,
                   Zabbix 6.4 or later (API token authentication)

.LINK
    https://github.com/EddyBouchouareb/zabbix-agent2-autodeploy
#>
[CmdletBinding()]
param(
    [string]$ConfigPath,

    [ValidateSet('Simulate', 'Install')]
    [string]$Mode = 'Simulate',

    [System.Security.SecureString]$ApiToken,

    [switch]$OnCall,

    [switch]$ReplaceLegacyAgent,

    [string]$ForceGroup,

    [string]$ForceRole,

    [switch]$AllowIPConflict,

    [string]$LogPath
)

#region Constants and state ------------------------------------------------------------------------

$script:ScriptVersion = '1.0.0'

$script:ExitCodes = @{
    Success              = 0
    NotAdministrator     = 1
    SiteNotFound         = 2
    IPConflict           = 3
    ApiError             = 4
    ZabbixObjectMissing  = 5
    LegacyAgentPresent   = 6
    InstallationFailed   = 7
    InvalidConfiguration = 8
    Unexpected           = 99
}

$script:InventoryModes = @{ Disabled = -1; Manual = 0; Automatic = 1 }

$script:LogFile              = $null
$script:ApiUrl               = $null
$script:ApiTokenPlainText    = $null
$script:SkipCertificateCheck = $false
$script:RequestId            = 0

#endregion

#region Logging and flow control ---------------------------------------------------------------------

function Write-Log {
    <#
    .SYNOPSIS
        Writes a status line to the console and appends it, timestamped, to the log file.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Message,

        [ValidateSet('Info', 'Success', 'Warning', 'Error', 'Section')]
        [string]$Level = 'Info'
    )

    $labels = @{ Info = '[INFO]'; Success = '[ OK ]'; Warning = '[WARN]'; Error = '[FAIL]' }
    $colors = @{ Info = 'Gray'; Success = 'Green'; Warning = 'Yellow'; Error = 'Red' }

    if ($Level -eq 'Section') {
        Write-Host -Object ''
        Write-Host -Object "== $Message" -ForegroundColor Cyan
    } else {
        Write-Host -Object ('  {0} {1}' -f $labels[$Level], $Message) -ForegroundColor $colors[$Level]
    }

    if ($script:LogFile) {
        $line = '{0:yyyy-MM-dd HH:mm:ss} {1,-7} {2}' -f (Get-Date), $Level.ToUpperInvariant(), $Message
        try {
            Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 -ErrorAction Stop
        } catch {
            Write-Verbose -Message "Cannot write to the log file: $($_.Exception.Message)"
        }
    }
}

function Stop-Deployment {
    <#
    .SYNOPSIS
        Stops the deployment by throwing an exception that carries the process exit code.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [int]$ExitCode,

        [Parameter(Mandatory)]
        [string]$Message
    )

    $exception = New-Object -TypeName System.InvalidOperationException -ArgumentList $Message
    $exception.Data['ExitCode'] = $ExitCode
    throw $exception
}

function Select-NonNull {
    <#
    .SYNOPSIS
        Emits the items of a value, skipping null items. Turns an optional setting into a safe list.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$InputObject
    )

    foreach ($item in @($InputObject)) {
        if ($null -ne $item) { $item }
    }
}

#endregion

#region Network helpers (pure functions) --------------------------------------------------------------

function ConvertTo-IPv4Number {
    <#
    .SYNOPSIS
        Converts a dotted IPv4 address to its 32-bit unsigned value.
    #>
    [CmdletBinding()]
    [OutputType([long])]
    param(
        [Parameter(Mandatory)]
        [string]$IPAddress
    )

    $octets = $IPAddress.Split('.')
    return ([long]$octets[0] * 16777216) + ([long]$octets[1] * 65536) + ([long]$octets[2] * 256) + [long]$octets[3]
}

function ConvertTo-Cidr {
    <#
    .SYNOPSIS
        Normalises a network declaration: '10.10.1.0' becomes '10.10.1.0/24'.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$Network
    )

    $value = $Network.Trim()
    if ($value -notlike '*/*') { $value = "$value/24" }
    return $value
}

function Test-CidrNotation {
    <#
    .SYNOPSIS
        Returns $true when the value is a valid IPv4 CIDR notation (a.b.c.d/n).
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [string]$Cidr
    )

    if (-not ($Cidr -match '^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})/(\d{1,2})$')) { return $false }
    foreach ($index in 1..4) {
        if ([int]$Matches[$index] -gt 255) { return $false }
    }
    return ([int]$Matches[5] -le 32)
}

function Test-IPv4InNetwork {
    <#
    .SYNOPSIS
        Returns $true when the IPv4 address belongs to the CIDR network. Integer arithmetic only.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [string]$IPAddress,

        [Parameter(Mandatory)]
        [string]$Cidr
    )

    $networkAddress, $prefixLength = $Cidr.Split('/')
    $size  = [long][math]::Pow(2, 32 - [int]$prefixLength)
    $start = [long]([math]::Floor((ConvertTo-IPv4Number -IPAddress $networkAddress) / $size) * $size)
    $value = ConvertTo-IPv4Number -IPAddress $IPAddress
    return (($value -ge $start) -and ($value -lt ($start + $size)))
}

#endregion

#region Configuration and decision logic (pure functions) ---------------------------------------------

function Test-DeploymentConfiguration {
    <#
    .SYNOPSIS
        Validates a configuration hashtable. Emits one message per problem; emits nothing when valid.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [hashtable]$Configuration
    )

    $missing = @('Zabbix', 'Naming', 'Sites', 'Roles', 'Agent' | Where-Object { -not $Configuration.ContainsKey($_) })
    foreach ($section in $missing) { "Missing section '$section'." }
    if ($missing.Count -gt 0) { return }

    if (-not $Configuration.Zabbix.Server) { 'Zabbix.Server is empty.' }
    if ([string]$Configuration.Zabbix.ApiUrl -notmatch '^https?://') { 'Zabbix.ApiUrl must start with http:// or https://.' }
    if ([string]$Configuration.Naming.TemplateFormat -notlike '*{0}*{1}*') { 'Naming.TemplateFormat must contain {0} (site) and {1} (role).' }
    if ([string]$Configuration.Naming.UnclassifiedGroupFormat -notlike '*{0}*') { 'Naming.UnclassifiedGroupFormat must contain {0} (site).' }

    $sites = @(Select-NonNull -InputObject $Configuration.Sites)
    if ($sites.Count -eq 0) { 'At least one site is required.' }

    $seenNetworks = @{}
    $seenNames    = @{}
    $seenPrefixes = @{}
    foreach ($site in $sites) {
        $siteName = [string]$site.Name
        if (-not $siteName) { 'A site has no Name.'; continue }
        if (-not $site.HostPrefix) { "Site '$siteName': HostPrefix is empty." }
        if (-not $site.DefaultGroup) { "Site '$siteName': DefaultGroup is empty." }

        if ($seenNames.ContainsKey($siteName)) { "Site name '$siteName' is declared twice." }
        $seenNames[$siteName] = $true

        $prefix = ([string]$site.HostPrefix).ToUpperInvariant()
        if ($prefix -and $seenPrefixes.ContainsKey($prefix)) { "Host prefix '$prefix' is used by sites '$($seenPrefixes[$prefix])' and '$siteName'." }
        if ($prefix) { $seenPrefixes[$prefix] = $siteName }

        foreach ($network in @(Select-NonNull -InputObject $site.Networks)) {
            $cidr = ConvertTo-Cidr -Network ([string]$network)
            if (-not (Test-CidrNotation -Cidr $cidr)) {
                "Site '$siteName': invalid network '$network' (expected '10.0.0.0' or '10.0.0.0/16')."
                continue
            }
            if ($seenNetworks.ContainsKey($cidr)) { "Network $cidr is declared twice (sites '$($seenNetworks[$cidr])' and '$siteName')." }
            $seenNetworks[$cidr] = $siteName
        }

        foreach ($rule in @(Select-NonNull -InputObject $site.GroupRules)) {
            if (-not $rule.NameLike -or -not $rule.Group) { "Site '$siteName': each GroupRules entry needs NameLike and Group." }
        }
    }
    if ($sites.Count -gt 0 -and $seenNetworks.Count -eq 0) { 'No network is declared in any site.' }

    $roleTypes = @('SqlServer', 'NameLike', 'WindowsFeature', 'Service', 'Default')
    $roles = @(Select-NonNull -InputObject $Configuration.Roles)
    if ($roles.Count -eq 0) { 'At least one role rule is required.' }
    foreach ($role in $roles) {
        if (-not $role.Name) { 'A role rule has no Name.'; continue }
        if ($roleTypes -notcontains $role.Type) {
            "Role '$($role.Name)': unknown Type '$($role.Type)' (expected $($roleTypes -join ', '))."
            continue
        }
        if ($role.Type -eq 'NameLike' -and -not $role.Pattern) { "Role '$($role.Name)': Pattern is required." }
        if ($role.Type -eq 'WindowsFeature' -and -not $role.Feature) { "Role '$($role.Name)': Feature is required." }
        if ($role.Type -eq 'Service' -and -not $role.ServiceName) { "Role '$($role.Name)': ServiceName is required." }
    }

    if ($Configuration.ContainsKey('Inventory') -and $Configuration.Inventory.Mode) {
        if (@('Automatic', 'Manual', 'Disabled') -notcontains [string]$Configuration.Inventory.Mode) {
            'Inventory.Mode must be Automatic, Manual or Disabled.'
        }
    }
    if ($Configuration.ContainsKey('OnCall') -and $Configuration.OnCall -and -not $Configuration.OnCall.Group) {
        'OnCall.Group is empty.'
    }

    if (-not $Configuration.Agent.InstallerPattern) { 'Agent.InstallerPattern is empty.' }
    foreach ($portSetting in 'ListenPort', 'ServerActivePort') {
        $port = 0
        if (-not [int]::TryParse([string]$Configuration.Agent[$portSetting], [ref]$port) -or $port -lt 1 -or $port -gt 65535) {
            "Agent.$portSetting must be a TCP port between 1 and 65535."
        }
    }
}

function Resolve-HostPlacement {
    <#
    .SYNOPSIS
        Resolves the site, the IP address to register and the classification status of the host.
    .DESCRIPTION
        The site comes from the most specific declared network that contains one of the host addresses.
        When no network matches, the site is inferred from the computer name prefix and the host is
        unclassified. Returns $null when neither the network nor the name identifies a site.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [hashtable]$Configuration,

        [Parameter(Mandatory)]
        [string]$ComputerName,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]]$IPAddresses,

        [string]$DefaultRouteIPAddress
    )

    $name  = $ComputerName.ToUpperInvariant()
    $sites = @(Select-NonNull -InputObject $Configuration.Sites)

    $networkMatches = @()
    foreach ($address in $IPAddresses) {
        foreach ($site in $sites) {
            foreach ($network in @(Select-NonNull -InputObject $site.Networks)) {
                $cidr = ConvertTo-Cidr -Network ([string]$network)
                if (Test-IPv4InNetwork -IPAddress $address -Cidr $cidr) {
                    $networkMatches += [pscustomobject]@{
                        IPAddress    = $address
                        Cidr         = $cidr
                        PrefixLength = [int]$cidr.Split('/')[1]
                        Site         = $site
                    }
                }
            }
        }
    }

    $siteFromName = $sites |
        Where-Object { $_.HostPrefix -and $name.StartsWith(([string]$_.HostPrefix).ToUpperInvariant(), [System.StringComparison]::Ordinal) } |
        Select-Object -First 1

    $warnings = @()
    if ($networkMatches.Count -gt 0) {
        $best = $networkMatches | Sort-Object -Property PrefixLength -Descending | Select-Object -First 1
        foreach ($other in @($networkMatches | Where-Object { $_.Site.Name -ne $best.Site.Name })) {
            $warnings += "IP $($other.IPAddress) also matches site $($other.Site.Name) ($($other.Cidr)); the most specific network wins."
        }

        $isCompliant = ($null -ne $siteFromName) -and ($siteFromName.Name -eq $best.Site.Name)
        if ($isCompliant) {
            $status = 'Compliant'
            $reason = "name starts with $($best.Site.HostPrefix)"
        } else {
            $status = 'Unclassified'
            $reason = "name does not start with $($best.Site.HostPrefix) on a $($best.Site.Name) network"
        }

        return [pscustomobject]@{
            Site      = $best.Site
            IPAddress = $best.IPAddress
            Network   = $best.Cidr
            Source    = 'Network'
            Status    = $status
            Reason    = $reason
            Warnings  = $warnings
        }
    }

    if ($null -ne $siteFromName) {
        $address = $DefaultRouteIPAddress
        if (-not $address -and $IPAddresses.Count -gt 0) { $address = $IPAddresses[0] }

        return [pscustomobject]@{
            Site      = $siteFromName
            IPAddress = $address
            Network   = $null
            Source    = 'HostPrefix'
            Status    = 'Unclassified'
            Reason    = "no declared network matches; site inferred from the $($siteFromName.HostPrefix) prefix"
            Warnings  = $warnings
        }
    }

    return $null
}

function Select-HostGroup {
    <#
    .SYNOPSIS
        Selects the primary host group: forced group, unclassified group, first name rule, or site default.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [hashtable]$Configuration,

        [Parameter(Mandatory)]
        [psobject]$Placement,

        [Parameter(Mandatory)]
        [string]$ComputerName,

        [string]$ForceGroup
    )

    if ($ForceGroup) {
        return [pscustomobject]@{ Name = $ForceGroup; Reason = 'forced by -ForceGroup' }
    }

    if ($Placement.Status -eq 'Unclassified') {
        return [pscustomobject]@{
            Name   = $Configuration.Naming.UnclassifiedGroupFormat -f $Placement.Site.Name
            Reason = "unclassified: $($Placement.Reason)"
        }
    }

    $name = $ComputerName.ToUpperInvariant()
    foreach ($rule in @(Select-NonNull -InputObject $Placement.Site.GroupRules)) {
        if ($name -like $rule.NameLike) {
            return [pscustomobject]@{ Name = $rule.Group; Reason = "name matches $($rule.NameLike)" }
        }
    }

    return [pscustomobject]@{ Name = $Placement.Site.DefaultGroup; Reason = "default group of site $($Placement.Site.Name)" }
}

function Get-RoleRuleDescription {
    <#
    .SYNOPSIS
        Returns a human-readable description of a role rule.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [hashtable]$Rule
    )

    switch ($Rule.Type) {
        'SqlServer' {
            if ($Rule.IncludeExpress) { return 'SQL Server instance (Express included)' }
            return 'SQL Server instance (Express excluded)'
        }
        'NameLike'       { return "computer name like '$($Rule.Pattern)'" }
        'WindowsFeature' { return "Windows feature '$($Rule.Feature)' installed" }
        'Service'        { return "service '$($Rule.ServiceName)' present" }
        'Default'        { return 'default role' }
        default          { return "unknown rule type '$($Rule.Type)'" }
    }
}

function Test-RoleRule {
    <#
    .SYNOPSIS
        Evaluates one declarative role rule against the collected host information.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [hashtable]$Rule,

        [Parameter(Mandatory)]
        [psobject]$HostInfo,

        [string]$HostPrefix
    )

    switch ($Rule.Type) {
        'Default' {
            return $true
        }
        'NameLike' {
            $pattern = ([string]$Rule.Pattern).Replace('{Prefix}', [string]$HostPrefix)
            return ($HostInfo.ComputerName -like $pattern)
        }
        'SqlServer' {
            $instances = @(Select-NonNull -InputObject $HostInfo.SqlInstances |
                Where-Object { $Rule.IncludeExpress -or ([string]$_.Edition -notlike '*Express*') })
            return ($instances.Count -gt 0)
        }
        'WindowsFeature' {
            return (@(Select-NonNull -InputObject $HostInfo.InstalledFeatures) -contains $Rule.Feature)
        }
        'Service' {
            return (@(Select-NonNull -InputObject $HostInfo.Services) -contains $Rule.ServiceName)
        }
        default {
            throw "Unknown role rule type '$($Rule.Type)'."
        }
    }
}

function Get-RoleCandidate {
    <#
    .SYNOPSIS
        Emits every role whose rule matches the host, in configuration (priority) order.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [hashtable]$Configuration,

        [Parameter(Mandatory)]
        [psobject]$HostInfo,

        [string]$HostPrefix
    )

    foreach ($rule in @(Select-NonNull -InputObject $Configuration.Roles)) {
        $isMatch = $false
        try {
            $isMatch = [bool](Test-RoleRule -Rule $rule -HostInfo $HostInfo -HostPrefix $HostPrefix)
        } catch {
            Write-Log -Level Warning -Message "Role rule '$($rule.Name)' failed: $($_.Exception.Message)"
        }
        if ($isMatch) {
            [pscustomobject]@{ Name = [string]$rule.Name; Rule = (Get-RoleRuleDescription -Rule $rule) }
        }
    }
}

#endregion

#region Host discovery -------------------------------------------------------------------------------

function Test-IsAdministrator {
    <#
    .SYNOPSIS
        Returns $true when the current process runs with administrative rights.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    $identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object -TypeName Security.Principal.WindowsPrincipal -ArgumentList $identity
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-LocalIPv4Address {
    <#
    .SYNOPSIS
        Emits the local IPv4 addresses, excluding loopback and APIPA addresses.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    try {
        Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop |
            Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } |
            ForEach-Object { $_.IPAddress }
    } catch {
        [System.Net.Dns]::GetHostAddresses($env:COMPUTERNAME) |
            Where-Object { $_.AddressFamily -eq 'InterNetwork' -and $_.IPAddressToString -notlike '127.*' } |
            ForEach-Object { $_.IPAddressToString }
    }
}

function Get-DefaultRouteIPv4Address {
    <#
    .SYNOPSIS
        Returns the IPv4 address of the interface that holds the default gateway, or $null.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    try {
        $ipConfiguration = Get-NetIPConfiguration -ErrorAction Stop |
            Where-Object { $_.IPv4DefaultGateway } |
            Select-Object -First 1
        if ($ipConfiguration) { return [string](@($ipConfiguration.IPv4Address)[0].IPAddress) }
    } catch {
        Write-Verbose -Message "Default route lookup failed: $($_.Exception.Message)"
    }
    return $null
}

function Get-SqlServerInstance {
    <#
    .SYNOPSIS
        Emits the SQL Server instances registered on the host, with their edition.
    #>
    [CmdletBinding()]
    param()

    $key = 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\Instance Names\SQL'
    if (-not (Test-Path -LiteralPath $key)) { return }

    $providerProperties = @('PSPath', 'PSParentPath', 'PSChildName', 'PSDrive', 'PSProvider')
    foreach ($property in (Get-ItemProperty -LiteralPath $key).PSObject.Properties) {
        if ($providerProperties -contains $property.Name) { continue }
        $edition = 'unknown'
        try {
            $setupKey = "HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\$($property.Value)\Setup"
            $edition  = (Get-ItemProperty -LiteralPath $setupKey -ErrorAction Stop).Edition
        } catch {
            Write-Verbose -Message "Edition not found for instance $($property.Name)."
        }
        [pscustomobject]@{ Instance = $property.Name; Edition = $edition }
    }
}

function Get-InstalledFeatureName {
    <#
    .SYNOPSIS
        Emits the names of the installed Windows Server features (nothing on client editions).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    try {
        Import-Module -Name ServerManager -ErrorAction Stop
        Get-WindowsFeature -ErrorAction Stop | Where-Object { $_.Installed } | ForEach-Object { $_.Name }
    } catch {
        Write-Verbose -Message "Windows features unavailable: $($_.Exception.Message)"
    }
}

function Get-HostInformation {
    <#
    .SYNOPSIS
        Collects every fact the decision logic needs, so that the logic itself stays side-effect free.
    #>
    [CmdletBinding()]
    param()

    [pscustomobject]@{
        ComputerName          = $env:COMPUTERNAME.ToUpperInvariant()
        IPAddresses           = @(Get-LocalIPv4Address)
        DefaultRouteIPAddress = Get-DefaultRouteIPv4Address
        SqlInstances          = @(Get-SqlServerInstance)
        InstalledFeatures     = @(Get-InstalledFeatureName)
        Services              = @(Get-Service -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
        IsAdministrator       = Test-IsAdministrator
    }
}

function Get-LocalInventory {
    <#
    .SYNOPSIS
        Returns Zabbix host inventory fields (OS, architecture, vendor, model, serial number).
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    $limits    = @{ os = 128; hw_arch = 32; vendor = 64; model = 64; serialno_a = 64 }
    $inventory = @{}
    try {
        $operatingSystem = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        $computerSystem  = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
        $bios            = Get-CimInstance -ClassName Win32_BIOS -ErrorAction Stop
        $values = @{
            os         = $operatingSystem.Caption
            hw_arch    = $operatingSystem.OSArchitecture
            vendor     = $computerSystem.Manufacturer
            model      = $computerSystem.Model
            serialno_a = $bios.SerialNumber
        }
        foreach ($field in $values.Keys) {
            $text  = ([string]$values[$field]).Trim()
            $limit = $limits[$field]
            if ($text.Length -gt $limit) { $text = $text.Substring(0, $limit) }
            if ($text) { $inventory[$field] = $text }
        }
    } catch {
        Write-Verbose -Message "Inventory collection failed: $($_.Exception.Message)"
    }
    return $inventory
}

function Test-TcpPort {
    <#
    .SYNOPSIS
        Returns $true when a TCP connection to the host and port succeeds within the timeout.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [string]$ComputerName,

        [Parameter(Mandatory)]
        [int]$Port,

        [int]$TimeoutMilliseconds = 3000
    )

    $client = New-Object -TypeName System.Net.Sockets.TcpClient
    try {
        $connection = $client.BeginConnect($ComputerName, $Port, $null, $null)
        if (-not $connection.AsyncWaitHandle.WaitOne($TimeoutMilliseconds, $false)) { return $false }
        $client.EndConnect($connection)
        return $true
    } catch {
        return $false
    } finally {
        $client.Close()
    }
}

#endregion

#region Zabbix API -----------------------------------------------------------------------------------

function ConvertTo-PlainText {
    <#
    .SYNOPSIS
        Converts a SecureString to plain text for the HTTP Authorization header.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()]
        [System.Security.SecureString]$SecureString
    )

    if ($null -eq $SecureString -or $SecureString.Length -eq 0) { return '' }
    return (New-Object -TypeName System.Net.NetworkCredential -ArgumentList '', $SecureString).Password
}

function Get-ApiTokenPlainText {
    <#
    .SYNOPSIS
        Resolves the API token: -ApiToken, then ZABBIX_API_TOKEN, then an interactive prompt.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()]
        [System.Security.SecureString]$ApiToken
    )

    $fromParameter = ConvertTo-PlainText -SecureString $ApiToken
    if ($fromParameter) { return $fromParameter.Trim() }

    if ($env:ZABBIX_API_TOKEN) { return $env:ZABBIX_API_TOKEN.Trim() }

    try {
        $prompted = Read-Host -Prompt 'Zabbix API token (leave empty to skip the API checks)' -AsSecureString
        return (ConvertTo-PlainText -SecureString $prompted).Trim()
    } catch {
        Write-Verbose -Message "No interactive prompt available: $($_.Exception.Message)"
        return ''
    }
}

function Enable-InsecureCertificatePolicy {
    <#
    .SYNOPSIS
        Disables TLS certificate validation (lab use only).
    #>
    [CmdletBinding()]
    param()

    $script:SkipCertificateCheck = $true
    if ($PSVersionTable.PSVersion.Major -ge 6) { return }

    if (-not ('ZabbixDeploy.TrustAllCertificatePolicy' -as [type])) {
        Add-Type -TypeDefinition @'
namespace ZabbixDeploy
{
    public class TrustAllCertificatePolicy : System.Net.ICertificatePolicy
    {
        public bool CheckValidationResult(System.Net.ServicePoint servicePoint,
            System.Security.Cryptography.X509Certificates.X509Certificate certificate,
            System.Net.WebRequest request, int certificateProblem)
        {
            return true;
        }
    }
}
'@
    }
    [System.Net.ServicePointManager]::CertificatePolicy = New-Object -TypeName ZabbixDeploy.TrustAllCertificatePolicy
}

function Invoke-ZabbixApi {
    <#
    .SYNOPSIS
        Calls a Zabbix JSON-RPC method with Bearer token authentication and returns its result.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Method,

        [Parameter(Mandatory)]
        [AllowNull()]
        [object]$Params
    )

    $script:RequestId++
    $body = @{ jsonrpc = '2.0'; method = $Method; params = $Params; id = $script:RequestId } |
        ConvertTo-Json -Depth 10 -Compress

    $request = @{
        Uri         = $script:ApiUrl
        Method      = 'Post'
        ContentType = 'application/json-rpc'
        Headers     = @{ Authorization = "Bearer $($script:ApiTokenPlainText)" }
        Body        = [System.Text.Encoding]::UTF8.GetBytes($body)
        TimeoutSec  = 30
        ErrorAction = 'Stop'
    }
    if ($script:SkipCertificateCheck -and $PSVersionTable.PSVersion.Major -ge 6) { $request['SkipCertificateCheck'] = $true }

    $response = Invoke-RestMethod @request
    if ($response.PSObject.Properties['error']) {
        throw "Zabbix API error on $Method : $($response.error.message) $($response.error.data)"
    }
    return $response.result
}

function Wait-ZabbixAgentAvailability {
    <#
    .SYNOPSIS
        Polls the agent interface of a host until Zabbix reports it available, or the timeout expires.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$HostId,

        [int]$TimeoutSeconds = 90,

        [int]$IntervalSeconds = 10
    )

    $deadline  = (Get-Date).AddSeconds($TimeoutSeconds)
    $lastError = ''
    do {
        Start-Sleep -Seconds $IntervalSeconds
        $interface = @(Invoke-ZabbixApi -Method 'hostinterface.get' -Params @{
                output  = @('available', 'error')
                hostids = @($HostId)
                filter  = @{ type = @(1) }
            }) | Select-Object -First 1
        if ($interface) {
            if ([string]$interface.available -eq '1') { return [pscustomobject]@{ Available = $true; Error = '' } }
            $lastError = [string]$interface.error
        }
    } while ((Get-Date) -lt $deadline)

    return [pscustomobject]@{ Available = $false; Error = $lastError }
}

#endregion

#region Agent installation ---------------------------------------------------------------------------

function Get-ZabbixAgent2State {
    <#
    .SYNOPSIS
        Returns the state of an installed Zabbix Agent 2 (version, service status, configured Hostname), or $null.
    #>
    [CmdletBinding()]
    param()

    $service = Get-Service -Name 'Zabbix Agent 2' -ErrorAction SilentlyContinue
    if (-not $service) { return $null }

    $folder    = Join-Path -Path $env:ProgramFiles -ChildPath 'Zabbix Agent 2'
    $imagePath = (Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\Zabbix Agent 2' -ErrorAction SilentlyContinue).ImagePath
    if ($imagePath -match '^"?([^"]+)\\zabbix_agent2\.exe') { $folder = $Matches[1] }

    $executable = Join-Path -Path $folder -ChildPath 'zabbix_agent2.exe'
    $configFile = Join-Path -Path $folder -ChildPath 'zabbix_agent2.conf'

    $version = 'unknown'
    if (Test-Path -LiteralPath $executable) { $version = (Get-Item -LiteralPath $executable).VersionInfo.ProductVersion }

    $configuredHostname = ''
    if (Test-Path -LiteralPath $configFile) {
        $line = Get-Content -LiteralPath $configFile |
            Where-Object { $_ -match '^\s*Hostname\s*=' } |
            Select-Object -Last 1
        if ($line) { $configuredHostname = ($line -split '=', 2)[1].Trim() }
    }

    return [pscustomobject]@{
        Status     = [string]$service.Status
        Version    = $version
        Hostname   = $configuredHostname
        ConfigFile = $configFile
    }
}

function Uninstall-LegacyZabbixAgent {
    <#
    .SYNOPSIS
        Removes the legacy "Zabbix Agent" (v1): MSI uninstall when registered, service removal otherwise.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    $uninstallKeys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    $product = Get-ItemProperty -Path $uninstallKeys -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -like 'Zabbix Agent*' -and $_.DisplayName -notlike 'Zabbix Agent 2*' } |
        Select-Object -First 1

    if ($product -and $product.PSChildName -match '^\{[0-9A-Fa-f-]+\}$') {
        Write-Log -Message "Uninstalling $($product.DisplayName) $($product.DisplayVersion)"
        $process = Start-Process -FilePath 'msiexec.exe' -ArgumentList @('/x', $product.PSChildName, '/qn', '/norestart') -Wait -PassThru
        if ($process.ExitCode -notin 0, 3010) {
            Write-Log -Level Error -Message "msiexec /x returned $($process.ExitCode)."
            return $false
        }
    } else {
        Write-Log -Message 'Legacy agent not registered as an MSI product: stopping and deleting the service.'
        Stop-Service -Name 'Zabbix Agent' -Force -ErrorAction SilentlyContinue
        & sc.exe delete 'Zabbix Agent' | Out-Null
    }

    Start-Sleep -Seconds 3
    return ($null -eq (Get-Service -Name 'Zabbix Agent' -ErrorAction SilentlyContinue))
}

function Find-AgentInstaller {
    <#
    .SYNOPSIS
        Finds the agent MSI in the configured source folder, then next to the script. Newest file first.
    #>
    [CmdletBinding()]
    [OutputType([System.IO.FileInfo])]
    param(
        [Parameter(Mandatory)]
        [hashtable]$AgentConfiguration
    )

    $folders = @()
    if ($AgentConfiguration.InstallerSource) {
        $folders += [Environment]::ExpandEnvironmentVariables([string]$AgentConfiguration.InstallerSource)
    }
    if ($PSScriptRoot) { $folders += $PSScriptRoot }

    foreach ($folder in $folders) {
        $searchPath = Join-Path -Path $folder -ChildPath $AgentConfiguration.InstallerPattern
        $found = @(Get-ChildItem -Path $searchPath -File -ErrorAction SilentlyContinue |
            Sort-Object -Property LastWriteTime -Descending)
        if ($found.Count -gt 0) { return $found }
    }
}

function Install-ZabbixAgent2 {
    <#
    .SYNOPSIS
        Copies the MSI locally and installs Zabbix Agent 2 silently. Returns the msiexec exit code.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)]
        [System.IO.FileInfo]$Installer,

        [Parameter(Mandatory)]
        [string]$Server,

        [Parameter(Mandatory)]
        [string]$HostName,

        [Parameter(Mandatory)]
        [int]$ListenPort,

        [Parameter(Mandatory)]
        [string]$WorkingDirectory
    )

    $localCopy  = Join-Path -Path $WorkingDirectory -ChildPath $Installer.Name
    $msiLogFile = Join-Path -Path $WorkingDirectory -ChildPath 'zabbix_agent2_install.log'

    Copy-Item -LiteralPath $Installer.FullName -Destination $localCopy -Force -ErrorAction Stop
    try {
        $format    = '/i "{0}" /qn /norestart /l*v "{1}" SERVER={2} SERVERACTIVE={2} HOSTNAME={3} LISTENPORT={4}'
        $arguments = $format -f $localCopy, $msiLogFile, $Server, $HostName, $ListenPort
        Write-Log -Message "msiexec $arguments"
        $process = Start-Process -FilePath 'msiexec.exe' -ArgumentList $arguments -Wait -PassThru
        return $process.ExitCode
    } finally {
        Remove-Item -LiteralPath $localCopy -Force -ErrorAction SilentlyContinue
    }
}

function Add-ZabbixAgentFirewallRule {
    <#
    .SYNOPSIS
        Creates an inbound rule for the agent port, restricted to the Zabbix server addresses.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$DisplayName,

        [Parameter(Mandatory)]
        [int]$Port,

        [Parameter(Mandatory)]
        [string]$Server
    )

    if (Get-NetFirewallRule -DisplayName $DisplayName -ErrorAction SilentlyContinue) {
        Write-Log -Level Success -Message "Firewall rule '$DisplayName' already present."
        return
    }

    $remoteAddresses = @([System.Net.Dns]::GetHostAddresses($Server) |
        Where-Object { $_.AddressFamily -eq 'InterNetwork' } |
        ForEach-Object { $_.IPAddressToString })
    if ($remoteAddresses.Count -eq 0) { throw "Cannot resolve $Server to an IPv4 address." }

    $rule = @{
        DisplayName   = $DisplayName
        Direction     = 'Inbound'
        Protocol      = 'TCP'
        LocalPort     = $Port
        RemoteAddress = $remoteAddresses
        Action        = 'Allow'
        Profile       = 'Any'
        ErrorAction   = 'Stop'
    }
    New-NetFirewallRule @rule | Out-Null
    Write-Log -Level Success -Message "Firewall: TCP $Port allowed from $($remoteAddresses -join ', ') only."
}

#endregion

#region Orchestration --------------------------------------------------------------------------------

function Invoke-Deployment {
    <#
    .SYNOPSIS
        Runs the deployment steps. Throws (via Stop-Deployment) with an exit code on any blocking issue.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$ConfigPath,

        [Parameter(Mandatory)]
        [ValidateSet('Simulate', 'Install')]
        [string]$Mode,

        [AllowNull()]
        [System.Security.SecureString]$ApiToken,

        [switch]$OnCall,

        [switch]$ReplaceLegacyAgent,

        [string]$ForceGroup,

        [string]$ForceRole,

        [switch]$AllowIPConflict
    )

    $simulate = ($Mode -eq 'Simulate')
    Write-Log -Level Section -Message "Zabbix Agent 2 deployment $($script:ScriptVersion), mode: $Mode"
    if ($simulate) { Write-Log -Level Warning -Message 'Simulate mode: nothing will be changed.' }

    # Step 0 - configuration -------------------------------------------------------------------------
    Write-Log -Level Section -Message 'Step 0 - Configuration'
    if (-not (Test-Path -LiteralPath $ConfigPath)) {
        Stop-Deployment -ExitCode $script:ExitCodes.InvalidConfiguration -Message "Configuration file not found: $ConfigPath. Copy config\config.example.psd1 to config\config.psd1 and adapt it."
    }
    try {
        $config = Import-PowerShellDataFile -LiteralPath $ConfigPath
    } catch {
        Stop-Deployment -ExitCode $script:ExitCodes.InvalidConfiguration -Message "Cannot read $ConfigPath : $($_.Exception.Message)"
    }
    $configurationErrors = @(Test-DeploymentConfiguration -Configuration $config)
    if ($configurationErrors.Count -gt 0) {
        foreach ($configurationError in $configurationErrors) { Write-Log -Level Error -Message $configurationError }
        Stop-Deployment -ExitCode $script:ExitCodes.InvalidConfiguration -Message "Invalid configuration: $($configurationErrors.Count) problem(s)."
    }
    $sites = @(Select-NonNull -InputObject $config.Sites)
    Write-Log -Level Success -Message "Loaded $ConfigPath ($($sites.Count) site(s), $(@(Select-NonNull -InputObject $config.Roles).Count) role rule(s))."

    # Step 1 - host information ----------------------------------------------------------------------
    Write-Log -Level Section -Message 'Step 1 - Host information'
    $hostInfo = Get-HostInformation
    if (-not $hostInfo.IsAdministrator) {
        if (-not $simulate) { Stop-Deployment -ExitCode $script:ExitCodes.NotAdministrator -Message 'Run PowerShell as Administrator to install.' }
        Write-Log -Level Warning -Message 'Not running as Administrator: some detections may be incomplete.'
    }
    $computerName = $hostInfo.ComputerName
    Write-Log -Message "Computer name  : $computerName"
    Write-Log -Message "IPv4 addresses : $($hostInfo.IPAddresses -join ', ')"
    if ($hostInfo.IPAddresses.Count -eq 0) {
        Stop-Deployment -ExitCode $script:ExitCodes.SiteNotFound -Message 'No IPv4 address found on this host.'
    }

    # Steps 2 and 3 - site and host name ---------------------------------------------------------------
    Write-Log -Level Section -Message 'Step 2 - Site resolution'
    $placement = Resolve-HostPlacement -Configuration $config -ComputerName $computerName -IPAddresses $hostInfo.IPAddresses -DefaultRouteIPAddress $hostInfo.DefaultRouteIPAddress
    if ($null -eq $placement) {
        $prefixes = ($sites | ForEach-Object { $_.HostPrefix }) -join ', '
        Stop-Deployment -ExitCode $script:ExitCodes.SiteNotFound -Message "Cannot determine the site: no address matches a declared network and '$computerName' starts with no known prefix ($prefixes)."
    }
    foreach ($warning in $placement.Warnings) { Write-Log -Level Warning -Message $warning }
    $siteName   = [string]$placement.Site.Name
    $hostPrefix = ([string]$placement.Site.HostPrefix).ToUpperInvariant()
    if ($placement.Source -eq 'Network') {
        Write-Log -Level Success -Message "Site $siteName (network $($placement.Network)), registered IP $($placement.IPAddress)"
    } else {
        Write-Log -Level Warning -Message "No declared network matches: site $siteName inferred from the name, registered IP $($placement.IPAddress)"
    }

    Write-Log -Level Section -Message 'Step 3 - Host name check'
    if ($placement.Status -eq 'Compliant') {
        Write-Log -Level Success -Message "$computerName starts with $hostPrefix"
    } else {
        Write-Log -Level Warning -Message "Unclassified host: $($placement.Reason)"
    }

    # Step 4 - groups and tags -----------------------------------------------------------------------
    Write-Log -Level Section -Message 'Step 4 - Host groups and tags'
    $primaryGroup = Select-HostGroup -Configuration $config -Placement $placement -ComputerName $computerName -ForceGroup $ForceGroup
    $groupNames = @($primaryGroup.Name)
    $tags = @(Select-NonNull -InputObject $config.Tags)
    Write-Log -Level Success -Message "$($primaryGroup.Name) ($($primaryGroup.Reason))"
    if ($OnCall) {
        if (-not $config.ContainsKey('OnCall') -or -not $config.OnCall) {
            Stop-Deployment -ExitCode $script:ExitCodes.InvalidConfiguration -Message '-OnCall was used but the configuration has no OnCall section.'
        }
        $groupNames += [string]$config.OnCall.Group
        $tags += @(Select-NonNull -InputObject $config.OnCall.Tags)
        Write-Log -Level Success -Message "$($config.OnCall.Group) (-OnCall)"
    }

    # Step 5 - role ------------------------------------------------------------------------------------
    Write-Log -Level Section -Message 'Step 5 - Role detection'
    foreach ($instance in $hostInfo.SqlInstances) { Write-Log -Message "SQL Server instance: $($instance.Instance) ($($instance.Edition))" }
    if ($ForceRole) {
        $candidates = @([pscustomobject]@{ Name = $ForceRole.ToUpperInvariant(); Rule = 'forced by -ForceRole' })
    } else {
        $candidates = @(Get-RoleCandidate -Configuration $config -HostInfo $hostInfo -HostPrefix $hostPrefix)
    }
    if ($candidates.Count -eq 0) {
        Stop-Deployment -ExitCode $script:ExitCodes.ZabbixObjectMissing -Message 'No role rule matched. Add a rule of Type Default at the end of Roles.'
    }
    Write-Log -Message "Matching roles, by priority: $(($candidates | ForEach-Object { $_.Name }) -join ' > ')"

    # Step 6 - Zabbix ----------------------------------------------------------------------------------
    Write-Log -Level Section -Message 'Step 6 - Zabbix checks'
    Write-Log -Message "Zabbix server  : $($config.Zabbix.Server)"
    $script:ApiUrl            = [string]$config.Zabbix.ApiUrl
    $script:ApiTokenPlainText = Get-ApiTokenPlainText -ApiToken $ApiToken

    $apiAvailable = $false
    $groupIds     = @()
    $role         = $candidates[0]
    $templateName = $config.Naming.TemplateFormat -f $siteName, $role.Name
    $templateId   = $null
    $existingHost = $null
    $hostId       = $null

    if (-not $script:ApiTokenPlainText) {
        if (-not $simulate) {
            Stop-Deployment -ExitCode $script:ExitCodes.ApiError -Message 'An API token is required in Install mode (-ApiToken, ZABBIX_API_TOKEN or prompt).'
        }
        Write-Log -Level Warning -Message 'No API token: host groups, template and duplicates are NOT verified.'
    } else {
        if ($config.Zabbix.SkipCertificateCheck) {
            Enable-InsecureCertificatePolicy
            Write-Log -Level Warning -Message 'TLS certificate validation is disabled (Zabbix.SkipCertificateCheck).'
        }

        try {
            $groups = @(Invoke-ZabbixApi -Method 'hostgroup.get' -Params @{
                    output = @('groupid', 'name')
                    filter = @{ name = $groupNames }
                })
        } catch {
            Stop-Deployment -ExitCode $script:ExitCodes.ApiError -Message "Cannot query the Zabbix API at $($script:ApiUrl) : $($_.Exception.Message)"
        }
        $apiAvailable = $true
        foreach ($groupName in $groupNames) {
            if (-not ($groups | Where-Object { $_.name -eq $groupName })) {
                Stop-Deployment -ExitCode $script:ExitCodes.ZabbixObjectMissing -Message "Host group '$groupName' does not exist in Zabbix."
            }
        }
        $groupIds = @($groups | ForEach-Object { @{ groupid = $_.groupid } })
        Write-Log -Level Success -Message "API reachable, host group(s) found: $($groupNames -join ', ')"

        $templateNames = @($candidates | ForEach-Object { $config.Naming.TemplateFormat -f $siteName, $_.Name })
        $templates = @(Invoke-ZabbixApi -Method 'template.get' -Params @{
                output = @('templateid', 'host')
                filter = @{ host = $templateNames }
            })
        $role = $null
        foreach ($candidate in $candidates) {
            $candidateTemplate = $config.Naming.TemplateFormat -f $siteName, $candidate.Name
            $found = $templates | Where-Object { $_.host -eq $candidateTemplate } | Select-Object -First 1
            if ($found) {
                $role         = $candidate
                $templateName = $candidateTemplate
                $templateId   = $found.templateid
                break
            }
            Write-Log -Level Warning -Message "Role '$($candidate.Name)' matched but template '$candidateTemplate' does not exist: trying the next role."
        }
        if (-not $role) {
            Stop-Deployment -ExitCode $script:ExitCodes.ZabbixObjectMissing -Message "None of these templates exists: $($templateNames -join ' | ')"
        }
    }
    Write-Log -Level Success -Message "Role           : $($role.Name) ($($role.Rule))"
    $templateSuffix = ''
    if (-not $apiAvailable) { $templateSuffix = ' (not verified)' }
    Write-Log -Level Success -Message "Template       : $templateName$templateSuffix"

    if ($apiAvailable) {
        $existingHost = @(Invoke-ZabbixApi -Method 'host.get' -Params @{
                output                = @('hostid', 'host', 'inventory_mode')
                filter                = @{ host = @($computerName) }
                selectHostGroups      = @('name')
                selectParentTemplates = @('host')
            }) | Select-Object -First 1

        if ($existingHost) {
            $hostId = [string]$existingHost.hostid
            Write-Log -Level Warning -Message "Host $computerName already exists in Zabbix (hostid $hostId): it will NOT be modified."
            $currentGroups    = @($existingHost.hostgroups | ForEach-Object { $_.name })
            $currentTemplates = @($existingHost.parentTemplates | ForEach-Object { $_.host })
            $missingGroups    = @($groupNames | Where-Object { $currentGroups -notcontains $_ })
            if ($missingGroups.Count -eq 0) {
                Write-Log -Level Success -Message 'Existing host groups are compliant.'
            } else {
                Write-Log -Level Warning -Message "Existing host groups: $($currentGroups -join ', ') (missing: $($missingGroups -join ', '))"
            }
            if ($currentTemplates.Count -eq 1 -and $currentTemplates[0] -eq $templateName) {
                Write-Log -Level Success -Message 'Existing template is compliant.'
            } else {
                Write-Log -Level Warning -Message "Existing templates: $($currentTemplates -join ', ') (expected: $templateName only)"
            }
            if ([string]$existingHost.inventory_mode -ne '1') {
                Write-Log -Level Warning -Message 'Existing host inventory is not in Automatic mode.'
            }
        }

        $interfaces = @(Invoke-ZabbixApi -Method 'hostinterface.get' -Params @{
                output = @('hostid', 'ip')
                filter = @{ ip = @($placement.IPAddress) }
            })
        $conflictingIds = @($interfaces | Where-Object { $_.hostid -ne $hostId } | ForEach-Object { $_.hostid } | Select-Object -Unique)
        if ($conflictingIds.Count -gt 0) {
            $conflicting = @(Invoke-ZabbixApi -Method 'host.get' -Params @{ output = @('host'); hostids = $conflictingIds })
            $conflictingNames = ($conflicting | ForEach-Object { $_.host }) -join ', '
            if ($AllowIPConflict) {
                Write-Log -Level Warning -Message "IP $($placement.IPAddress) is already used by: $conflictingNames (allowed by -AllowIPConflict)"
            } else {
                Stop-Deployment -ExitCode $script:ExitCodes.IPConflict -Message "IP $($placement.IPAddress) is already used in Zabbix by: $conflictingNames. Rename or delete that host, or use -AllowIPConflict."
            }
        } else {
            Write-Log -Level Success -Message "IP $($placement.IPAddress) is not used by any other Zabbix host."
        }
    }

    # Step 7 - local agent ---------------------------------------------------------------------------
    Write-Log -Level Section -Message 'Step 7 - Local agent'
    $agentConfig  = $config.Agent
    $agent2       = Get-ZabbixAgent2State
    $legacyAgent  = Get-Service -Name 'Zabbix Agent' -ErrorAction SilentlyContinue
    $installAgent = ($null -eq $agent2)

    if ($agent2) {
        Write-Log -Level Success -Message "Zabbix Agent 2 already installed: version $($agent2.Version), service $($agent2.Status)"
        if (-not $agent2.Hostname) {
            Write-Log -Level Warning -Message "No Hostname= line in $($agent2.ConfigFile): check that the reported name is $computerName."
        } elseif ($agent2.Hostname -ne $computerName) {
            Write-Log -Level Warning -Message "Hostname=$($agent2.Hostname) in $($agent2.ConfigFile) instead of $computerName : active checks will not be received."
        }
    }

    if ($legacyAgent) {
        if ($ReplaceLegacyAgent) {
            Write-Log -Level Warning -Message 'Legacy Zabbix Agent (v1) found: it will be uninstalled (-ReplaceLegacyAgent).'
        } elseif ($simulate) {
            Write-Log -Level Warning -Message "Legacy Zabbix Agent (v1) found: use -ReplaceLegacyAgent, otherwise both agents compete for port $($agentConfig.ListenPort)."
        } else {
            Stop-Deployment -ExitCode $script:ExitCodes.LegacyAgentPresent -Message 'Legacy Zabbix Agent (v1) found: run again with -ReplaceLegacyAgent.'
        }
    }

    $installer = $null
    if ($installAgent) {
        $installers = @(Find-AgentInstaller -AgentConfiguration $agentConfig)
        if ($installers.Count -gt 0) {
            $installer = $installers[0]
            Write-Log -Level Success -Message "Installer      : $($installer.FullName)"
            if ($installers.Count -gt 1) { Write-Log -Level Warning -Message "$($installers.Count) installers found: the most recent one is used. Keep only one." }
        } else {
            $message = "No $($agentConfig.InstallerPattern) found in '$($agentConfig.InstallerSource)' or next to the script."
            if ($simulate) {
                Write-Log -Level Warning -Message $message
            } else {
                Stop-Deployment -ExitCode $script:ExitCodes.InstallationFailed -Message $message
            }
        }
    }

    $serverActivePort = [int]$agentConfig.ServerActivePort
    if (Test-TcpPort -ComputerName $config.Zabbix.Server -Port $serverActivePort) {
        Write-Log -Level Success -Message "TCP $serverActivePort reachable on $($config.Zabbix.Server) (active checks)."
    } else {
        Write-Log -Level Warning -Message "TCP $serverActivePort unreachable on $($config.Zabbix.Server): active checks will not be received."
    }

    # Summary ----------------------------------------------------------------------------------------
    $inventoryMode = 'Automatic'
    if ($config.ContainsKey('Inventory') -and $config.Inventory.Mode) { $inventoryMode = [string]$config.Inventory.Mode }

    $zabbixState = 'not verified (no API token)'
    if ($existingHost) { $zabbixState = 'already exists, left unchanged' } elseif ($apiAvailable) { $zabbixState = 'to be created' }
    $agentState = 'already installed'
    if ($installAgent) { $agentState = 'to be installed' }
    if ($legacyAgent) { $agentState += ' (legacy v1 agent to remove)' }

    Write-Log -Level Section -Message 'Summary'
    $summary = [ordered]@{
        'Host'      = $computerName
        'IP'        = $placement.IPAddress
        'Site'      = $siteName
        'Groups'    = $groupNames -join ' + '
        'Template'  = $templateName
        'Tags'      = ($tags | ForEach-Object { "$($_.tag)=$($_.value)" }) -join ', '
        'Inventory' = $inventoryMode
        'Zabbix'    = $zabbixState
        'Agent'     = $agentState
    }
    foreach ($key in $summary.Keys) { Write-Log -Message ('{0,-10}: {1}' -f $key, $summary[$key]) }

    if ($simulate) {
        Write-Log -Level Warning -Message 'Simulation complete. Run again with -Mode Install to apply.'
        return
    }

    # Step 8 - installation --------------------------------------------------------------------------
    Write-Log -Level Section -Message 'Step 8 - Installation'

    if (-not $existingHost) {
        $hostDefinition = @{
            host        = $computerName
            description = "Created by Deploy-ZabbixAgent.ps1 $($script:ScriptVersion) on $(Get-Date -Format 'yyyy-MM-dd HH:mm')"
            interfaces  = @(@{ type = 1; main = 1; useip = 1; ip = $placement.IPAddress; dns = ''; port = [string]$agentConfig.ListenPort })
            groups      = $groupIds
            templates   = @(@{ templateid = $templateId })
            tags        = $tags
        }
        $hostDefinition['inventory_mode'] = $script:InventoryModes[$inventoryMode]
        if ($inventoryMode -ne 'Disabled') {
            $inventory = Get-LocalInventory
            $inventory['location'] = $siteName
            $hostDefinition['inventory'] = $inventory
        }
        try {
            $created = Invoke-ZabbixApi -Method 'host.create' -Params $hostDefinition
            $hostId  = [string](@($created.hostids)[0])
        } catch {
            Stop-Deployment -ExitCode $script:ExitCodes.ApiError -Message "host.create failed: $($_.Exception.Message)"
        }
        Write-Log -Level Success -Message "Host created in Zabbix (hostid $hostId)."
    }

    if ($legacyAgent) {
        if (-not (Uninstall-LegacyZabbixAgent)) {
            Stop-Deployment -ExitCode $script:ExitCodes.LegacyAgentPresent -Message 'The legacy Zabbix Agent could not be removed.'
        }
        Write-Log -Level Success -Message 'Legacy Zabbix Agent removed.'
    }

    if ($installAgent) {
        $workingDirectory = [Environment]::ExpandEnvironmentVariables([string]$agentConfig.WorkingDirectory)
        if (-not $workingDirectory) { $workingDirectory = [System.IO.Path]::GetTempPath() }
        try {
            $msiExitCode = Install-ZabbixAgent2 -Installer $installer -Server $config.Zabbix.Server -HostName $computerName -ListenPort ([int]$agentConfig.ListenPort) -WorkingDirectory $workingDirectory
        } catch {
            Stop-Deployment -ExitCode $script:ExitCodes.InstallationFailed -Message "Agent installation failed: $($_.Exception.Message)"
        }
        if ($msiExitCode -notin 0, 3010) {
            Stop-Deployment -ExitCode $script:ExitCodes.InstallationFailed -Message "msiexec returned $msiExitCode. See $(Join-Path -Path $workingDirectory -ChildPath 'zabbix_agent2_install.log')."
        }
        Write-Log -Level Success -Message "Zabbix Agent 2 installed (msiexec exit code $msiExitCode)."
    }

    try {
        Add-ZabbixAgentFirewallRule -DisplayName $agentConfig.FirewallRuleName -Port ([int]$agentConfig.ListenPort) -Server $config.Zabbix.Server
    } catch {
        Write-Log -Level Warning -Message "Firewall rule not created: $($_.Exception.Message)"
    }

    Start-Sleep -Seconds 3
    $service = Get-Service -Name 'Zabbix Agent 2' -ErrorAction SilentlyContinue
    if (-not $service) {
        Stop-Deployment -ExitCode $script:ExitCodes.InstallationFailed -Message "Service 'Zabbix Agent 2' not found after installation."
    }
    if ($service.Status -ne 'Running') {
        try {
            Start-Service -Name 'Zabbix Agent 2' -ErrorAction Stop
        } catch {
            Stop-Deployment -ExitCode $script:ExitCodes.InstallationFailed -Message "The Zabbix Agent 2 service does not start: $($_.Exception.Message)"
        }
    }
    Set-Service -Name 'Zabbix Agent 2' -StartupType Automatic
    Write-Log -Level Success -Message 'Zabbix Agent 2 service running, startup type Automatic.'

    if ($hostId) {
        $timeout = 90
        if ($agentConfig.AvailabilityTimeoutSeconds) { $timeout = [int]$agentConfig.AvailabilityTimeoutSeconds }
        Write-Log -Message "Waiting up to $timeout s for Zabbix to report the agent as available..."
        try {
            $availability = Wait-ZabbixAgentAvailability -HostId $hostId -TimeoutSeconds $timeout
            if ($availability.Available) {
                Write-Log -Level Success -Message 'Zabbix reports the agent as available.'
            } else {
                Write-Log -Level Warning -Message "Agent not yet available after $timeout s (Zabbix: $($availability.Error)). Check Monitoring > Hosts in a few minutes."
            }
        } catch {
            Write-Log -Level Warning -Message "Availability check failed: $($_.Exception.Message)"
        }
    }

    Write-Log -Level Section -Message 'Done'
    Write-Log -Level Success -Message "$computerName registered in $($groupNames -join ' + ') with template $templateName."
    Write-Log -Message 'Final check: Monitoring > Latest data must show recent values.'
}

#endregion

#region Entry point ----------------------------------------------------------------------------------
# The guard lets tests dot-source this file to load the functions without running a deployment.

if ($MyInvocation.InvocationName -ne '.') {
    Remove-TypeData -TypeName System.Array -ErrorAction SilentlyContinue   # Windows PowerShell 5.1 ConvertTo-Json array issue
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12

    if (-not $ConfigPath) { $ConfigPath = Join-Path -Path $PSScriptRoot -ChildPath 'config\config.psd1' }
    if (-not $LogPath) { $LogPath = Join-Path -Path $env:windir -ChildPath 'Temp\Deploy-ZabbixAgent.log' }
    $script:LogFile = $LogPath

    $exitCode = $script:ExitCodes.Success
    try {
        $deployment = @{
            ConfigPath         = $ConfigPath
            Mode               = $Mode
            ApiToken           = $ApiToken
            OnCall             = $OnCall
            ReplaceLegacyAgent = $ReplaceLegacyAgent
            ForceGroup         = $ForceGroup
            ForceRole          = $ForceRole
            AllowIPConflict    = $AllowIPConflict
        }
        Invoke-Deployment @deployment
    } catch {
        $carriedCode = $_.Exception.Data['ExitCode']
        if ($null -ne $carriedCode) {
            $exitCode = [int]$carriedCode
            Write-Log -Level Error -Message $_.Exception.Message
        } else {
            $exitCode = $script:ExitCodes.Unexpected
            Write-Log -Level Error -Message "Unexpected error at line $($_.InvocationInfo.ScriptLineNumber): $($_.Exception.Message)"
        }
    } finally {
        $script:ApiTokenPlainText = $null
    }

    Write-Log -Message "Exit code $exitCode. Log file: $($script:LogFile)"
    exit $exitCode
}

#endregion
