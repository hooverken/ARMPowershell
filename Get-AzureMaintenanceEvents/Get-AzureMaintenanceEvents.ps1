# Get-AzureMaintenanceEvents.ps1
# by Ken Hoover <moc.tfosorcim@revooh.nek>
# Dec 2026

# This script is an example of polling for pending maintenance events on an Azure VM by querying the API directly.
# If one is found, it logs the event to the Application event log on the local machine.
# You can easily modify this to run whatever code you want as well!

# A data collection rule can be used to collect the event and send it to a Log Analytics workspace.

# The Az.Maintenance module can also be used to interact with Azure maintenance events which is somewhat simpler
# but requires that the necessary module be present.  This script doesn't use any non-out-of-the-box modules.

# This script is intended to be run as a scheduled task, the -setup parameter will 
# create the necessary event log source and scheduled task.
 
#Requires -Version 7

[CmdletBinding()]
param (
    [Parameter(mandatory=$false)][Switch]$Test,             # Write a test event to the event log and exit.
    [Parameter(mandatory=$false)][Switch]$Setup,            # Configure the scheduled task and event log source.
    [Parameter(mandatory=$false)][Switch]$Run,              # Run the main polling loop.
    [Parameter(mandatory=$false)][PSCredential]$Credential  # A PSCredential object for the scheduled task principal.
)

# This function sends an approvel signal to ARM that it's OK to proceed with the
# specified maintenance event (GUID)
function approve-AzureMaintenanceEvent {
    param (
        [Parameter(Mandatory=$true)][string]$eventId
    )
    $uri = 'http://169.254.169.254/metadata/scheduledevents?api-version=2020-07-01'
    $headers = @{ Metadata = 'true' }

    try {
        # retrieve the pending events to make sure that the event ID is still there
        $schedule = Invoke-RestMethod -Method Get -Uri $uri -Headers $headers -ErrorAction Stop
        $event = $schedule.Events | Where-Object { $_.EventId -eq $eventId }
        if (-not $event) {
            throw "Scheduled event '$eventId' was not found."
        }

        # This script only acks a single event but you can ack as many events as you have GUIDs for (as an array)
        $body = @{
            DocumentIncarnation = $schedule.DocumentIncarnation
            StartRequests = @(
                @{ EventId = $eventId }
            )
        } | ConvertTo-Json -Depth 4

        # send the approval signal
        Invoke-RestMethod -Method Post -Uri $uri -Headers $headers -ContentType 'application/json' -Body $body -ErrorAction Stop
    }
    catch {
        $PSCmdlet.ThrowTerminatingError($_)
    }
}

# Runs code to deal with the maintenance event.  In this example it only logs the event and optionally approves it.
# This is where you would put your own code in to handle the maintenance event appropriately if the application
# can't ride out the event on its own.
function Handle-AzureMaintenanceEvent {
    # Prepare the system for handling a maintenance event.

    [CmdletBinding()]
    param (
        [Parameter()][psobject]$eventObject,    # guid of the event being approved
        [Parameter()][switch]$approve       # indicates whether to send an approval for the event
    )

    # Log the event
    Write-EventLog -LogName Application -Source "AzureMaintenanceEvents" -EventId 5667 -EntryType Warning -Message ($eventObject | ConvertTo-Json)
    
    # --- Insert code here to do whatever is needed to safe this machine for the event. ---

    # Approve the event so Azure knows that it's OK to proceed
    approve-AzureMaintenanceEvent -eventId $eventObject.EventId

}


if ($setup) {

    # This is a setup run.  We need to create the event log source and set up the scheduled task

    # Create event log source if it doesn't exist.
    if (-not (Get-EventLog -LogName Application -Source "AzureMaintenanceEvents" -ErrorAction SilentlyContinue)) {
        New-EventLog -LogName Application -Source "AzureMaintenanceEvents"
    }

    # Set up the scheduled task to start at system startup.

    $action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument '-NoProfile -ExecutionPolicy Bypass -File $MyInvocation.MyCommand.Path'
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $settings = New-ScheduledTaskSettingsSet -RunOnlyIfNetworkAvailable
    $principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
    $task = New-ScheduledTask -Action $action -Trigger $trigger -Settings $settings -Principal $principal
    Register-ScheduledTask -TaskName PollForAzureMaintenanceEvents -InputObject $task

    exit
}

if ($test) {
    # Writes a test entry to the event log and exits.
    # This is useful for testing the data collection rule and alert rules that need to trigger on the event.

    Write-Host "Writing dummy event to Application Log."

    # Note the test log entry is EventID 7665 and a "real" event entry is 5667

    $e = [ordered]@{
        "EventId" = "11111111-1111-1111-1111-111111111111"
        "EventType" = "TEST"
        "ResourceType" = "VirtualMachine"
        "Resources" = "ResourceName[]"
        "EventStatus" = "Scheduled"
        "NotBefore" = "2025-01-01T00:00:00Z"
        "Description" = "Test maintenance event to signal that everything is working."
    }

    Write-EventLog -LogName Application -Source "AzureMaintenanceEvents" -EventId 7665 -EntryType Warning -Message ($e | ConvertTo-Json)

    exit 
}

if ($run) {
    # This is the main run loop.  It will poll for maintenance events and log them to the event log.

    $lastDocumentIncarnation = 0
    while ($true) {

        # Check if there is a pending maintanence event for this VM.

        $result = Invoke-RestMethod -Headers @{"Metadata"="true"} -Method GET -Uri "http://169.254.169.254/metadata/scheduledevents?api-version=2020-07-01" | ConvertTo-Json -Depth 64

        if ($null -ne $result.events) {  # Check if the "events" property contains something.

            # If $result.events is not $null then got something back.

            # Check if there is a change from previous entries (will have higher documentIncarnation value than before)

            if ($result.documentIncarnation -gt $lastDocumentIncarnation) {
                $lastDocumentIncarnation = $result.documentIncarnation

                # Since there's something new here, get to work.

                Write-Verbose ("Maintenance event found: " + $result.events)

                ForEach-Object ($result.events) {

                    # EventID in this structure is the Azure maintenance event ID (a GUID),
                    # *not* the event ID that will be stamped as part of the event log entry.
                    
                    $e = [ordered]@{
                        "EventId" = $_.EventId          # Azure maintenance event ID (a GUID)
                        "EventType" = $_.EventType      # Type of the maintenance event
                        "Resources" = $_.Resources      # Array of resources affected by the maintenance event
                        "EventStatus" = $_.EventStatus  # Status of the maintenance event
                        "NotBefore" = $_.NotBefore      # Earliest time the maintenance event will occur.  Might be very soon!
                        "Description" = $_.Description
                    }

                    # do what we need to do since there's an event we need to handle.
                    Handle-AzureMaintenanceEvent -eventObject $e -approve
                }
            } else {
                # No change, sleep for a bit and try again.
                Write-Verbose "No change in maintenance events."
                continue
            }
        }
        Write-Verbose ("Nothing returned.  Sleeping for 15s..." )
        Start-Sleep -Seconds 15 
    }
}
