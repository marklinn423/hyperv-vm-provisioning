#Requires -RunAsAdministrator
#Requires -Modules Hyper-V, FailoverClusters
<#
.SYNOPSIS
    Provision a Windows Server 2022 VM on the Hyper-V failover cluster from the sysprepped golden VHDX.

.DESCRIPTION
    1. Asks for the VM name and IP (unless given as parameters)
    2. Copies the golden VHDX to the VM's folder on the CSV
    3. Injects an unattend.xml (hostname, static IP, DNS, time zone, local admin, domain join)
    4. Creates a Gen 2 VM, sets CPU / RAM / VLAN
    5. Adds the VM to the cluster as a highly-available role and starts it

    Run on a cluster node in an elevated PowerShell session.

    Defaults below are example values. Keep your real ones in a local settings.psd1
    (see settings.example.psd1) and splat it:  $s = Import-PowerShellDataFile .\settings.psd1; .\New-ClusterVM.ps1 @s

.EXAMPLE  Interactive - prompts for name, IP and passwords
    .\New-ClusterVM.ps1

.EXAMPLE  Non-interactive
    $join = Get-Credential 'EXAMPLE\svc-domainjoin'
    $la   = Get-Credential 'Administrator'
    .\New-ClusterVM.ps1 -Name APP-01 -IPAddress 192.0.2.50 -DomainJoinCredential $join -LocalAdminCredential $la

.EXAMPLE  Bulk from CSV (columns: Name,IP,Vlan,CPU,MemoryGB)
    $join = Get-Credential 'EXAMPLE\svc-domainjoin'
    $la   = Get-Credential 'Administrator'
    Import-Csv .\vms.csv | ForEach-Object {
        .\New-ClusterVM.ps1 -Name $_.Name -IPAddress $_.IP -VlanId $_.Vlan -CPU $_.CPU `
            -MemoryStartup ([int64]$_.MemoryGB * 1GB) -Force `
            -DomainJoinCredential $join -LocalAdminCredential $la
    }

.EXAMPLE  Workgroup VM (no domain join)
    .\New-ClusterVM.ps1 -DomainName ''
#>
[CmdletBinding()]
param(
    [string]$Name,                          # prompted if not given
    [string]$IPAddress,                     # prompted if not given
    [int]$PrefixLength = 24,
    [string]$Gateway = '192.0.2.1',
    [string[]]$DnsServers = @('192.0.2.11', '192.0.2.12'),
    [int]$VlanId = 50,                      # 50 = server VMs
    [int]$CPU = 4,
    [int64]$MemoryStartup = 8GB,
    [string]$SwitchName = 'SET-vSwitch',      # Switch Embedded Teaming vSwitch
    [string]$TemplateVhdx = 'C:\ClusterStorage\Volume1\Templates\WS2022-Golden.vhdx',
    [string]$VMRoot = 'C:\ClusterStorage\Volume1',
    [string]$DomainName = 'example.local',  # set to '' to skip domain join
    [string]$OUPath = 'OU=Servers,DC=example,DC=local',
    [string]$DomainJoinUser = 'EXAMPLE\svc-domainjoin',
    [pscredential]$DomainJoinCredential,    # prompted if not given
    [pscredential]$LocalAdminCredential,    # prompted if not given
    [string]$TimeZone = 'Mountain Standard Time',
    [switch]$Force                          # skip the "Continue?" confirmation
)

$ErrorActionPreference = 'Stop'
function X([string]$s) { [System.Security.SecurityElement]::Escape($s) }   # XML-escape

# ---------- Ask for name and IP ----------
while (-not $Name) {
    $Name = (Read-Host 'VM name (e.g. APP-01)').Trim().ToUpper()
    if ($Name -notmatch '^[A-Z0-9][A-Z0-9-]{0,14}$') {
        Write-Warning 'Use letters, numbers and hyphens only, max 15 characters.'
        $Name = $null
    }
    elseif (Get-VM -Name $Name -ErrorAction SilentlyContinue) {
        Write-Warning "A VM named $Name already exists."
        $Name = $null
    }
}
if ($Name.Length -gt 15) { throw "Computer names are limited to 15 characters: $Name" }

while (-not $IPAddress) {
    $IPAddress = (Read-Host "IP address (gateway $Gateway, /$PrefixLength)").Trim()
    if (-not ($IPAddress -as [ipaddress]) -or $IPAddress -notmatch '^\d{1,3}(\.\d{1,3}){3}$') {
        Write-Warning 'Not a valid IPv4 address.'
        $IPAddress = $null
    }
    elseif (Test-Connection -ComputerName $IPAddress -Count 1 -Quiet) {
        Write-Warning "$IPAddress already answers ping - pick another address."
        $IPAddress = $null
    }
}

