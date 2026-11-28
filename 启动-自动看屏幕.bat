@echo off
cd /d "%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0bugc-ai.ps1" -Loop
echo.
echo (loop ended)
pause
