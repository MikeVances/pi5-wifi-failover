#!/bin/bash
# =============================================================================
# net-watchdog.sh — WiFi Failover Watchdog for NetworkManager
# =============================================================================
# Runs every 15 seconds via systemd timer.
# In AP mode:  pings internet through ethernet; switches to client if it fails.
# In client:   pings ethernet; switches back to AP when internet returns.
#              Detects stuck Broadcom DHD driver and reloads it automatically.
#
# Designed for Orange Pi 5 (Rockchip + Broadcom BCM WiFi) but works on any
# Linux SBC with NetworkManager and a single WiFi interface.
# =============================================================================

# --- CONFIGURATION -----------------------------------------------------------
ETH_IFACE="end1"                    # Ethernet interface name
WIFI_IFACE="wlan0"                  # WiFi interface name
AP_CONNECTION="pi5-hotspot"         # NM connection name for AP (hotspot) mode
FALLBACK_CONNECTION="MikePhone"     # NM connection name for client (fallback) mode
ETH_NM_CONNECTION="Wired connection 1"  # NM connection name for ethernet

# Ping targets: at least ONE must respond for internet to be considered up.
# Using two independent hosts prevents false negatives from a single host outage.
PING_HOST1="ya.ru"                  # Primary   (resolves via DNS — catches DNS failures too)
PING_HOST2="77.88.8.8"             # Secondary (Yandex DNS, fixed IP — works when DNS is down)

# How many consecutive "wlan0 stuck in connecting" iterations before driver reload.
# Each iteration = timer interval (15s). Default: 10 × 15s = 2.5 minutes.
STUCK_THRESHOLD=10
# -----------------------------------------------------------------------------

STATE_FILE="/var/tmp/wifi-failover-mode"   # Persists current mode: "ap" or "client"
LOCK="/var/tmp/wifi-failover.lock"          # flock mutex — prevents concurrent runs
LOG="/var/log/wifi-failover.log"
STUCK_FILE="/var/tmp/wifi-failover-stuck"   # Consecutive stuck-driver counter

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') [watchdog] $1" >> "$LOG"; }

# Returns 0 (success) if at least one ping host responds on the given interface.
check_inet() {
    local iface=$1
    ping -c 1 -W 2 -I "$iface" "$PING_HOST1" > /dev/null 2>&1 || \
    ping -c 1 -W 2 -I "$iface" "$PING_HOST2" > /dev/null 2>&1
}

# Reloads the WiFi kernel module to recover from a stuck Broadcom DHD driver.
# Safe to call while SSH is active on the ethernet interface —
# a brief NM restart does not tear down existing TCP sessions on other interfaces.
reload_wifi_driver() {
    log "=== DRIVER RELOAD: WiFi chip stuck, reloading bcmdhd ==="
    systemctl stop NetworkManager
    sleep 1
    rmmod bcmdhd 2>/dev/null || true
    sleep 2
    modprobe bcmdhd
    sleep 3
    systemctl start NetworkManager
    sleep 4
    # Re-enable autoconnect in case NM blocked it during previous failures
    nmcli con mod "$FALLBACK_CONNECTION" connection.autoconnect yes 2>/dev/null
    log "=== DRIVER RELOAD complete, NM restarted ==="
}

# --- MUTEX -------------------------------------------------------------------
# Only one instance of this watchdog may run at a time.
# If the timer fires while a previous run is still in progress, exit immediately.
exec 200>"$LOCK"
flock -n 200 || exit 0

CURRENT_MODE=$(cat "$STATE_FILE" 2>/dev/null)