# ---------- Credentials ----------
if ($DomainName -and -not $DomainJoinCredential) {
    $DomainJoinCredential = Get-Credential -UserName $DomainJoinUser -Message "Password for the domain join account ($DomainName)"
}
if (-not $LocalAdminCredential) {
    $LocalAdminCredential = Get-Credential -UserName 'Administrator' -Message "Local Administrator password for $Name"
}

# ---------- Summary ----------
Write-Host ''
Write-Host "  Name      : $Name"
Write-Host "  IP        : $IPAddress/$PrefixLength  gw $Gateway  dns $($DnsServers -join ', ')"
Write-Host "  VLAN      : $(if ($VlanId -gt 0) { $VlanId } else { 'untagged' })  on $SwitchName"
Write-Host "  CPU / RAM : $CPU vCPU / $($MemoryStartup / 1GB) GB startup"
Write-Host "  Domain    : $(if ($DomainName) { "$DomainName -> $OUPath" } else { 'none (workgroup)' })"
Write-Host ''
if (-not $Force) {
    if ((Read-Host 'Continue? (Y/N)') -notmatch '^[Yy]') { Write-Host 'Cancelled.'; return }
}

# ---------- Pre-checks ----------
if (Get-VM -Name $Name -ErrorAction SilentlyContinue) { throw "VM '$Name' already exists on this node." }
if (Get-ClusterGroup -Name $Name -ErrorAction SilentlyContinue) { throw "Cluster role '$Name' already exists." }
if (-not (Test-Path $TemplateVhdx)) { throw "Template not found: $TemplateVhdx" }
if (-not (Get-VMSwitch -Name $SwitchName -ErrorAction SilentlyContinue)) { throw "Virtual switch '$SwitchName' not found on this node." }

$vmDir   = Join-Path $VMRoot $Name
$diskDir = Join-Path $vmDir 'Virtual Hard Disks'
$vhdx    = Join-Path $diskDir "$Name.vhdx"
if (Test-Path $vhdx) { throw "Disk already exists: $vhdx - remove the old folder first." }
New-Item -ItemType Directory -Path $diskDir -Force | Out-Null

# ---------- 1. Copy golden disk ----------
Write-Host "[1/5] Copying golden image -> $vhdx"
Copy-Item -Path $TemplateVhdx -Destination $vhdx
Set-ItemProperty -Path $vhdx -Name IsReadOnly -Value $false

# ---------- 2. Build unattend.xml ----------
Write-Host "[2/5] Building unattend.xml"
$adminPw = X $LocalAdminCredential.GetNetworkCredential().Password

$dnsXml = ''
for ($i = 0; $i -lt $DnsServers.Count; $i++) {
    $dnsXml += "<IpAddress wcm:action=`"add`" wcm:keyValue=`"$($i + 1)`">$($DnsServers[$i])</IpAddress>"
}

$joinXml = ''
if ($DomainName) {
    $j = $DomainJoinCredential.GetNetworkCredential()
    $jDomain = if ($j.Domain) { $j.Domain } else { $DomainName }
    $ouXml = if ($OUPath) { "<MachineObjectOU>$(X $OUPath)</MachineObjectOU>" } else { '' }
    $joinXml = @"
    <component name="Microsoft-Windows-UnattendedJoin" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
      <Identification>
        <Credentials>
          <Domain>$(X $jDomain)</Domain>
          <Username>$(X $j.UserName)</Username>
          <Password>$(X $j.Password)</Password>
        </Credentials>
        <JoinDomain>$(X $DomainName)</JoinDomain>
        $ouXml
      </Identification>
    </component>
"@
}

$unattend = @"
<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
  <settings pass="specialize">
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <ComputerName>$Name</ComputerName>
      <TimeZone>$TimeZone</TimeZone>
    </component>
    <component name="Microsoft-Windows-TCPIP" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <Interfaces>
        <Interface wcm:action="add">
          <Identifier>Ethernet</Identifier>
          <Ipv4Settings><DhcpEnabled>false</DhcpEnabled></Ipv4Settings>
          <UnicastIpAddresses>
            <IpAddress wcm:action="add" wcm:keyValue="1">$IPAddress/$PrefixLength</IpAddress>
          </UnicastIpAddresses>
          <Routes>
            <Route wcm:action="add">
              <Identifier>0</Identifier>
              <Prefix>0.0.0.0/0</Prefix>
              <NextHopAddress>$Gateway</NextHopAddress>
            </Route>
          </Routes>
        </Interface>
      </Interfaces>
    </component>
    <component name="Microsoft-Windows-DNS-Client" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <Interfaces>
        <Interface wcm:action="add">
          <Identifier>Ethernet</Identifier>
          <DNSServerSearchOrder>$dnsXml</DNSServerSearchOrder>
        </Interface>
      </Interfaces>
    </component>
