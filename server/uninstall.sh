#!/bin/bash
set -euo pipefail

# ServerScreen Daemon Uninstaller
# Run as root: sudo ./uninstall.sh

DAEMON_USER="serverscreen"
DAEMON_GROUP="serverscreen"
INSTALL_DIR="/usr/local/bin"
CONFIG_DIR="/etc/serverscreen"
SYSTEMD_DIR="/etc/systemd/system"
UDEV_DIR="/etc/udev/rules.d"
RUN_DIR="/run/serverscreen"

echo "=== ServerScreen Daemon Uninstaller ==="

# Check root
if [[ $EUID -ne 0 ]]; then
    echo "This script must be run as root (sudo)"
    exit 1
fi

# 1. Stop and disable service
echo "Stopping service..."
systemctl stop serverscreen-daemon.service 2>/dev/null || true
systemctl disable serverscreen-daemon.service 2>/dev/null || true

# 2. Remove systemd unit
echo "Removing systemd unit..."
rm -f "$SYSTEMD_DIR/serverscreen-daemon.service"
systemctl daemon-reload

# 3. Remove udev rules
echo "Removing udev rules..."
rm -f "$UDEV_DIR/99-serverscreen-adb.rules"
rm -f "$UDEV_DIR/99-serverscreen-vcsa.rules"
udevadm control --reload-rules
udevadm trigger

# 4. Remove installed files
echo "Removing installed files..."
rm -f "$INSTALL_DIR/serverscreen_daemon.py"
rm -f "$INSTALL_DIR/serverscreen-adb-reverse"

# 5. Remove config directory (ask first)
if [[ -d "$CONFIG_DIR" ]]; then
    read -p "Remove config directory $CONFIG_DIR? [y/N] " -n 1 -r
    echo
    if [[ $REPLY =~ ^[Yy]$ ]]; then
        rm -rf "$CONFIG_DIR"
        echo "  Removed $CONFIG_DIR"
    else
        echo "  Kept $CONFIG_DIR"
    fi
fi

# 6. Remove runtime directory
echo "Cleaning up runtime directory..."
rm -rf "$RUN_DIR"

# 7. Remove user and group (ask first)
if id "$DAEMON_USER" &>/dev/null; then
    read -p "Remove user '$DAEMON_USER' and group '$DAEMON_GROUP'? [y/N] " -n 1 -r
    echo
    if [[ $REPLY =~ ^[Yy]$ ]]; then
        userdel "$DAEMON_USER" 2>/dev/null || true
        groupdel "$DAEMON_GROUP" 2>/dev/null || true
        echo "  Removed user and group"
    else
        echo "  Kept user and group"
    fi
fi

echo ""
echo "=== Uninstall Complete ==="