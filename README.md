# Hyper-V Cluster VM Provisioning

PowerShell that turns "I need a new server" into a running, domain-joined, highly available VM in a few minutes. It builds Windows Server 2022 VMs from a sysprepped golden image on a Hyper-V failover cluster.

Built for a two-site hotel and casino infrastructure lab (BAIST Network Management capstone).
[![Watch the demo](https://img.youtube.com/vi/dRgI8C4HRiY/hqdefault.jpg)](https://youtu.be/dRgI8C4HRiY)

*1:30 demo: one command builds a domain-joined, highly available VM.*

## What it does

`New-ClusterVM.ps1`

1. Asks for the VM name and IP, or takes them as parameters. It checks the name is valid and not already used, and pings the IP to make sure it's free.
2. Copies the golden VHDX to the VM's folder on the Cluster Shared Volume.
3. Generates an `unattend.xml` with the hostname, static IP, DNS, time zone, local admin password and domain join into the right OU, then injects it into the disk.
4. Creates a Generation 2 VM and sets its CPU, dynamic memory, boot order and VLAN.
5. Adds it to the cluster as a highly available role, starts it, and waits for the guest heartbeat.

`Remove-ClusterVM.ps1` reverses it: removes the cluster role, the VM, its folder and disk, and optionally the AD computer object. It supports `-WhatIf`.

## Usage

```powershell
# Interactive: prompts for name, IP and passwords
.\New-ClusterVM.ps1

# With your own environment settings (copy settings.example.psd1 to settings.psd1 first)
$s = Import-PowerShellDataFile .\settings.psd1
.\New-ClusterVM.ps1 @s -Name APP-01 -IPAddress 192.0.2.50

# Bulk build from a CSV
$join = Get-Credential 'EXAMPLE\svc-domainjoin'
$la   = Get-Credential 'Administrator'
Import-Csv .\vms.example.csv | ForEach-Object {
    .\New-ClusterVM.ps1 @s -Name $_.Name -IPAddress $_.IP -VlanId $_.Vlan -CPU $_.CPU `
        -MemoryStartup ([int64]$_.MemoryGB * 1GB) -Force `
        -DomainJoinCredential $join -LocalAdminCredential $la
}

# Tear down
.\Remove-ClusterVM.ps1 -Name APP-01 -RemoveADComputer
```

## Requirements

- Run elevated on a Hyper-V failover cluster node, with the `Hyper-V` and `FailoverClusters` modules
- A sysprepped Generation 2 Windows Server VHDX on a Cluster Shared Volume
- A domain-join service account that is only allowed to create computer objects in the target OU

## Design notes

- **No secrets in the repo or the script.** Credentials are prompted for with `Get-Credential`, and environment values live in a local `settings.psd1` that git ignores.
- **Passwords don't stay on the disk.** `unattend.xml` has to hold the admin and domain-join passwords in plain text, so a one-time `SetupComplete.cmd` deletes it (and itself) as soon as setup finishes.
- **Least privilege.** Domain join runs as a dedicated service account, not a Domain Admin.
- **Safe to re-run.** Pre-checks stop the script before it changes anything if the VM, cluster role, disk or vSwitch already exists or is missing.

## What I learned

Building this taught me how to create a golden image properly and the thinking behind it: sysprep, generalizing, and keeping one clean template so every server starts identical. From there I learned the full provisioning process and kept adding features, like automatic domain join into the right OU with a least-privilege service account.

The remove script taught me the most. A script that deletes VMs is just as powerful as one that builds them, and one bad input or missing check could wipe out the wrong VM, or all of them. That's why Remove-ClusterVM.ps1 requires an exact VM name, validates it, asks for confirmation, and supports -WhatIf so you can see exactly what will be deleted before anything happens.

---
Example values (192.0.2.0/24, example.local) are placeholders; the lab used its own addressing.
