#!/bin/bash
# Build ServerScreen APK locally
# Requires: Java 11+, Android SDK (ANDROID_HOME set)
# Usage: ./build_apk.sh [debug|release]

set -euo pipefail

BUILD_TYPE="${1:-release}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ANDROID_DIR="$SCRIPT_DIR/android"

echo "=== ServerScreen APK Builder ==="
echo "Build type: $BUILD_TYPE"
echo ""

# Check Java
if ! command -v java &>/dev/null; then
    echo "ERROR: Java not found. Install OpenJDK 11 or later."
    exit 1
fi

JAVA_VERSION=$(java -version 2>&1 | head -n 1 | cut -d'"' -f2 | cut -d'.' -f1)
if [[ $JAVA_VERSION -lt 11 ]]; then
    echo "ERROR: Java 11 or later required. Found: $JAVA_VERSION"
    exit 1
fi

# Check Android SDK
if [[ -z "${ANDROID_HOME:-}" ]] && [[ -z "${ANDROID_SDK_ROOT:-}" ]]; then
    echo "ERROR: ANDROID_HOME not set."
    echo "Install Android SDK and set ANDROID_HOME, or run: export ANDROID_HOME=\$HOME/Android/Sdk"
    exit 1
fi

ANDROID_SDK="${ANDROID_HOME:-$ANDROID_SDK_ROOT}"
echo "Using Android SDK: $ANDROID_SDK"

# Check for Gradle wrapper
if [[ ! -f "$ANDROID_DIR/gradlew" ]]; then
    echo "Generating Gradle wrapper..."
    cd "$ANDROID_DIR"
    gradle wrapper --gradle-version 8.5 --distribution-type bin
    chmod +x gradlew
fi

# Build
echo ""
echo "Building $BUILD_TYPE APK..."
cd "$ANDROID_DIR"

if [[ "$BUILD_TYPE" == "release" ]]; then
    ./gradlew assembleRelease --no-daemon
    APK_PATH="app/build/outputs/apk/release/app-release.apk"
else
    ./gradlew assembleDebug --no-daemon
    APK_PATH="app/build/outputs/apk/debug/app-debug.apk"
fi

if [[ ! -f "$APK_PATH" ]]; then
    echo "ERROR: APK not found at $APK_PATH"
    exit 1
fi

APK_SIZE=$(du -h "$APK_PATH" | cut -f1)
echo ""
echo "=== Build Complete ==="
echo "APK: $APK_PATH"
echo "Size: $APK_SIZE"
echo ""
echo "Install on connected device:"
echo "  adb install -r $APK_PATH"
echo ""