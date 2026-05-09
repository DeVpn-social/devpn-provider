#!/bin/bash
# DeVpn Provider - Pro Variant Build Script
# v2.3 - Pi 5 + 3.5" SPI ILI9486 + agent v4.4.0 (self-contained dashboard + touch rotation)
# Build: May 2026
#
# Changes from v2.2:
# - Adds X11 touchscreen rotation matrix (matches dtoverlay rotate=270)
# - Touch input now correctly aligned with rotated display (Update Now button etc.)
#
# Changes from v2.1:
# - Bakes in agent v4.4.0 (no heartbeat-triggered dashboard fetch)
# - Validates agent VERSION matches expected (fails build if mismatched)
# - Validates dashboard.html is clean kiosk content (fails build if contaminated)
# - Final image is fully self-contained: boot UI works without server contact

set -e

AGENT_VERSION="4.4.0"
API_URL="https://api.devpn.org"
LOG="/var/log/devpn-build.log"

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | sudo tee -a "$LOG"
}

log "================================================="
log "  DeVpn Pro v2.3 Build - Starting"
log "  Agent:   v${AGENT_VERSION} (self-contained dashboard)"
log "  Display: 3.5\" SPI ILI9486 (tft35a)"
log "================================================="

# Section 1: Base packages
log "Section 1: Base packages"
sudo apt-get update -qq
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    wireguard socat miniupnpc curl jq iptables iptables-persistent \
    python3 python3-pip python3-flask python3-psutil python3-requests git || true

# Section 2: Kiosk packages (no lightdm, no openbox)
log "Section 2: Kiosk packages"
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    xserver-xorg xserver-xorg-video-fbdev xinit x11-xserver-utils \
    chromium unclutter || true

# Section 3: SPI display (tft35a / ILI9486)
log "Section 3: SPI display (tft35a)"
sudo curl -4 -sSL "${API_URL}/static/manufacturing/overlays/tft35a.dtbo" \
    -o /boot/firmware/overlays/tft35a.dtbo

if [ ! -s /boot/firmware/overlays/tft35a.dtbo ]; then
    log "ERROR: Failed to download tft35a.dtbo"
    exit 1
fi

CONFIG=/boot/firmware/config.txt
sudo cp "$CONFIG" "${CONFIG}.bak-prebuild"
sudo sed -i '/^dtoverlay=vc4-kms-v3d/d' "$CONFIG"
sudo sed -i '/^dtoverlay=vc4-fkms-v3d/d' "$CONFIG"
sudo sed -i '/^dtoverlay=mhs35/d' "$CONFIG"
sudo sed -i '/^dtoverlay=tft35a/d' "$CONFIG"

sudo tee -a "$CONFIG" > /dev/null << 'EOF'

# DeVpn Pro - 3.5" SPI Display (tft35a / ILI9486)
dtparam=spi=on
dtoverlay=tft35a:rotate=270
hdmi_force_hotplug=1
hdmi_group=2
hdmi_mode=87
hdmi_cvt 480 320 60 6 0 0 0
EOF

# Section 3.5: Touchscreen rotation (matches display rotate=270)
log "Section 3.5: X11 touchscreen rotation"
sudo mkdir -p /etc/X11/xorg.conf.d
sudo tee /etc/X11/xorg.conf.d/99-touchscreen-rotation.conf > /dev/null << 'XORG_EOF'
# DeVpn Pro - Touchscreen rotation matrix
# Display rotated 270° via dtoverlay=tft35a:rotate=270
# Touch panel (ADS7846) needs matching transformation to align tap coords
#
# If touch is mis-oriented after first boot, swap the matrix to one of these:
#   No rotation:  "1 0 0 0 1 0 0 0 1"
#   90° CW:       "0 -1 1 1 0 0 0 0 1"  <-- current (matches rotate=270)
#   180° flip:    "-1 0 1 0 -1 1 0 0 1"
#   270° CW:      "0 1 0 -1 0 1 0 0 1"

Section "InputClass"
    Identifier "DeVpn Touchscreen"
    MatchProduct "ADS7846 Touchscreen"
    Option "TransformationMatrix" "0 -1 1 1 0 0 0 0 1"
    Option "EmulateThirdButton" "1"
    Option "EmulateThirdButtonTimeout" "750"
EndSection
XORG_EOF

# VALIDATE: touch config must be present and non-empty
if [ ! -s /etc/X11/xorg.conf.d/99-touchscreen-rotation.conf ]; then
    log "ERROR: Touch rotation config not written — refusing to build"
    exit 1
fi
log "Touchscreen rotation config installed (90° CW matrix)"

# Section 4: DeVpn agent
log "Section 4: DeVpn agent install"
sudo mkdir -p /opt/devpn /opt/dvpn-node
sudo curl -4 -sSL "${API_URL}/static/dvpn-provider.py" -o /opt/devpn/agent.py

# VALIDATE: agent must match expected version
ACTUAL_AGENT_VERSION=$(grep -E '^VERSION[[:space:]]*=' /opt/devpn/agent.py | head -1 | cut -d'"' -f2)
if [ -z "$ACTUAL_AGENT_VERSION" ]; then
    log "ERROR: Could not detect agent VERSION from /opt/devpn/agent.py — refusing to build"
    exit 1
fi
if [ "$ACTUAL_AGENT_VERSION" != "$AGENT_VERSION" ]; then
    log "ERROR: Expected agent v$AGENT_VERSION but got v$ACTUAL_AGENT_VERSION — refusing to build broken image"
    exit 1
