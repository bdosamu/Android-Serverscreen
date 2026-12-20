#!/bin/bash
set -euo pipefail

# ServerScreen Daemon Installer
# Run as root: sudo ./install.sh

DAEMON_USER="serverscreen"
DAEMON_GROUP="serverscreen"
INSTALL_DIR="/usr/local/bin"
CONFIG_DIR="/etc/serverscreen"
SYSTEMD_DIR="/etc/systemd/system"
UDEV_DIR="/etc/udev/rules.d"
RUN_DIR="/run/serverscreen"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "=== ServerScreen Daemon Installer ==="

# Check root
if [[ $EUID -ne 0 ]]; then
    echo "This script must be run as root (sudo)"
    exit 1
fi

# 1. Create user and group
echo "Creating user and group..."
if ! getent group "$DAEMON_GROUP" >/dev/null; then
    groupadd --system "$DAEMON_GROUP"
    echo "  Created group: $DAEMON_GROUP"
else
    echo "  Group $DAEMON_GROUP already exists"
fi

if ! id "$DAEMON_USER" &>/dev/null; then
    # Create with home directory (needed for ADB config/keys)
    useradd --system --create-home --home-dir /home/$DAEMON_USER \
        --shell /usr/sbin/nologin \
        --groups tty --gid "$DAEMON_GROUP" "$DAEMON_USER"
    echo "  Created user: $DAEMON_USER (home: /home/$DAEMON_USER, in tty group)"
else
    # Ensure user is in tty group and has home directory
    usermod -a -G tty "$DAEMON_USER"
    if [[ ! -d /home/$DAEMON_USER ]]; then
        mkdir -p /home/$DAEMON_USER
        chown "$DAEMON_USER:$DAEMON_GROUP" /home/$DAEMON_USER
        chmod 750 /home/$DAEMON_USER
        usermod -d /home/$DAEMON_USER "$DAEMON_USER"
        echo "  Created home directory: /home/$DAEMON_USER"
    fi
    echo "  User $DAEMON_USER already exists, updated groups and home"
fi

# 2. Create runtime directory
echo "Setting up runtime directory..."
mkdir -p "$RUN_DIR"
chown "$DAEMON_USER:$DAEMON_GROUP" "$RUN_DIR"
chmod 770 "$RUN_DIR"
echo "  Created $RUN_DIR (owned by $DAEMON_USER:$DAEMON_GROUP, mode 770)"

# 3. Install daemon script
echo "Installing daemon..."
cp "$SCRIPT_DIR/serverscreen_daemon.py" "$INSTALL_DIR/serverscreen_daemon.py"
chmod 755 "$INSTALL_DIR/serverscreen_daemon.py"
echo "  Installed to $INSTALL_DIR/serverscreen_daemon.py"

# 4. Install config
echo "Installing config..."
mkdir -p "$CONFIG_DIR"
if [[ ! -f "$CONFIG_DIR/config.yaml" ]]; then
    cp "$SCRIPT_DIR/config.yaml.example" "$CONFIG_DIR/config.yaml"
    chown "$DAEMON_USER:$DAEMON_GROUP" "$CONFIG_DIR/config.yaml"
    chmod 640 "$CONFIG_DIR/config.yaml"
    echo "  Installed config to $CONFIG_DIR/config.yaml"
else
    echo "  Config already exists at $CONFIG_DIR/config.yaml (skipping)"
    # Migrate the old socket location into the systemd RuntimeDirectory.
    if grep -q 'unix_socket:.*"/run/serverscreen.sock"' "$CONFIG_DIR/config.yaml"; then
        sed -i 's|unix_socket:.*"/run/serverscreen.sock"|unix_socket: "/run/serverscreen/serverscreen.sock"|' "$CONFIG_DIR/config.yaml"
        echo "  Migrated unix_socket to /run/serverscreen/serverscreen.sock"
    fi
fi

# 5. Install systemd service
echo "Installing systemd service..."
cat > "$SYSTEMD_DIR/serverscreen-daemon.service" <<'EOF'
[Unit]
Description=ServerScreen Console Mirror Daemon
Documentation=man:serverscreen_daemon(1)
After=network.target
Wants=network.target

[Service]
Type=exec
User=serverscreen
Group=serverscreen
SupplementaryGroups=tty
Environment=HOME=/home/serverscreen
# /run is cleared on boot; let systemd create the socket directory before
# the mount namespace is set up (otherwise ReadWritePaths fails -> 226/NAMESPACE).
RuntimeDirectory=serverscreen
RuntimeDirectoryMode=0770
ExecStart=/usr/local/bin/serverscreen_daemon.py -c /etc/serverscreen/config.yaml
Restart=always
RestartSec=5
StandardOutput=journal
StandardError=journal
SyslogIdentifier=serverscreen
# Security hardening
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ReadWritePaths=/run/serverscreen /home/serverscreen
CapabilityBoundingSet=CAP_DAC_OVERRIDE CAP_CHOWN
AmbientCapabilities=CAP_DAC_OVERRIDE CAP_CHOWN

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
echo "  Installed systemd unit"

# 6. Install udev rule for adb reverse automation
echo "Installing udev rules..."

# Rule for USB device add (phone plug)
cat > "$UDEV_DIR/99-serverscreen-adb.rules" <<'EOF'
# ServerScreen: Auto-apply adb reverse when any Android device connects.
# Match every USB device so unknown vendor IDs work too; the helper checks
# `adb devices` and exits quickly if no authorized phone is present.
ACTION=="add", SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", \
  RUN+="/usr/local/bin/serverscreen-adb-reverse"
