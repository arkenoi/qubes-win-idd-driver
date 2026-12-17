@echo off
setlocal enabledelayedexpansion
set "arg=%~1"
for /f "tokens=4* delims=|" %%a in ("%arg%") do set "handler=%%a"
start "" /b cmd /c !handler!
