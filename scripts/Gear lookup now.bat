@echo off
rem Looks up gear for the names saved at your last /reload, right now (the watcher normally does this).
set "API=C:\Program Files (x86)\World of Warcraft\_forever_\ForeverPlanData\api"
powershell -NoProfile -ExecutionPolicy Bypass -File "%API%\fp_gear.ps1" -Once
echo.
echo Now /reload in game.
pause
