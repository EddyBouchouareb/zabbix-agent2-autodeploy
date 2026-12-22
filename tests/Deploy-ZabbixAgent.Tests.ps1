#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }
<#
    Unit tests for the decision logic of Deploy-ZabbixAgent.ps1.
    The script is dot-sourced: its entry-point guard prevents any deployment from running.
    Run from the repository root:  Invoke-Pester -Path ./tests -Output Detailed
#>

BeforeAll {
    . (Join-Path -Path $PSScriptRoot -ChildPath '..\Deploy-ZabbixAgent.ps1')

    function New-TestConfiguration {
        @{
            Zabbix    = @{ Server = 'zabbix.test'; ApiUrl = 'https://zabbix.test/api_jsonrpc.php'; SkipCertificateCheck = $false }
            Naming    = @{ TemplateFormat = 'T - {0} - {1}'; UnclassifiedGroupFormat = 'T - {0} - UNCLASSIFIED' }
            Sites     = @(
                @{
                    Name         = 'NORTH'
                    HostPrefix   = 'NOR'
                    Networks     = @('10.1.0.0/16', '10.1.5.0')
                    DefaultGroup = 'T - NORTH - SERVERS'
                    GroupRules   = @(@{ NameLike = 'NORERP*'; Group = 'T - NORTH - ERP' })
                }
                @{
                    Name         = 'SOUTH'
                    HostPrefix   = 'SOU'
                    Networks     = @('10.2.0.0/16', '10.1.9.0/24')
                    DefaultGroup = 'T - SOUTH - SERVERS'
                    GroupRules   = @()
                }
            )
            Roles     = @(
                @{ Name = 'MSSQL'; Type = 'SqlServer'; IncludeExpress = $false }
                @{ Name = 'ERP'; Type = 'NameLike'; Pattern = '{Prefix}ERP*' }
                @{ Name = 'RDS'; Type = 'WindowsFeature'; Feature = 'RDS-RD-Server' }
                @{ Name = 'IIS'; Type = 'Service'; ServiceName = 'W3SVC' }
                @{ Name = 'WINDOWS'; Type = 'Default' }
            )
            Tags      = @(@{ tag = 'type'; value = 'server' })
            OnCall    = @{ Group = 'T - ON-CALL'; Tags = @(@{ tag = 'oncall'; value = 'yes' }) }
            Inventory = @{ Mode = 'Automatic' }
            Agent     = @{
                InstallerSource            = 'C:\NotUsed'
                InstallerPattern           = 'zabbix_agent2-*.msi'
                ListenPort                 = 10050
                ServerActivePort           = 10051
                FirewallRuleName           = 'Zabbix Agent 2 (TCP 10050)'
                WorkingDirectory           = '%WINDIR%\Temp'
                AvailabilityTimeoutSeconds = 30
            }
        }
    }

    function New-TestHostInfo {
        param(
            [string]$ComputerName = 'NORSRV01',
            [object[]]$SqlInstances = @(),
            [string[]]$InstalledFeatures = @(),
            [string[]]$Services = @()
        )
        [pscustomobject]@{
            ComputerName          = $ComputerName
            IPAddresses           = @()
            DefaultRouteIPAddress = $null
            SqlInstances          = $SqlInstances
            InstalledFeatures     = $InstalledFeatures
            Services              = $Services
            IsAdministrator       = $true
        }
    }
}

Describe 'ConvertTo-Cidr' {
    It 'appends /24 when no prefix length is given' {
        ConvertTo-Cidr -Network '10.10.1.0' | Should -Be '10.10.1.0/24'
    }
    It 'keeps an explicit prefix length' {
        ConvertTo-Cidr -Network '10.10.128.0/17' | Should -Be '10.10.128.0/17'
    }
    It 'trims surrounding whitespace' {
        ConvertTo-Cidr -Network ' 10.0.0.0 ' | Should -Be '10.0.0.0/24'
    }
}

Describe 'Test-CidrNotation' {
    It 'accepts <Cidr>' -TestCases @(
        @{ Cidr = '10.0.0.0/8' }
        @{ Cidr = '192.168.1.0/24' }
        @{ Cidr = '0.0.0.0/0' }
        @{ Cidr = '10.1.2.3/32' }
    ) {
        Test-CidrNotation -Cidr $Cidr | Should -BeTrue
    }

    It 'rejects <Cidr>' -TestCases @(
        @{ Cidr = '10.0.0/24' }
        @{ Cidr = '256.0.0.0/24' }
        @{ Cidr = '10.0.0.0/33' }
        @{ Cidr = 'not-a-network' }
    ) {
        Test-CidrNotation -Cidr $Cidr | Should -BeFalse
    }
}

