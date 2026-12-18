@echo off
rem Tests the gear lookup on your character, then installs the background watcher.
set "API=C:\Program Files (x86)\World of Warcraft\_forever_\ForeverPlanData\api"
echo Testing the gear lookup on Evan Tanner...
powershell -NoProfile -ExecutionPolicy Bypass -File "%API%\fp_gear.ps1" -Test "Evan Tanner"
echo.
echo Installing the background watcher...
powershell -NoProfile -ExecutionPolicy Bypass -File "%API%\install_gear.ps1"
echo.
echo Done. In game: /reload, wait about 30 seconds, /reload again.
pause
