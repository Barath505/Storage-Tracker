@echo off
setlocal
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0StorageTracker.ps1"
if errorlevel 1 (
    echo.
    echo Storage Tracker stopped with an error. The details are shown above.
    pause
)
endlocal

