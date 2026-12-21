#!/bin/sh
# One-click, idempotent deployment for:
#   client -> Debian relay (nftables TCP/443) -> WireGuard -> landing Xray REALITY
#
# Run on the RELAY VPS as root:
#   sh /root/dsh-deploy.sh all
#
# The script copies itself to the landing VPS over SSH (stdin only). It needs
# root SSH key access from the relay to the landing VPS. On first use it creates
# /etc/dsh-relay/ssh/id_ed25519; add the printed .pub key to the landing VPS
# once, then run the same command again.
#
# Optional environment overrides:
#   RELAY_HOST=179.255.110.49
#   LANDING_HOST=45.196.237.209
#   LANDING_PORT=50235
#   CLIENT_PORT=18081
#   DSH_CLIENT_DIR=/root/vps-relay-client

set -eu

RELAY_HOST="${RELAY_HOST:-179.255.110.49}"
LANDING_HOST="${LANDING_HOST:-45.196.237.209}"
LANDING_PORT="${LANDING_PORT:-50235}"
CLIENT_PORT="${CLIENT_PORT:-18081}"
LANDING_USER="${LANDING_USER:-root}"
DSH_STATE_DIR="${DSH_STATE_DIR:-/etc/dsh-relay}"
DSH_CLIENT_DIR="${DSH_CLIENT_DIR:-/root/vps-relay-client}"
SSH_KEY="$DSH_STATE_DIR/ssh/id_ed25519"
SSH_KNOWN_HOSTS="$DSH_STATE_DIR/ssh/known_hosts"
XRAY_VERSION="v26.11.9"
DEFAULT_SNI="www.mozilla.org"

log() { printf '\n==> %s\n' "$*"; }
ok() { printf '    [OK] %s\n' "$*"; }
die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }
need_root() { [ "$(id -u)" = "0" ] || die "Run this script as root."; }
marker() {
    # marker "<captured text>" NAME
    printf '%s\n' "$1" | sed -n "s/^$2=//p" | tail -n 1
}

init_ssh_key() {
    install -d -m 0700 "$DSH_STATE_DIR" "$DSH_STATE_DIR/ssh"
    if [ ! -s "$SSH_KEY" ]; then
        command -v ssh-keygen >/dev/null 2>&1 || die "ssh-keygen is required on the relay."
        ssh-keygen -q -t ed25519 -N '' -C 'dsh-relay-deploy' -f "$SSH_KEY"
    fi
    chmod 600 "$SSH_KEY"
    chmod 644 "$SSH_KEY.pub"
    touch "$SSH_KNOWN_HOSTS"
    chmod 600 "$SSH_KNOWN_HOSTS"
}

landing_ssh() {
    # The remote command is passed as one argument to ssh.
    ssh -i "$SSH_KEY" \
        -o BatchMode=yes \
        -o IdentitiesOnly=yes \
        -o ConnectTimeout=15 \
        -o StrictHostKeyChecking=accept-new \
        -o UserKnownHostsFile="$SSH_KNOWN_HOSTS" \
        -o LogLevel=ERROR \
        -p "$LANDING_PORT" "$LANDING_USER@$LANDING_HOST" "$@"
}

print_auth_help() {
    printf '\n' >&2
    printf 'The relay needs SSH key access to the landing VPS.\n' >&2
    printf 'On the landing VPS, add this public key to /root/.ssh/authorized_keys:\n\n' >&2
    cat "$SSH_KEY.pub" >&2
    printf '\nThen run this script again on the relay.\n' >&2
}

check_landing_access() {
    init_ssh_key
    if ! landing_ssh 'true' >/dev/null 2>&1; then
        print_auth_help
        exit 2
    fi
    remote_os=$(landing_ssh 'cat /etc/alpine-release 2>/dev/null || true')
    [ -n "$remote_os" ] || die "SSH reached $LANDING_HOST:$LANDING_PORT, but it does not look like the Alpine landing VPS."
    ok "Relay -> landing SSH key authentication works (Alpine $remote_os)."
}

