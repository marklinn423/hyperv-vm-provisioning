#Requires -RunAsAdministrator
#Requires -Modules Hyper-V, FailoverClusters
<#
.SYNOPSIS
    Remove a VM built by New-ClusterVM.ps1: cluster role, VM and its folder on the CSV.

.DESCRIPTION
    1. Removes the VM's cluster role (and its resources)
    2. Stops and deletes the VM
    3. Deletes the VM folder (disk included) under $VMRoot
    4. Optionally deletes the computer object from Active Directory

    Use -WhatIf to see what would be removed without changing anything.

.EXAMPLE
    .\Remove-ClusterVM.ps1 -Name APP-01

.EXAMPLE  Also clean up the AD computer account (needs the ActiveDirectory module)
    .\Remove-ClusterVM.ps1 -Name APP-01 -RemoveADComputer
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9-]{0,14}$')]
    [string]$Name,
    [string]$VMRoot = 'C:\ClusterStorage\Volume1',   # must match New-ClusterVM.ps1
    [switch]$RemoveADComputer
)

$ErrorActionPreference = 'Stop'
$vmDir = Join-Path $VMRoot $Name

# 1. Cluster role
$group = Get-ClusterGroup -Name $Name -ErrorAction SilentlyContinue
if ($group -and $PSCmdlet.ShouldProcess($Name, 'Remove cluster role')) {
    Write-Host "[1/4] Removing cluster role $Name"
    $group | Stop-ClusterGroup | Out-Null
    $group | Remove-ClusterGroup -RemoveResources -Force
}

# 2. VM (the cluster role may live on another node; look it up cluster-wide)
$vm = Get-ClusterNode | ForEach-Object { Get-VM -ComputerName $_.Name -Name $Name -ErrorAction SilentlyContinue } |
      Select-Object -First 1
if ($vm -and $PSCmdlet.ShouldProcess("$Name on $($vm.ComputerName)", 'Stop and delete VM')) {
    Write-Host "[2/4] Deleting VM $Name on $($vm.ComputerName)"
    if ($vm.State -ne 'Off') { $vm | Stop-VM -TurnOff -Force }
    $vm | Remove-VM -Force
}

# 3. Folder and disk
if ((Test-Path $vmDir) -and $PSCmdlet.ShouldProcess($vmDir, 'Delete folder and disk')) {
    Write-Host "[3/4] Deleting $vmDir"
    Remove-Item -Path $vmDir -Recurse -Force
}

# 4. AD computer object
if ($RemoveADComputer) {
    Import-Module ActiveDirectory
    $comp = Get-ADComputer -Filter "Name -eq '$Name'" -ErrorAction SilentlyContinue
    if ($comp -and $PSCmdlet.ShouldProcess($comp.DistinguishedName, 'Delete AD computer')) {
        Write-Host "[4/4] Deleting AD computer $($comp.DistinguishedName)"
        $comp | Remove-ADComputer -Confirm:$false
    }
}

Write-Host "Done: $Name removed." -ForegroundColor Green
