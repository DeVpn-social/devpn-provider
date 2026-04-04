#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────
# DeVpn Provider Installer (DIY)
# Usage: curl -sSL https://api.devpn.org/static/install-provider.sh | sudo bash -s -- --token YOUR_TOKEN
# ─────────────────────────────────────────────────────────────────────
# set -e removed — errors handled explicitly

API_URL="https://api.devpn.org"
INSTALL_DIR="/opt/devpn"
CONFIG_FILE="$INSTALL_DIR/config.json"
ENV_FILE="$INSTALL_DIR/.env"
WG_CONF="/etc/wireguard/wg0.conf"
SERVICE_NAME="devpn-agent"
AGENT_URL="$API_URL/static/dvpn-provider.py"

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
CYAN='\033[0;36m'
NC='\033[0m'

log()  { echo -e "${GREEN}[OK]${NC} $1"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
err()  { echo -e "${RED}[ERROR]${NC} $1"; }
info() { echo -e "${CYAN}[...]${NC} $1"; }

# ─── Parse arguments ────────────────────────────────────────────────
DIY_TOKEN=""
while [[ $# -gt 0 ]]; do
    case $1 in
        --token) DIY_TOKEN="$2"; shift 2 ;;
        --token=*) DIY_TOKEN="${1#*=}"; shift ;;
        *) shift ;;
    esac
done

if [ -z "$DIY_TOKEN" ]; then
    err "Missing --token argument."
    echo "Usage: curl -sSL $API_URL/static/install-provider.sh | sudo bash -s -- --token YOUR_TOKEN"
    echo "Get your token at: https://devpn.org/provider-signup"
    exit 1
fi

# ─── Check root ─────────────────────────────────────────────────────
if [ "$(id -u)" -ne 0 ]; then
    err "This script must be run as root (use sudo)."
    exit 1
fi

# ─── Check Linux ────────────────────────────────────────────────────
if [ "$(uname -s)" != "Linux" ]; then
    err "This installer only supports Linux."
    exit 1
fi

echo ""
echo "══════════════════════════════════════════════════════════"
echo "  DeVpn Provider Installer (DIY)"
echo "══════════════════════════════════════════════════════════"
echo ""

# --- Disable IPv6 (force IPv4 for traffic verification) ---
info "Disabling IPv6 (required for traffic verification)..."
sysctl -w net.ipv6.conf.all.disable_ipv6=1 > /dev/null 2>&1
sysctl -w net.ipv6.conf.default.disable_ipv6=1 > /dev/null 2>&1
if ! grep -q "net.ipv6.conf.all.disable_ipv6" /etc/sysctl.conf 2>/dev/null; then
    echo "" >> /etc/sysctl.conf
    echo "# DeVpn — disable IPv6 for traffic verification" >> /etc/sysctl.conf
    echo "net.ipv6.conf.all.disable_ipv6=1" >> /etc/sysctl.conf
    echo "net.ipv6.conf.default.disable_ipv6=1" >> /etc/sysctl.conf
fi
sysctl -p > /dev/null 2>&1 || true
info "IPv6 disabled — node will report IPv4 for verification"

# ─── Install dependencies ───────────────────────────────────────────
info "Installing dependencies..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq > /dev/null 2>&1
apt-get install -y -qq wireguard python3 python3-pip python3-venv curl jq miniupnpc speedtest-cli > /dev/null 2>&1 || true
log "Dependencies installed"

# ─── Check Python 3 ─────────────────────────────────────────────────
if ! command -v python3 &> /dev/null; then
    err "Python 3 is required but could not be installed."
    exit 1
fi