# ---------------------------------------------------------------------------
# Relay-side functions (Debian 13)
# ---------------------------------------------------------------------------

ensure_relay_wireguard() {
    need_root
    WG=/usr/local/bin/wg
    if [ ! -x "$WG" ]; then
        if command -v wg >/dev/null 2>&1; then
            WG=$(command -v wg)
        else
            command -v apt-get >/dev/null 2>&1 || die "apt-get not found on relay."
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -qq
            apt-get install -y -qq --no-install-recommends wireguard-tools
            WG=$(command -v wg)
        fi
    fi
    modprobe wireguard
    umask 077
    install -d -m 0700 /etc/wireguard
    if [ -s /etc/wireguard/wg0.key ]; then
        state=existing
    else
        "$WG" genkey > /etc/wireguard/wg0.key
        state=created
    fi
    chmod 600 /etc/wireguard/wg0.key
    RELAY_WG_BIN="$WG"
    RELAY_PUB=$("$WG" pubkey < /etc/wireguard/wg0.key)
    ok "Relay WireGuard key: $state."
}

configure_relay() {
    need_root
    umask 077

    tmp=$(mktemp)
    private=$(cat /etc/wireguard/wg0.key)
    printf '[Interface]\nListenPort = 51820\nPrivateKey = %s\n\n[Peer]\n# landing (Taiwan), initiates handshake from behind NAT\nPublicKey = %s\nAllowedIPs = 10.77.0.2/32\n' \
        "$private" "$LANDING_PUB" > "$tmp"
    relay_wg_changed=0
    if [ ! -f /etc/wireguard/wg0.conf ] || ! cmp -s "$tmp" /etc/wireguard/wg0.conf; then
        install -m 0600 "$tmp" /etc/wireguard/wg0.conf
        relay_wg_changed=1
    fi
    rm -f "$tmp"
    unset private

    sed "s|__WG__|$RELAY_WG_BIN|g" > /usr/local/sbin/dsh-wg0-up <<'EOF'
#!/bin/sh
set -eu
WG=__WG__
CONF=/etc/wireguard/wg0.conf
ADDR=10.77.0.1/30
if ! ip link show dev wg0 >/dev/null 2>&1; then
  modprobe wireguard
  ip link add dev wg0 type wireguard
fi
"$WG" setconf wg0 "$CONF"
ip addr replace "$ADDR" dev wg0
ip link set dev wg0 mtu 1420 up
EOF
    cat > /usr/local/sbin/dsh-wg0-down <<'EOF'
#!/bin/sh
if ip link show dev wg0 >/dev/null 2>&1; then
  ip link del dev wg0
fi
EOF
    chmod 755 /usr/local/sbin/dsh-wg0-up /usr/local/sbin/dsh-wg0-down

    cat > /etc/systemd/system/dsh-wg0.service <<'EOF'
[Unit]
Description=DSH WireGuard tunnel to landing VPS (wg0)
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/dsh-wg0-up
ExecStop=/usr/local/sbin/dsh-wg0-down

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable dsh-wg0.service >/dev/null 2>&1 || true
    if systemctl is-active --quiet dsh-wg0.service; then
        if [ "$relay_wg_changed" = "1" ]; then systemctl restart dsh-wg0.service; fi
    else
        systemctl start dsh-wg0.service
    fi
    ok "Relay WireGuard service is active."

    cat > /etc/sysctl.d/99-dsh-relay.conf <<'EOF'
# Enable IPv4 forwarding for the dedicated relay -> landing NAT path.
net.ipv4.ip_forward = 1
EOF
    sysctl -q -p /etc/sysctl.d/99-dsh-relay.conf

    tmp=$(mktemp)
    cat > "$tmp" <<'EOF'
table ip dsh_relay {
    chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
        iifname "eth0" tcp dport 443 counter dnat to 10.77.0.2:443 comment "DSH: public 443 to landing Xray"
    }
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        oifname "wg0" ip daddr 10.77.0.2 tcp dport 443 counter masquerade comment "DSH: relay-to-landing source NAT"
    }
    chain forward {
        type filter hook forward priority filter; policy accept;
        iifname "eth0" oifname "wg0" ip daddr 10.77.0.2 tcp dport 443 counter accept comment "DSH: relay to landing"
        ct state established,related counter accept comment "DSH: return flows"
    }
}
EOF
    relay_nat_changed=0
    if [ ! -f /etc/dsh-relay.nft ] || ! cmp -s "$tmp" /etc/dsh-relay.nft; then
        install -m 0600 "$tmp" /etc/dsh-relay.nft
        relay_nat_changed=1
    fi
    rm -f "$tmp"

    cat > /usr/local/sbin/dsh-relay-nat-up <<'EOF'
