@echo off
powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0watchdog.ps1" >> "%~dp0..\logs\watchdog.out.log" 2>&1