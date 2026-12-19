#!/bin/bash
# ServerScreen Phone Installer
# Run on the server (with phone connected via USB) to build & install the app automatically.
# Usage: ./phone_install.sh [debug|release]

set -euo pipefail

BUILD_TYPE="${1:-debug}"
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ANDROID_DIR="$PROJECT_DIR/android"

echo "=== ServerScreen Phone Installer ==="
echo "Build type: $BUILD_TYPE"
echo ""

# Check adb
if ! command -v adb &>/dev/null; then
    echo "ERROR: adb not found. Install: sudo apt install android-tools-adb"
    exit 1
fi

# Check for connected device
echo "Checking for connected device..."
DEVICES=$(adb devices | grep -E "^\S+\s+device$" | wc -l)
if [[ $DEVICES -eq 0 ]]; then
    echo "No authorized device found."
    echo "1. Enable USB debugging on phone"
    echo "2. Approve RSA fingerprint dialog on phone"
    echo "3. Run: adb devices"
    exit 1
fi

echo "Found $DEVICES device(s):"
adb devices | grep -E "^\S+\s+device$"
echo ""

# Check for Gradle wrapper
if [[ ! -f "$ANDROID_DIR/gradlew" ]]; then
    echo "Generating Gradle wrapper..."
    cd "$ANDROID_DIR"
    gradle wrapper --gradle-version 8.5 --distribution-type bin 2>/dev/null || {
        echo "ERROR: 'gradle' command not found. Install Gradle or Android Studio."
        exit 1
    }
    chmod +x gradlew
fi

# Build APK
echo "Building ${BUILD_TYPE} APK..."
cd "$ANDROID_DIR"
if [[ "$BUILD_TYPE" == "release" ]]; then
    ./gradlew assembleRelease --no-daemon -q
    APK_PATH="app/build/outputs/apk/release/app-release.apk"
else
    ./gradlew assembleDebug --no-daemon -q
    APK_PATH="app/build/outputs/apk/debug/app-debug.apk"
fi

if [[ ! -f "$APK_PATH" ]]; then
    echo "ERROR: APK not found at $APK_PATH"
    exit 1
fi

APK_SIZE=$(stat -c%s "$APK_PATH" 2>/dev/null || stat -f%z "$APK_PATH")
echo "APK built: $APK_PATH ($(($APK_SIZE / 1024)) KB)"
echo ""

# Install
echo "Installing on phone..."
adb install -r "$APK_PATH"

echo ""
echo "=== Done! ==="
echo "App installed. Launch 'ServerScreen' on the phone."
echo ""
echo "If the app doesn't auto-connect:"
echo "  1. Ensure server daemon is running: systemctl status serverscreen-daemon"
echo "  2. Check adb tunnel: adb reverse --list"
echo "  3. Manually run: ./pairing/adb_reverse.sh"