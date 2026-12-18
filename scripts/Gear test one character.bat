@echo off
rem Looks up one character and shows what was read. Type the name as shown in game, e.g. Mef Agar
set "API=C:\Program Files (x86)\World of Warcraft\_forever_\ForeverPlanData\api"
set /p NAME=Character name: 
powershell -NoProfile -ExecutionPolicy Bypass -File "%API%\fp_gear.ps1" -Test "%NAME%"
pause
