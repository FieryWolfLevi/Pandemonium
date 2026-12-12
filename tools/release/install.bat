@echo off
setlocal
cd /d "%~dp0"
if not exist "PUKEY_GODDESS_SHOT_TRICK.exe" (
  echo This folder does not contain PUKEY_GODDESS_SHOT_TRICK.exe.
  echo Unpack the PandemoniumLoader zip into the game's root folder and run install.bat from there.
  pause
  exit /b 1
)
set W=PUKEY_GODDESS_SHOT_TRICK\Binaries\Win64
if not exist "%W%\version.dll" (
  echo version.dll is missing. Unpack the whole zip again ^(antivirus may have removed it^).
  pause
  exit /b 1
)
if not exist "%W%\PandemoniumLoader.dll" (
  echo PandemoniumLoader.dll is missing. Unpack the whole zip again.
  pause
  exit /b 1
)
if not exist "%W%\PandemoniumLoader\Scripts\main.lua" (
  echo The PandemoniumLoader scripts are missing. Unpack the whole zip again.
  pause
  exit /b 1
)
if not exist "Mods" mkdir "Mods"
echo.
echo PandemoniumLoader is installed. Nothing else is needed on Windows.
echo Start the game from Steam; the title screen gets a "Mods" button.
pause
