@echo off
rem UpdateScan main entry - forwards to the silent GUI launcher.
rem For a truly zero-console start, double-click UpdateScan.lnk instead.
start "" /B wscript.exe //nologo "%~dp0UpdateScan.vbs"
exit /b 0
