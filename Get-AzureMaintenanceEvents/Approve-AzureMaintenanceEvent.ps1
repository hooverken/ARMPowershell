# Approve-AzureMaintenanceEvent.ps1
# Ken Hoover
# Dec 2026

# Sends an approval signal for an scheduled Azure maintenance event for a VM so it can begin ahead of schedule.
# Run on the affected Azure VM. 

# If you have the Az.Maintenance module installed you can also do this with Approve-AzScheduledEvent,
# which does basically the same thing as this script but that adds some complexity on the part of the VM
# that's doing the approval.

[CmdletBinding(SupportsShouldProcess)]
param (
	[Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string]$EventId  # maintenance event GUID to ack
)

# Acknowledgment is treated as a signal that the VM is ready
# to ride out the event and permits the event to start before its notBefore time.
$uri = 'http://169.254.169.254/metadata/scheduledevents?api-version=2020-07-01'
$headers = @{ Metadata = 'true' }

try {
	$schedule = Invoke-RestMethod -Method Get -Uri $uri -Headers $headers -ErrorAction Stop
	$event = $schedule.Events | Where-Object { $_.EventId -eq $EventId }
	if (-not $event) {
		throw "Scheduled event '$EventId' was not found."
	}

    # This script only acks a single event but you can ack as many events as you have GUIDs for (as an array)
	$body = @{
		DocumentIncarnation = $schedule.DocumentIncarnation
		StartRequests = @(
			@{ EventId = $EventId }
		)
	} | ConvertTo-Json -Depth 4

	if ($PSCmdlet.ShouldProcess($EventId, 'Acknowledge scheduled event and allow it to start')) {
		Invoke-RestMethod -Method Post -Uri $uri -Headers $headers `
			-ContentType 'application/json' -Body $body -ErrorAction Stop
	}
}
catch {
	$PSCmdlet.ThrowTerminatingError($_)
}
