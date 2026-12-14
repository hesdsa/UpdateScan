@echo off
rem Legacy launcher - forwards to the silent GUI (no console window).
start "" /B wscript.exe //nologo "%~dp0UpdateScan.vbs"
exit /b 0
