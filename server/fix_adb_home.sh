#!/bin/bash
# Fix ADB home directory issue for serverscreen user
# Run as root: sudo ./fix_adb_home.sh
# This fixes the "Cannot mkdir '/home/serverscreen/.android'" error

set -euo pipefail

DAEMON_USER="serverscreen"
DAEMON_GROUP="serverscreen"
HOME_DIR="/var/lib/serverscreen"
SYSTEMD_DIR="/etc/systemd/system"

echo "=== Fixing ADB home directory for $DAEMON_USER ==="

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

# 1. Create/update home directory
echo "Setting up home directory..."
mkdir -p "$HOME_DIR"
chown "$DAEMON_USER:$DAEMON_GROUP" "$HOME_DIR"
chmod 750 "$HOME_DIR"
echo "  Created $HOME_DIR"

# 2. Update user's home directory in /etc/passwd
if ! usermod -d "$HOME_DIR" "$DAEMON_USER" 2>/dev/null; then
    echo "  Note: Could not update /etc/passwd home directory (may be already correct)"
fi

# 3. Update systemd service to set HOME
echo "Updating systemd service..."
if grep -q "Environment=HOME=" "$SYSTEMD_DIR/serverscreen-daemon.service" 2>/dev/null; then
    # Update existing HOME line
    sed -i "s|Environment=HOME=.*|Environment=HOME=$HOME_DIR|" "$SYSTEMD_DIR/serverscreen-daemon.service"
else
    # Add HOME after User= line
    sed -i "/^User=/a Environment=HOME=$HOME_DIR" "$SYSTEMD_DIR/serverscreen-daemon.service"
fi

# Also update ProtectHome to read-only instead of yes
sed -i "s|ProtectHome=yes|ProtectHome=read-only|" "$SYSTEMD_DIR/serverscreen-daemon.service"

# Update ReadWritePaths to include home directory
if grep -q "ReadWritePaths=" "$SYSTEMD_DIR/serverscreen-daemon.service"; then
    sed -i "s|ReadWritePaths=/run/serverscreen|ReadWritePaths=/run/serverscreen $HOME_DIR|" "$SYSTEMD_DIR/serverscreen-daemon.service"
fi

systemctl daemon-reload
echo "  Service updated"

# 4. Create helper script
cat > "/usr/local/bin/serverscreen-adb-setup" <<'EOF'
#!/bin/bash
# Helper: Run ADB as serverscreen user with proper HOME
set -euo pipefail

DAEMON_USER="serverscreen"
HOME_DIR="/var/lib/serverscreen"

# Ensure HOME is set and .android directory exists
sudo -u "$DAEMON_USER" HOME="$HOME_DIR" bash -c '
    mkdir -p "$HOME/.android"
    exec adb "$@"
' _ "$@"
EOF

chmod 755 "/usr/local/bin/serverscreen-adb-setup"
echo "  Installed serverscreen-adb-setup helper"

# 5. Add udev rules for USB access
echo "Adding USB access rules..."
cat > "/etc/udev/rules.d/99-adb-access.rules" <<'EOF'
# Grant plugdev group access to ADB devices
SUBSYSTEM=="usb", ATTR{idVendor}=="18d1", MODE="0660", GROUP="plugdev"  # Google
SUBSYSTEM=="usb", ATTR{idVendor}=="2717", MODE="0660", GROUP="plugdev"  # Xiaomi
SUBSYSTEM=="usb", ATTR{idVendor}=="04e8", MODE="0660", GROUP="plugdev"  # Samsung
SUBSYSTEM=="usb", ATTR{idVendor}=="0bb4", MODE="0660", GROUP="plugdev"  # HTC
SUBSYSTEM=="usb", ATTR{idVendor}=="12d1", MODE="0660", GROUP="plugdev"  # Huawei
EOF

udevadm control --reload-rules
udevadm trigger

# 6. Add user to plugdev group
usermod -a -G plugdev "$DAEMON_USER"
echo "  Added $DAEMON_USER to plugdev group"

echo ""
echo "=== Fix Complete ==="
echo ""
echo "Now run ADB setup:"
echo ""
echo "  serverscreen-adb-setup devices"
echo ""
echo "On the phone, approve the RSA fingerprint dialog."
echo ""