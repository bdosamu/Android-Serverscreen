# ServerScreen

Mirror your Ubuntu server's physical console (TTY1) on an old Android phone via USB/ADB.

## What it does

- Phone displays **exactly what's on the server's monitor**: boot messages, GRUB, login prompt, all terminal activity
- Keystrokes typed on the server's physical keyboard appear on the phone (because they're rendered into the same console buffer)
- Works over USB cable using `adb reverse` — no network required
- Minimal Android app (API 21+, ~150 KB APK) — runs on very old phones
- Headless server daemon reads `/dev/vcsu1` (kernel console buffer), sends cell diffs over Unix socket

## Architecture

```
Server (Ubuntu)                          Phone (Android)
┌─────────────────────┐                  ┌─────────────────────┐
│  Linux VT (tty1)    │                  │  ConsoleView        │
│  /dev/vcsu1         │◄── poll + diff   │  (Canvas.drawText)  │
└─────────┬───────────┘                  └──────────┬──────────┘
          │                                         │
          │  Unix socket /run/serverscreen/serverscreen.sock │
          │  (adb reverse)                          │
          ▼                                         ▼
┌─────────────────────┐                  ┌─────────────────────┐
│  Daemon (Python)    │◄────────────────►│  ConsoleService     │
│  serverscreen_daemon│   binary frames  │  (foreground)       │
└─────────────────────┘                  └─────────────────────┘
```

## Requirements

### Server (Ubuntu 20.04+)
- Python 3.8+
- `adb` (android-tools-adb)
- Root access for installation
- Physical or virtual console (works on bare metal, VMs with console)

### Phone (Android 5.0+ / API 21)
- USB debugging enabled
- USB cable (OTG if needed)

## Quick Start

### 1. Server: Install daemon

```bash
cd server
sudo ./install.sh
```

This will:
- Create `serverscreen` user (in `tty` group for `/dev/vcsu1` access)
- Install daemon to `/usr/local/bin/serverscreen_daemon.py`
- Install systemd service (`serverscreen-daemon.service`)
- Install udev rules for:
  - Console buffer permissions (`/dev/vcsu*`)
  - Auto `adb reverse` on USB plug
- Start the service

### 2. Server: Authorize ADB

```bash
serverscreen-adb-setup devices
```

This helper script sets the proper `HOME` environment and creates `.android/` automatically.

On the phone, approve the dialog:
> "Allow USB debugging?" → ✓ "Always allow from this computer" → OK

**If you already ran install.sh and got "Cannot mkdir '/home/serverscreen/.android'":**
```bash
cd server
sudo ./fix_adb_home.sh
serverscreen-adb-setup devices
```

### 3. Phone: Install APK

**Option A: Use pre-built APK (included in repo)**

Two APKs are already built and committed:
- `serverscreen-release.apk` — **40 KB** (minified, optimized, recommended)
- `serverscreen.apk` — 805 KB (debug build, includes debug symbols)

Transfer to phone and install:
```bash
# Via ADB (phone connected via USB)
adb install -r serverscreen-release.apk

# Or copy to phone and tap to install
adb push serverscreen-release.apk /sdcard/Download/
# Then on phone: Files app → Download → tap APK → Install
```

**Option B: Build from server (one command, USB install)**
```bash
./phone_install.sh release  # builds & installs via USB
```

**Option C: Build locally (Windows/Linux/macOS)**

Requirements:
- JDK 17+ (Temurin, OpenJDK, etc.)
- Android SDK (with platform 34, build-tools 34.0.0)
- `ANDROID_HOME` environment variable set

```bash
cd android

# Windows (PowerShell)
$env:JAVA_HOME = "C:\path\to\jdk-17"
$env:ANDROID_HOME = "$env:LOCALAPPDATA\Android\Sdk"
.\gradlew.bat assembleRelease

# Linux/macOS
export JAVA_HOME=/path/to/jdk-17
export ANDROID_HOME=~/Android/Sdk
./gradlew assembleRelease

# APK at: app/build/outputs/apk/release/app-release.apk
```

### 4. Connect