Describe 'Test-IPv4InNetwork' {
    It '<IPAddress> in <Cidr> is <Expected>' -TestCases @(
        @{ IPAddress = '10.10.130.25';  Cidr = '10.10.128.0/17'; Expected = $true }
        @{ IPAddress = '10.10.127.255'; Cidr = '10.10.128.0/17'; Expected = $false }
        @{ IPAddress = '10.10.1.20';    Cidr = '10.10.1.0/24';   Expected = $true }
        @{ IPAddress = '10.10.2.1';     Cidr = '10.10.1.0/24';   Expected = $false }
        @{ IPAddress = '192.168.5.7';   Cidr = '192.168.5.9/24'; Expected = $true }
        @{ IPAddress = '8.8.8.8';       Cidr = '0.0.0.0/0';      Expected = $true }
        @{ IPAddress = '10.1.2.3';      Cidr = '10.1.2.3/32';    Expected = $true }
        @{ IPAddress = '10.1.2.4';      Cidr = '10.1.2.3/32';    Expected = $false }
    ) {
        Test-IPv4InNetwork -IPAddress $IPAddress -Cidr $Cidr | Should -Be $Expected
    }
}

Describe 'Test-DeploymentConfiguration' {
    It 'accepts a valid configuration' {
        @(Test-DeploymentConfiguration -Configuration (New-TestConfiguration)) | Should -HaveCount 0
    }

    It 'accepts the shipped example configuration' {
        $examplePath = Join-Path -Path $PSScriptRoot -ChildPath '..\config\config.example.psd1'
        $example = Import-PowerShellDataFile -LiteralPath $examplePath
        @(Test-DeploymentConfiguration -Configuration $example) | Should -HaveCount 0
    }

    It 'reports a missing section' {
        $configuration = New-TestConfiguration
        $configuration.Remove('Roles')
        (Test-DeploymentConfiguration -Configuration $configuration) -join ' ' | Should -Match "Missing section 'Roles'"
    }

    It 'reports a network declared twice' {
        $configuration = New-TestConfiguration
        $configuration.Sites[1].Networks = @('10.1.0.0/16')
        (Test-DeploymentConfiguration -Configuration $configuration) -join ' ' | Should -Match 'declared twice'
    }

    It 'reports an invalid network' {
        $configuration = New-TestConfiguration
        $configuration.Sites[0].Networks = @('10.1.0/16')
        (Test-DeploymentConfiguration -Configuration $configuration) -join ' ' | Should -Match 'invalid network'
    }

    It 'reports a host prefix used by two sites' {
        $configuration = New-TestConfiguration
        $configuration.Sites[1].HostPrefix = 'NOR'
        (Test-DeploymentConfiguration -Configuration $configuration) -join ' ' | Should -Match 'is used by sites'
    }

    It 'reports an unknown role type' {
        $configuration = New-TestConfiguration
        $configuration.Roles += @{ Name = 'BAD'; Type = 'Magic' }
        (Test-DeploymentConfiguration -Configuration $configuration) -join ' ' | Should -Match "unknown Type 'Magic'"
    }

    It 'reports an invalid agent port' {
        $configuration = New-TestConfiguration
        $configuration.Agent.ListenPort = 70000
        (Test-DeploymentConfiguration -Configuration $configuration) -join ' ' | Should -Match 'ListenPort'
    }

    It 'reports a configuration without any network' {
        $configuration = New-TestConfiguration
        foreach ($site in $configuration.Sites) { $site.Networks = @() }
        (Test-DeploymentConfiguration -Configuration $configuration) -join ' ' | Should -Match 'No network'
    }
}

Describe 'Resolve-HostPlacement' {
    BeforeAll {
        $configuration = New-TestConfiguration
    }

    It 'resolves the site from the network and marks a matching name as compliant' {
        $placement = Resolve-HostPlacement -Configuration $configuration -ComputerName 'norsrv01' -IPAddresses @('10.1.20.4')
        $placement.Site.Name | Should -Be 'NORTH'
        $placement.Status | Should -Be 'Compliant'
        $placement.Network | Should -Be '10.1.0.0/16'
        $placement.IPAddress | Should -Be '10.1.20.4'
    }

    It 'prefers the most specific network of the same site' {
        $placement = Resolve-HostPlacement -Configuration $configuration -ComputerName 'NORSRV02' -IPAddresses @('10.1.5.10')
        $placement.Network | Should -Be '10.1.5.0/24'
        $placement.Warnings | Should -HaveCount 0
    }

    It 'prefers the most specific network across sites and reports the other match' {
        $placement = Resolve-HostPlacement -Configuration $configuration -ComputerName 'SOUSRV01' -IPAddresses @('10.1.9.4')
        $placement.Site.Name | Should -Be 'SOUTH'
        $placement.Status | Should -Be 'Compliant'
        $placement.Warnings | Should -HaveCount 1
    }

    It 'marks the host unclassified when the name does not match the network site' {
        $placement = Resolve-HostPlacement -Configuration $configuration -ComputerName 'NORSRV03' -IPAddresses @('10.2.3.4')
        $placement.Site.Name | Should -Be 'SOUTH'
        $placement.Status | Should -Be 'Unclassified'
    }

    It 'infers the site from the name prefix when no network matches' {
        $placement = Resolve-HostPlacement -Configuration $configuration -ComputerName 'SOUSRV04' -IPAddresses @('172.16.0.5', '192.168.0.5') -DefaultRouteIPAddress '192.168.0.5'
        $placement.Site.Name | Should -Be 'SOUTH'
        $placement.Source | Should -Be 'HostPrefix'
        $placement.Status | Should -Be 'Unclassified'
        $placement.IPAddress | Should -Be '192.168.0.5'
    }

    It 'falls back to the first address when there is no default route' {
        $placement = Resolve-HostPlacement -Configuration $configuration -ComputerName 'SOUSRV05' -IPAddresses @('172.16.0.6')
        $placement.IPAddress | Should -Be '172.16.0.6'
    }

    It 'returns $null when neither the network nor the name identifies a site' {
        Resolve-HostPlacement -Configuration $configuration -ComputerName 'SRV-TEST' -IPAddresses @('172.16.0.7') | Should -BeNullOrEmpty
    }
}

