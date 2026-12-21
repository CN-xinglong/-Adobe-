@echo off
setlocal
set "SCRIPT=%~dp0Adobe-Network-Control.ps1"
if not exist "%SCRIPT%" (
    echo [ERROR] Adobe-Network-Control.ps1 was not found next to this launcher.
    pause
    exit /b 1
)
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%" -Undo -Pause
exit /b %ERRORLEVEL%
