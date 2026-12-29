@echo off
rem Check a Pandemonium mod and build a shareable ZIP (no game launch). Works from the repository and a generated workspace.
setlocal EnableDelayedExpansion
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
set "HERE=%~dp0"
if exist "%HERE%.pandemonium-workspace.json" if exist "%HERE%.pandemonium\check_mod.py" (
    %PY% "%HERE%.pandemonium\check_mod.py" pack --workspace "%HERE%." %*
    goto done
)
if exist "%HERE%.pandemonium-workspace.json" (
    set "ROOT=%PANDEMONIUM_MODDERS_TOOLS%"
    if not defined ROOT for /f "usebackq delims=" %%p in (`%PY% -c "import json,sys; print(json.load(open(sys.argv[1]))['moddersTools'])" "%HERE%.pandemonium-workspace.json"`) do set "ROOT=%%p"
    %PY% "!ROOT!\cli.py" build-zip --workspace "%HERE%." %*
) else (
    %PY% "%HERE%cli.py" build-zip --workspace "%CD%" %*
)
:done
if errorlevel 1 pause
