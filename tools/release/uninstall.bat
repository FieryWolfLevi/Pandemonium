@echo off
setlocal
cd /d "%~dp0"
if not exist "PUKEY_GODDESS_SHOT_TRICK.exe" (
  echo Run this from the game's root folder ^(next to PUKEY_GODDESS_SHOT_TRICK.exe^).
  pause
  exit /b 1
)
tasklist /FI "IMAGENAME eq PUKEY_GODDESS_SHOT_TRICK-Win64-Shipping.exe" 2>nul | find /I "Shipping.exe" >nul
if not errorlevel 1 (
  echo Close the game first.
  pause
  exit /b 1
)
set W=PUKEY_GODDESS_SHOT_TRICK\Binaries\Win64
del /q "%W%\version.dll" 2>nul
del /q "%W%\PandemoniumLoader.dll" 2>nul
if exist "%W%\PandemoniumLoader" rmdir /s /q "%W%\PandemoniumLoader"
del /q "PUKEY_GODDESS_SHOT_TRICK\Content\Paks\~mods\PNDM_*" 2>nul
del /q "PUKEY_GODDESS_SHOT_TRICK\Content\Paks\~mods\PGST_*" 2>nul
if /I "%1"=="purge" if exist "Mods" rmdir /s /q "Mods"
del /q INSTALL.txt UNINSTALL.txt THIRD-PARTY.md install.sh uninstall.sh install.bat 2>nul
echo PandemoniumLoader removed.
if /I not "%1"=="purge" echo The Mods folder was kept. Run "uninstall.bat purge" to delete it as well.
start /b "" cmd /c del /q "%~f0" ^& exit
