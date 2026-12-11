# Copy to settings.psd1 (ignored by git) and put your real values in it.
# Usage:  $s = Import-PowerShellDataFile .\settings.psd1; .\New-ClusterVM.ps1 @s
# Never put passwords here; the script prompts for credentials.
@{
    PrefixLength   = 24
    Gateway        = '192.0.2.1'
    DnsServers     = @('192.0.2.11', '192.0.2.12')
    VlanId         = 50
    CPU            = 4
    MemoryStartup  = 8GB
    SwitchName     = 'SET-vSwitch'
    TemplateVhdx   = 'C:\ClusterStorage\Volume1\Templates\WS2022-Golden.vhdx'
    VMRoot         = 'C:\ClusterStorage\Volume1'
    DomainName     = 'example.local'
    OUPath         = 'OU=Servers,DC=example,DC=local'
    DomainJoinUser = 'EXAMPLE\svc-domainjoin'
    TimeZone       = 'Mountain Standard Time'
}
