@echo off
setlocal enabledelayedexpansion
if errorlevel 1 exit 1

if not exist "%CONDA_PREFIX%\lib\package.conf.d\package.cache" (
  call %CONDA_PREFIX%\bin\ghc-pkg recache
  if errorlevel 1 exit 1
)