EOF

# Rule for tty group access to vcsa/vcsu devices
cat > "$UDEV_DIR/99-serverscreen-vcsa.rules" <<'EOF'
# ServerScreen: Allow tty group read access to console buffer devices
KERNEL=="vcsa[0-9]*", GROUP="tty", MODE="0640"
KERNEL=="vcsu[0-9]*", GROUP="tty", MODE="0640"
EOF

udevadm control --reload-rules
udevadm trigger
echo "  Installed udev rules"

# 7. Install adb reverse script
echo "Installing adb reverse helper..."
cat > "$INSTALL_DIR/serverscreen-adb-reverse" <<'EOF'
#!/bin/bash
# ServerScreen: Re-apply adb reverse tunnel
# Runs as serverscreen user via udev rule

set -euo pipefail

DAEMON_USER="serverscreen"
HOME_DIR="/home/serverscreen"
SOCKET_PATH="/run/serverscreen/serverscreen.sock"
TCP_PORT="54321"

# Wait for adb to be ready (USB enumeration can take a while)
for i in {1..30}; do
    if sudo -u "$DAEMON_USER" env HOME="$HOME_DIR" adb devices 2>/dev/null | grep -q "device$"; then
        break
    fi
    sleep 1
done

# Try Unix socket first (preferred)
# reverse <remote-on-device> <local-on-server>
if sudo -u "$DAEMON_USER" env HOME="$HOME_DIR" adb reverse "tcp:$TCP_PORT" "localfilesystem:$SOCKET_PATH" 2>/dev/null; then
    logger -t serverscreen "adb reverse: Unix socket tunnel established"
    exit 0
fi

# Fallback to TCP
if sudo -u "$DAEMON_USER" env HOME="$HOME_DIR" adb reverse "tcp:$TCP_PORT" "tcp:$TCP_PORT" 2>/dev/null; then
    logger -t serverscreen "adb reverse: TCP tunnel established"
    exit 0
fi

logger -t serverscreen "adb reverse: Failed to establish tunnel"
exit 1
EOF

chmod 755 "$INSTALL_DIR/serverscreen-adb-reverse"
echo "  Installed adb reverse script"

# 8. Enable and start service
echo "Enabling and starting service..."
systemctl enable serverscreen-daemon.service
systemctl start serverscreen-daemon.service
echo "  Service enabled and started"

# 9. Setup adb for serverscreen user
# 9. Create helper script for ADB setup as serverscreen user
cat > "$INSTALL_DIR/serverscreen-adb-setup" <<'EOF'
#!/bin/bash
# Helper: Run ADB as serverscreen user with proper HOME
set -euo pipefail

DAEMON_USER="serverscreen"
HOME_DIR="/home/serverscreen"

# Ensure HOME is set and .android directory exists
sudo -u "$DAEMON_USER" HOME="$HOME_DIR" bash -c '
    mkdir -p "$HOME/.android"
    exec adb "$@"
' _ "$@"
EOF

chmod 755 "$INSTALL_DIR/serverscreen-adb-setup"

# 10. Setup udev rule for USB device access
# Always install our own rules file. Grant the serverscreen group access so the
# daemon (running as serverscreen) can open ADB USB devices regardless of the
# phone's vendor ID. A generic usb_device rule covers unknown vendors too.
echo "Installing ADB USB access rules..."
cat > "$UDEV_DIR/99-serverscreen-usb.rules" <<'EOF'
# ServerScreen: allow the serverscreen daemon to access ADB USB devices.
# Generic rule so any Android vendor ID works (not just the listed ones).
SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", MODE="0660", GROUP="serverscreen"
# Also cover usb interfaces for tools that open the interface node directly.
SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_interface", MODE="0660", GROUP="serverscreen"
EOF

udevadm control --reload-rules
udevadm trigger
echo "  Installed ADB USB access rules"

# 11. Add serverscreen user to plugdev group (if the group exists)
if getent group plugdev >/dev/null; then
    usermod -a -G plugdev "$DAEMON_USER"
    echo "  Added $DAEMON_USER to plugdev group"
else
    echo "  Group plugdev not present (serverscreen group access is used instead)"
fi

echo ""
echo "=== IMPORTANT: ADB Setup ==="
echo "The daemon runs as user '$DAEMON_USER' and needs ADB access."
echo ""
echo "To authorize ADB (as root):"
echo ""
echo "  serverscreen-adb-setup devices"
echo ""
echo "On the phone, approve the dialog:"
echo "  \"Allow USB debugging?\" -> check \"Always allow from this computer\" -> OK"
echo ""
echo "The helper sets HOME=/home/serverscreen and creates .android/ automatically."
echo "If the device shows 'no permissions', unplug/re-plug it (or run:"
echo "  sudo udevadm control --reload-rules && sudo udevadm trigger)"
echo "then restart the ADB server with:"
echo "  sudo -u serverscreen env HOME=/home/serverscreen adb kill-server"
echo "  serverscreen-adb-setup devices"
echo ""

echo "=== Installation Complete ==="
echo ""
echo "Status checks:"
echo "  systemctl status serverscreen-daemon.service"
echo "  journalctl -u serverscreen-daemon.service -f"
echo ""
echo "Config file: $CONFIG_DIR/config.yaml"
echo "Unix socket: $RUN_DIR/serverscreen/serverscreen.sock"
echo "TCP port: 54321 (via adb reverse)"