@echo off
rem DSH remote access supervisor: keeps watchdog.ps1 alive (restarts it if it exits).
rem Started by start-remote.vbs (double-click) or the Startup folder entry.
setlocal
set "ROOT=%~dp0.."
set "LOG=%ROOT%\logs\supervisor.log"
if not exist "%ROOT%\logs" mkdir "%ROOT%\logs"
echo %date% %time% supervisor started >> "%LOG%"
:loop
powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%ROOT%\scripts\watchdog.ps1"
echo %date% %time% watchdog exited, restarting in 15s >> "%LOG%"
timeout /t 15 /nobreak >nul
goto loop
