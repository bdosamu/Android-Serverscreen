#!/bin/bash
# Quick fix for ADB home directory issue
# Run as root: sudo ./quick_fix_adb.sh
# This works even if the user was created with --no-create-home

set -euo pipefail

DAEMON_USER="serverscreen"
DAEMON_GROUP="serverscreen"

echo "=== Quick ADB Home Directory Fix ==="

# Check root
if [[ $EUID -ne 0 ]]; then
    echo "This script must be run as root (sudo)"
    exit 1
fi

# Check if user exists
if ! id "$DAEMON_USER" &>/dev/null; then
    echo "ERROR: User $DAEMON_USER does not exist. Run install.sh first."
    exit 1
fi

# Option 1: Create /home/serverscreen (simplest)
echo "Creating /home/serverscreen..."
mkdir -p /home/$DAEMON_USER
chown $DAEMON_USER:$DAEMON_GROUP /home/$DAEMON_USER
chmod 750 /home/$DAEMON_USER

# Update /etc/passwd to point to /home/serverscreen
if grep -q "^$DAEMON_USER:" /etc/passwd; then
    # Check current home directory
    CURRENT_HOME=$(getent passwd $DAEMON_USER | cut -d: -f6)
    if [[ "$CURRENT_HOME" != "/home/$DAEMON_USER" ]]; then
        usermod -d /home/$DAEMON_USER $DAEMON_USER
        echo "  Updated home directory to /home/$DAEMON_USER"
    else
        echo "  Home directory already correct: /home/$DAEMON_USER"
    fi
fi

# Create .android directory
mkdir -p /home/$DAEMON_USER/.android
chown -R $DAEMON_USER:$DAEMON_GROUP /home/$DAEMON_USER/.android
chmod 700 /home/$DAEMON_USER/.android

echo ""
echo "=== Fix Complete ==="
echo ""
echo "Now run ADB setup:"
echo ""
echo "  sudo -u $DAEMON_USER adb devices"
echo ""
echo "On the phone, approve the RSA fingerprint dialog."
echo ""