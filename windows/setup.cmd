@echo off
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0manage.ps1" setup
set "setup_exit=%ERRORLEVEL%"
pause
exit /b %setup_exit%
