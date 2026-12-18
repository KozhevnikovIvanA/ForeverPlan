@echo off
rem Stops and removes the background gear watcher.
powershell -NoProfile -Command "Unregister-ScheduledTask -TaskName 'ForeverPlan gear' -Confirm:$false; Write-Host Removed."
pause
