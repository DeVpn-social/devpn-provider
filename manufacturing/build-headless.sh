#!/bin/bash
# ============================================================================
#   DeVpn Node (Headless) — Manufacturing SD Card Builder
#   Run on a fresh Raspberry Pi OS Lite image to produce the Headless variant.
#   NOT for customer use — factory/manufacturing only.
# ============================================================================
# ----------------------------------------------------------------------------
# v2.2 (May 9, 2026): Bumped agent 4.3.8 -> 4.4.0
# ----------------------------------------------------------------------------
set -e

VARIANT="headless"
AGENT_VERSION="4.4.0"
API_URL="https://api.devpn.org"
DEVPN_DIR="/opt/devpn"
CONFIG_DIR="/opt/dvpn-node"

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; CYAN='\033[0;36m'; NC='\033[0m'
log()  { echo -e "${GREEN}[MFG]${NC} $1"; }
warn() { echo -e "${YELLOW}[MFG]${NC} $1"; }
err()  { echo -e "${RED}[MFG]${NC} $1"; exit 1; }

echo -e "${CYAN}"
echo "══════════════════════════════════════════════════════════"
echo "  DeVpn Node (Headless) — Manufacturing Build"
echo "  Agent v${AGENT_VERSION}"
echo "══════════════════════════════════════════════════════════"
echo -e "${NC}"

[ "$(id -u)" -ne 0 ] && err "Must run as root"

# ── 1. System packages ─────────────────────────────────────────────
log "Installing system packages..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get upgrade -y -qq
apt-get install -y -qq \
    wireguard wireguard-tools \
    python3 python3-pip python3-venv python3-requests \
    curl jq miniupnpc iptables socat \
    speedtest-cli \
    > /dev/null 2>&1
log "Packages installed"

# ── 2. Create directories ──────────────────────────────────────────
mkdir -p "$DEVPN_DIR" "$CONFIG_DIR"
log "Directories created"

# ── 3. Download DeVpn provider agent v${AGENT_VERSION} ─────────────
log "Downloading DeVpn provider agent v${AGENT_VERSION}..."
curl -sSL "${API_URL}/static/dvpn-provider.py" -o "${DEVPN_DIR}/dvpn-provider.py"
chmod +x "${DEVPN_DIR}/dvpn-provider.py"

# Verify version
DOWNLOADED_VER=$(grep -m1 '^VERSION' "${DEVPN_DIR}/dvpn-provider.py" | grep -oP '"[^"]+"' | tr -d '"')
if [ "$DOWNLOADED_VER" != "$AGENT_VERSION" ]; then
    warn "Expected v${AGENT_VERSION}, got v${DOWNLOADED_VER}"
fi
log "Agent v${DOWNLOADED_VER} installed"

# ── 4. Create systemd service for agent ────────────────────────────
cat > /etc/systemd/system/devpn-agent.service << 'SVC'
[Unit]
Description=DeVpn Provider Agent
After=network-online.target wg-quick@wg0.service
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/bin/python3 /opt/devpn/dvpn-provider.py --agent
WorkingDirectory=/opt/devpn
Restart=always
RestartSec=10
Environment=PYTHONUNBUFFERED=1

[Install]
WantedBy=multi-user.target
SVC
systemctl daemon-reload
systemctl enable devpn-agent
log "Agent service created"

# ── 5. Install first-boot.sh ───────────────────────────────────────
log "Installing first-boot registration script..."
curl -sSL "${API_URL}/static/first-boot.sh" -o "${DEVPN_DIR}/first-boot.sh"
chmod +x "${DEVPN_DIR}/first-boot.sh"

# Patch device_type for this variant
sed -i "s/raspberry_pi_pro/raspberry_pi_headless/g" "${DEVPN_DIR}/first-boot.sh"

# Create first-boot systemd service (runs once)
cat > /etc/systemd/system/devpn-firstboot.service << 'FB'
[Unit]
Description=DeVpn First Boot Registration
After=network-online.target
Wants=network-online.target
Before=devpn-agent.service
ConditionPathExists=!/opt/devpn/.registered

[Service]
Type=oneshot
ExecStart=/bin/bash /opt/devpn/first-boot.sh
RemainAfterExit=yes
TimeoutStartSec=300

[Install]
WantedBy=multi-user.target
FB
systemctl daemon-reload
systemctl enable devpn-firstboot
log "First-boot service installed"

# ── 6. Disable IPv6 (persistent) ──────────────────────────────────
log "Disabling IPv6..."
cat > /etc/sysctl.d/99-devpn-ipv6.conf << 'IPV6'
# DeVpn — disable IPv6 for traffic verification
net.ipv6.conf.all.disable_ipv6=1
net.ipv6.conf.default.disable_ipv6=1
IPV6
sysctl -p /etc/sysctl.d/99-devpn-ipv6.conf > /dev/null 2>&1 || true
log "IPv6 disabled"

# ── 7. Enable IP forwarding (persistent) ──────────────────────────
cat > /etc/sysctl.d/99-devpn-forward.conf << 'FWD'
net.ipv4.ip_forward=1
FWD
sysctl -p /etc/sysctl.d/99-devpn-forward.conf > /dev/null 2>&1 || true
log "IP forwarding enabled"

# ── 8. Performance tuning ─────────────────────────────────────────
cat > /etc/sysctl.d/99-devpn-perf.conf << 'PERF'
net.core.rmem_max=26214400
net.core.wmem_max=26214400
net.core.rmem_default=1048576
net.core.wmem_default=1048576
net.ipv4.tcp_fastopen=3
net.ipv4.tcp_mtu_probing=1
PERF
sysctl -p /etc/sysctl.d/99-devpn-perf.conf > /dev/null 2>&1 || true