fi
log "Agent validated: v$ACTUAL_AGENT_VERSION"

sudo cp /opt/devpn/agent.py /opt/dvpn-node/dvpn-provider.py
sudo chmod +x /opt/devpn/agent.py
sudo curl -4 -sSL "${API_URL}/static/first-boot.sh" -o /opt/devpn/first-boot.sh
sudo chmod +x /opt/devpn/first-boot.sh
echo "pro" | sudo tee /opt/devpn/variant > /dev/null
echo "${AGENT_VERSION}" | sudo tee /opt/devpn/agent-version > /dev/null

# Section 5: Systemd services
log "Section 5: Systemd services"
sudo tee /etc/systemd/system/devpn-agent.service > /dev/null << 'EOF'
[Unit]
Description=DeVpn Provider Agent
After=network-online.target wg-quick@wg0.service
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/bin/python3 /opt/devpn/agent.py
WorkingDirectory=/opt/devpn
Restart=always
RestartSec=10
Environment=PYTHONUNBUFFERED=1

[Install]
WantedBy=multi-user.target
EOF

sudo tee /etc/systemd/system/devpn-firstboot.service > /dev/null << 'EOF'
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
EOF

sudo curl -4 -sSL "${API_URL}/static/pi-dashboard.py" -o /opt/devpn/dashboard.py
sudo curl -4 -sSL "${API_URL}/static/dashboard.html" -o /opt/devpn/dashboard.html

# VALIDATE: dashboard.html must be clean kiosk content (no website chrome)
DASH_FILE="/opt/devpn/dashboard.html"
if [ ! -s "$DASH_FILE" ]; then
    log "ERROR: dashboard.html download empty or missing"
    exit 1
fi
if grep -qE "btn-nav-signup|max-width:1200px|footer-grid" "$DASH_FILE"; then
    log "ERROR: dashboard.html contains website chrome (navbar/footer/signup) — refusing to build broken image"
    exit 1
fi
KIOSK_MARKERS=$(grep -cE "main-grid|earn-card|stat-tile" "$DASH_FILE" || true)
if [ "$KIOSK_MARKERS" -lt 5 ]; then
    log "ERROR: dashboard.html missing kiosk grid (got $KIOSK_MARKERS markers, need >=5) — refusing to build"
    exit 1
fi
log "Dashboard validated: clean kiosk ($KIOSK_MARKERS grid markers, 0 website chrome)"

sudo tee /etc/systemd/system/devpn-dashboard.service > /dev/null << 'EOF'
[Unit]
Description=DeVpn Dashboard Server
After=network.target

[Service]
Type=simple
ExecStart=/usr/bin/python3 /opt/devpn/dashboard.py
WorkingDirectory=/opt/devpn
Restart=always
RestartSec=5
Environment=PYTHONUNBUFFERED=1

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable devpn-firstboot.service
sudo systemctl enable devpn-agent.service
sudo systemctl enable devpn-dashboard.service

# Section 6: Kiosk display chain (getty autologin -> startx -> chromium)
log "Section 6: Kiosk display chain"
sudo systemctl disable lightdm 2>/dev/null || true
sudo systemctl mask lightdm 2>/dev/null || true

sudo mkdir -p /etc/systemd/system/getty@tty1.service.d
sudo tee /etc/systemd/system/getty@tty1.service.d/autologin.conf > /dev/null << 'EOF'
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin pi --noclear %I $TERM
EOF

sudo tee /home/pi/.bash_profile > /dev/null << 'EOF'
if [ -f ~/.bashrc ]; then
    . ~/.bashrc
fi

if [ -z "$DISPLAY" ] && [ "$(tty)" = "/dev/tty1" ]; then
    startx 2>/tmp/startx.log
fi
EOF
sudo chown pi:pi /home/pi/.bash_profile

sudo tee /home/pi/.xinitrc > /dev/null << 'EOF'
#!/bin/bash
xset s off
xset s noblank
xset -dpms
unclutter -idle 0.5 -root &
exec chromium \
    --noerrdialogs --disable-infobars --kiosk --incognito \
    --window-size=480,320 --window-position=0,0 \
    --disable-translate --no-first-run --fast --fast-start \
    --disable-features=TranslateUI --disk-cache-dir=/dev/null \
    --check-for-update-interval=31536000 --disable-component-update \
    http://localhost:8080/screen
EOF
sudo chmod +x /home/pi/.xinitrc
sudo chown pi:pi /home/pi/.xinitrc

# Section 7: Disable IPv6
log "Section 7: Disable IPv6"
sudo tee /etc/sysctl.d/99-disable-ipv6.conf > /dev/null << 'EOF'
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
net.ipv6.conf.lo.disable_ipv6 = 1
EOF
sudo sysctl -p /etc/sysctl.d/99-disable-ipv6.conf || true

# Section 8: Cleanup for imaging
log "Section 8: Cleanup for imaging"
sudo apt-get clean
sudo apt-get autoremove -y -qq
sudo rm -rf /tmp/*
sudo rm -f /home/pi/.bash_history

log "================================================="
log "  DeVpn Pro v2.3 Build - COMPLETE"
log "  Variant:    Pro (3.5\" SPI touchscreen)"
log "  Display:    ILI9486 via tft35a overlay"
log "  Resolution: 480x320, rotate 270 (touch matrix: 90° CW)"
log "  Agent:      v${AGENT_VERSION} (self-contained dashboard)"
log "  Dashboard:  Flask :8080 -> Chromium kiosk"
log "================================================="
log "Ready to clone. Power off and image the SD card."
