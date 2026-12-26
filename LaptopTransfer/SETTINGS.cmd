@echo off
if not exist "%~dp0Transfer.ps1" (
  echo Transfer.ps1 is not next to this file. Extract the whole zip first, then run SETTINGS again.
  pause
  exit /b 1
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Transfer.ps1" -SettingsOnly
if errorlevel 1 pause
