@echo OFF
setlocal
rem -----------------------------------------------------------------------------
rem crypto_mount.cmd (wrapper -> crypto_mount.ps1)
rem v3.6.0xg  2026/12/09  XDG / MIS Center
rem
rem Objectives:
rem   Portable batch entrypoint so VeraCrypt mount/dismount workflows can be
rem   invoked directly from cmd.exe, Task Scheduler, or Explorer .lnk shortcuts
rem   without PowerShell ExecutionPolicy friction or hardcoded machine paths.
rem
rem Core Components & Data Flow:
rem   1. Locate sibling crypto_mount.ps1 via %~dp0.
rem   2. Resolve PowerShell host in order: pwsh.exe (PATH) -> powershell.exe
rem      (PATH) -> %SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe.
rem   3. Forward all CLI arguments (%*) to crypto_mount.ps1 with -NoProfile
rem      and -ExecutionPolicy Bypass, then propagate its exit code cleanly.
rem -----------------------------------------------------------------------------

rem --- [1] Locate target PowerShell engine script ---
set "PS_SCRIPT=%~dp0crypto_mount.ps1"
if not exist "%PS_SCRIPT%" (
    echo [ERROR] Script not found: "%PS_SCRIPT%"
    endlocal & exit /b 1
)

rem --- [2] Discover PowerShell executable (PATH-first, SystemRoot fallback) ---
set "PS_EXE="
rem Built-in %%~$PATH:P avoids external 'where.exe' and PATH shadowing issues
for %%P in (pwsh.exe) do if not defined PS_EXE set "PS_EXE=%%~$PATH:P"
if not defined PS_EXE (
    for %%P in (powershell.exe) do if not defined PS_EXE set "PS_EXE=%%~$PATH:P"
)
if not defined PS_EXE (
    if exist "%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" (
        set "PS_EXE=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
    )
)
if not defined PS_EXE (
    echo [ERROR] PowerShell executable not found.
    endlocal & exit /b 1
)

rem --- [3] Invoke PowerShell engine and forward exit status ---
"%PS_EXE%" -NoProfile -ExecutionPolicy Bypass -File "%PS_SCRIPT%" %*
endlocal & exit /b %ERRORLEVEL%
