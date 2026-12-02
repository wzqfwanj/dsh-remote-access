@echo off
rem Double-click helper: install/refresh logon autostart and start remote access now.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\install.ps1"
pause
