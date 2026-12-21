#!/bin/sh
set -eu

SS_METHOD="chacha20-ietf-poly1305"
LANDING_CONFIG="/etc/ssserver/config.json"

usage() {
  echo "用法：$0" >&2
  echo "请在落地机上以 root 运行。" >&2
  exit 2
}

require_root() {
  if [ "$(id -u)" -ne 0 ]; then
    echo "请以 root 运行。" >&2
    exit 1
  fi
}

prompt_port() {
  variable_name=$1
  label=$2
  default_value=$3
  supplied_value=$4

  if [ -n "$supplied_value" ]; then
    port_value=$supplied_value
  else
    printf "%s [%s]：" "$label" "$default_value"
    IFS= read -r port_value || {
      echo "无法读取端口。" >&2
      exit 1
    }
    port_value=${port_value:-$default_value}
  fi

  case "$port_value" in
    ""|*[!0-9]*)
      echo "$label 必须是 1 到 65535 之间的数字。" >&2
      exit 1
      ;;
  esac
  while [ "${#port_value}" -gt 1 ] && [ "${port_value#0}" != "$port_value" ]; do
    port_value=${port_value#0}
  done
  if [ "${#port_value}" -gt 5 ] || [ "$port_value" -lt 1 ] || [ "$port_value" -gt 65535 ]; then
    echo "$label 必须是 1 到 65535 之间的数字。" >&2
    exit 1
  fi
  PORT_RESULT=$port_value
}

prompt_landing_host() {
  detected_host=""
  if command -v curl >/dev/null 2>&1; then
    detected_host=$(curl -4fsS --max-time 5 https://api.ipify.org 2>/dev/null || true)
  fi
  if [ -z "$detected_host" ] && command -v wget >/dev/null 2>&1; then
    detected_host=$(wget -qO- -T 5 https://api.ipify.org 2>/dev/null || true)
  fi

  case "$detected_host" in
    ""|*[!0-9.]*)
      detected_host=""
      ;;
  esac

  if [ -n "${LANDING_HOST:-}" ]; then
    host_value=$LANDING_HOST
  elif [ -n "$detected_host" ]; then
    host_value=$detected_host
    printf "已自动检测本机公网地址：%s\n" "$host_value"
  else
    printf "请输入落地机公网 IPv4 地址或域名："
    IFS= read -r host_value || {
      echo "无法读取落地机地址。" >&2
      exit 1
    }
  fi

  case "$host_value" in
    ""|*[!A-Za-z0-9.-]*)
      echo "请输入仅包含字母、数字、点或连字符的公网 IPv4 地址或域名。" >&2
      exit 1
      ;;
  esac
  if [ "${#host_value}" -gt 253 ]; then
    echo "落地机地址过长。" >&2
    exit 1
  fi
  LANDING_HOST=$host_value
}

generate_shared_password() {
  if [ ! -r /dev/urandom ] || ! command -v od >/dev/null 2>&1 || ! command -v tr >/dev/null 2>&1; then
    echo "无法生成随机密码，系统缺少 /dev/urandom、od 或 tr。" >&2
    exit 1
  fi
  SS_PASSWORD=$(od -An -N32 -tx1 /dev/urandom | tr -d '[:space:]')
  if [ "${#SS_PASSWORD}" -ne 64 ]; then
    echo "随机密码生成失败。" >&2
    exit 1
  fi
}

install_landing_server() {
  if [ -x /sbin/openrc-run ] || command -v apk >/dev/null 2>&1; then
    if ! command -v ssserver >/dev/null 2>&1; then
      apk add --no-cache shadowsocks-rust-ssserver
    fi
    LANDING_SERVER_BIN="$(command -v ssserver)"
    LANDING_INIT="openrc"
    return
  fi

  if command -v systemctl >/dev/null 2>&1 && command -v apt-get >/dev/null 2>&1; then
    if ! command -v ss-server >/dev/null 2>&1; then
      apt-get update
      DEBIAN_FRONTEND=noninteractive apt-get install -y shadowsocks-libev
    fi
    LANDING_SERVER_BIN="$(command -v ss-server)"
    LANDING_INIT="systemd"
    return
  fi

  echo "落地机需使用 Alpine/OpenRC 或 Debian、Ubuntu/systemd。" >&2
  exit 1
}

