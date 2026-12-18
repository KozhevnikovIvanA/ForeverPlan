@echo off
set "API=C:\Program Files (x86)\World of Warcraft\_forever_\ForeverPlanData\api"
if not exist "%API%\gear.log" goto none
notepad "%API%\gear.log"
goto :eof
:none
echo No gear.log yet: run "1 - Gear setup (run once)" first.
pause
