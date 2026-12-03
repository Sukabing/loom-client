@echo off
setlocal
set "setup=%~dp0setup.ps1"
cd /d "%TEMP%"
(
  powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%setup%" -Uninstall
  if errorlevel 1 (
    echo.
    pause
    exit /b 1
  )
  echo.
  pause
  exit /b 0
)
