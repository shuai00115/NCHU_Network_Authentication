@echo off
setlocal
echo NCHU website diagnostic
echo 1. Dorm - OpenWrt
echo 2. Phone hotspot
choice /C 12 /N /M "Select network [1/2]: "
if errorlevel 3 exit /b 1
if errorlevel 2 (set "mode=Hotspot") else (set "mode=Dorm")
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Test-NchuWebsite.ps1" -Network %mode%
echo.
pause
