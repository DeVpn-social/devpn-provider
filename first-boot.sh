#!/bin/bash
# DeVpn Node - First Boot Auto-Registration
# Runs once on first boot to generate unique identity and register with CP1.
# After successful registration, creates /opt/devpn/.registered to skip on future boots.

# set -e removed — errors handled explicitly per-command

MARKER="/opt/devpn/.registered"
CONFIG_DIR="/opt/dvpn-node"
CONFIG_FILE="$CONFIG_DIR/config.json"
DEVPN_DIR="/opt/devpn"
API_URL="https://api.devpn.org"
WG_CONF="/etc/wireguard/wg0.conf"

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] FIRST-BOOT: $1"
}

# Already registered — skip
if [ -f "$MARKER" ]; then
    log "Already registered, skipping."
    exit 0
fi

log "=== DeVpn First Boot ==="

# --- Disable IPv6 (force IPv4 for traffic verification) ---
log "Disabling IPv6 (required for traffic verification)..."
sysctl -w net.ipv6.conf.all.disable_ipv6=1 > /dev/null 2>&1
sysctl -w net.ipv6.conf.default.disable_ipv6=1 > /dev/null 2>&1
if ! grep -q "net.ipv6.conf.all.disable_ipv6" /etc/sysctl.conf 2>/dev/null; then
    echo "" >> /etc/sysctl.conf
    echo "# DeVpn — disable IPv6 for traffic verification" >> /etc/sysctl.conf
    echo "net.ipv6.conf.all.disable_ipv6=1" >> /etc/sysctl.conf
    echo "net.ipv6.conf.default.disable_ipv6=1" >> /etc/sysctl.conf
fi
sysctl -p > /dev/null 2>&1 || true
log "IPv6 disabled — node will report IPv4 for verification"

# Give DHCP time to settle after IPv6 disable
sleep 5

# Wait for network (up to 60 seconds)
log "Waiting for network..."
for i in $(seq 1 90); do
    if curl -4 -s --max-time 5 -o /dev/null https://api.devpn.org/api/exits/available; then
        log "Network ready."
        break
    fi
    if [ $i -eq 90 ]; then
        log "ERROR: No network after 180s. Will retry on next boot."
        exit 1
    fi
    sleep 2
done


# Install UPnP client if not present
if ! command -v upnpc &> /dev/null; then
    log "Installing miniupnpc..."
    apt-get update -qq > /dev/null 2>&1 || true
    apt-get install -y -qq miniupnpc > /dev/null 2>&1 || true
    log "miniupnpc installed"
fi

# Generate unique provider_id from CPU serial
SERIAL=$(grep -i 'serial' /proc/cpuinfo | awk '{print $3}' | tail -c 9)
if [ -z "$SERIAL" ] || [ "$SERIAL" = "0" ]; then
    # Fallback to MAC address
    SERIAL=$(cat /sys/class/net/eth0/address 2>/dev/null | sed 's/://g' | tail -c 9)
fi
if [ -z "$SERIAL" ]; then
    log "ERROR: Cannot determine unique hardware ID."
    exit 1
fi
PROVIDER_ID="pi-${SERIAL}"
log "Provider ID: $PROVIDER_ID"

# Generate WireGuard keys
log "Generating WireGuard keys..."
mkdir -p "$CONFIG_DIR"
umask 077
PRIVKEY=$(wg genkey)
PUBKEY=$(echo "$PRIVKEY" | wg pubkey)
echo "$PRIVKEY" > "$CONFIG_DIR/privatekey"
echo "$PUBKEY" > "$CONFIG_DIR/publickey"
chmod 600 "$CONFIG_DIR/privatekey"
log "WG public key: $PUBKEY"

# Detect location
log "Detecting location..."
# Force IPv4 (-4) to prevent IPv6 addresses which VPN clients can't use
# Try multiple location services (some ISPs block ip-api.com)
LOCATION=""
PUBLIC_IP=""
CITY=""
COUNTRY=""

