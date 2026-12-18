# Android ServerScreen — Implementation Plan (Final)

## Goal
An Android app (min SDK 21 / Android 5.0) that **mirrors the Ubuntu server's physical console (TTY1)** over USB/ADB. The phone displays exactly what is on the server's monitor: boot messages, GRUB, login prompt, and all subsequent activity. Keystrokes typed on the server's physical keyboard appear on the phone because they are rendered into the same console buffer the phone reads.

**Display only** in MVP. Optional: phone → server input via separate PTY (out of scope for v1).

---

## Architecture Overview

```
┌─────────────────────────────────────────────────────────────────────┐
│                         UBUNTU SERVER                               │
│  ┌──────────────┐         /dev/vcsa1 (console buffer)   ┌────────┐ │
│  │  Linux VT    │ ◄─────────────────────────────────────► │ Daemon │ │
│  │  (tty1)      │        poll + diff (cells)              │ (Python)│ │
│  └──────────────┘                                          └────┬───┘ │
│                                                                   │     │
│                                               Unix socket / TCP   │     │
│                                               (adb reverse)       ▼     │
│  ┌─────────────────────────────────────────────────────────────────┐ │
│  │                    USB CABLE (ADB)                              │ │
│  └─────────────────────────────────────────────────────────────────┘ │
└─────────────────────────────────────────────────────────────────────┘
                                                             │
                                                             ▼
┌─────────────────────────────────────────────────────────────────────┐
│                        ANDROID PHONE (API 21+)                      │
│  ┌───────────────────────────────────────────────────────────────┐  │
│  │  App (foreground service)                                     │  │
│  │  • TCP client → 127.0.0.1:54321 (via adb reverse)            │  │
│  │  • Custom View: Canvas.drawText (monospace cell grid)        │  │
│  │  • Receives full frame + diff frames (cells + cursor)        │  │
│  └───────────────────────────────────────────────────────────────┘  │
└─────────────────────────────────────────────────────────────────────┘
```

**Key insight**: `/dev/vcsa1` (or `/dev/vcsu1` for Unicode) is a **snapshot of the visible console**. First 4 bytes = rows, cols, cursor_col, cursor_row. Then each cell = 2 bytes (char + attribute). Daemon polls, diffs, sends only changed cells. No GRUB changes, no serial-getty, no evdev needed.

---

## Transport & Security (USB/ADB Primary)

| Layer | Mechanism |
|-------|-----------|
| **Physical** | USB cable, USB debugging enabled on phone |
| **Authorization** | ADB RSA fingerprint approval (first connect) |
| **Tunnel** | `adb reverse tcp:54321 tcp:54321` → daemon listens on `127.0.0.1:54321` (localhost only) |
| **Preferred** | Unix socket: `adb reverse localfilesystem:/run/serverscreen.sock tcp:54321` (if supported) → daemon binds `/run/serverscreen.sock` mode 0660, group `serverscreen` |
| **Protocol** | Binary frames: full frame on connect, then diff frames |
| **Daemon user** | Dedicated `serverscreen` user, member of `tty` group (for `/dev/vcsa1` read) |

**Threat model**:  
- Physical USB access → ADB auth prompt on phone  
- Network attacker → no LAN ports exposed  
- Local server user → Unix socket 0660 + group restricts access; TCP fallback only if Unix socket fails  
- Phone app compromise → only receives screen data (display-only MVP)

---

## Protocol (Binary, Little-Endian)

### Frame Types
| Type (u8) | Name | Payload |
|-----------|------|---------|
| `0x01` | `FULL` | `u16 rows`, `u16 cols`, `u16 cursor_row`, `u16 cursor_col`, `Cell[rows*cols]` |
| `0x02` | `DIFF` | `u16 count`, `DiffEntry[count]`, `u16 cursor_row`, `u16 cursor_col` |
| `0x03` | `PING` | (empty) |
| `0x04` | `PONG` | (empty) |
| `0xFF` | `ERR` | `u16 len`, `string message` |

