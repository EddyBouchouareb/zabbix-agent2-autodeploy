#
# Deploy-ZabbixAgent configuration (example)
#
# Copy this file to config.psd1 in the same folder and adapt it to your environment.
# config.psd1 is excluded from Git: it describes your network and must not be published.
#
# This is a PowerShell data file: only literal values are allowed (no variables, no code).
# Validate your changes with a simulation run before any installation:
#     .\Deploy-ZabbixAgent.ps1
#
@{
    # --------------------------------------------------------------------------------------------
    # Zabbix server and API
    # --------------------------------------------------------------------------------------------
    Zabbix = @{
        # Address the agent connects to (Server and ServerActive). DNS name or IP address.
        Server               = 'zabbix.example.com'

        # Zabbix API endpoint. Keep the DNS name with HTTPS so that the certificate matches.
        ApiUrl               = 'https://zabbix.example.com/api_jsonrpc.php'

        # Disables TLS certificate validation. Lab use only.
        SkipCertificateCheck = $false
    }

    # --------------------------------------------------------------------------------------------
    # Naming conventions
    # --------------------------------------------------------------------------------------------
    Naming = @{
        # Template linked to each host. {0} = site name, {1} = role name.
        TemplateFormat          = 'ACME - {0} - {1}'

        # Group used when the site is known but the host cannot be classified. {0} = site name.
        UnclassifiedGroupFormat = 'ACME - {0} - UNCLASSIFIED'
    }

    # --------------------------------------------------------------------------------------------
    # Sites
    #   Networks     '10.10.1.0' means 10.10.1.0/24; any other prefix length is written explicitly.
    #                When several networks match, the most specific one (longest prefix) wins.
    #   HostPrefix   Computer names of the site must start with this prefix, otherwise the host
    #                goes to the unclassified group of the site.
    #   GroupRules   Optional. The first rule whose NameLike pattern matches sets the group.
    #                Wildcards: * (any characters) and ? (one character).
    # --------------------------------------------------------------------------------------------
    Sites = @(
        @{
            Name         = 'PARIS'
            HostPrefix   = 'PAR'
            Networks     = @('10.10.1.0', '10.10.2.0', '10.10.128.0/17')
            DefaultGroup = 'ACME - PARIS - SERVERS'
            GroupRules   = @(
                @{ NameLike = 'PARERP*'; Group = 'ACME - PARIS - ERP' }
            )
        }
        @{
            Name         = 'LYON'
            HostPrefix   = 'LYO'
            Networks     = @('10.20.0.0/16')
            DefaultGroup = 'ACME - LYON - SERVERS'
            GroupRules   = @(
                @{ NameLike = 'LYOERP*'; Group = 'ACME - LYON - ERP' }
            )
        }
        @{
            Name         = 'LILLE'
            HostPrefix   = 'LIL'
            Networks     = @('10.30.10.0', '10.30.20.0')
            DefaultGroup = 'ACME - LILLE - SERVERS'
            GroupRules   = @()
        }
    )

    # --------------------------------------------------------------------------------------------
    # Roles, in priority order
    #   Every matching rule becomes a candidate. The first candidate whose template
    #   (Naming.TemplateFormat) exists in Zabbix is linked: exactly one template per host.
    #
    #   Type            Extra keys        Matches when
    #   SqlServer       IncludeExpress    a SQL Server instance is registered (Express excluded by default)
    #   NameLike        Pattern           the computer name matches Pattern ({Prefix} = site HostPrefix)
    #   WindowsFeature  Feature           the Windows Server feature is installed
    #   Service         ServiceName       the Windows service exists
    #   Default         (none)            always: keep it last
    # --------------------------------------------------------------------------------------------
    Roles = @(
        @{ Name = 'MSSQL';              Type = 'SqlServer';      IncludeExpress = $false }
        @{ Name = 'ERP PROD - WINDOWS'; Type = 'NameLike';       Pattern = '{Prefix}ERPP*' }
        @{ Name = 'ERP TEST - WINDOWS'; Type = 'NameLike';       Pattern = '{Prefix}ERPT*' }
        @{ Name = 'ARR WINDOWS';        Type = 'NameLike';       Pattern = '*ARR*' }
        @{ Name = 'RDS WINDOWS';        Type = 'WindowsFeature'; Feature = 'RDS-RD-Server' }
        @{ Name = 'WINDOWS';            Type = 'Default' }
    )

    # --------------------------------------------------------------------------------------------
    # Tags applied to every created host
    # --------------------------------------------------------------------------------------------
    Tags = @(
        @{ tag = 'type'; value = 'server' }
    )

    # --------------------------------------------------------------------------------------------
    # On-call: group and tags added on top of the normal ones when -OnCall is used
    # --------------------------------------------------------------------------------------------
    OnCall = @{
        Group = 'ACME - ON-CALL'
        Tags  = @(
            @{ tag = 'oncall'; value = 'yes' }
        )
    }

    # --------------------------------------------------------------------------------------------
    # Host inventory: Automatic (recommended), Manual or Disabled.
    # In Automatic and Manual modes the inventory is pre-filled at creation time
    # (OS, architecture, vendor, model, serial number, site).
    # --------------------------------------------------------------------------------------------
    Inventory = @{
        Mode = 'Automatic'
    }

    # --------------------------------------------------------------------------------------------
    # Agent installation
    #   InstallerSource   Folder searched first for the MSI; the script folder is searched next.
    #                     Environment variables are expanded (%WINDIR%, %ProgramData%...).
    #   InstallerPattern  Use the same major version as the Zabbix server. Newest file wins.
    # --------------------------------------------------------------------------------------------
    Agent = @{
        InstallerSource            = '\\files.corp.example.com\Software\Zabbix'
        InstallerPattern           = 'zabbix_agent2-*.msi'
        ListenPort                 = 10050
        ServerActivePort           = 10051
        FirewallRuleName           = 'Zabbix Agent 2 (TCP 10050)'
        WorkingDirectory           = '%WINDIR%\Temp'
        AvailabilityTimeoutSeconds = 90
    }
}
