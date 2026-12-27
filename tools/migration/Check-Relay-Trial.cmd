@echo off
setlocal
set "router=192.168.1.1"
set "ssh=%SystemRoot%\System32\OpenSSH\ssh.exe"
set "script=%~dp0relay-trial.sh"
set "client=%~dp0relay-trial-client.ps1"
if not exist "%script%" goto missing
if not exist "%client%" goto missing
if not exist "%ssh%" goto missing
echo NCHU website: 120-second relay bypass, then automatic restore.
echo Only proceed on YOUR dorm router. DNS may briefly pause on all devices.
echo Do not change any router settings or reboot during this test.
choice /C YN /N /M "Run on root@%router%? [Y/N] "
if errorlevel 2 exit /b 1
if not errorlevel 1 exit /b 1
echo Enter your router SSH password if prompted. Keep this window open.
"%ssh%" -T -o ConnectTimeout=8 -o ClearAllForwardings=yes -o ServerAliveInterval=15 -o ServerAliveCountMax=3 root@%router% "sh -s" < "%script%" | powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%client%" -Router "%router%"
set "result=%errorlevel%"
if not "%result%"=="0" echo Please check the log. Do not assume that the test or restore succeeded.
pause
exit /b %result%
:missing
echo Missing Windows OpenSSH, relay-trial.sh or relay-trial-client.ps1.
pause
exit /b 1