# =============================================================================
# AP MODE: ethernet is the primary internet source
# =============================================================================
if [ "$CURRENT_MODE" = "ap" ]; then
    echo 0 > "$STUCK_FILE" 2>/dev/null   # Not in client mode — reset stuck counter

    if ! check_inet "$ETH_IFACE"; then
        # First ping failed — wait 5s and check again to avoid false positives
        # (a single dropped packet should not trigger a failover)
        sleep 5

        # Re-read state: the NM dispatcher may have already switched to client
        CURRENT_MODE=$(cat "$STATE_FILE" 2>/dev/null)
        if [ "$CURRENT_MODE" = "client" ]; then
            log "Dispatcher already switched to client — checking Tailscale"
            tailscale up --accept-routes 2>/dev/null
            exit 0
        fi

        if ! check_inet "$ETH_IFACE"; then
            log "Ping FAILED (2/2) — switching to fallback WiFi"
            echo 0 > "$STUCK_FILE" 2>/dev/null
            echo "client" > "$STATE_FILE"

            # Lower ethernet route priority so traffic flows through WiFi fallback
            nmcli con mod "$ETH_NM_CONNECTION" ipv4.route-metric 700
            nmcli con down "$AP_CONNECTION" 2>/dev/null

            # Unblock fallback connection (NM may have blocked it after previous failures)
            nmcli con mod "$FALLBACK_CONNECTION" connection.autoconnect yes 2>/dev/null

            # Poll for NM auto-connect (up to 90 seconds)
            for i in $(seq 1 18); do
                sleep 5
                STATE=$(nmcli -t -f NAME,STATE con show --active 2>/dev/null \
                        | grep "^${FALLBACK_CONNECTION}:" | cut -d: -f2)
                if [ "$STATE" = "activated" ]; then
                    log "Fallback WiFi connected (attempt $i)"
                    echo 0 > "$STUCK_FILE" 2>/dev/null
                    sleep 3
                    tailscale up --accept-routes
                    log "Tailscale up"
                    exit 0
                fi
            done
            log "Fallback WiFi did not connect within 90s — enable hotspot on phone?"
        else
            log "Ping: first attempt failed, second OK — packet loss, ignoring"
        fi
    fi

# =============================================================================
# CLIENT MODE: using fallback WiFi (e.g. iPhone hotspot)
# =============================================================================
else
    # Guard: AP hotspot must NOT be running while in client mode —
    # it would occupy wlan0 and prevent the fallback connection from associating.
    AP_RUNNING=$(nmcli -t -f NAME,STATE con show --active 2>/dev/null \
                 | grep "^${AP_CONNECTION}:" | cut -d: -f2)
    if [ "$AP_RUNNING" = "activated" ]; then
        log "WARN: AP hotspot is running in client mode — forcing it down"
        nmcli con down "$AP_CONNECTION" 2>/dev/null
        nmcli con mod "$FALLBACK_CONNECTION" connection.autoconnect yes 2>/dev/null
        sleep 2
    fi

    if check_inet "$ETH_IFACE"; then
        # Ethernet internet is back — return to AP mode
        log "Ethernet ping OK — switching back to AP mode"
        echo 0 > "$STUCK_FILE" 2>/dev/null
        echo "ap" > "$STATE_FILE"
        nmcli con mod "$ETH_NM_CONNECTION" ipv4.route-metric 100
        nmcli con down "$FALLBACK_CONNECTION" 2>/dev/null
        sleep 2
        nmcli con up "$AP_CONNECTION"
        log "AP mode activated"
    else
        MIKE_STATE=$(nmcli -t -f NAME,STATE con show --active 2>/dev/null \
                     | grep "^${FALLBACK_CONNECTION}:" | cut -d: -f2)

        if [ "$MIKE_STATE" = "activated" ]; then
            # Fallback WiFi is up — make sure Tailscale is running
            echo 0 > "$STUCK_FILE" 2>/dev/null
            if ! tailscale status 2>/dev/null | grep -q "^100\."; then
                log "Fallback WiFi active, Tailscale down — bringing up"
                tailscale up --accept-routes
            fi
        else
            # Fallback WiFi not connected — check whether the driver is stuck
            WLAN_STATE=$(nmcli -t -f DEVICE,STATE dev 2>/dev/null \
                         | grep "^${WIFI_IFACE}:" | cut -d: -f2)

            if [[ "$WLAN_STATE" == *connecting* ]]; then
                # wlan0 is stuck in "connecting" — characteristic of a frozen
                # Broadcom DHD driver after repeated AP/client mode switches.
                # "disconnected" is normal (hotspot SSID simply not visible yet).
                stuck=$(cat "$STUCK_FILE" 2>/dev/null || echo 0)
                stuck=$((stuck + 1))
                echo "$stuck" > "$STUCK_FILE"

                if [ "$stuck" -ge "$STUCK_THRESHOLD" ]; then
                    log "WARN: wlan0 stuck in 'connecting' for ${stuck} iterations — reloading driver"
                    echo 0 > "$STUCK_FILE"
                    reload_wifi_driver
                fi
            else
                # Clean disconnected state — hotspot just not available yet
                echo 0 > "$STUCK_FILE" 2>/dev/null
            fi
        fi
    fi
fi