#!/bin/sh
set -eu
nft delete table ip dsh_relay 2>/dev/null || true
nft -f /etc/dsh-relay.nft
EOF
    cat > /usr/local/sbin/dsh-relay-nat-down <<'EOF'
#!/bin/sh
nft delete table ip dsh_relay 2>/dev/null || true
EOF
    chmod 755 /usr/local/sbin/dsh-relay-nat-up /usr/local/sbin/dsh-relay-nat-down

    cat > /etc/systemd/system/dsh-relay-nat.service <<'EOF'
[Unit]
Description=DSH TCP 443 relay to landing over WireGuard (nftables)
Wants=network-online.target dsh-wg0.service
After=network-online.target dsh-wg0.service
Requires=dsh-wg0.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/dsh-relay-nat-up
ExecReload=/usr/local/sbin/dsh-relay-nat-up
ExecStop=/usr/local/sbin/dsh-relay-nat-down

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable dsh-relay-nat.service >/dev/null 2>&1 || true
    if systemctl is-active --quiet dsh-relay-nat.service; then
        if [ "$relay_nat_changed" = "1" ] || ! nft list table ip dsh_relay >/dev/null 2>&1; then
            systemctl reload dsh-relay-nat.service
        fi
    else
        systemctl start dsh-relay-nat.service
    fi
    systemctl is-active --quiet dsh-relay-nat.service || die "dsh-relay-nat.service failed."
    ok "nftables TCP/443 relay is active; IPv4 forwarding is enabled."
}

wait_for_handshake() {
    i=0
    while [ "$i" -lt 15 ]; do
        ts=$("$RELAY_WG_BIN" show wg0 latest-handshakes 2>/dev/null | awk 'NR==1{print $2}' || true)
        case "${ts:-}" in
            ''|*[!0-9]*) ;;
            *) [ "$ts" -gt 0 ] && return 0 ;;
        esac
        i=$((i + 1))
        sleep 1
    done
    return 1
}

write_client_files() {
    umask 077
    mkdir -p "$DSH_CLIENT_DIR"
    chmod 700 "$DSH_CLIENT_DIR"
    client_json="$DSH_CLIENT_DIR/xray-client.json"
    cat > "$client_json" <<EOF
{
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "listen": "127.0.0.1",
      "port": $CLIENT_PORT,
      "protocol": "socks",
      "settings": {
        "auth": "noauth",
        "udp": true,
        "userLevel": 0
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "routeOnly": true
      }
    }
  ],
  "outbounds": [
    {
      "tag": "proxy",
      "protocol": "vless",
      "settings": {
        "vnext": [
          {
            "address": "$RELAY_HOST",
            "port": 443,
            "users": [
              {
                "id": "$XRAY_UUID",
                "encryption": "none",
                "flow": "xtls-rprx-vision"
              }
            ]
          }
        ]
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "serverName": "$XRAY_SNI",
          "fingerprint": "chrome",
          "publicKey": "$XRAY_PUBLIC",
          "shortId": "$XRAY_SHORT",
          "spiderX": "/"
        }
      }
    }
  ],
  "routing": {
    "rules": []
  }
}
EOF
    chmod 600 "$client_json"
    printf 'vless://%s@%s:443?encryption=none&flow=xtls-rprx-vision&security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s&spx=%%2F&type=tcp#Taiwan-via-Relay\n' \
        "$XRAY_UUID" "$RELAY_HOST" "$XRAY_SNI" "$XRAY_PUBLIC" "$XRAY_SHORT" \
        > "$DSH_CLIENT_DIR/vless-reality-uri.txt"
    chmod 600 "$DSH_CLIENT_DIR/vless-reality-uri.txt"
}

