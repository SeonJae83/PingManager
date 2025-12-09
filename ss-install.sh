#!/usr/bin/env bash
set -euo pipefail

echo "====================================================="
echo "  Shadowsocks Multi-User Manager - FULL Installation  "
echo "====================================================="

INSTALL_BIN="/usr/local/sbin"
USERBASE="/etc/shadowsocks-libev"

echo "[STEP 1] Installing required packages..."
apt update -y
apt install -y shadowsocks-libev jq openssl

mkdir -p "$INSTALL_BIN" "$USERBASE"

###############################################################
# 기본 config.json 제거 + 기본 서비스 비활성화
###############################################################
echo "[STEP] Removing default Shadowsocks config.json and disabling default service..."
rm -f /etc/shadowsocks-libev/config.json 2>/dev/null || true
systemctl stop shadowsocks-libev 2>/dev/null || true
systemctl disable shadowsocks-libev 2>/dev/null || true

###############################################################
# 1. ss-findport (10001~11999 랜덤 셔플 + Retry 10회)
###############################################################
cat > "${INSTALL_BIN}/ss-findport" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

USERBASE="/etc/shadowsocks-libev"
IFACE="${1:-}"

if [ -z "$IFACE" ]; then
    echo "[ERROR] Usage: ss-findport <iface>" >&2
    exit 1
fi

declare -A USED

