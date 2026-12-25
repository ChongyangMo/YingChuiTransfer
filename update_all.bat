@echo off
chcp 65001 >nul
py -3 "%~dp0scripts\oneclick\deploy_main.py" %*
if not errorlevel 1 goto done
echo %cmdcmdline% | find /i "/c" >nul
if not errorlevel 1 pause
exit /b 1
:done
echo %cmdcmdline% | find /i "/c" >nul
if not errorlevel 1 pause
exit /b 0
