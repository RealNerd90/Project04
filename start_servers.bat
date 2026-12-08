@echo off
title "Start Attendance Backend & Mobile App"
cd /d "%~dp0"

set "ADB_BIN="
if exist "%LOCALAPPDATA%\Android\Sdk\platform-tools\adb.exe" (
    set "ADB_BIN=%LOCALAPPDATA%\Android\Sdk\platform-tools\adb.exe"
) else (
    where adb >nul 2>&1 && set "ADB_BIN=adb"
)

echo [1/2] Setting up ADB Reverse Port Forwarding for all connected Android devices...
if defined ADB_BIN (
    "%ADB_BIN%" start-server >nul 2>&1
    for /f "skip=1 tokens=1,2" %%a in ('"%ADB_BIN%" devices') do (
        if "%%b"=="device" (
            echo   - Forwarding tcp:8000 on %%a
            "%ADB_BIN%" -s %%a reverse tcp:8000 tcp:8000
        )
    )
) else (
    echo   - ADB not found; mobile app will auto-discover backend via Wi-Fi/LAN.
)

echo [2/2] Starting Django Backend in a new window...
start "Django Backend Server" cmd /k "cd /d "%~dp0backend_api" && python manage.py runserver 0.0.0.0:8000"

echo.
echo Backend server is starting on 0.0.0.0:8000 (USB: 127.0.0.1:8000, Emulator: 10.0.2.2:8000, plus Wi-Fi auto-discovery).
echo Now starting Flutter mobile app...
cd /d "%~dp0mobile_app"
call flutter run
pause
