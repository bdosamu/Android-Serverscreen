#!/bin/bash
# Manual adb reverse helper
# Run this on the server after connecting the phone via USB
# Usage: ./adb_reverse.sh [socket|tcp]

set -euo pipefail

MODE="${1:-socket}"
DAEMON_USER="serverscreen"
SOCKET_PATH="/run/serverscreen/serverscreen.sock"
TCP_PORT="54321"

echo "ServerScreen ADB Reverse Helper"
echo "Mode: $MODE"
echo ""

# Check if adb is available
if ! command -v adb &>/dev/null; then
    echo "ERROR: adb not found in PATH"
    echo "Install: sudo apt install android-tools-adb"
    exit 1
fi

# Check for connected devices
echo "Checking for connected devices..."
DEVICES=$(adb devices | grep -E "^\S+\s+device$" | wc -l)
if [[ $DEVICES -eq 0 ]]; then
    echo "No authorized devices found."
    echo "Run 'adb devices' to see status."
    echo "On the phone: enable USB debugging, approve RSA fingerprint dialog."
    exit 1
fi

echo "Found $DEVICES authorized device(s)."
adb devices

if [[ "$MODE" == "socket" ]]; then
    echo "Setting up Unix socket reverse tunnel..."
    if adb reverse "tcp:$TCP_PORT" "localfilesystem:$SOCKET_PATH"; then
        echo "SUCCESS: Unix socket tunnel established"
        echo "  Phone:127.0.0.1:$TCP_PORT -> Server:$SOCKET_PATH"
    else
        echo "Unix socket not supported by this ADB version, falling back to TCP..."
        MODE="tcp"
    fi
fi

if [[ "$MODE" == "tcp" ]]; then
    echo "Setting up TCP reverse tunnel..."
    if adb reverse "tcp:$TCP_PORT" "tcp:$TCP_PORT"; then
        echo "SUCCESS: TCP tunnel established"
        echo "  Phone:127.0.0.1:$TCP_PORT -> Server:127.0.0.1:$TCP_PORT"
    else
        echo "ERROR: Failed to establish TCP tunnel"
        exit 1
    fi
fi

echo ""
echo "Tunnel active. Start the Android app to connect."
echo "To remove: adb reverse --remove-all"