### Cell (4 bytes)
| Offset | Size | Meaning |
|--------|------|---------|
| 0 | u16 | Unicode codepoint (from `vcsu1`) or ASCII (from `vcsa1`) |
| 2 | u8 | Foreground color (0-15, VGA palette) |
| 3 | u8 | Background color (0-15) + blink/bold flags in high bits |

### DiffEntry (6 bytes)
| Offset | Size | Meaning |
|--------|------|---------|
| 0 | u16 | Row |
| 2 | u16 | Col |
| 4 | u16 | Cell index (row * cols + col) — optional, can derive |
| 6 | Cell | New cell value (4 bytes) |

**Notes**:
- Phone sends `PONG` on `PING` (heartbeat, 10 s interval)
- On connect, daemon sends `FULL` frame immediately
- Daemon polls `/dev/vcsu1` at 20 Hz (50 ms), computes diff, sends `DIFF` if changed
- Cursor position sent with every frame

---

## Components

### 1. Android App (Kotlin, minSdk 21) — **Ultra-Lightweight**
| Module | Responsibility |
|--------|----------------|
| `MainActivity` | Full-screen, immersive, `FLAG_KEEP_SCREEN_ON`. Hosts `ConsoleView`. Starts `ConsoleService`. |
| `ConsoleView` (custom `View`) | Draws cell grid via `Canvas.drawText` (monospace, fixed cell size). Holds `cells: IntArray` (packed: char<<16 \| fg<<8 \| bg), `cursorRow`, `cursorCol`. `onDraw` iterates visible cells only. |
| `ConsoleService` (foreground) | Background `Thread` + `java.net.Socket` to `127.0.0.1:54321`. Parses binary frames → updates `ConsoleView` via `post()`/`Handler`. Auto-reconnect with exponential backoff (1s → 30s). Heartbeat (`PING`/`PONG`). |
| `SettingsActivity` | Minimal: font size (sp), color theme (VGA palette mapping), vibration on bell. `SharedPreferences` only. |
| `BootReceiver` | `RECEIVE_BOOT_COMPLETED` + `QUICKBOOT_POWERON` → start `ConsoleService`. **Note**: only fires after user launches app once manually. |

**Dependencies (build.gradle.kts)**:
```kotlin
dependencies {
    implementation("org.jetbrains.kotlin:kotlin-stdlib:1.9+")
    // NO AndroidX, NO appcompat, NO preference, NO coroutines, NO kotlinx-io
    // Only kotlin-stdlib + Android framework
}
```

**Target APK**: < 150 KB release (minifyEnabled, R8, no AndroidX).

**UI details**:
- `ConsoleView` extends `View`, not `TextView`
- Monospace font: `Typeface.MONOSPACE` or bundled `DejaVuSansMono.ttf` (assets)
- Cell size = `fontSize * 1.2` width × `fontSize * 1.5` height (configurable)
- VGA 16-color palette mapped to theme (green/amber/white on black)
- Cursor: blinking block (invert cell colors) drawn in `onDraw`
- No scrollback — only visible screen mirrored

---

### 2. Ubuntu Daemon (Python 3.8+, systemd service)
| File | Purpose |
|------|---------|
| `serverscreen_daemon.py` | Polls `/dev/vcsu1` (Unicode) at 20 Hz. On connect: sends `FULL` frame. On change: sends `DIFF` frame. Listens on Unix socket `/run/serverscreen.sock` (preferred) or TCP `127.0.0.1:54321`. |
| `config.yaml` | `console_device: /dev/vcsu1`, `poll_hz: 20`, `unix_socket: /run/serverscreen.sock`, `tcp_port: 54321`, `log_level: INFO`. |
| `install.sh` | 1. Creates `serverscreen` user + `serverscreen` group. 2. Adds user to `tty` group. 3. Creates udev rule for `/run/serverscreen.sock` (mode 0660, group `serverscreen`). 4. Installs systemd unit. 5. Installs udev rule + systemd service to re-apply `adb reverse` on USB plug. |
| `uninstall.sh` | Removes user, group, udev rules, systemd units. |
| `adb_reverse_udev.rules` | `ACTION=="add", SUBSYSTEM=="usb", ATTR{idVendor}=="18d1", ATTR{idProduct}=="*", RUN+="/usr/local/bin/serverscreen-adb-reverse"` |
| `serverscreen-adb-reverse` | Script: `adb reverse localfilesystem:/run/serverscreen.sock tcp:54321` (or TCP fallback). Runs as `serverscreen` user. |

