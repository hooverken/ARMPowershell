# Convert-VmDisksToZRS.ps1

## Purpose

This PowerShell script replaces the managed OS and data disks on an Azure VM with zone-redundant storage (ZRS) disks.  It creates snapshots of the existing disks, creates new ZRS disks from those snapshots, and updates the VM to use the new disks.

## About ZRS Disks in Azure

Zone-redundant managed disks replicate data across availability zones in a region.  Unlike a zonal disk, a ZRS disk is not pinned to a single availability zone.  ZRS disks are a prerequisite for the VM zone-migration feature (currently in Preview) described in the [Azure VM zone resilience documentation](https://learn.microsoft.com/azure/virtual-machines/zone-resilience).

This script changes the disks attached to the VM.  It does **not** move the VM to another availability zone.

> **Important note 1**: The VM must be in the **Stopped (deallocated)** state before running this script.  A VM that is only stopped inside the guest operating system is not sufficient.  The script aborts if the VM is not deallocated and does not start it after conversion.

> **Important note 2**: By default, the script deletes the original managed disks and the temporary snapshots after updating the VM.  Use `-nocleanup` to retain them for validation and recovery.  Take an independent backup before making changes.

## Prerequisites

- Azure PowerShell with the `Az.Accounts` and `Az.Compute` modules installed.
- An authenticated Azure session with the correct subscription selected using `Connect-AzAccount` and `Set-AzContext`.
- Permissions to read and update the VM and to create and delete managed disks and snapshots.
- A deallocated VM using managed OS and data disks.  Ephemeral OS disks are not supported.
- Support for the target ZRS disk SKU in the VM's region, with sufficient quota and no policies blocking creation.
- All attached managed disks must be in the resource group specified by `-ResourceGroupName`; the script looks up disks by name in that resource group.

## Parameters

- `-ResourceGroupName` (required): The name of the resource group containing the VM and its managed disks.
- `-VMName` (required): The name of the VM whose disks will be replaced.
- `-nocleanup` (optional): Retains the original managed disks and the snapshots after conversion.  If omitted, the script attempts to delete both after successfully updating the VM.
- `-Verbose` (optional): Displays progress details, including snapshot and disk creation, VM updates, and disk attachment information.

---

## Examples

### Sign in and select the subscription

Run these commands before using the script so that it operates against the intended subscription.

```powershell
Connect-AzAccount
Set-AzContext -SubscriptionId '<subscription-id>'
```

---

### Deallocate the VM before conversion

This shuts down and deallocates the VM, causing downtime.  Allow the command to complete before running the conversion.

```powershell
Stop-AzVM -ResourceGroupName 'myResourceGroup' -Name 'myVM' -Force
```

---

### Convert disks and retain the original disks and snapshots

This is the recommended first use.  The script replaces the VM's disks but leaves the original disks and snapshots available while you validate the result.

```powershell
.\Convert-VmDisksToZRS.ps1 -ResourceGroupName 'myResourceGroup' -VMName 'myVM' -nocleanup -Verbose
```

Retained resources continue to incur charges.  Remove them manually only after validating the VM and confirming they are no longer needed.

---

### Convert disks with automatic cleanup

This replaces the VM's disks and then attempts to delete the original disks and temporary snapshots.

```powershell
.\Convert-VmDisksToZRS.ps1 -ResourceGroupName 'myResourceGroup' -VMName 'myVM' -Verbose
```

---

### Start the VM after conversion

The script leaves the VM deallocated.  Review the attached disks before starting it, then validate the operating system, data volumes, and applications.

```powershell
Get-AzVM -ResourceGroupName 'myResourceGroup' -Name 'myVM' |
    Select-Object -ExpandProperty StorageProfile

Start-AzVM -ResourceGroupName 'myResourceGroup' -Name 'myVM'
```

---

## How It Works

1. Verifies that the VM exists and is deallocated.
2. Inventories the managed OS disk and all attached data disks.
3. Creates a full, non-incremental snapshot of each disk named `<original-disk-name>-snapshot-<yyyyMMddHHmmss>`.
4. Creates a replacement disk named `<original-disk-name>-zrs` in the original disk's location, without a zone assignment.
5. Replaces the OS disk and detaches the original data disks in the first VM update.
6. Attaches the replacement data disks at their original LUNs, preserving their caching settings, in a second VM update.
7. Unless `-nocleanup` is specified, attempts to delete the snapshots and original disks.

The replacement disk SKU is selected from the original SKU:

| Original disk SKU | Replacement disk SKU |
| --- | --- |
| Name begins with `Premium` | `Premium_ZRS` |
| Any other SKU | `StandardSSD_ZRS` |

The script copies the disk size and performance tier when present, as well as the OS type and Hyper-V generation for the OS disk.  It does not perform a full compatibility check or explicitly copy every disk or attachment setting.  Review specialized configurations such as customer-managed encryption, shared disks, custom performance settings, and write acceleration before using it.  The SKU selection alone does not guarantee that a source disk configuration can be converted.

## Limitations and Recovery

- Every attached disk is processed, including disks that are already ZRS.  There is no disk-selection filter.
- Replacement disk names are fixed.  Check for existing `<original-disk-name>-zrs` resources before running or retrying the script; it does not implement resume or collision handling.
- The two VM updates are not atomic.  If the second update fails, the VM can be left with the new OS disk and its original data disks detached.
- If a VM update fails, the script stops without performing cleanup.  Snapshots, original disks, and replacement disks are retained, but there is **no automatic rollback**.  Inspect the VM's current attachments before attempting manual recovery or a retry.
- Failures during snapshot or disk creation can also leave resources behind.  Inspect the resource group before retrying.
- Cleanup errors are suppressed, so a successful VM update does not guarantee that all original disks and snapshots were deleted.  Verify cleanup manually.
- Snapshots and replacement disks require additional storage and incur charges while they exist.  Downtime lasts until you manually start and validate the VM.