main() {
    need_root
    [ -r /etc/debian_version ] && command -v systemctl >/dev/null 2>&1 \
        || die "Run this command on the Debian relay VPS."
    [ -f "$0" ] || die "Save this script to a file and run it as: sh /root/dsh-deploy.sh all"
    case "$CLIENT_PORT" in ''|*[!0-9]*) die "CLIENT_PORT must be numeric." ;; esac
    [ "$CLIENT_PORT" -ge 1024 ] && [ "$CLIENT_PORT" -le 65535 ] || die "CLIENT_PORT is out of range."

    log "Checking relay -> landing SSH key access"
    check_landing_access

    log "Preparing WireGuard on the relay"
    ensure_relay_wireguard

    log "Preparing WireGuard and Xray on the landing VPS over SSH"
    if ! landing_out=$(landing_ssh 'sh -s -- _landing_ensure_wg' < "$0"); then
        die "Landing WireGuard preparation failed."
    fi
    LANDING_PUB=$(marker "$landing_out" DSH_WG_PUB)
    [ -n "$LANDING_PUB" ] || die "Landing did not return a WireGuard public key."
    ok "Landing WireGuard key is ready."

    log "Configuring WireGuard and TCP/443 forwarding on the relay"
    configure_relay

    log "Configuring WireGuard and Xray REALITY on the landing VPS"
    if ! landing_out=$(landing_ssh "DSH_RELAY_PUB='$RELAY_PUB' DSH_RELAY_HOST='$RELAY_HOST' sh -s -- _landing_configure" < "$0"); then
        die "Landing configuration failed."
    fi
    XRAY_UUID=$(marker "$landing_out" DSH_XRAY_UUID)
    XRAY_PUBLIC=$(marker "$landing_out" DSH_XRAY_PUBLIC)
    XRAY_SHORT=$(marker "$landing_out" DSH_XRAY_SHORT)
    XRAY_SNI=$(marker "$landing_out" DSH_XRAY_SNI)
    [ -n "$XRAY_UUID" ] && [ -n "$XRAY_PUBLIC" ] && [ -n "$XRAY_SHORT" ] && [ -n "$XRAY_SNI" ] \
        || die "Landing did not return complete client connection parameters."
    ok "Landing WireGuard, Xray service and/or existing credentials are ready."

    log "Waiting for an authenticated WireGuard handshake"
    wait_for_handshake || die "WireGuard handshake did not complete within 15 seconds. Check UDP/51820 connectivity."
    ok "WireGuard handshake completed."

    log "Writing client configuration on the relay"
    write_client_files
    ok "Client files written with mode 0600 to $DSH_CLIENT_DIR"

    printf '\n============================================================\n'
    printf 'Deployment completed successfully.\n'
    printf '  Public entry: %s:443 (TCP, VLESS+REALITY)\n' "$RELAY_HOST"
    printf '  Tunnel:       UDP/51820, 10.77.0.1 -> 10.77.0.2\n'
    printf '  Exit server:  Xray on landing tunnel address 10.77.0.2:443\n'
    printf '  Client JSON:  %s/xray-client.json\n' "$DSH_CLIENT_DIR"
    printf '  Share URI:    %s/vless-reality-uri.txt\n' "$DSH_CLIENT_DIR"
    printf 'The landing public egress IP is dynamic and is never stored here.\n'
    printf 'Client files contain access credentials; keep them private.\n'
}