for LOC_URL in "http://ip-api.com/json/" "https://ipapi.co/json/" "https://ipwhois.app/json/" "https://freeipapi.com/api/json"; do
    LOCATION=$(curl -4 -s --max-time 5 "$LOC_URL" 2>/dev/null || echo '{}')
    PUBLIC_IP=$(echo "$LOCATION" | python3 -c "
import sys,json
d=json.load(sys.stdin)
print(d.get('query','') or d.get('ip','') or d.get('ipAddress',''))
" 2>/dev/null || echo "")
    CITY=$(echo "$LOCATION" | python3 -c "
import sys,json
d=json.load(sys.stdin)
print(d.get('city','') or d.get('cityName',''))
" 2>/dev/null || echo "")
    COUNTRY=$(echo "$LOCATION" | python3 -c "
import sys,json
d=json.load(sys.stdin)
print(d.get('countryCode','') or d.get('country_code','') or d.get('country',''))
" 2>/dev/null || echo "")
    if [ -n "$PUBLIC_IP" ] && ! echo "$PUBLIC_IP" | grep -q ":"; then
        log "Location detected via $LOC_URL"
        break
    fi
    log "Service $LOC_URL failed or returned IPv6, trying next..."
done

# Validate: if still empty or IPv6, try pure IP services
if [ -z "$PUBLIC_IP" ] || echo "$PUBLIC_IP" | grep -q ":"; then
    log "IPv6 detected or empty ($PUBLIC_IP) — retrying with IPv4..."
    PUBLIC_IP=$(curl -4 -s --max-time 10 https://api.ipify.org 2>/dev/null || echo "")
fi
if [ -z "$PUBLIC_IP" ] || echo "$PUBLIC_IP" | grep -q ":"; then
    PUBLIC_IP=$(curl -4 -s --max-time 10 https://ipv4.icanhazip.com 2>/dev/null || echo "")
fi
log "Location: $CITY, $COUNTRY ($PUBLIC_IP)"

# --- Read claim code from boot partition (baked during SD card provisioning) ---
CLAIM_CODE=""
CLAIM_CODE_FILE=""
if [ -f "/boot/firmware/devpn_claim_code.txt" ]; then
    CLAIM_CODE=$(cat /boot/firmware/devpn_claim_code.txt | tr -d '[:space:]')
    CLAIM_CODE_FILE="/boot/firmware/devpn_claim_code.txt"
    log "Found claim code on boot partition: $CLAIM_CODE"
elif [ -f "/boot/devpn_claim_code.txt" ]; then
    CLAIM_CODE=$(cat /boot/devpn_claim_code.txt | tr -d '[:space:]')
    CLAIM_CODE_FILE="/boot/devpn_claim_code.txt"
    log "Found claim code on boot partition (legacy path): $CLAIM_CODE"
else
    log "No claim code found on boot partition (DIY or unpaired node)."
fi

# Create WireGuard server config
DEFAULT_IFACE=$(ip route | grep default | awk '{print $5}' | head -1)
DEFAULT_IFACE=${DEFAULT_IFACE:-eth0}
cat > "$WG_CONF" << WGEOF
[Interface]
PrivateKey = $PRIVKEY
Address = 10.0.0.1/24
ListenPort = 51820

PostUp = iptables -t nat -A POSTROUTING -s 10.0.0.0/24 -o $DEFAULT_IFACE -j MASQUERADE
PostUp = iptables -A FORWARD -i wg0 -j ACCEPT
PostUp = iptables -A FORWARD -o wg0 -j ACCEPT
PostUp = sysctl -w net.ipv4.ip_forward=1
PostDown = iptables -t nat -D POSTROUTING -s 10.0.0.0/24 -o $DEFAULT_IFACE -j MASQUERADE
PostDown = iptables -D FORWARD -i wg0 -j ACCEPT
PostDown = iptables -D FORWARD -o wg0 -j ACCEPT
WGEOF
chmod 600 "$WG_CONF"
log "WireGuard config written to $WG_CONF"

# Start WireGuard
log "Starting WireGuard..."
wg-quick down wg0 2>/dev/null || true
wg-quick up wg0
systemctl enable wg-quick@wg0 2>/dev/null || true
log "WireGuard active."

# Make IP forwarding persistent
echo "net.ipv4.ip_forward=1" > /etc/sysctl.d/99-devpn-forward.conf
sysctl -p /etc/sysctl.d/99-devpn-forward.conf 2>/dev/null
log "IP forwarding persisted in /etc/sysctl.d/99-devpn-forward.conf"

# Install iptables-persistent to survive reboots
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq iptables-persistent > /dev/null 2>&1 || true
netfilter-persistent save 2>/dev/null || true
log "iptables rules saved (iptables-persistent)"

# --- NAT Detection & UPnP Port Forwarding ---
log "Checking NAT status..."
LOCAL_IPS=$(ip -4 addr show | grep 'inet ' | awk '{print $2}' | cut -d/ -f1)
BEHIND_NAT=true
for lip in $LOCAL_IPS; do
    if [ "$lip" = "$PUBLIC_IP" ]; then
        BEHIND_NAT=false
        break
    fi
done

UPNP_ENABLED=false
EXTERNAL_IP="$PUBLIC_IP"
PORT_FORWARD_NEEDED=false

if [ "$BEHIND_NAT" = "true" ]; then
    log "Behind NAT detected. Attempting UPnP port forwarding..."

    # Get local IP on default interface
    LOCAL_IP=$(ip -4 addr show "$DEFAULT_IFACE" | grep 'inet ' | awk '{print $2}' | cut -d/ -f1 | head -1)
    if [ -z "$LOCAL_IP" ]; then
        LOCAL_IP=$(hostname -I | awk '{print $1}')
    fi
    log "Local IP: $LOCAL_IP"

    # Try UPnP port forward
    if upnpc -e "DeVpn Node" -a "$LOCAL_IP" 51820 51820 UDP 2>/dev/null; then
        log "UPnP port forward SUCCESS: UDP 51820 -> $LOCAL_IP:51820"
        UPNP_ENABLED=true

        # Get external IP from UPnP
        UPNP_EXT_IP=$(upnpc -s 2>/dev/null | grep -i 'ExternalIPAddress' | awk '{print $NF}' || echo "")
        if [ -n "$UPNP_EXT_IP" ]; then
            EXTERNAL_IP="$UPNP_EXT_IP"
            log "UPnP external IP: $EXTERNAL_IP"
        fi

        # UPnP renewal cron (backup — agent v4.0.2+ renews internally)
        CRON_CMD="*/30 * * * * /usr/bin/upnpc -e 'DeVpn Node' -a $LOCAL_IP 51820 51820 UDP > /dev/null 2>&1"
        (crontab -l 2>/dev/null | grep -v 'DeVpn Node'; echo "$CRON_CMD") | crontab -
        log "UPnP renewal cron set (backup — agent also renews internally)"
    else
        log "UPnP failed. Manual port forwarding required."
        PORT_FORWARD_NEEDED=true
        echo "$LOCAL_IP" > "$DEVPN_DIR/local_ip.txt"
    fi
else
    log "Public IP on local interface — direct connection mode."
fi


# ===== CGNAT DETECTION =====
IS_CGNAT="false"

if [ "$BEHIND_NAT" = "true" ]; then
    # Method 1: Check if default gateway is in CGNAT range (100.64.0.0/10)
    GW_IP=$(ip route | grep default | awk '{print $3}' | head -1)
    if echo "$GW_IP" | grep -qE "^100\.(6[4-9]|[7-9][0-9]|1[0-1][0-9]|12[0-7])\."; then
        IS_CGNAT="true"
        log "CGNAT detected: gateway $GW_IP is in CGNAT range"
    fi

    # Method 2: If UPnP got an external IP, check if THAT is also private/CGNAT
    if [ "$IS_CGNAT" = "false" ] && [ "$UPNP_ENABLED" = "true" ] && [ -n "$UPNP_EXT_IP" ]; then
        if echo "$UPNP_EXT_IP" | grep -qE "^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.|100\.(6[4-9]|[7-9][0-9]|1[0-1][0-9]|12[0-7])\.)"; then
            IS_CGNAT="true"
            log "CGNAT detected: UPnP external IP $UPNP_EXT_IP is private/CGNAT"
        fi
    fi

    # Method 3: If behind NAT, UPnP failed, and port unreachable — likely CGNAT
    if [ "$IS_CGNAT" = "false" ] && [ "$UPNP_ENABLED" = "false" ] && [ "$PORT_FORWARD_NEEDED" = "true" ]; then
        CGNAT_HOPS=$(traceroute -n -m 4 -w 2 -q 1 $PUBLIC_IP 2>/dev/null | grep -cE "100\.(6[4-9]|[7-9][0-9]|1[0-1][0-9]|12[0-7])\." || echo "0")
        if [ "$CGNAT_HOPS" -gt 0 ]; then
            IS_CGNAT="true"
            log "CGNAT detected: traceroute shows CGNAT hops"
        else
            IS_CGNAT="likely"
            log "CGNAT possible: behind NAT, no UPnP, port unreachable"
        fi
    fi
fi

log "CGNAT status: $IS_CGNAT"

# --- Verify port 51820 is reachable from the internet ---
if [ -n "$PUBLIC_IP" ]; then
    log "Verifying port 51820 (UDP) is reachable from the internet..."
    sleep 2
    PORT_OPEN=false
    # Try external port check service
    PORT_RESULT=$(curl -4 -s --max-time 12 "https://portchecker.io/api/v1/query" \
        -H "Content-Type: application/json" \
        -d "{\"host\":\"$PUBLIC_IP\",\"ports\":[\"51820\"]}" 2>/dev/null || echo "{}")
    if echo "$PORT_RESULT" | grep -qi '"open"'; then
        PORT_OPEN=true
    fi
    # Backup: try control plane verify endpoint
    if [ "$PORT_OPEN" = false ]; then
        VERIFY_RESULT=$(curl -4 -s --max-time 12 "$API_URL/api/provider/verify/$PUBLIC_IP" 2>/dev/null || echo "{}")
        if echo "$VERIFY_RESULT" | grep -qi '"reachable".*true\|"verified".*true'; then
            PORT_OPEN=true
        fi
    fi
    if [ "$PORT_OPEN" = true ]; then
        log "Port 51820 verified OPEN — your node will pass traffic verification!"
    else
        log "WARNING: Port 51820 may not be reachable from the internet."
        log "Your node may fail traffic verification and not earn rewards."
        log "Fix: curl -4 -sSL https://api.devpn.org/static/fix-network.sh | sudo bash"
        log "Help: https://devpn.org/help-port-forward"
    fi
fi

# Build registration JSON with UPnP info
REG_JSON="{\"provider_id\":\"$PROVIDER_ID\",\"public_key\":\"$PUBKEY\",\"public_ip\":\"$PUBLIC_IP\",\"city\":\"$CITY\",\"country\":\"$COUNTRY\",\"max_concurrent_users\":10,\"upnp_enabled\":$UPNP_ENABLED,\"external_ip\":\"$EXTERNAL_IP\",\"wg_port\":51820"
if [ -n "$CLAIM_CODE" ]; then
    REG_JSON="$REG_JSON,\"claim_code\":\"$CLAIM_CODE\""
fi
REG_JSON="$REG_JSON,\"is_cgnat\":\"$IS_CGNAT\"}"

# Register with API (3 retries)
log "Registering with DeVpn..."
REG_STATUS=""
AGENT_TOKEN=""
HW_LINKED=""
for REG_ATTEMPT in 1 2 3; do
    REG_RESPONSE=$(curl -4 -s --max-time 15 -X POST "$API_URL/api/provider/register" \
        -H "Content-Type: application/json" \
        -d "$REG_JSON" 2>/dev/null || echo '{"status":"curl_failed"}')

    REG_STATUS=$(echo "$REG_RESPONSE" | python3 -c "import sys,json; print(json.load(sys.stdin).get('status',''))" 2>/dev/null || echo "")
    AGENT_TOKEN=$(echo "$REG_RESPONSE" | python3 -c "import sys,json; print(json.load(sys.stdin).get('agent_token',''))" 2>/dev/null || echo "")
    HW_LINKED=$(echo "$REG_RESPONSE" | python3 -c "import sys,json; print(json.load(sys.stdin).get('hw_linked',''))" 2>/dev/null || echo "")

    if [ "$REG_STATUS" = "registered" ] || [ "$REG_STATUS" = "updated" ] || [ "$REG_STATUS" = "created" ] || [ "$REG_STATUS" = "exists" ]; then
        log "Registration attempt $REG_ATTEMPT: SUCCESS ($REG_STATUS)"
        break
    fi
    log "Registration attempt $REG_ATTEMPT failed (status=$REG_STATUS). Retrying in 5s..."
    sleep 5
done

if [ "$REG_STATUS" != "registered" ] && [ "$REG_STATUS" != "updated" ] && [ "$REG_STATUS" != "created" ] && [ "$REG_STATUS" != "exists" ]; then
    log "ERROR: Registration failed after 3 attempts. Response: $REG_RESPONSE"
    exit 1
fi
log "Registration: $REG_STATUS"
if [ "$HW_LINKED" = "True" ]; then
    log "Node linked to hardware order via claim code."
fi

# Clean up claim code file from boot partition (security)
if [ -n "$CLAIM_CODE_FILE" ]; then
    rm -f "$CLAIM_CODE_FILE"
    log "Removed claim code file: $CLAIM_CODE_FILE"
fi

# Run connectivity check if UPnP succeeded or direct connection
if [ "$UPNP_ENABLED" = "true" ] || [ "$BEHIND_NAT" = "false" ]; then
    log "Requesting connectivity check..."
    CHECK_RESPONSE=$(curl -4 -s --max-time 15 -X POST "$API_URL/api/provider/connectivity-check" \
        -H "Content-Type: application/json" \
        -d "{\"provider_id\":\"$PROVIDER_ID\",\"agent_token\":\"$AGENT_TOKEN\"}" 2>/dev/null || echo '{}')
    CHECK_STATUS=$(echo "$CHECK_RESPONSE" | python3 -c "import sys,json; print(json.load(sys.stdin).get('status',''))" 2>/dev/null || echo "")
    if [ "$CHECK_STATUS" = "reachable" ]; then
        log "Connectivity check PASSED — node is directly reachable."
    elif [ "$UPNP_ENABLED" = "true" ]; then
        # UPnP succeeded but connectivity check failed — likely double NAT
        log "WARNING: UPnP succeeded but connectivity check failed — possible double NAT"
        log "Reporting double_nat status to CP1..."
        curl -4 -s --max-time 10 -X POST "$API_URL/api/provider/heartbeat"             -H "Content-Type: application/json"             -d "{\"provider_id\":\"$PROVIDER_ID\",\"agent_token\":\"$AGENT_TOKEN\",\"connectivity_status\":\"double_nat\"}" 2>/dev/null || true
        log "Double NAT: node is behind two routers. See devpn.org/help/port-forward#double-nat"
    else
        log "Connectivity check: $CHECK_STATUS (may need time to propagate)"
    fi
fi

# --- Speed Test (report actual speed for correct tier) ---
log "Running initial speed test..."
apt-get install -y -qq speedtest-cli > /dev/null 2>&1 || pip3 install speedtest-cli > /dev/null 2>&1 || true

SPEED_JSON=$(timeout 45 speedtest-cli --json 2>/dev/null || echo '{}')
DL_SPEED=$(echo "$SPEED_JSON" | python3 -c "import sys,json; d=json.load(sys.stdin); print(round(d.get('download',0)/1000000, 1))" 2>/dev/null || echo "0")
UL_SPEED=$(echo "$SPEED_JSON" | python3 -c "import sys,json; d=json.load(sys.stdin); print(round(d.get('upload',0)/1000000, 1))" 2>/dev/null || echo "0")

if [ "$DL_SPEED" != "0" ] && [ -n "$DL_SPEED" ]; then
    log "Speed test: ${DL_SPEED} Mbps down / ${UL_SPEED} Mbps up"
    SPEED_RESP=$(curl -4 -s --max-time 15 -X POST "$API_URL/api/provider/update-speed" \
        -H "Content-Type: application/json" \
        -d "{\"provider_id\":\"$PROVIDER_ID\",\"agent_token\":\"$AGENT_TOKEN\",\"speed_mbps\":$DL_SPEED,\"upload_mbps\":$UL_SPEED}" 2>/dev/null || echo '{}')
    SPEED_TIER=$(echo "$SPEED_RESP" | python3 -c "import sys,json; print(json.load(sys.stdin).get('speed_tier','unknown'))" 2>/dev/null || echo "unknown")
    log "Speed tier: $SPEED_TIER"
else
    log "Speed test failed — agent will measure on first heartbeat"
fi

# Daily speed test cron (3 AM)
SPEED_CRON="0 3 * * * /usr/bin/speedtest-cli --json 2>/dev/null | python3 -c \"import sys,json; d=json.load(sys.stdin); import urllib.request; urllib.request.urlopen(urllib.request.Request('$API_URL/api/provider/update-speed', data=json.dumps({'provider_id':'$PROVIDER_ID','agent_token':'$AGENT_TOKEN','speed_mbps':round(d['download']/1e6,1),'upload_mbps':round(d['upload']/1e6,1)}).encode(), headers={'Content-Type':'application/json'}, method='POST'), timeout=15)\" >> /var/log/devpn-speedtest.log 2>&1"
(crontab -l 2>/dev/null | grep -v 'speedtest'; echo "$SPEED_CRON") | crontab -
log "Daily speed test cron set (3 AM) - builds 7-day rolling average"

# Save config.json
python3 -c "
import json
config = {
    'provider_id': '$PROVIDER_ID',
    'provider_name': '$PROVIDER_ID',
    'api_url': '$API_URL',
    'wg_pubkey': '$PUBKEY',
    'wg_port': 51820,
    'tunnel_ip': '10.0.0.1',
    'tunnel_subnet': '10.0.0.0/24',
    'device_type': 'raspberry_pi_pro',
    'update_mode': 'manual',
    'version': '4.0.0',
    'wallet_address': '',
    'agent_token': '$AGENT_TOKEN',
    'upnp_enabled': $( [ "$UPNP_ENABLED" = "true" ] && echo True || echo False ),
    'port_forward_needed': $( [ "$PORT_FORWARD_NEEDED" = "true" ] && echo True || echo False ),
    'is_cgnat': '$IS_CGNAT'
}
with open('$CONFIG_FILE', 'w') as f:
    json.dump(config, f, indent=4)
print('Config saved to $CONFIG_FILE')
"

# Also save a copy to /opt/devpn/config.json for dashboard reference
cp "$CONFIG_FILE" "$DEVPN_DIR/config.json" 2>/dev/null || true

# Reset stats
echo '{}' > "$DEVPN_DIR/stats.json"


# --- Pin static IP so local address survives reboots ---
log "Configuring static IP to prevent local IP changes..."
DHCPCD_CONF="/etc/dhcpcd.conf"
if [ -f "$DHCPCD_CONF" ] && ! grep -q "# DeVpn static IP" "$DHCPCD_CONF" 2>/dev/null; then
    CURRENT_IP_CIDR=$(ip -4 addr show "$DEFAULT_IFACE" | grep 'inet ' | awk '{print $2}' | head -1)
    CURRENT_GW=$(ip route | grep default | awk '{print $3}' | head -1)
    if [ -n "$CURRENT_IP_CIDR" ] && [ -n "$CURRENT_GW" ]; then
        cat >> "$DHCPCD_CONF" << STATICEOF

# DeVpn static IP — prevents local IP changes that break port forwarding
interface $DEFAULT_IFACE
static ip_address=$CURRENT_IP_CIDR
static routers=$CURRENT_GW
static domain_name_servers=8.8.8.8 8.8.4.4
STATICEOF
        touch /opt/devpn/.static-ip-set
        log "Static IP pinned: $CURRENT_IP_CIDR via $CURRENT_GW on $DEFAULT_IFACE"
    else
        log "WARNING: Could not determine IP/gateway for static config"
    fi
else
    log "Static IP already configured or dhcpcd.conf not found"
fi

# --- Install network persistence service (UPnP re-forward on boot) ---
log "Installing network persistence service..."
curl -4 -sSL "$API_URL/static/devpn-static-ip.sh" -o /opt/devpn/devpn-static-ip.sh
chmod +x /opt/devpn/devpn-static-ip.sh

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
log "Network persistence service installed (static IP + UPnP on every boot)"

# Mark as registered
touch "$MARKER"
log "Provider Agreement: https://devpn.org/provider-agreement"
log "=== First boot complete. Provider $PROVIDER_ID registered and ready. ==="

# Agent will start automatically after this service completes (systemd dependency)
