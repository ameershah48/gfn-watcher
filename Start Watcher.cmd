@echo off
title GeForce NOW watcher
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0GfnWatcher.ps1" %*
pause