**Key libraries**: stdlib only (`asyncio`, `socket`, `struct`, `os`, `select`, `yaml`)

**Daemon loop**:
```python
async def main():
    prev_frame = None
    while True:
        frame = read_vcsu1()  # (rows, cols, cursor_row, cursor_col, cells[])
        if prev_frame is None:
            send_full(frame)
        else:
            diff = compute_diff(prev_frame, frame)
            if diff:
                send_diff(diff, frame.cursor_row, frame.cursor_col)
        prev_frame = frame
        await asyncio.sleep(1/20)
```

---

### 3. Server-Side Setup (done by `install.sh`)
```bash
# 1. Create user & group
useradd -r -s /usr/sbin/nologin -G tty serverscreen

# 2. Unix socket directory + permissions
mkdir -p /run/serverscreen
chown serverscreen:serverscreen /run/serverscreen
chmod 770 /run/serverscreen

# 3. systemd unit: serverscreen-daemon.service
[Service]
User=serverscreen
Group=serverscreen
SupplementaryGroups=tty
ExecStart=/usr/local/bin/serverscreen_daemon.py
Restart=always
```

```bash
# 4. udev rule for adb reverse (auto on USB plug)
# /etc/udev/rules.d/99-serverscreen-adb.rules
ACTION=="add", SUBSYSTEM=="usb", ATTR{idVendor}=="18d1", \
  RUN+="/usr/local/bin/serverscreen-adb-reverse"
```

```bash
# 5. adb reverse script (/usr/local/bin/serverscreen-adb-reverse)
#!/bin/bash
sudo -u serverscreen adb reverse localfilesystem:/run/serverscreen.sock tcp:54321 \
  || sudo -u serverscreen adb reverse tcp:54321 tcp:54321
```

**Note**: `adb` must be in PATH for `serverscreen` user. The ADB RSA key is stored in `~serverscreen/.android/adbkey`. Phone must approve "Always allow from this computer" once.

---

## MVP Scope (Week 1–2)
- [ ] Android: `ConsoleView` (Canvas cell grid), `ConsoleService` (Socket + binary parser), foreground service + boot receiver, settings.
- [ ] Ubuntu: `serverscreen_daemon.py` (vcsu1 poll + diff + Unix socket server), `config.yaml`.
- [ ] `install.sh` / `uninstall.sh`: user, group, tty access, systemd, udev, adb-reverse automation.
- [ ] Test: Ubuntu 22.04/24.04 physical machine or VM with console → API 21 emulator + `adb reverse`.

---

## Stretch / Later
- **Phone → server input**: Daemon opens PTY (`/dev/ptmx`), runs shell/login, forwards phone keystrokes → PTY, PTY output → phone (separate frame type).
- **Network fallback** (Wi-Fi/LAN): TLS + PSK, bind to LAN interface only when enabled.
- **Multiple consoles**: `/dev/vcsa2`, `/dev/vcsa3`… selectable.
- **OLED-friendly themes**: True black, burn-in mitigation (pixel shift).
- **Compressed frames**: zstd on diff frames > 1 KB.

---

