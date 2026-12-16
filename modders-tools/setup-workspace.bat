@echo off
rem One-click Pandemonium modding workspace setup.
setlocal
set "PY="
python -c "import sys" >nul 2>nul && set "PY=python"
if not defined PY (
    py -3 -c "import sys" >nul 2>nul && set "PY=py -3"
)
if not defined PY (
    echo Python 3 was not found on PATH.
    echo Install Python 3.10 or newer from https://www.python.org/downloads/ and tick
    echo Add python.exe to PATH, or install it from the Microsoft Store.
    pause
    exit /b 1
)
%PY% "%~dp0cli.py" setup %*
if errorlevel 1 pause
