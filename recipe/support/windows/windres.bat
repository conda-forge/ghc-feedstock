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
