@echo off
setlocal EnableExtensions DisableDelayedExpansion
set "mode=Stop"
if /I "%~1"=="--preview" set "mode=Preview"
if not "%~1"=="" if /I not "%~1"=="--preview" exit /b 2
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -ExecutionPolicy RemoteSigned -File "%~dp0Portable.ps1" -Mode %mode%
set "rc=%ERRORLEVEL%"
if "%mode%"=="Stop" pause
exit /b %rc%
