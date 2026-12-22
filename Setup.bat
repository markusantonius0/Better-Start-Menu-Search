@echo off
setlocal
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Setup.ps1"
set "RC=%ERRORLEVEL%"
if not "%RC%"=="0" (
    echo.
    echo Setup encountered an error. See the messages above.
)
echo.
echo Press any key to close this window...
pause >nul
exit /b %RC%