setup_landing_server() {
  require_root
  prompt_landing_host
  prompt_port LANDING_SS_PORT "落地机 SS 监听端口" "8443" "${LANDING_SS_PORT:-}"
  LANDING_SS_PORT=$PORT_RESULT
  prompt_port RELAY_VLESS_PORT "中转机 VLESS 入站端口" "8443" "${RELAY_VLESS_PORT:-}"
  RELAY_VLESS_PORT=$PORT_RESULT
  generate_shared_password
  install_landing_server

  config_dir=${LANDING_CONFIG%/*}
  mkdir -p "$config_dir"
  if [ -f "$LANDING_CONFIG" ]; then
    cp -a "$LANDING_CONFIG" "$LANDING_CONFIG.bak.$(date +%Y%m%d%H%M%S)"
  fi

  umask 077
  cat > "$LANDING_CONFIG" <<EOF
{
  "server": "0.0.0.0",
  "server_port": $LANDING_SS_PORT,
  "password": "$SS_PASSWORD",
  "method": "$SS_METHOD",
  "mode": "tcp_only",
  "timeout": 300
}
EOF
  chmod 600 "$LANDING_CONFIG"

  if [ "$LANDING_INIT" = "openrc" ]; then
    cat > /etc/init.d/ssserver <<EOF
#!/sbin/openrc-run
description="Shadowsocks landing service"
command="$LANDING_SERVER_BIN"
command_args="-c $LANDING_CONFIG"
command_background="yes"
pidfile="/run/ssserver.pid"
output_log="/var/log/ssserver.log"
error_log="/var/log/ssserver.log"

depend() {
  need net
}
EOF
    chmod 755 /etc/init.d/ssserver
    rc-update add ssserver default
    rc-service ssserver restart >/dev/null 2>&1 || rc-service ssserver start
  else
    cat > /etc/systemd/system/ss-landing.service <<EOF
[Unit]
Description=Shadowsocks landing service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=$LANDING_SERVER_BIN -c $LANDING_CONFIG
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable ss-landing.service
    systemctl restart ss-landing.service || systemctl start ss-landing.service
    systemctl is-active --quiet ss-landing.service
  fi

  if command -v ss >/dev/null 2>&1; then
    ss -lnt | grep -q ":$LANDING_SS_PORT" || {
      echo "SS 未能监听 TCP 端口 $LANDING_SS_PORT。" >&2
      exit 1
    }
  fi

  echo "落地机 SS 已启动，监听 TCP 端口 $LANDING_SS_PORT。"
  printf "\n已自动生成两端共用的 SS 密码，请复制保存，稍后在中转机提示时粘贴：\n%s\n\n" "$SS_PASSWORD"
}

emit_relay_setup() {
  printf "\n# 请把下面整段内容复制到中转机的 root 终端执行。\n"
  printf "LANDING_HOST='%s' LANDING_SS_PORT='%s' RELAY_VLESS_PORT='%s' sh -s <<'RELAY_SETUP'\n" \
    "$LANDING_HOST" "$LANDING_SS_PORT" "$RELAY_VLESS_PORT"
  cat <<'RELAY_SETUP'
#!/bin/sh
set -eu

CONFIG="/etc/sing-box/japan-egress/sing-box.json"
SERVICE="japan-egress-singbox.service"
INBOUND_TAG="vless-japan-egress"
OUTBOUND_TAG="japan-socks"
SS_METHOD="chacha20-ietf-poly1305"

if [ "$(id -u)" -ne 0 ]; then
  echo "请在中转机的 root 终端执行这段内容。" >&2
  exit 1
fi
if [ ! -f "$CONFIG" ] || ! command -v python3 >/dev/null 2>&1 || ! command -v systemctl >/dev/null 2>&1; then
  echo "中转机需要已有 sing-box 配置、Python 3 和 systemd。" >&2
  exit 1
fi

SING_BOX="/etc/sing-box/bin/sing-box"
if [ ! -x "$SING_BOX" ]; then
  SING_BOX="$(command -v sing-box || true)"
fi
if [ -z "$SING_BOX" ]; then
  echo "未找到 sing-box 可执行文件。" >&2
  exit 1
fi

SS_PASSWORD="$(python3 -c 'import getpass; print(getpass.getpass("请输入落地机上设置的同一条 SS 密码："))')"
SING_BOX_VERSION="$("$SING_BOX" version 2>/dev/null | sed -n '1p')"
export SS_PASSWORD LANDING_HOST LANDING_SS_PORT RELAY_VLESS_PORT SS_METHOD INBOUND_TAG OUTBOUND_TAG SING_BOX_VERSION

python3 - <<'PY'
import os
import socket

password = os.environ["SS_PASSWORD"]
if len(password) < 32 or any(c not in "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-" for c in password):
    raise SystemExit("密码需与落地机一致，至少 32 位，并且只能包含字母、数字、下划线或连字符。")
with socket.create_connection((os.environ["LANDING_HOST"], int(os.environ["LANDING_SS_PORT"])), timeout=5):
    pass
print("已连通落地机 SS TCP 端口。")
PY

BACKUP="$CONFIG.bak.landing.$(date +%Y%m%d%H%M%S)"
cp -a "$CONFIG" "$BACKUP"
python3 - "$CONFIG" <<'PY'
import json
import os
import re
import sys

path = sys.argv[1]
with open(path, encoding="utf-8") as f:
    data = json.load(f)

inbounds = data.get("inbounds", [])
inbound_matches = [x for x in inbounds if x.get("tag") == os.environ["INBOUND_TAG"]]
if len(inbound_matches) != 1:
    raise SystemExit("未找到唯一的中转机 VLESS 入站，配置未修改。")
inbound_matches[0]["listen_port"] = int(os.environ["RELAY_VLESS_PORT"])

outbounds = data.get("outbounds", [])
outbound_matches = [x for x in outbounds if x.get("tag") == os.environ["OUTBOUND_TAG"]]
if len(outbound_matches) != 1:
    raise SystemExit("未找到唯一的 SS 出站，配置未修改。")
outbound_matches[0].clear()
outbound_matches[0].update({
    "type": "shadowsocks",
    "tag": os.environ["OUTBOUND_TAG"],
    "server": os.environ["LANDING_HOST"],
    "server_port": int(os.environ["LANDING_SS_PORT"]),
    "method": os.environ["SS_METHOD"],
    "password": os.environ["SS_PASSWORD"],
    "network": "tcp",
})

route = data.setdefault("route", {})
if not isinstance(route, dict):
    raise SystemExit("路由配置格式异常，配置未修改。")
rules = route.setdefault("rules", [])
if not isinstance(rules, list):
    raise SystemExit("路由规则格式异常，配置未修改。")
inbound_tag = os.environ["INBOUND_TAG"]
outbound_tag = os.environ["OUTBOUND_TAG"]
legacy_rule = {"inbound": inbound_tag, "outbound": outbound_tag}
modern_rule = {"inbound": inbound_tag, "action": "route", "outbound": outbound_tag}
if not any(rule in (legacy_rule, modern_rule) for rule in rules if isinstance(rule, dict)):
    version_match = re.search(r"(\d+)\.(\d+)", os.environ.get("SING_BOX_VERSION", ""))
    modern_schema = bool(version_match and tuple(map(int, version_match.groups())) >= (1, 11))
    if any(isinstance(rule, dict) and "action" in rule for rule in rules):
        modern_schema = True
    route_rule = modern_rule if modern_schema else legacy_rule
    rules.insert(0, route_rule)

temporary_path = path + ".tmp"
with open(temporary_path, "w", encoding="utf-8") as f:
    json.dump(data, f, ensure_ascii=False, indent=2)
    f.write("\n")
os.chmod(temporary_path, 0o600)
os.replace(temporary_path, path)
PY

if ! "$SING_BOX" check -c "$CONFIG"; then
  cp -a "$BACKUP" "$CONFIG"
  echo "sing-box 配置校验失败，已恢复原配置。" >&2
  exit 1
fi
if ! systemctl restart "$SERVICE"; then
  cp -a "$BACKUP" "$CONFIG"
  systemctl restart "$SERVICE" >/dev/null 2>&1 || true
  echo "服务重启失败，已恢复原配置。" >&2
  exit 1
fi
systemctl is-active --quiet "$SERVICE"
echo "中转机配置完成。VLESS 监听 TCP 端口 $RELAY_VLESS_PORT，流量经落地机转发。"
RELAY_SETUP
  printf "RELAY_SETUP\n"
}

[ "$#" -eq 0 ] || usage
setup_landing_server
emit_relay_setup
