@echo off
setlocal enabledelayedexpansion

REM Windres wrapper to handle GCC as preprocessor
REM Based on ghc-bootstrap-feedstock windres.bat

REM This script lives next to the mingw tools, so resolve them from its own
REM directory (BUILD_PREFIX may be in MSYS form here)
REM installed as bin\ghc_windres.bat; the mingw tools live in Library\bin
set "TOOLDIR=%~dp0"
if not exist "%~dp0x86_64-w64-mingw32-windres.exe" if not exist "%~dp0windres.exe" set "TOOLDIR=%~dp0..\Library\bin\"
set "WINDRES_CMD=%TOOLDIR%x86_64-w64-mingw32-windres.exe"
if not exist "%WINDRES_CMD%" set "WINDRES_CMD=%TOOLDIR%windres.exe"

REM Set preprocessor to GCC with appropriate flags
set "PREPROC_CMD=%TOOLDIR%x86_64-w64-mingw32-gcc.exe"
set "PREPROC_CMD=%PREPROC_CMD:\=/%"
set "PREPROC_ARGS=-E -xc -DRC_INVOKED"

REM Filter out --preprocessor arguments from GHC (which may be malformed)
REM and build our own preprocessor specification
set "OTHER_ARGS="

:loop
if "%~1"=="" goto :endloop

REM Check if this argument starts with --preprocessor
set "ARG=%~1"
set "CHECK=!ARG:~0,14!"

if "!CHECK!" == "--preprocessor" (
    REM Skip GHC's preprocessor argument
    shift
    goto :loop
)

REM ghc writes the embedded-manifest .rc with a quoted Windows path; windres'
REM rc lexer reads \b \a ... as escapes. Rewrite backslash runs to '/'; on failure keep the original arg.
set "CHECK8=!ARG:~0,8!"
if /i "!CHECK8!"=="--input=" (
    set "RCIN=!ARG:~8!"
    set "RCOUT=!ARG:~8!.fix.rc"
    if exist "!RCOUT!" del /f /q "!RCOUT!" >nul 2>&1
    "%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -Command "(Get-Content -Encoding Default -LiteralPath $env:RCIN) | ForEach-Object { if ($_ -match 'MOVEABLE PURE|^\s*1\s+24') { $_ -replace '\\+(?=[^\x22]*\x22)','/' } else { $_ } } | Set-Content -Encoding Default -LiteralPath $env:RCOUT" 1>&2
    if not errorlevel 1 if exist "!RCOUT!" (
        set "OTHER_ARGS=!OTHER_ARGS! "--input=!RCOUT!""
        shift
        goto :loop
    )
    if exist "!RCOUT!" del /f /q "!RCOUT!" >nul 2>&1
)

REM Keep this argument
set "OTHER_ARGS=!OTHER_ARGS! %1"
shift
goto :loop

:endloop

REM Build final command with our preprocessor specification
set "FINAL=--preprocessor=!PREPROC_CMD!"
for %%a in (!PREPROC_ARGS!) do (
    set "FINAL=!FINAL! --preprocessor-arg=%%a"
)
set "FINAL=!FINAL!!OTHER_ARGS!"

REM Execute the real windres with corrected arguments
echo windres.bat: "!WINDRES_CMD!" !FINAL! 1>&2
!WINDRES_CMD! !FINAL!
exit /b %errorlevel%
