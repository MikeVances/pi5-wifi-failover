#!/bin/bash
# =============================================================================
# install.sh — WiFi Failover installer
# =============================================================================
# Run as root: sudo bash install.sh
# =============================================================================

set -e

if [ "$EUID" -ne 0 ]; then
    echo "Run as root: sudo bash install.sh"
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "Installing WiFi failover scripts..."

# Watchdog
install -m 755 "$SCRIPT_DIR/scripts/net-watchdog.sh" /usr/local/bin/net-watchdog.sh

# NM dispatcher
install -m 755 "$SCRIPT_DIR/scripts/99-wifi-switch" /etc/NetworkManager/dispatcher.d/99-wifi-switch

# systemd units
install -m 644 "$SCRIPT_DIR/systemd/net-watchdog.service" /etc/systemd/system/net-watchdog.service
install -m 644 "$SCRIPT_DIR/systemd/net-watchdog.timer"   /etc/systemd/system/net-watchdog.timer

# Enable and start timer
systemctl daemon-reload
systemctl enable net-watchdog.timer
systemctl restart net-watchdog.timer

echo ""
echo "Done. Edit the CONFIGURATION section in:"
echo "  /usr/local/bin/net-watchdog.sh"
echo "  /etc/NetworkManager/dispatcher.d/99-wifi-switch"
echo ""
echo "Key settings to adjust:"
echo "  ETH_IFACE            — your ethernet interface (ip link show)"
echo "  AP_CONNECTION        — NM connection name for your hotspot"
echo "  FALLBACK_CONNECTION  — NM connection name for your fallback WiFi"
echo "  ETH_NM_CONNECTION    — NM connection name for your wired ethernet"
echo "  PING_HOST1/2         — internet reachability check targets"
echo ""
echo "Check logs: tail -f /var/log/wifi-failover.log"
