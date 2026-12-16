@echo off
start "Claude notifier" /min powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -STA -File "%~dp0notify.ps1"
