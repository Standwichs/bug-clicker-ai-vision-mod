@echo off
cd /d "%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0bugc-ai.ps1" -SelfTest
echo.
pause