# 1) Shadowsocks JSON 사용 포트 제외
for f in "$USERBASE"/*__"${IFACE}".json; do
    [ -e "$f" ] || continue
    PORT=$(jq -r '.server_port // empty' "$f" 2>/dev/null || true)
    [[ "$PORT" =~ ^[0-9]+$ ]] && USED["$PORT"]=1
done

# 2) OS LISTEN 중인 포트 제외
while read -r port; do
    USED["$port"]=1
done < <(ss -lntH | awk '{print $4}' | sed 's/.*://g' | grep -E '^[0-9]+$' || true)

generate_shuffled_ports() {
    seq 10001 11999 | shuf
}

# 3) Retry 10회
for ((try=1; try<=10; try++)); do
    while read -r p; do
        if [[ -z "${USED[$p]+x}" ]]; then
            echo "$p"
            exit 0
        fi
    done < <(generate_shuffled_ports)
done

echo "[ERROR] No available random port in range 10001-11999 after 10 retries" >&2
exit 1
EOF
chmod +x "${INSTALL_BIN}/ss-findport"

###############################################################
# 2. ss-add (User 생성) - server/local_address = 인터페이스 IP
###############################################################
cat > "${INSTALL_BIN}/ss-add" <<'EOF'
#!/usr/bin/env bash

set -u

IFACE="${1:-}"
USER="${2:-}"

if [ -z "$IFACE" ] || [ -z "$USER" ]; then
    echo "[USAGE] ss-add <iface> <user>" >&2
    exit 1
fi

USERBASE="/etc/shadowsocks-libev"
mkdir -p "$USERBASE"

JSON_PATH="${USERBASE}/${USER}__${IFACE}.json"
SERVICE_NAME="ss@${USER}__${IFACE}.service"

# 중복 생성 금지
if [ -f "$JSON_PATH" ]; then
    echo "[ERROR] Config already exists: $JSON_PATH" >&2
    exit 1
fi

# 인터페이스 IP 자동 감지
IPADDR=$(ip -4 addr show "$IFACE" 2>/dev/null | grep -oP '(?<=inet\s)\d+(\.\d+){3}' | head -n1)
if [ -z "$IPADDR" ]; then
    echo "[ERROR] Could not detect IPv4 for $IFACE" >&2
    exit 1
fi

PORT=$(/usr/local/sbin/ss-findport "$IFACE")
PASSWORD=$(openssl rand -base64 12)

cat > "$JSON_PATH" <<EOJ
{
    "server": "$IPADDR",
    "server_port": $PORT,
    "password": "$PASSWORD",
    "timeout": 300,
    "method": "aes-256-gcm",
    "mode": "tcp_and_udp",
    "fast_open": false,
    "no_delay": true,
    "local_address": "$IPADDR"
}
EOJ

cat > "/etc/systemd/system/${SERVICE_NAME}" <<EOS
[Unit]
Description=Shadowsocks-Libev Instance (${USER} on ${IFACE})
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/usr/bin/ss-server -c ${JSON_PATH}
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOS

systemctl daemon-reload
systemctl enable --now "$SERVICE_NAME"

echo "[SUCCESS] User added: $USER on $IFACE"
echo "          Port: $PORT"
echo "          Password: $PASSWORD"
echo "          Bind IP: $IPADDR"
echo "          Config: $JSON_PATH"
EOF
chmod +x "${INSTALL_BIN}/ss-add"

###############################################################
# 3. ss-del (User 삭제)
###############################################################
cat > "${INSTALL_BIN}/ss-del" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

IFACE="${1:-}"
USER="${2:-}"

if [ -z "$IFACE" ] || [ -z "$USER" ]; then
    echo "[USAGE] ss-del <iface> <user>" >&2
    exit 1
fi

JSON_PATH="/etc/shadowsocks-libev/${USER}__${IFACE}.json"
SERVICE="ss@${USER}__${IFACE}.service"

systemctl stop "$SERVICE" 2>/dev/null || true
systemctl disable "$SERVICE" 2>/dev/null || true
rm -f "/etc/systemd/system/$SERVICE"
rm -f "$JSON_PATH"

systemctl daemon-reload

echo "[SUCCESS] Removed user: $USER on $IFACE"
EOF
chmod +x "${INSTALL_BIN}/ss-del"

###############################################################
# 4. ss-list
###############################################################
cat > "${INSTALL_BIN}/ss-list" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

USERBASE="/etc/shadowsocks-libev"

echo "=== Active Shadowsocks Users ==="
for f in "$USERBASE"/*.json; do
    [ -e "$f" ] || continue
    base=$(basename "$f")
    USER="${base%%__*}"
    IFACE="${base#*__}"
    IFACE="${IFACE%.json}"
    PORT=$(jq -r '.server_port' "$f")
    SERVER_IP=$(jq -r '.server' "$f")
    echo "User: $USER | IFACE: $IFACE | BindIP: $SERVER_IP | Port: $PORT"
done
EOF
chmod +x "${INSTALL_BIN}/ss-list"

###############################################################
# 5. ss-ipupdate (부팅 후 인터페이스 IP 자동 동기화)
###############################################################
cat > "${INSTALL_BIN}/ss-ipupdate" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

USERBASE="/etc/shadowsocks-libev"
echo "[INFO] ss-ipupdate: checking interface IP changes..."

for f in "$USERBASE"/*.json; do
    [ -e "$f" ] || continue

    base=$(basename "$f")
    USER="${base%%__*}"
    IFACE="${base#*__}"
    IFACE="${IFACE%.json}"

    CUR_IP=$(ip -4 addr show "$IFACE" | grep -oP '(?<=inet\s)\d+(\.\d+){3}' | head -n1)

    if [ -z "$CUR_IP" ]; then
        echo "[WARN] $IFACE has no IPv4 — skipping"
        continue
    fi

    OLD_SERVER=$(jq -r '.server' "$f")
    OLD_LOCAL=$(jq -r '.local_address' "$f")

    if [ "$OLD_SERVER" = "$CUR_IP" ] && [ "$OLD_LOCAL" = "$CUR_IP" ]; then
        continue
    fi

    echo "[UPDATE] $f: ($OLD_SERVER/$OLD_LOCAL) → $CUR_IP"

    TMP="${f}.tmp"
    jq --arg ip "$CUR_IP" '.server=$ip | .local_address=$ip' "$f" > "$TMP"
    mv "$TMP" "$f"

    systemctl restart "ss@${USER}__${IFACE}.service"
done

echo "[INFO] ss-ipupdate complete."
EOF
chmod +x "${INSTALL_BIN}/ss-ipupdate"

###############################################################
# 6. systemd timer for ss-ipupdate
###############################################################
cat > /etc/systemd/system/ss-ipupdate.service <<'EOF'
[Unit]
Description=Sync Shadowsocks JSON with interface IPs
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/ss-ipupdate
EOF

cat > /etc/systemd/system/ss-ipupdate.timer <<'EOF'
[Unit]
Description=Run ss-ipupdate 60s after boot

[Timer]
OnBootSec=60
Unit=ss-ipupdate.service

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable --now ss-ipupdate.timer

###############################################################
# 7. ss-uninstall (shadowsocks-libev만 삭제, 대기 없음)
###############################################################
cat > "${INSTALL_BIN}/ss-uninstall" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

echo "[WARNING] This will remove all Shadowsocks configs & services immediately."

USERBASE="/etc/shadowsocks-libev"

# Stop & disable ss-ipupdate timer/service
systemctl stop ss-ipupdate.timer 2>/dev/null || true
systemctl disable ss-ipupdate.timer 2>/dev/null || true
systemctl stop ss-ipupdate.service 2>/dev/null || true
systemctl disable ss-ipupdate.service 2>/dev/null || true

rm -f /etc/systemd/system/ss-ipupdate.service
rm -f /etc/systemd/system/ss-ipupdate.timer

# Stop all ss@ services
systemctl list-units --type=service | grep 'ss@' | awk '{print $1}' | while read -r S; do
    systemctl stop "$S" || true
    systemctl disable "$S" || true
    rm -f "/etc/systemd/system/$S"
done

# Remove JSON configs
rm -rf "$USERBASE"

# Remove management utilities
rm -f /usr/local/sbin/ss-findport \
      /usr/local/sbin/ss-add \
      /usr/local/sbin/ss-del \
      /usr/local/sbin/ss-list \
      /usr/local/sbin/ss-ipupdate \
      /usr/local/sbin/ss-uninstall

systemctl daemon-reload

echo "[STEP] Removing shadowsocks-libev package only..."
apt remove --purge -y shadowsocks-libev || true
apt autoremove -y || true

echo "[DONE] Shadowsocks has been fully removed."
EOF

chmod +x "${INSTALL_BIN}/ss-uninstall"


###############################################################
# END
###############################################################
echo ""
echo "[INSTALL COMPLETE]"
echo "Commands available:"
echo "  ss-add <iface> <user>"
echo "  ss-del <iface> <user>"
echo "  ss-list"
echo "  ss-uninstall"
echo ""
echo "[READY]"
