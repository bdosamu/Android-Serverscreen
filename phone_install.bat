@echo off
REM ServerScreen Phone Installer (Windows)
REM Run in PowerShell or cmd with phone connected via USB
REM Usage: phone_install.bat [debug|release]

set BUILD_TYPE=%~1
if "%BUILD_TYPE%"=="" set BUILD_TYPE=debug

set PROJECT_DIR=%~dp0
set ANDROID_DIR=%PROJECT_DIR%android

echo === ServerScreen Phone Installer ===
echo Build type: %BUILD_TYPE%
echo.

REM Check adb
where adb >nul 2>nul
if %ERRORLEVEL% NEQ 0 (
    echo ERROR: adb not found in PATH.
    echo Install Android Platform Tools: https://developer.android.com/tools/releases/platform-tools
    exit /b 1
)

REM Check for connected device
echo Checking for connected device...
adb devices | findstr /R /C:"^[^ ]*[ 	][ 	]*device$" >nul
if %ERRORLEVEL% NEQ 0 (
    echo No authorized device found.
    echo 1. Enable USB debugging on phone
    echo 2. Approve RSA fingerprint dialog on phone
    echo 3. Run: adb devices
    exit /b 1
)

echo Found device(s):
adb devices | findstr /R /C:"^[^ ]*[ 	][ 	]*device$"
echo.

REM Check for Gradle wrapper
if not exist "%ANDROID_DIR%\gradlew.bat" (
    echo Generating Gradle wrapper...
    cd /d "%ANDROID_DIR%"
    gradle wrapper --gradle-version 8.5 --distribution-type bin 2>nul
    if %ERRORLEVEL% NEQ 0 (
        echo ERROR: 'gradle' command not found. Install Gradle or Android Studio.
        exit /b 1
    )
)

REM Build APK
echo Building %BUILD_TYPE% APK...
cd /d "%ANDROID_DIR%"
if "%BUILD_TYPE%"=="release" (
    .\gradlew.bat assembleRelease --no-daemon -q
    set APK_PATH=app\build\outputs\apk\release\app-release.apk
) else (
    .\gradlew.bat assembleDebug --no-daemon -q
    set APK_PATH=app\build\outputs\apk\debug\app-debug.apk
)

if not exist "%APK_PATH%" (
    echo ERROR: APK not found at %APK_PATH%
    exit /b 1
)

echo APK built: %APK_PATH%
echo.

REM Install
echo Installing on phone...
adb install -r "%APK_PATH%"

echo.
echo === Done! ===
echo App installed. Launch 'ServerScreen' on the phone.
echo.
echo If the app doesn't auto-connect:
echo   1. Ensure server daemon is running: systemctl status serverscreen-daemon
echo   2. Check adb tunnel: adb reverse --list
echo   3. Manually run: .\pairing\adb_reverse.sh