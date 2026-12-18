@echo off
rem One-time setup for the Group panel gear lookup: tests your own character, then installs the watcher.
cd /d "%~dp0"
echo Testing the gear lookup on Evan Tanner...
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0fp_gear.ps1" -Test "Evan Tanner"
echo.
echo Installing the background watcher...
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0install_gear.ps1"
echo.
echo Done. In game: /reload, wait about 10 seconds, /reload again.
pause
