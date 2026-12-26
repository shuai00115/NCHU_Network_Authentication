@echo off
setlocal
set "router=192.168.1.1"
set "script=%~dp0rebind-check.sh"
set "report=%~dp0nchu-rebind-%RANDOM%-%RANDOM%.log"
set "ssh=%SystemRoot%\System32\OpenSSH\ssh.exe"
if not exist "%script%" goto missing
if not exist "%ssh%" goto missing
if exist "%report%" goto failed
echo NCHU DNS test - temporary loopback DNS only
echo Check that %router% is YOUR OpenWrt router.
choice /C YN /N /M "Run the test on root@%router%? [Y/N] "
if errorlevel 2 exit /b 1
if not errorlevel 1 exit /b 1
echo Enter the router SSH password if prompted. Wait for the report.
"%ssh%" -T -o ConnectTimeout=8 -o ClearAllForwardings=yes root@%router% "sh -s" < "%script%" > "%report%"
set "result=%errorlevel%"
if exist "%report%" (
    echo Saved to "%report%"
    start "" notepad.exe "%report%"
)
if not "%result%"=="0" goto failed
echo Test completed.
pause
exit /b 0
:missing
echo Windows OpenSSH or rebind-check.sh was not found.
pause
exit /b 1
:failed
echo Test incomplete. Check the SSH message and any partial report.
pause
exit /b 1