# ---------------------------------------------------------------------------
# Landing-side stages. These are executed over SSH by the relay-side main().
# Only public connection parameters are printed to stdout as DSH_* markers.
# ---------------------------------------------------------------------------

_landing_ensure_wg() {
    need_root
    [ "$(uname -m)" = "x86_64" ] || { echo "Landing must be x86_64." >&2; exit 1; }
    if ! command -v wg >/dev/null 2>&1; then
        command -v apk >/dev/null 2>&1 || { echo "apk not found on landing." >&2; exit 1; }
        apk add --no-cache wireguard-tools >/dev/null 2>&1 || { echo "apk add wireguard-tools failed." >&2; exit 1; }
    fi
    WG=$(command -v wg)
    umask 077
    mkdir -p /etc/wireguard
    chmod 700 /etc/wireguard
    if [ -s /etc/wireguard/wg0.key ]; then
        state=existing
    else
        "$WG" genkey > /etc/wireguard/wg0.key
        state=created
    fi
    chmod 600 /etc/wireguard/wg0.key
    printf 'DSH_WG_PUB=%s\n' "$("$WG" pubkey < /etc/wireguard/wg0.key)"
    printf 'DSH_WG_KEY_STATE=%s\n' "$state"
}

_landing_install_xray() {
    X=/usr/local/bin/xray
    if [ -x "$X" ] && "$X" version 2>/dev/null | grep -q '26\.11\.9' \
        && [ -s /usr/local/share/xray/geoip.dat ] && [ -s /usr/local/share/xray/geosite.dat ]; then
        return 0
    fi
    if ! command -v curl >/dev/null 2>&1; then
        apk add --no-cache curl ca-certificates >/dev/null 2>&1 || { echo "Could not install curl on landing." >&2; exit 1; }
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        apk add --no-cache python3 >/dev/null 2>&1 || { echo "Could not install python3 on landing." >&2; exit 1; }
    fi
    work=/tmp/dsh-xray-install
    rm -rf "$work"
    mkdir -p "$work"
    curl -fsSL --retry 3 --connect-timeout 15 --max-time 180 -o "$work/xray.zip" \
        "https://github.com/XTLS/Xray-core/releases/download/$XRAY_VERSION/Xray-linux-64.zip" || { echo "Xray download failed." >&2; exit 1; }
    curl -fsSL --retry 3 --connect-timeout 15 --max-time 30 -o "$work/xray.zip.dgst" \
        "https://github.com/XTLS/Xray-core/releases/download/$XRAY_VERSION/Xray-linux-64.zip.dgst" || { echo "Xray checksum download failed." >&2; exit 1; }
    actual=$(sha256sum "$work/xray.zip" | awk '{print $1}')
    expected=$(sed -n 's/^SHA2-256= *//p' "$work/xray.zip.dgst" | tr -d '\r\n')
    if [ -z "$expected" ] || [ "$actual" != "$expected" ]; then
        rm -rf "$work"
        echo "Xray archive SHA-256 verification failed." >&2
        exit 1
    fi
    python3 -m zipfile -e "$work/xray.zip" "$work/unpacked" || { echo "Could not unpack Xray archive." >&2; exit 1; }
    [ -s "$work/unpacked/xray" ] || { echo "Xray archive missing binary." >&2; exit 1; }
    install -d -m 0755 /usr/local/bin /usr/local/share/xray /etc/xray /var/log/xray
    install -m 0755 "$work/unpacked/xray" /usr/local/bin/xray
    install -m 0644 "$work/unpacked/geoip.dat" /usr/local/share/xray/geoip.dat
    install -m 0644 "$work/unpacked/geosite.dat" /usr/local/share/xray/geosite.dat
    rm -rf "$work"
}

