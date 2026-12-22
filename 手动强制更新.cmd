@echo off
chcp 936 >nul
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0update.ps1" -Force
echo.
echo Force update finished. Press any key to close.
pause >nul