Describe 'Select-HostGroup' {
    BeforeAll {
        $configuration = New-TestConfiguration
    }

    It 'uses the default group of the site' {
        $placement = Resolve-HostPlacement -Configuration $configuration -ComputerName 'NORSRV01' -IPAddresses @('10.1.20.4')
        (Select-HostGroup -Configuration $configuration -Placement $placement -ComputerName 'NORSRV01').Name | Should -Be 'T - NORTH - SERVERS'
    }

    It 'applies the first matching group rule' {
        $placement = Resolve-HostPlacement -Configuration $configuration -ComputerName 'NORERP01' -IPAddresses @('10.1.20.5')
        (Select-HostGroup -Configuration $configuration -Placement $placement -ComputerName 'NORERP01').Name | Should -Be 'T - NORTH - ERP'
    }

    It 'uses the unclassified group of the site for an unclassified host' {
        $placement = Resolve-HostPlacement -Configuration $configuration -ComputerName 'NORSRV03' -IPAddresses @('10.2.3.4')
        (Select-HostGroup -Configuration $configuration -Placement $placement -ComputerName 'NORSRV03').Name | Should -Be 'T - SOUTH - UNCLASSIFIED'
    }

    It 'gives priority to -ForceGroup' {
        $placement = Resolve-HostPlacement -Configuration $configuration -ComputerName 'NORSRV03' -IPAddresses @('10.2.3.4')
        (Select-HostGroup -Configuration $configuration -Placement $placement -ComputerName 'NORSRV03' -ForceGroup 'T - LAB').Name | Should -Be 'T - LAB'
    }
}

Describe 'Get-RoleCandidate' {
    BeforeAll {
        $configuration = New-TestConfiguration
    }

    It 'returns only the default role for a plain server' {
        $roles = @(Get-RoleCandidate -Configuration $configuration -HostInfo (New-TestHostInfo) -HostPrefix 'NOR')
        ($roles.Name -join ',') | Should -Be 'WINDOWS'
    }

    It 'puts MSSQL first when a full SQL Server instance exists' {
        $sql = [pscustomobject]@{ Instance = 'MSSQLSERVER'; Edition = 'Standard Edition (64-bit)' }
        $roles = @(Get-RoleCandidate -Configuration $configuration -HostInfo (New-TestHostInfo -SqlInstances @($sql)) -HostPrefix 'NOR')
        $roles[0].Name | Should -Be 'MSSQL'
    }

    It 'ignores SQL Server Express by default' {
        $sql = [pscustomobject]@{ Instance = 'SQLEXPRESS'; Edition = 'Express Edition (64-bit)' }
        $roles = @(Get-RoleCandidate -Configuration $configuration -HostInfo (New-TestHostInfo -SqlInstances @($sql)) -HostPrefix 'NOR')
        $roles.Name | Should -Not -Contain 'MSSQL'
    }

    It 'replaces {Prefix} in name patterns' {
        $roles = @(Get-RoleCandidate -Configuration $configuration -HostInfo (New-TestHostInfo -ComputerName 'NORERP01') -HostPrefix 'NOR')
        $roles[0].Name | Should -Be 'ERP'
    }

    It 'detects Windows features and services' {
        $hostInfo = New-TestHostInfo -InstalledFeatures @('RDS-RD-Server') -Services @('W3SVC')
        $roles = @(Get-RoleCandidate -Configuration $configuration -HostInfo $hostInfo -HostPrefix 'NOR')
        ($roles.Name -join ',') | Should -Be 'RDS,IIS,WINDOWS'
    }
}
