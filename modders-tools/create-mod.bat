@echo off
rem Create a Pandemonium mod. Works from the repository and from a generated workspace.
setlocal
set "ROOT=%PANDEMONIUM_MODDERS_TOOLS%"
if not defined ROOT if exist "%~dp0.pandemonium-workspace.json" for /f "usebackq delims=" %%p in (`python -c "import json,sys; print(json.load(open(sys.argv[1]))['moddersTools'])" "%~dp0.pandemonium-workspace.json"`) do set "ROOT=%%p"
if not defined ROOT set "ROOT=%~dp0"
python "%ROOT%\cli.py" create-mod %*
if errorlevel 1 pause
