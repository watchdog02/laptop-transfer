@echo off
rem Windows: double-click this file, or run it with --demo to try it without laptops.
cd /d "%~dp0"
py -3 -c "" >nul 2>&1
if not errorlevel 1 (
  py -3 dashboard\dashboard.py %*
  goto end
)
python -c "import sys; sys.exit(sys.version_info[0] != 3)" >nul 2>&1
if not errorlevel 1 (
  python dashboard\dashboard.py %*
  goto end
)
echo Python 3 is needed. Install it from https://www.python.org/downloads/ and run this again.
:end
pause
