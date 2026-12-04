@echo off
rem Windows shim so `claude-ergo` works from cmd, PowerShell and Windows Terminal.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0claude-ergo.ps1" %*
exit /b %ERRORLEVEL%
