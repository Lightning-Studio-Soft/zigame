@echo off
setlocal EnableDelayedExpansion
rem Run the Zig build pinned in .zigversion from cmd, PowerShell or go-task on Windows.
rem Same search order as tools/zig: %ZIG_PINNED%, %ZIG_INSTALL_ROOT%\zig-<ver>\*, D:\Tools\zig-<ver>\*,
rem D:\Tools\zig-master\*<ver>*, %USERPROFILE%\.zig\<ver>.  tools\zig.cmd --where prints the exe.
set "root=%~dp0.."
set /p ver=<"%root%\.zigversion"
set "ver=%ver: =%"
set "found="
if defined ZIG_PINNED if exist "%ZIG_PINNED%" set "found=%ZIG_PINNED%"
if not defined found for %%B in ("%ZIG_INSTALL_ROOT%" "D:\Tools" "%USERPROFILE%\.zig") do (
  if not defined found if not "%%~B"=="" (
    for %%D in ("%%~B\zig-%ver%" "%%~B\zig-master" "%%~B\%ver%") do (
      if not defined found if exist "%%~D\" (
        for /d %%E in ("%%~D\zig-*%ver%*") do if not defined found if exist "%%~E\zig.exe" set "found=%%~E\zig.exe"
        if not defined found if exist "%%~D\zig.exe" set "found=%%~D\zig.exe"
      )
    )
  )
)
if not defined found (
  echo tools\zig.cmd: pinned Zig %ver% not found. 1>&2
  echo   install it with: bash tools/zig_bump.sh %ver%   ^(or set ZIG_PINNED=C:\path\to\zig.exe^) 1>&2
  exit /b 1
)
for /f "delims=" %%V in ('"%found%" version 2^>nul') do set "got=%%V"
if not "%got%"=="%ver%" (
  echo tools\zig.cmd: %found% reports "%got%", pinned is %ver%. 1>&2
  exit /b 1
)
if "%~1"=="--where" (
  echo %found%
  exit /b 0
)
"%found%" %*
exit /b %ERRORLEVEL%
