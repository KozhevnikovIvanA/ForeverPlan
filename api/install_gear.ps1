# Registers the gear watcher in Task Scheduler (runs as you, only while you're logged in, no window).
# Each run watches for a /reload for ~5 minutes, then the next run takes over.
# Remove later with:  Unregister-ScheduledTask -TaskName "ForeverPlan gear" -Confirm:$false
$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
$vbs = Join-Path $Here "fp_gear.vbs"
$action = New-ScheduledTaskAction -Execute "wscript.exe" -Argument ('"{0}"' -f $vbs)
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5) -RepetitionDuration (New-TimeSpan -Days 3650)
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 6)
Register-ScheduledTask -TaskName "ForeverPlan gear" -Action $action -Trigger $trigger -Settings $settings -Description "Looks up gear for the ForeverPlan Group panel after each /reload" -Force | Out-Null
Write-Host "Installed: 'ForeverPlan gear' watches for /reload. Log: $Here\gear.log"
