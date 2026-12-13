@echo off
rem ForeverPlan wheel test: wheel_test.bat [seconds]  (default 180, max 900). Esc stops it.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0wheel_test.ps1" %*
pause