PY_VER=$(python3 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')
info "Python version: $PY_VER"

# ─── Create install directory ───────────────────────────────────────
mkdir -p "$INSTALL_DIR"

# ─── Download agent script ──────────────────────────────────────────
info "Downloading DeVpn provider agent..."
curl -4 -sSL "$AGENT_URL" -o "$INSTALL_DIR/dvpn-provider.py"
chmod +x "$INSTALL_DIR/dvpn-provider.py"
log "Agent downloaded to $INSTALL_DIR/dvpn-provider.py"

# ─── Generate WireGuard keys ────────────────────────────────────────
info "Generating WireGuard keys..."
WG_PRIVKEY=$(wg genkey)
WG_PUBKEY=$(echo "$WG_PRIVKEY" | wg pubkey)
log "WireGuard keys generated"

# ─── Detect location ────────────────────────────────────────────────
info "Detecting location..."
# Force IPv4 (-4) to prevent IPv6 addresses which VPN clients can't use
# Try multiple location services (some ISPs block certain services)
PUBLIC_IP=""
CITY=""
COUNTRY=""

for LOC_URL in "https://ipinfo.io/json" "http://ip-api.com/json/" "https://ipapi.co/json/" "https://ipwhois.app/json/"; do
    LOC_JSON=$(curl -4 -s --max-time 5 "$LOC_URL" 2>/dev/null || echo '{}')
    PUBLIC_IP=$(echo "$LOC_JSON" | python3 -c "
import sys,json
d=json.load(sys.stdin)
print(d.get('query','') or d.get('ip','') or d.get('ipAddress',''))
" 2>/dev/null || echo "")
    CITY=$(echo "$LOC_JSON" | python3 -c "
import sys,json
d=json.load(sys.stdin)
print(d.get('city','') or d.get('cityName',''))
" 2>/dev/null || echo "")
    COUNTRY=$(echo "$LOC_JSON" | python3 -c "
import sys,json
d=json.load(sys.stdin)
print(d.get('country','') or d.get('country_name','') or d.get('countryName',''))
" 2>/dev/null || echo "")
    if [ -n "$PUBLIC_IP" ] && ! echo "$PUBLIC_IP" | grep -q ":"; then
        log "Location detected via $LOC_URL"
        break
    fi
    warn "Service $LOC_URL failed or returned IPv6, trying next..."
done

# Validate: if still empty or IPv6, try pure IP services
if [ -z "$PUBLIC_IP" ] || echo "$PUBLIC_IP" | grep -q ":"; then
    warn "IPv6 detected or empty ($PUBLIC_IP) — retrying with IPv4..."
    PUBLIC_IP=$(curl -4 -s --max-time 10 https://api.ipify.org 2>/dev/null || echo "")
fi
if [ -z "$PUBLIC_IP" ] || echo "$PUBLIC_IP" | grep -q ":"; then
    PUBLIC_IP=$(curl -4 -s --max-time 10 https://ipv4.icanhazip.com 2>/dev/null || echo "")
fi

if [ -n "$PUBLIC_IP" ]; then
    log "Location: $CITY, $COUNTRY ($PUBLIC_IP)"
else
    warn "Could not detect public IP — registration will continue without it"
fi

# ─── Generate provider ID ───────────────────────────────────────────
HOSTNAME_HASH=$(hostname | md5sum | head -c 8)
PROVIDER_ID="diy-${HOSTNAME_HASH}"

# Check if already installed (idempotent)
if [ -f "$CONFIG_FILE" ]; then
    EXISTING_PID=$(python3 -c "import json; print(json.load(open('$CONFIG_FILE')).get('provider_id',''))" 2>/dev/null || echo "")
    if [ -n "$EXISTING_PID" ]; then
        PROVIDER_ID="$EXISTING_PID"
        info "Existing provider ID found: $PROVIDER_ID (updating)"
    fi
fi

# ─── Register with API ──────────────────────────────────────────────
info "Registering provider $PROVIDER_ID with DeVpn..."
REG_PAYLOAD=$(python3 -c "
import json
print(json.dumps({
    'provider_id': '$PROVIDER_ID',
    'public_key': '$WG_PUBKEY',
    'public_ip': '$PUBLIC_IP',
    'city': '$CITY',
    'country': '$COUNTRY',
    'max_concurrent_users': 10,
    'diy_token': '$DIY_TOKEN',
    'upnp_enabled': False,
    'external_ip': '$PUBLIC_IP',
    'wg_port': 51820
}))
")

REG_STATUS=""
AGENT_TOKEN=""
DIY_LINKED=""
for REG_ATTEMPT in 1 2 3; do
    REG_RESPONSE=$(curl -4 -s --max-time 15 -X POST "$API_URL/api/provider/register" \
        -H "Content-Type: application/json" \
        -H "Authorization: Bearer $DIY_TOKEN" \
        -d "$REG_PAYLOAD" 2>/dev/null || echo '{"status":"curl_failed"}')

    REG_STATUS=$(echo "$REG_RESPONSE" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('status',''))" 2>/dev/null || echo "")
    AGENT_TOKEN=$(echo "$REG_RESPONSE" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('agent_token',''))" 2>/dev/null || echo "")
    DIY_LINKED=$(echo "$REG_RESPONSE" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('diy_linked',''))" 2>/dev/null || echo "")

    if [ "$REG_STATUS" = "registered" ] || [ "$REG_STATUS" = "updated" ] || [ "$REG_STATUS" = "created" ]; then
        break
    fi
    log "Registration attempt $REG_ATTEMPT failed ($REG_STATUS). Retrying in 5s..."
    sleep 5
done

if [ "$REG_STATUS" != "registered" ] && [ "$REG_STATUS" != "updated" ] && [ "$REG_STATUS" != "created" ]; then
    err "Registration failed after 3 attempts. API response:"
    echo "$REG_RESPONSE" | python3 -m json.tool 2>/dev/null || echo "$REG_RESPONSE"
    exit 1
fi

log "Registered: $REG_STATUS (provider: $PROVIDER_ID)"
if [ "$DIY_LINKED" = "True" ]; then
    log "Account linked automatically via DIY token"
fi

# ─── NAT Detection & UPnP Port Forwarding ──────────────────────────
info "Checking NAT status..."
LOCAL_IPS=$(ip -4 addr show | grep -oP '(?<=inet\s)\d+\.\d+\.\d+\.\d+' | grep -v '127.0.0.1')
BEHIND_NAT=false
UPNP_ENABLED=false
IS_CGNAT="false"
EXTERNAL_IP="$PUBLIC_IP"
PORT_FORWARD_NEEDED=false

if [ -n "$PUBLIC_IP" ]; then
    if ! echo "$LOCAL_IPS" | grep -q "$PUBLIC_IP"; then
        BEHIND_NAT=true
        info "Behind NAT — attempting UPnP port forwarding..."
    else
        log "Public IP matches local interface — direct connection"
    fi
else
    BEHIND_NAT=true
    warn "Could not detect public IP — assuming NAT"
fi

if [ "$BEHIND_NAT" = true ]; then
    LOCAL_IP=$(hostname -I | awk '{print $1}')
    info "Local IP: $LOCAL_IP"

    if upnpc -e "DeVpn Node" -a "$LOCAL_IP" 51820 51820 UDP 2>/dev/null; then
        log "UPnP port forward SUCCESS: UDP 51820 -> $LOCAL_IP:51820"
        UPNP_ENABLED=true

        UPNP_EXT_IP=$(upnpc -s 2>/dev/null | grep -i 'ExternalIPAddress' | awk '{print $NF}' || echo "")
        if [ -n "$UPNP_EXT_IP" ]; then
            EXTERNAL_IP="$UPNP_EXT_IP"
            log "UPnP external IP: $EXTERNAL_IP"
        fi

        # UPnP renewal cron (backup — agent v4.0.2+ renews internally)
        CRON_CMD="*/30 * * * * upnpc -e 'DeVpn Node' -a $LOCAL_IP 51820 51820 UDP > /dev/null 2>&1"
        (crontab -l 2>/dev/null | grep -v 'DeVpn Node'; echo "$CRON_CMD") | crontab -
        log "UPnP renewal cron set (backup — agent also renews internally)"
    else
        warn "UPnP failed. Manual port forwarding required."
        warn "Forward UDP port 51820 to $LOCAL_IP on your router."
        warn "Instructions: https://devpn.org/help/port-forward"
        PORT_FORWARD_NEEDED=true
    fi
fi


# ===== CGNAT DETECTION =====
IS_CGNAT="false"

if [ "$BEHIND_NAT" = true ]; then
    # Method 1: Check if default gateway is in CGNAT range (100.64.0.0/10)
    GW_IP=$(ip route | grep default | awk '{print $3}' | head -1)
    if echo "$GW_IP" | grep -qE "^100\.(6[4-9]|[7-9][0-9]|1[0-1][0-9]|12[0-7])\."; then
        IS_CGNAT="true"
        info "CGNAT detected: gateway $GW_IP is in CGNAT range"
    fi

    # Method 2: If UPnP got an external IP, check if THAT is also private/CGNAT
    if [ "$IS_CGNAT" = "false" ] && [ "$UPNP_ENABLED" = true ] && [ -n "$UPNP_EXT_IP" ]; then
        if echo "$UPNP_EXT_IP" | grep -qE "^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.|100\.(6[4-9]|[7-9][0-9]|1[0-1][0-9]|12[0-7])\.)"; then
            IS_CGNAT="true"
            info "CGNAT detected: UPnP external IP $UPNP_EXT_IP is private/CGNAT"
        fi
    fi

    # Method 3: If behind NAT, UPnP failed, and port unreachable — likely CGNAT
    if [ "$IS_CGNAT" = "false" ] && [ "$UPNP_ENABLED" = false ] && [ "$PORT_FORWARD_NEEDED" = true ]; then
        CGNAT_HOPS=$(traceroute -n -m 4 -w 2 -q 1 $PUBLIC_IP 2>/dev/null | grep -cE "100\.(6[4-9]|[7-9][0-9]|1[0-1][0-9]|12[0-7])\." || echo "0")
        if [ "$CGNAT_HOPS" -gt 0 ]; then
            IS_CGNAT="true"
            info "CGNAT detected: traceroute shows CGNAT hops"
        else
            IS_CGNAT="likely"
            info "CGNAT possible: behind NAT, no UPnP, port unreachable"
        fi
    fi
fi

info "CGNAT status: $IS_CGNAT"

# ─── Configure WireGuard (wg0 for VPN serving) ──────────────────────
info "Configuring WireGuard VPN interface (wg0)..."
DEFAULT_IFACE=$(ip route | grep default | awk '{print $5}' | head -1)
DEFAULT_IFACE=${DEFAULT_IFACE:-eth0}

cat > "$WG_CONF" << WGEOF
[Interface]
PrivateKey = $WG_PRIVKEY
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

wg-quick down wg0 2>/dev/null || true
wg-quick up wg0
systemctl enable wg-quick@wg0 2>/dev/null || true
log "WireGuard wg0 configured and running"

# --- Verify port 51820 is reachable from the internet ---
if [ -n "$PUBLIC_IP" ]; then
    info "Verifying port 51820 (UDP) is reachable from the internet..."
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
        info "Port 51820 verified OPEN — your node will pass traffic verification!"
    else
        warn "WARNING: Port 51820 may not be reachable from the internet."
        info "Your node may fail traffic verification and not earn rewards."
        warn "Fix: curl -sSL https://api.devpn.org/static/fix-network.sh | sudo bash"
        warn "Help: https://devpn.org/help-port-forward"
    fi
fi

# ─── Save config ────────────────────────────────────────────────────
python3 -c "
import json
from datetime import datetime
config = {
    'provider_id': '$PROVIDER_ID',
    'api_url': '$API_URL',
    'agent_token': '$AGENT_TOKEN',
    'wg_pubkey': '$WG_PUBKEY',
    'tunnel_ip': '10.0.0.1',
    'tunnel_subnet': '10.0.0.0/24',
    'version': '4.0.0',
    'installed_at': datetime.now().isoformat(),
    'diy': True,
    'is_cgnat': '$IS_CGNAT'
}
with open('$CONFIG_FILE', 'w') as f:
    json.dump(config, f, indent=2)
"
log "Config saved to $CONFIG_FILE"

# Save .env with DIY token
cat > "$ENV_FILE" << ENVEOF
DIY_TOKEN=$DIY_TOKEN
AGENT_TOKEN=$AGENT_TOKEN
PROVIDER_ID=$PROVIDER_ID
ENVEOF
chmod 600 "$ENV_FILE"

# ─── Create systemd service ─────────────────────────────────────────
info "Creating systemd service..."
cat > "/etc/systemd/system/${SERVICE_NAME}.service" << SVCEOF
[Unit]
Description=DeVpn Provider Agent
After=network-online.target wireguard.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/bin/python3 $INSTALL_DIR/dvpn-provider.py --agent
WorkingDirectory=$INSTALL_DIR
Restart=always
RestartSec=10
Environment=PYTHONUNBUFFERED=1

[Install]
WantedBy=multi-user.target
SVCEOF

systemctl daemon-reload
systemctl enable "$SERVICE_NAME"
systemctl restart "$SERVICE_NAME"
log "Service $SERVICE_NAME created and started"

# ─── Print summary ──────────────────────────────────────────────────
echo ""
echo "══════════════════════════════════════════════════════════"
echo -e "  ${GREEN}SETUP COMPLETE!${NC}"
echo "══════════════════════════════════════════════════════════"
echo ""
echo "  Provider ID:   $PROVIDER_ID"
echo "  Location:      $CITY, $COUNTRY"
echo "  Public IP:     ${PUBLIC_IP:-unknown}"
echo "  Tunnel:        10.0.0.1/24 :51820"
if [ "$PORT_FORWARD_NEEDED" = true ]; then
echo "  Connectivity:  PORT FORWARD NEEDED (UDP 51820)"
echo "  Help:          https://devpn.org/help/port-forward"
elif [ "$UPNP_ENABLED" = true ]; then
echo "  Connectivity:  UPnP (direct)"
fi
echo "  Config:        $CONFIG_FILE"
echo "  Service:       $SERVICE_NAME"
echo ""
echo "  Dashboard:     https://devpn.org/provider-dashboard"
echo ""
echo "  Your node is linked to your account automatically."
echo "  Earnings will appear on your provider dashboard."
echo ""
echo "══════════════════════════════════════════════════════════"
echo ""
