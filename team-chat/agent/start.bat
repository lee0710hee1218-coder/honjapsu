@echo off
cd /d "%~dp0"
:loop
node --env-file=.env agent.mjs
echo Restarting in 10 seconds...
timeout /t 10 /nobreak >nul
goto loop
