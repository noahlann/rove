@echo off
setlocal
if defined ROVE_WSL_DISTRO (
  wsl.exe -d "%ROVE_WSL_DISTRO%" --cd "%~dp0.." --exec bash scripts/rove-desktop %*
) else (
  wsl.exe --cd "%~dp0.." --exec bash scripts/rove-desktop %*
)
if errorlevel 1 pause
