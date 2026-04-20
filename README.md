# WiFi Failover for SBC (Orange Pi 5 / Raspberry Pi)

Automatic WiFi mode switching for single-board computers with NetworkManager:

- **AP mode** (hotspot) — when ethernet has internet
- **Client mode** (connects to phone hotspot) — when ethernet loses internet
- **Tailscale** stays reachable through the phone when wired internet is down
- **Auto-recovery** from stuck Broadcom BCM/DHD WiFi driver — no manual reboot needed

```
Ethernet OK  →  SBC runs its own WiFi hotspot (AP mode)
                └── your devices connect to it as usual

Ethernet down → SBC connects to your phone hotspot (client mode)
                └── Tailscale stays up → remote SSH access preserved
```

## Hardware tested on

- **Orange Pi 5** (Rockchip RK3588, Broadcom BCM WiFi, `bcmdhd` kernel module)

Should work on any SBC running Ubuntu/Debian with:
- NetworkManager
- A single WiFi interface (`wlan0`)
- Broadcom BCM WiFi (`bcmdhd`) or compatible

## How it works

Two complementary components handle failover:

### 1. NM Dispatcher (`99-wifi-switch`)
Reacts **instantly** to NM interface events (`connectivity-change`, `up`, `down`).
- Ethernet goes `full` → switch to AP hotspot immediately
- Ethernet goes `none` (cable pulled) → stop AP, wait for NM to auto-connect to fallback WiFi

### 2. Ping Watchdog (`net-watchdog.sh` + systemd timer)
Runs every **15 seconds** to handle slow cases the dispatcher can't see:
- Router blocks internet (cable still connected, NM shows `limited`) → ping detects it
- AP hotspot anomalously occupies `wlan0` in client mode → forces it down
- `wlan0` stuck in `connecting` state for 2.5 min → reloads `bcmdhd` kernel module automatically

### Race condition protection
- `flock` mutex prevents two watchdog instances from running concurrently
- Double-ping with 5s gap before switching — protects against single packet loss false positives
- Dispatcher re-checks state file before acting (watchdog may have already switched)

### Broadcom DHD driver auto-recovery
The `bcmdhd` driver on Rockchip SBCs can freeze after repeated AP↔client switches.
Symptoms: `wlan0` stuck in `connecting` state, `scanning → associating → disconnected` loop.
The watchdog detects this and runs `rmmod bcmdhd && modprobe bcmdhd` — no reboot needed.
SSH over ethernet survives the brief NetworkManager restart.

## Prerequisites

```bash
# NetworkManager must be managing WiFi
nmcli general status

# Two NM connection profiles required:
nmcli con show   # should list your AP hotspot and fallback WiFi connections

# Tailscale (optional, for remote access)
tailscale status
```

## Installation

```bash
git clone https://github.com/MikeVances/pi5-wifi-failover
cd pi5-wifi-failover
sudo bash install.sh
```

Then edit the **CONFIGURATION** block at the top of both scripts:

```bash
sudo nano /usr/local/bin/net-watchdog.sh
sudo nano /etc/NetworkManager/dispatcher.d/99-wifi-switch
```

Key variables:

| Variable | Default | Description |
|----------|---------|-------------|
| `ETH_IFACE` | `end1` | Ethernet interface (`ip link show`) |
| `WIFI_IFACE` | `wlan0` | WiFi interface |
| `AP_CONNECTION` | `pi5-hotspot` | NM connection name for your AP hotspot |
| `FALLBACK_CONNECTION` | `MikePhone` | NM connection name for fallback WiFi |
| `ETH_NM_CONNECTION` | `Wired connection 1` | NM connection name for ethernet |
| `PING_HOST1` | `ya.ru` | Primary internet check target |
| `PING_HOST2` | `77.88.8.8` | Secondary check target (Yandex DNS) |
| `STUCK_THRESHOLD` | `10` | Driver reload after N stuck iterations (×15s) |

## NM connection setup

Your AP hotspot profile must have autoconnect disabled (watchdog controls it):
```bash
nmcli con mod "your-hotspot" connection.autoconnect no
nmcli con mod "your-hotspot" connection.autoconnect-priority 0
```

Your fallback WiFi must have autoconnect enabled with unlimited retries:
```bash
nmcli con mod "your-fallback" connection.autoconnect yes
nmcli con mod "your-fallback" connection.autoconnect-retries 0   # 0 = unlimited
nmcli con mod "your-fallback" connection.autoconnect-priority 100
```

## Monitoring

```bash
# Live log
tail -f /var/log/wifi-failover.log

# Current mode
cat /var/tmp/wifi-failover-mode

# Timer status
systemctl status net-watchdog.timer

# Active connections
nmcli con show --active
```

## iPhone hotspot note

iOS Personal Hotspot auto-disables ~90 seconds after the last client disconnects.

In production this is not an issue: you turn hotspot on when internet fails, the SBC connects within 15–30s, and stays connected as long as you need it.

During development/testing: keep the hotspot on before triggering failover so the SBC has the full 90s window to connect.

## Tailscale flags

If you use non-default Tailscale flags (e.g. `--accept-routes`), update both scripts:
```bash
# In net-watchdog.sh and 99-wifi-switch, change:
tailscale up
# to:
tailscale up --accept-routes   # or whatever flags you use
```

## File overview

```
scripts/
  net-watchdog.sh      — ping watchdog (runs every 15s via systemd timer)
  99-wifi-switch       — NM dispatcher (runs instantly on interface events)
systemd/
  net-watchdog.service — oneshot service wrapping the watchdog script
  net-watchdog.timer   — fires every 15s, waits 90s after boot
install.sh             — copies files and enables the timer
```

## License

MIT
