@echo off
setlocal
set "TSFG_BIN_DIR=%~dp0"
for %%I in ("%TSFG_BIN_DIR%..") do set "TSFG_DEFAULT_ROOT=%%~fI"
if not defined TSFG_SDK_ROOT set "TSFG_SDK_ROOT=%TSFG_DEFAULT_ROOT%"
if exist "%TSFG_DEFAULT_ROOT%\toolchain\node\node.exe" (
  "%TSFG_DEFAULT_ROOT%\toolchain\node\node.exe" "%TSFG_DEFAULT_ROOT%\tooling\tsfgc.mjs" %*
) else if defined TSFG_LOCKED_NODE (
  "%TSFG_LOCKED_NODE%" "%TSFG_DEFAULT_ROOT%\tooling\tsfgc.mjs" %*
) else (
  node "%TSFG_DEFAULT_ROOT%\tooling\tsfgc.mjs" %*
)
exit /b %ERRORLEVEL%
