@echo off
setlocal
set "SCRIPT_DIR=%~dp0"
powershell.exe -STA -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT_DIR%codex-isp.ps1" -ConsoleMode %*
endlocal
