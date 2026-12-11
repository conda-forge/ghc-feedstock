@echo off
setlocal enabledelayedexpansion

:: rattler-build has already activated the build/host environments, so no
:: conda activation is needed here. Hand over to the flat MSYS2 bash script.

:: Convert backslashes
set _PREFIX=%PREFIX:\=/%
set _BUILD_PREFIX=%BUILD_PREFIX:\=/%
set _SRC_DIR=%SRC_DIR:\=/%
set _RECIPE_DIR=%RECIPE_DIR:\=/%

:: Keep the C:/... form (Windows-compatible, used when patching GHC settings)
set _PREFIX_=%_PREFIX%
set _BUILD_PREFIX_=%_BUILD_PREFIX%

:: Convert C: and D: to /c and /d (Unix-style for bash/configure)
set _PREFIX=%_PREFIX:C:=/c/%
set _BUILD_PREFIX=%_BUILD_PREFIX:C:=/c/%
set _SRC_DIR=%_SRC_DIR:C:=/c/%
set _RECIPE_DIR=%_RECIPE_DIR:C:=/c/%

set _PREFIX=%_PREFIX:D:=/d/%
set _BUILD_PREFIX=%_BUILD_PREFIX:D:=/d/%
set _SRC_DIR=%_SRC_DIR:D:=/d/%
set _RECIPE_DIR=%_RECIPE_DIR:D:=/d/%

set _PREFIX=%_PREFIX://=/%
set _BUILD_PREFIX=%_BUILD_PREFIX://=/%
set _SRC_DIR=%_SRC_DIR://=/%
set _RECIPE_DIR=%_RECIPE_DIR://=/%

set MSYSTEM=MINGW64
set MSYS2_PATH_TYPE=inherit
set MSYS2_ARG_CONV_EXCL=*
set CHERE_INVOKING=1

bash -lc "%_RECIPE_DIR%/build_mingw.sh"
if errorlevel 1 exit 1
