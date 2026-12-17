# Convert-VmDisksToZRS.ps1
# by Ken Hoover <nek.revooh@microsoft.com> with assistance from GH Copilot
# Initial version - December 2026

# This is an example of how to convert managed disks on an Azure VM from LRS to ZRS redundancy.
# It does NOT handle VMs with ephemeral OS disks.
# ZRS disks are required for the (Preview) feature of migrating an Azure VM from one AZ to another
#   (ref: https://learn.microsoft.com/azure/virtual-machines/zone-resilience)

# This script performs the following steps:
# - Inventory the managed disks on a VM
# - Snapshot all disks
# - Create new ZRS disks from the snapshots
# - Swap the original disks for ZRS disks on the VM
# - Clean up by deleting the old disks (use -nocleanup to skip this step and leave the old disks/snapshots)

# IMPORTANT:  VM must be deallocated for this process to work.  The script will abort if the VM is not deallocated.


[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ResourceGroupName,
    [Parameter(Mandatory)][string]$VMName,
    [Parameter(Mandatory=$false)][switch]$nocleanup    # Don't clean up the snapshots and the original (non-ZRS) managed disks when finished
)

$ErrorActionPreference = 'Stop'

# Verify VM exists
Write-verbose "Verifying that VM '$VMName' exists in resource group '$ResourceGroupName'"
$vm = Get-AzVM -ResourceGroupName $ResourceGroupName -Name $VMName -ErrorAction SilentlyContinue
if (-not $vm) { throw "VM '$VMName' not found in resource group '$ResourceGroupName'." }

# Verify VM is stopped (deallocated)
$status = Get-AzVM -ResourceGroupName $ResourceGroupName -Name $VMName -Status
$powerState = ($status.Statuses | Where-Object { $_.Code -like 'PowerState/*' }).Code
if ($powerState -ne 'PowerState/deallocated') {
    throw "VM '$VMName' must be stopped (deallocated) for this process to work.  Current state: $powerState"
} else {
    Write-verbose "VM '$VMName' is in the correct state: $powerState"
}

$timestamp = Get-Date -Format 'yyyyMMddHHmmss'

# Build list of disks: OS disk (no LUN) + data disks (with LUN)
$diskList = @()
$diskList += [pscustomobject]@{ Type = 'OS'; Lun = $null; DiskName = $vm.StorageProfile.OsDisk.Name; DiskId = $vm.StorageProfile.OsDisk.ManagedDisk.Id }
foreach ($dd in $vm.StorageProfile.DataDisks) {
    $diskList += [pscustomobject]@{ Type = 'Data'; Lun = $dd.Lun; DiskName = $dd.Name; DiskId = $dd.ManagedDisk.Id }
}

$newDisks = @()
foreach ($d in $diskList) {
    Write-verbose "Processing disk $($d.DiskName) of type $($d.Type)"
    $orig = Get-AzDisk -ResourceGroupName $ResourceGroupName -DiskName $d.DiskName
    if ($orig.Zones) { Write-Verbose "Disk $($d.DiskName) is in zone(s): $($orig.Zones -join ',')" }

    # Create full snapshot
    $snapName = "$($d.DiskName)-snapshot-$timestamp"
    Write-verbose "Creating snapshot $snapName"
    $snapCfg = New-AzSnapshotConfig -SourceUri $orig.Id -Location $orig.Location -CreateOption Copy -Incremental:$false
    $snap = New-AzSnapshot -ResourceGroupName $ResourceGroupName -SnapshotName $snapName -Snapshot $snapCfg

    # Create new ZRS disk from snapshot, same performance tier, no zone
    $newName = "$($d.DiskName)-zrs"
    $diskParams = @{
        Location      = $orig.Location
        CreateOption  = 'Copy'
        SourceResourceId = $snap.Id
        SkuName       = if ($orig.Sku.Name -like 'Premium*') { 'Premium_ZRS' } else { 'StandardSSD_ZRS' }
    }
    $cfg = New-AzDiskConfig @diskParams
    if ($orig.Tier) { $cfg.Tier = $orig.Tier }
    if ($orig.DiskSizeGB) { $cfg.DiskSizeGB = $orig.DiskSizeGB }
    if ($d.Type -eq 'OS') {
        $cfg.OsType = $orig.OsType
        $cfg.HyperVGeneration = $orig.HyperVGeneration
    }
    $cfg.Zones = $null
    Write-verbose "Creating new disk $newName"
    $new = New-AzDisk -ResourceGroupName $ResourceGroupName -DiskName $newName -Disk $cfg

    $newDisks += [pscustomobject]@{ Type = $d.Type; Lun = $d.Lun; OldName = $d.DiskName; Disk = $new }
}

# Replace OS disk and detach old data disks. Azure rejects swapping a data disk's managedDisk.id in place,
# so detach in one update and attach the ZRS disks in a second update.
$origDataDisks = @{}
foreach ($dd in $vm.StorageProfile.DataDisks) { $origDataDisks[$dd.Name] = $dd }

foreach ($n in $newDisks) {
    if ($n.Type -eq 'OS') {
        Write-verbose "Replacing OS disk with $($n.Disk.Name)"
        $vm.StorageProfile.OsDisk.Name = $n.Disk.Name
        $vm.StorageProfile.OsDisk.ManagedDisk.Id = $n.Disk.Id
        # Don't touch CreateOption/ImageReference/OSProfile: the VM was created FromImage and Azure rejects any change to that
        Write-verbose "OS disk createOption stays '$($vm.StorageProfile.OsDisk.CreateOption)'"
    }
    else {
        Write-verbose "Removing data disk $($n.OldName)"
        Remove-AzVMDataDisk -VM $vm -Name $n.OldName | Out-Null
    }
}

try {
    Write-verbose "Update 1 of 2: swapping OS disk and detaching old data disks on $VMName..."
    Update-AzVM -ResourceGroupName $ResourceGroupName -VM $vm | Out-Null

    # Attach the new ZRS data disks, preserving original caching
    $vm = Get-AzVM -ResourceGroupName $ResourceGroupName -Name $VMName
    foreach ($n in ($newDisks | Where-Object Type -eq 'Data' | Sort-Object Lun)) {
        $od = $origDataDisks[$n.OldName]
        $caching = if ($od.Caching) { [string]$od.Caching } else { 'None' }
        Write-verbose "Adding data disk $($n.Disk.Name) at LUN $($n.Lun) (caching $caching)"
        Add-AzVMDataDisk -VM $vm -Name $n.Disk.Name -ManagedDiskId $n.Disk.Id -Lun $n.Lun -CreateOption Attach -Caching $caching | Out-Null
    }

    Write-verbose "Update 2 of 2: attaching ZRS data disks on $VMName..."
    Update-AzVM -ResourceGroupName $ResourceGroupName -VM $vm | Out-Null
    Write-Host "VM '$VMName' updated with ZRS disks."
}
catch {
    # Leave snapshots, original disks and new ZRS disks in place so nothing is lost
    throw "Failed to update VM '$VMName': $_.  No cleanup was performed."
}

if (!($nocleanup)) {
    Write-verbose "Cleaning up snapshots and removing old disks"
    foreach ($n in $newDisks) {
        $snapName = "$($n.OldName)-snapshot-$timestamp"
        Remove-AzSnapshot -ResourceGroupName $ResourceGroupName -SnapshotName $snapName -Force -ErrorAction SilentlyContinue -Verbose
        Remove-AzDisk -ResourceGroupName $ResourceGroupName -DiskName $n.OldName -Force -ErrorAction SilentlyContinue -Verbose
    }
}