$joinXml
  </settings>
  <settings pass="oobeSystem">
    <component name="Microsoft-Windows-International-Core" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <InputLocale>en-US</InputLocale>
      <SystemLocale>en-US</SystemLocale>
      <UILanguage>en-US</UILanguage>
      <UserLocale>en-CA</UserLocale>
    </component>
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <OOBE>
        <HideEULAPage>true</HideEULAPage>
        <ProtectYourPC>3</ProtectYourPC>
      </OOBE>
      <UserAccounts>
        <AdministratorPassword>
          <Value>$adminPw</Value>
          <PlainText>true</PlainText>
        </AdministratorPassword>
      </UserAccounts>
    </component>
  </settings>
</unattend>
"@

# ---------- 3. Inject unattend into the disk ----------
Write-Host "[3/5] Injecting unattend.xml into the VHDX"
$disk = Mount-VHD -Path $vhdx -Passthru | Get-Disk
try {
    $part = $disk | Get-Partition | Where-Object Type -eq 'Basic' |
            Sort-Object Size -Descending | Select-Object -First 1
    if ("$($part.DriveLetter)" -notmatch '^[A-Z]$') {
        $part | Add-PartitionAccessPath -AssignDriveLetter
        $part = Get-Partition -DiskNumber $disk.Number -PartitionNumber $part.PartitionNumber
    }
    $root = "$($part.DriveLetter):"
    if (-not (Test-Path "$root\Windows")) { throw "No Windows folder found on $root - is the template sysprepped Gen 2?" }

    New-Item -ItemType Directory -Path "$root\Windows\Panther" -Force | Out-Null
    Set-Content -Path "$root\Windows\Panther\unattend.xml" -Value $unattend -Encoding UTF8

    # SetupComplete runs once after setup: removes the unattend so passwords don't stay on disk
    New-Item -ItemType Directory -Path "$root\Windows\Setup\Scripts" -Force | Out-Null
    Set-Content -Path "$root\Windows\Setup\Scripts\SetupComplete.cmd" -Encoding ASCII -Value @'
@echo off
del /q /f %WINDIR%\Panther\unattend.xml
del /q /f %WINDIR%\Setup\Scripts\SetupComplete.cmd
'@
}
finally {
    Dismount-VHD -Path $vhdx
}

# ---------- 4. Create the VM ----------
Write-Host "[4/5] Creating VM $Name"
New-VM -Name $Name -Generation 2 -MemoryStartupBytes $MemoryStartup `
       -VHDPath $vhdx -SwitchName $SwitchName -Path $VMRoot | Out-Null

Set-VM -Name $Name -ProcessorCount $CPU -DynamicMemory `
       -MemoryMinimumBytes 1GB -MemoryMaximumBytes ($MemoryStartup * 2) `
       -AutomaticCheckpointsEnabled $false -AutomaticStartAction Nothing -AutomaticStopAction ShutDown
Set-VMFirmware -VMName $Name -FirstBootDevice (Get-VMHardDiskDrive -VMName $Name)
Enable-VMIntegrationService -VMName $Name -Name 'Guest Service Interface'
if ($VlanId -gt 0) { Set-VMNetworkAdapterVlan -VMName $Name -Access -VlanId $VlanId }

# ---------- 5. Make it highly available and start ----------
Write-Host "[5/5] Adding to cluster and starting"
Add-ClusterVirtualMachineRole -VMName $Name | Out-Null
Start-ClusterGroup -Name $Name | Out-Null

Write-Host "Waiting for guest heartbeat (sysprep specialize + reboot)..."
Wait-VM -Name $Name -For Heartbeat -Timeout 900

if ($DomainName) {
    Write-Host "Done: $Name is up at $IPAddress. Domain join to $DomainName finishes during first boot - check AD in a minute." -ForegroundColor Green
} else {
    Write-Host "Done: $Name is up at $IPAddress (workgroup)." -ForegroundColor Green
}