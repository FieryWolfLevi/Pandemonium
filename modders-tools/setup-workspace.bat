@echo off
rem One-click Pandemonium modding workspace setup.
setlocal
python "%~dp0cli.py" setup %*
if errorlevel 1 pause
