@echo off
if not exist "%~dp0Window.ps1" (
  echo Window.ps1 is not next to this file. Extract the whole zip first, then run START again.
  pause
  exit /b 1
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Window.ps1"
if errorlevel 1 pause