# Reduce GPU memory (headless — no display)
BOOT_CFG=""
if [ -f /boot/firmware/config.txt ]; then
    BOOT_CFG="/boot/firmware/config.txt"
elif [ -f /boot/config.txt ]; then
    BOOT_CFG="/boot/config.txt"
fi
if [ -n "$BOOT_CFG" ]; then
    grep -q "gpu_mem=" "$BOOT_CFG" || echo "gpu_mem=16" >> "$BOOT_CFG"
fi

# Disable Bluetooth (not needed)
systemctl disable bluetooth 2>/dev/null || true
log "System tuned"

# ── 9. UPnP tools ready ───────────────────────────────────────────
log "UPnP tools ready (miniupnpc installed)"

# ── 10. Install convenience commands ──────────────────────────────
cat > /usr/local/bin/dvpn-status << 'CMD'
#!/bin/bash
echo ""
echo "  ===== DeVpn Node (Headless) ====="
echo "  Device:     $(cat /proc/device-tree/model 2>/dev/null | tr '\0' ' ')"
echo "  Provider:   $(cat /opt/devpn/config.json 2>/dev/null | python3 -c 'import sys,json;print(json.load(sys.stdin).get("provider_id","not registered"))' 2>/dev/null || echo 'not registered')"
echo "  Agent:      $(systemctl is-active devpn-agent 2>/dev/null || echo 'unknown')"
echo "  WireGuard:  $(wg show wg0 2>/dev/null | head -1 || echo 'Not running')"
echo "  Peers:      $(wg show wg0 peers 2>/dev/null | wc -l) connected"
echo "  Public IP:  $(curl -s4 --max-time 5 ifconfig.me 2>/dev/null || echo 'Unknown')"
echo "  Uptime:     $(uptime -p)"
echo "  CPU Temp:   $(cat /sys/class/thermal/thermal_zone0/temp 2>/dev/null | awk '{printf "%.1f C", $1/1000}')"
echo "  RAM:        $(free -m | awk '/^Mem:/{printf "%dMB/%dMB", $3, $2}')"
echo ""
CMD
chmod +x /usr/local/bin/dvpn-status

cat > /usr/local/bin/dvpn-logs << 'CMD'
#!/bin/bash
journalctl -u devpn-agent -f --no-hostname
CMD
chmod +x /usr/local/bin/dvpn-logs
log "Convenience commands installed"

# ── 11. Write variant marker ─────────────────────────────────
# NOTE: Claim codes are NOT generated here. This is a MASTER image.
# Claim codes are written per-unit by flash_and_provision.bat after cloning.
echo "$VARIANT" > "${DEVPN_DIR}/variant"
echo "$AGENT_VERSION" > "${DEVPN_DIR}/agent-version"
log "Variant: $VARIANT (master image — no claim code)"


# ── 12. Clean up ──────────────────────────────────────────────────

# ── Install network persistence service (static IP + UPnP on boot) ─
log "Installing network persistence service..."
curl -sSL "${API_URL}/static/devpn-static-ip.sh" -o "${DEVPN_DIR}/devpn-static-ip.sh"
chmod +x "${DEVPN_DIR}/devpn-static-ip.sh"

cat > /etc/systemd/system/devpn-network-persist.service << 'NPSVC'
[Unit]
Description=DeVpn Network Persistence (Static IP + UPnP)
After=network-online.target
Wants=network-online.target
Before=devpn-agent.service wg-quick@wg0.service

[Service]
Type=oneshot
ExecStart=/bin/bash /opt/devpn/devpn-static-ip.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
NPSVC
systemctl daemon-reload
systemctl enable devpn-network-persist
log "Network persistence service installed (static IP + UPnP re-forward on every boot)"

log "Cleaning up for imaging..."
apt-get clean
apt-get autoremove -y -qq > /dev/null 2>&1
rm -rf /var/cache/apt/archives/*.deb
rm -rf /var/lib/apt/lists/*
rm -rf /tmp/* /var/tmp/*
rm -f /var/log/*.log /var/log/*.gz /var/log/*.[0-9]
journalctl --vacuum-size=1M > /dev/null 2>&1 || true
rm -f /root/.bash_history /home/*/.bash_history
history -c 2>/dev/null || true
log "Cleanup complete"

# ── Done ──────────────────────────────────────────────────────────
echo ""
echo -e "${CYAN}══════════════════════════════════════════════════════════${NC}"
echo -e "${GREEN}  BUILD COMPLETE — DeVpn Node (Headless)${NC}"
echo -e "${CYAN}══════════════════════════════════════════════════════════${NC}"
echo ""
echo -e "  Variant:      ${CYAN}Headless${NC}"
echo -e "  Agent:        v${AGENT_VERSION}"
echo -e "  Image:        ${YELLOW}MASTER (no claim code)${NC}"
echo ""
echo "  Claim codes are generated per-unit by flash_and_provision.bat"
echo "  after cloning this master image to individual SD cards."
echo ""
echo ""
echo "  Customer flow:"
echo "    1. Plug in node"
echo "    2. First boot auto-registers with DeVpn"
echo "    3. Customer visits devpn.org/claim"
echo "    4. Enters claim code (from box label) → node links to account"
echo ""
echo -e "${CYAN}══════════════════════════════════════════════════════════${NC}"
