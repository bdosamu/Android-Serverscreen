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
    useradd --system --no-create-home --shell /usr/sbin/nologin \
        --groups tty --gid "$DAEMON_GROUP" "$DAEMON_USER"
    echo "  Created user: $DAEMON_USER (in tty group)"
else
    # Ensure user is in tty group
    usermod -a -G tty "$DAEMON_USER"
    echo "  User $DAEMON_USER already exists, added to tty group"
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
ProtectHome=yes
ReadWritePaths=/run/serverscreen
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
# ServerScreen: Auto-apply adb reverse when Android device connects
# Google USB vendor ID = 18d1
ACTION=="add", SUBSYSTEM=="usb", ATTR{idVendor}=="18d1", \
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
SOCKET_PATH="/run/serverscreen.sock"
TCP_PORT="54321"

# Wait for adb to be ready
for i in {1..10}; do
    if sudo -u "$DAEMON_USER" adb devices 2>/dev/null | grep -q "device$"; then
        break
    fi
    sleep 1
done

# Try Unix socket first (preferred)
if sudo -u "$DAEMON_USER" adb reverse "localfilesystem:$SOCKET_PATH" "tcp:$TCP_PORT" 2>/dev/null; then
    logger -t serverscreen "adb reverse: Unix socket tunnel established"
    exit 0
fi

# Fallback to TCP
if sudo -u "$DAEMON_USER" adb reverse "tcp:$TCP_PORT" "tcp:$TCP_PORT" 2>/dev/null; then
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
echo ""
echo "=== IMPORTANT: ADB Setup ==="
echo "The daemon runs as user '$DAEMON_USER' and needs ADB access."
echo "Run the following to authorize ADB:"
echo ""
echo "  sudo -u $DAEMON_USER adb devices"
echo ""
echo "Then on the phone, approve the RSA fingerprint dialog:"
echo "  \"Allow USB debugging?\" -> check \"Always allow from this computer\" -> OK"
echo ""
echo "After approval, the udev rule will auto-apply 'adb reverse' on USB connect."
echo ""

echo "=== Installation Complete ==="
echo ""
echo "Status checks:"
echo "  systemctl status serverscreen-daemon.service"
echo "  journalctl -u serverscreen-daemon.service -f"
echo ""
echo "Config file: $CONFIG_DIR/config.yaml"
echo "Unix socket: $RUN_DIR/serverscreen.sock"
echo "TCP port: $TCP_PORT (via adb reverse)"