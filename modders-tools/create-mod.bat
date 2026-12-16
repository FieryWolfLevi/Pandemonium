@echo off
rem Create a Pandemonium mod. Works from the repository and from a generated workspace.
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
set "ROOT=%PANDEMONIUM_MODDERS_TOOLS%"
if not defined ROOT if exist "%~dp0.pandemonium\create_mod.py" (
    %PY% "%~dp0.pandemonium\create_mod.py" --root "%~dp0." %*
    goto done
)
if not defined ROOT if exist "%~dp0.pandemonium-workspace.json" for /f "usebackq delims=" %%p in (`%PY% -c "import json,sys; print(json.load(open(sys.argv[1]))['moddersTools'])" "%~dp0.pandemonium-workspace.json"`) do set "ROOT=%%p"
if not defined ROOT set "ROOT=%~dp0"
if exist "%~dp0.pandemonium-workspace.json" (
    %PY% "%ROOT%\cli.py" create-mod --root "%~dp0." %*
) else (
    %PY% "%ROOT%\cli.py" create-mod %*
)
:done
if errorlevel 1 pause