_landing_configure() {
    need_root
    : "${DSH_RELAY_PUB:?Missing relay public key}"
    : "${DSH_RELAY_HOST:?Missing relay host}"
    RELAY_PUB="$DSH_RELAY_PUB"
    RELAY_HOST="$DSH_RELAY_HOST"
    X=/usr/local/bin/xray
    CFG=/etc/xray/config.json

    umask 077
    tmp=$(mktemp)
    private=$(cat /etc/wireguard/wg0.key)
    printf '[Interface]\nPrivateKey = %s\nAddress = 10.77.0.2/30\nMTU = 1420\n\n[Peer]\n# relay (DMIT)\nPublicKey = %s\nEndpoint = %s:51820\nAllowedIPs = 10.77.0.1/32\nPersistentKeepalive = 25\n' \
        "$private" "$RELAY_PUB" "$RELAY_HOST" > "$tmp"
    changed=0
    if [ ! -f /etc/wireguard/wg0.conf ] || ! cmp -s "$tmp" /etc/wireguard/wg0.conf; then
        install -m 0600 "$tmp" /etc/wireguard/wg0.conf
        changed=1
    fi
    rm -f "$tmp"
    unset private

    ln -sf /etc/init.d/wg-quick /etc/init.d/wg-quick.wg0
    rc-update add wg-quick.wg0 default >/dev/null 2>&1 || true
    if rc-service wg-quick.wg0 status >/dev/null 2>&1; then
        if [ "$changed" = "1" ]; then rc-service wg-quick.wg0 restart >/dev/null; fi
    else
        rc-service wg-quick.wg0 start >/dev/null
    fi

    _landing_install_xray
    [ -x "$X" ] || { echo "Xray binary missing after installation." >&2; exit 1; }

    if [ -s "$CFG" ]; then
        config_state=existing
        vals=$(python3 - "$CFG" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
i = c["inbounds"][0]
r = i["streamSettings"]["realitySettings"]
print("uuid=" + i["settings"]["clients"][0]["id"])
print("priv=" + r["privateKey"])
print("short=" + r["shortIds"][0])
print("sni=" + r["serverNames"][0])
PY
)
        XRAY_UUID=$(printf '%s\n' "$vals" | sed -n 's/^uuid=//p')
        private=$(printf '%s\n' "$vals" | sed -n 's/^priv=//p')
        XRAY_SHORT=$(printf '%s\n' "$vals" | sed -n 's/^short=//p')
        XRAY_SNI=$(printf '%s\n' "$vals" | sed -n 's/^sni=//p')
        XRAY_PUBLIC=$("$X" x25519 -i "$private" | sed -n 's/^Password (PublicKey): //p')
        unset private vals
        [ -n "$XRAY_UUID" ] && [ -n "$XRAY_PUBLIC" ] && [ -n "$XRAY_SHORT" ] && [ -n "$XRAY_SNI" ] \
            || { echo "Existing Xray config is incomplete." >&2; exit 1; }
        chmod 600 "$CFG"
        if ! XRAY_LOCATION_ASSET=/usr/local/share/xray "$X" run -test -c "$CFG" >/tmp/dsh-xray-test.log 2>&1; then
            cat /tmp/dsh-xray-test.log >&2
            rm -f /tmp/dsh-xray-test.log
            echo "Existing Xray configuration failed validation." >&2
            exit 1
        fi
        rm -f /tmp/dsh-xray-test.log
        xray_needs_restart=0
    else
        config_state=new
        XRAY_UUID=$("$X" uuid | tail -n 1)
        keypair=$("$X" x25519)
        private=$(printf '%s\n' "$keypair" | sed -n 's/^PrivateKey: //p')
        XRAY_PUBLIC=$(printf '%s\n' "$keypair" | sed -n 's/^Password (PublicKey): //p')
        unset keypair
        XRAY_SHORT=$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')
        XRAY_SNI="$DEFAULT_SNI"
        [ -n "$XRAY_UUID" ] && [ -n "$private" ] && [ -n "$XRAY_PUBLIC" ] && [ -n "$XRAY_SHORT" ] \
            || { echo "Failed to generate Xray credentials." >&2; exit 1; }
        mkdir -p /etc/xray /var/log/xray
        chmod 700 /etc/xray
        tmp=$(mktemp)
        cat > "$tmp" <<EOF
{
  "log": {
    "loglevel": "warning",
    "access": "none",
    "error": "/var/log/xray/error.log"
  },
  "inbounds": [
    {
      "tag": "vless-reality-taiwan",
      "listen": "10.77.0.2",
      "port": 443,
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "$XRAY_UUID",
            "flow": "xtls-rprx-vision",
            "email": "default-client"
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "dest": "$XRAY_SNI:443",
          "xver": 0,
          "serverNames": ["$XRAY_SNI"],
          "privateKey": "$private",
          "shortIds": ["$XRAY_SHORT"]
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "routeOnly": false
      }
    }
  ],
  "outbounds": [
    {
      "tag": "direct",
      "protocol": "freedom"
    },
    {
      "tag": "block",
      "protocol": "blackhole"
    }
  ],
  "routing": {
    "domainStrategy": "AsIs",
    "rules": [
      {
        "type": "field",
        "ip": ["geoip:private"],
        "outboundTag": "block"
      }
    ]
  }
}
EOF
        unset private
        if ! XRAY_LOCATION_ASSET=/usr/local/share/xray "$X" run -test -c "$tmp" >/tmp/dsh-xray-test.log 2>&1; then
            cat /tmp/dsh-xray-test.log >&2
            rm -f "$tmp" /tmp/dsh-xray-test.log
            echo "Generated Xray configuration failed validation." >&2
            exit 1
        fi
        rm -f /tmp/dsh-xray-test.log
        install -m 0600 "$tmp" "$CFG"
        rm -f "$tmp"
        xray_needs_restart=1
    fi

    cat > /etc/init.d/xray <<'EOF'
