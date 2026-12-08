@echo off
title Django Backend Server (Port 8000)
echo Starting Django Backend Server for Attendance System...
cd /d "%~dp0"

set "ADB_BIN="
if exist "%LOCALAPPDATA%\Android\Sdk\platform-tools\adb.exe" (
    set "ADB_BIN=%LOCALAPPDATA%\Android\Sdk\platform-tools\adb.exe"
) else (
    where adb >nul 2>&1 && set "ADB_BIN=adb"
)

REM Forward port 8000 on every connected Android device/emulator
if defined ADB_BIN (
    "%ADB_BIN%" start-server >nul 2>&1
    for /f "skip=1 tokens=1,2" %%a in ('"%ADB_BIN%" devices') do (
        if "%%b"=="device" (
            "%ADB_BIN%" -s %%a reverse tcp:8000 tcp:8000 >nul 2>&1
        )
    )
)

python manage.py runserver 0.0.0.0:8000
pause