Plug phone into server via USB. The udev rule auto-applies `adb reverse`. Launch the app on the phone — it connects automatically and mirrors the console.

## Manual ADB Reverse (if auto fails)

```bash
cd pairing
./adb_reverse.sh
```

Or manually:
```bash
# Unix socket (preferred)
adb reverse localfilesystem:/run/serverscreen/serverscreen.sock tcp:54321

# TCP fallback
adb reverse tcp:54321 tcp:54321
```

## Configuration

Server config: `/etc/serverscreen/config.yaml`

```yaml
console_device: "/dev/vcsu1"   # Console buffer device
poll_hz: 20                    # Poll rate
unix_socket: "/run/serverscreen/serverscreen.sock"
tcp_port: 54321
log_level: "INFO"
```

Phone settings (in-app menu):
- Font size (sp)
- Color theme: Green / Amber / White on black
- Vibrate on bell (BEL character)

## How it works

### Console buffer (`/dev/vcsu1`)
The Linux kernel exports the visible console contents via `/dev/vcsuN` (Unicode) and `/dev/vcsaN` (ASCII+attributes). Format:
```
uint16 rows, cols, cursor_x, cursor_y
uint16 chars[rows * cols]  (UTF-16LE)
```
The daemon polls at 20 Hz, computes cell diffs, sends only changed cells.

### Binary protocol
- **FULL frame** (on connect/resize): all cells + cursor
- **DIFF frame** (periodic): changed cells + cursor
- **PING/PONG** (heartbeat): 10s interval

### Security
- **USB/ADB only** — no network exposure
- ADB RSA fingerprint approval = authorization
- Daemon runs as non-root `serverscreen` user
- Unix socket `/run/serverscreen/serverscreen.sock` mode 0660, group `serverscreen`
- TCP fallback binds only `127.0.0.1`

## Troubleshooting

### "Cannot mkdir '/home/serverscreen/.android'"
**Cause:** ADB needs a home directory for config/keys, but `serverscreen` user was created without one.

**Fix:**
```bash
cd server
sudo ./fix_adb_home.sh
# or
sudo ./quick_fix_adb.sh
serverscreen-adb-setup devices
```

Or manually:
```bash
sudo mkdir -p /home/serverscreen
sudo chown serverscreen:serverscreen /home/serverscreen
sudo chmod 750 /home/serverscreen
sudo -u serverscreen adb devices
```

### "No authorized devices"
```bash
serverscreen-adb-setup devices
# If unauthorized: approve dialog on phone
# If empty: check USB cable, USB debugging enabled
```

### Daemon not reading console
```bash
# Check user in tty group
groups serverscreen
# Should include: serverscreen tty

# Check vcsu1 readable
sudo -u serverscreen cat /dev/vcsu1 | xxd | head -20
```

### App shows black screen
- Check logcat: `adb logcat -s ConsoleService`
- Verify tunnel: `adb reverse --list`
- Check daemon logs: `journalctl -u serverscreen-daemon.service -f`

### Boot receiver not starting service
**Important**: `BOOT_COMPLETED` is only delivered after the app has been **launched manually at least once**. Open the app once after install, then it will auto-start on boot.

## Uninstall

Server:
```bash
cd server
sudo ./uninstall.sh
```

Phone: Uninstall "ServerScreen" app normally.

## Building release APK

```bash
cd android
./gradlew assembleRelease
# APK at: app/build/outputs/apk/release/app-release.apk
# Size: ~40 KB (minified with R8, resource shrinking enabled)
```

### Windows build notes

If building on Windows with limited RAM, the included `gradle.properties` uses:
```properties
org.gradle.jvmargs=-Xmx384m -XX:MaxMetaspaceSize=192m
org.gradle.daemon=false
```

This keeps memory usage under 1 GB. For faster builds with more RAM, increase to `-Xmx1024m`.

## License

MIT

## References

- Linux console buffer: `man 4 vcsa`, kernel source `drivers/tty/vt/vc_screen.c`
- ADB reverse: `adb help reverse`
- Android foreground services: developer.android.com/guide/components/foreground-services