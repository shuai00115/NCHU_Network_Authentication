@echo off
setlocal
set "router=192.168.1.1"
set "script=%~dp0relay-trial.sh"
set "report=%~dp0retire-dns-%RANDOM%-%RANDOM%.log"
set "ssh=%SystemRoot%\System32\OpenSSH\ssh.exe"
if not exist "%script%" goto missing
if not exist "%ssh%" goto missing
if exist "%report%" goto failed
echo One-time migration for an existing NCHU installation.
echo This PERMANENTLY removes ONLY /www.nchu.edu.cn/192.168.1.53
echo and any verified no-op delete/add pair for that rule.
echo DNS may briefly pause. Use only after a successful relay trial.
echo It does not install packages, reboot or stop socat.
choice /C YN /N /M "Remove this DNS override on your router root@%router%? [Y/N] "
if errorlevel 2 exit /b 1
if not errorlevel 1 exit /b 1
echo Enter the router SSH password if prompted. Keep this window open.
"%ssh%" -T -o ConnectTimeout=8 -o ClearAllForwardings=yes root@%router% "sh -s -- --retire" < "%script%" > "%report%"
set "result=%errorlevel%"
echo Report: "%report%"
if exist "%report%" start "" notepad.exe "%report%"
if not "%result%"=="0" goto failed
findstr /B /C:"RETIRED " "%report%" >nul || goto failed
findstr /B /C:"END 0" "%report%" >nul || goto failed
echo DNS migration verified. Check the website before upgrading.
pause
exit /b 0
:missing
echo Missing Windows OpenSSH or relay-trial.sh.
pause
exit /b 1
:failed
echo Migration not confirmed. Check the report before proceeding.
pause
exit /b 1