#!/sbin/openrc-run
name="Xray VLESS REALITY"
description="Xray VLESS REALITY exit server (WireGuard-only listener)"
command="/usr/local/bin/xray"
command_args="run -c /etc/xray/config.json"
command_user="root"
pidfile="/run/xray.pid"
export XRAY_LOCATION_ASSET="/usr/local/share/xray"
supervisor=supervise-daemon
respawn_delay=3
respawn_max=0

depend() {
    need net wg-quick.wg0
    after wg-quick.wg0
}
EOF
    chmod 755 /etc/init.d/xray
    rc-update add xray default >/dev/null 2>&1 || true
    if rc-service xray status >/dev/null 2>&1; then
        if [ "$xray_needs_restart" = "1" ]; then rc-service xray restart >/dev/null; fi
    else
        rc-service xray start >/dev/null
    fi
    rc-service wg-quick.wg0 status >/dev/null 2>&1 || { echo "Landing WireGuard failed to start." >&2; exit 1; }
    rc-service xray status >/dev/null 2>&1 || { echo "Landing Xray failed to start." >&2; exit 1; }

    printf 'DSH_CONFIG_STATE=%s\n' "$config_state"
    printf 'DSH_XRAY_UUID=%s\n' "$XRAY_UUID"
    printf 'DSH_XRAY_PUBLIC=%s\n' "$XRAY_PUBLIC"
    printf 'DSH_XRAY_SHORT=%s\n' "$XRAY_SHORT"
    printf 'DSH_XRAY_SNI=%s\n' "$XRAY_SNI"
}

case "${1:-all}" in
    all)
        main
        ;;
    public-key)
        init_ssh_key
        cat "$SSH_KEY.pub"
        ;;
    _landing_ensure_wg)
        _landing_ensure_wg
        ;;
    _landing_configure)
        _landing_configure
        ;;
    *)
        printf 'Usage: sh %s [all|public-key]\n' "$0" >&2
        exit 2
        ;;
esac
