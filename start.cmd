@echo off
rem Запуск всего проекта одной командой (логика — в start.ps1 рядом).
rem Ключи: -Force (перезапуск начисто), -NoInfra (без Docker-инфраструктуры).
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0start.ps1" %*