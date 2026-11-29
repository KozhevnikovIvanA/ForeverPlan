# Registers the 5-minute poll in Task Scheduler (runs as you, only while you're logged in, no window).
# Remove later with:  Unregister-ScheduledTask -TaskName "ForeverPlan AH poll" -Confirm:$false
$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
$vbs = Join-Path $Here "fp_poll.vbs"
$action = New-ScheduledTaskAction -Execute "wscript.exe" -Argument ('"{0}"' -f $vbs)
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5) -RepetitionDuration (New-TimeSpan -Days 3650)
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 4)
Register-ScheduledTask -TaskName "ForeverPlan AH poll" -Action $action -Trigger $trigger -Settings $settings -Description "Pulls WoW Forever auction snapshots every 5 min (ForeverPlan)" -Force | Out-Null
Write-Host "Installed: 'ForeverPlan AH poll' runs every 5 minutes. Log: $Here\poll.log"