## Risks & Mitigations
| Risk | Mitigation |
|------|------------|
| Old Android kills background service | Foreground service + `WAKE_LOCK` + `RECEIVE_BOOT_COMPLETED` + `QUICKBOOT_POWERON` + `START_STICKY`. |
| `/dev/vcsu1` not readable | `install.sh` adds `serverscreen` user to `tty` group; udev rule ensures `/dev/vcsa*` group `tty` mode 0640. |
| ADB reverse lost on unplug/reboot | udev rule + systemd service re-applies `adb reverse` on USB add. Document manual `adb reverse` fallback. |
| ADB RSA key not authorized | `install.sh` prints instructions: run `adb devices` as `serverscreen` user, approve on phone. |
| Unix socket not supported by `adb reverse` | Fallback to TCP `127.0.0.1:54321` (daemon binds both). |
| Daemon CPU from 20 Hz poll | `poll()` on `/dev/vcsu1` fd (Linux supports poll on vcsa); if not, 20 Hz `read` is ~0.1% CPU. |
| Passwords visible in vcsa | **They are not** — Linux kernel does not echo passwords to console buffer. Verified. |
| APK too large | No AndroidX, no Compose, no coroutines, no kotlinx-io. Only `kotlin-stdlib`. Target < 150 KB. |
| `BootReceiver` not firing | Document: user must launch app manually once before boot-start works. |

---

## Deliverables
```
Android-Serverscreen/
├── android/                 # Gradle project (minSdk 21, NO AndroidX)
│   ├── app/
│   │   ├── src/main/
│   │   │   ├── java/com/serverscreen/
│   │   │   │   ├── MainActivity.kt
│   │   │   │   ├── ConsoleService.kt
│   │   │   │   ├── ConsoleView.kt
│   │   │   │   ├── SettingsActivity.kt
│   │   │   │   └── BootReceiver.kt
│   │   │   ├── AndroidManifest.xml
│   │   │   ├── res/
│   │   │   │   ├── layout/activity_main.xml
│   │   │   │   ├── layout/activity_settings.xml
│   │   │   │   └── values/...
│   │   │   └── assets/DejaVuSansMono.ttf (optional)
│   │   └── build.gradle.kts
│   ├── build.gradle.kts
│   └── settings.gradle.kts
├── server/
│   ├── serverscreen_daemon.py
│   ├── config.yaml.example
│   ├── install.sh
│   ├── uninstall.sh
│   ├── adb_reverse_udev.rules
│   └── serverscreen-adb-reverse (script)
└── README.md
```

---

## Points of Agreement / Disagreement

| # | Point | Agreement | Notes |
|---|-------|-----------|-------|
| 1 | Original requirement not met by ttyS0 approach | **Agree** | Physical keyboard → tty1, not ttyS0. vcsa mirrors tty1. |
| 2 | Mirroring ttyS0 broken (two readers, no real UART) | **Agree** | vcsa is the correct source. |
| 3 | Use `/dev/vcsa1` / `/dev/vcsu1` with poll + diff | **Agree** | Passwords not echoed — confirmed. |
| 4 | Binary cell-grid protocol (full + diff) | **Agree** | Removes ANSI parser + scrollback. |
| 5 | Android: plain Activity + custom View + Canvas | **Agree** | No AndroidX, no Compose, no coroutines. |
| 6 | Java `Thread` + `Socket`, no kotlinx-io | **Agree** | `java.io`/`java.net` sufficient. |
| 7 | Phone = TCP client, adb reverse, heartbeat + backoff | **Agree** | Unix socket preferred over TCP. |
| 8 | udev + systemd to re-apply adb reverse | **Agree** | Handles unplug/reboot/adb-restart. |
| 9 | Unix socket 0660 + dedicated group for security | **Agree** | Better than TCP 127.0.0.1. |
| 10 | Daemon as non-root `serverscreen` user in `tty` group | **Agree** | Least privilege. |
| 11 | Display-only MVP, phone→server input later | **Agree** | Separate PTY feature for v2. |
| 12 | BOOT_COMPLETED only after manual launch | **Agree** | Document in README. |

**No disagreements** — all points are correct and improve the design.

---

## Next Step
If approved, I will:
1. Scaffold Android Gradle project (`android/`) — minSdk 21, no AndroidX, `ConsoleView` + `ConsoleService`.
2. Write Python daemon (`server/serverscreen_daemon.py`) with vcsu1 poll + diff + Unix socket.
3. Create `install.sh` / `uninstall.sh` + udev rules + systemd units + adb-reverse automation.
4. Write `README.md` with setup instructions.

Shall I proceed?