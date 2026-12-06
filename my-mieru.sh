#!/usr/bin/env bash
# mieru 个人自建一键脚本(单用户,仅供自己使用) —— 支持 IPv4 + IPv6 双栈
#
# 用法(在全新的 Debian / Ubuntu / CentOS / Rocky VPS 上,用 root 执行):
#   bash my-mieru.sh                                交互式输入端口/用户名/密码并安装
#   bash my-mieru.sh -p 23456 -u alice -w Secr3t!   带参数直接安装(跳过交互提问)
#   bash my-mieru.sh --show                         重新打印客户端配置与 Throne 二维码
#   bash my-mieru.sh uninstall                      卸载 mita 并删除本脚本及所有生成的文件
#
# 可选环境变量(优先级低于命令行参数,高于交互默认值):
#   MITA_VERSION=3.38.1   指定版本(默认取 GitHub 最新版)
#   MIERU_PORT=23456      指定端口(默认在 11000-29901 里随机挑一个空闲的)
#   MIERU_USER=alice      指定用户名(默认随机生成 uxxxxxxx)
#   MIERU_PASS=xxxx       指定密码(默认随机生成 24 位字母数字)
set -euo pipefail

SCRIPT_PATH="$(readlink -f "$0" 2>/dev/null || realpath "$0" 2>/dev/null || echo "$0")"
FALLBACK_VERSION="3.38.1"
STATE_DIR="/etc/mieru-selfhost"
STATE_FILE="$STATE_DIR/state.env"
CLIENT_YAML="/root/mieru-client.yaml"
CLIENT_JSON="/root/mieru-singbox.json"

red()   { printf '\033[31m%s\033[0m\n' "$*"; }
green() { printf '\033[32m%s\033[0m\n' "$*"; }
info()  { printf '==> %s\n' "$*"; }
die()   { red "错误:$*"; exit 1; }

[ "$(id -u)" -eq 0 ] || die "请用 root 运行(sudo -i 之后再执行)"

# ---------- 系统检测 ----------
detect_pkg() {
  if command -v dpkg >/dev/null 2>&1 && command -v apt-get >/dev/null 2>&1; then echo deb
  elif command -v rpm >/dev/null 2>&1; then echo rpm
  else die "只支持 Debian/Ubuntu(deb)或 CentOS/Rocky/Fedora(rpm)"; fi
}

detect_arch() {
  case "$(uname -m)" in
    x86_64|amd64)  echo amd64 ;;
    aarch64|arm64) echo arm64 ;;
    *) die "不支持的 CPU 架构:$(uname -m)(只支持 amd64 / arm64)" ;;
  esac
}

latest_version() {
  local v
  v=$(curl -fsSL --max-time 15 https://api.github.com/repos/enfein/mieru/releases/latest 2>/dev/null \
      | grep -m1 '"tag_name"' | sed -E 's/.*"v?([0-9.]+)".*/\1/') || true
  [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && echo "$v" || echo "$FALLBACK_VERSION"
}

# 检测公网 IPv4
public_ipv4() {
  local ip
  for u in https://api.ipify.org https://ifconfig.me https://ipinfo.io/ip https://ipv4.icanhazip.com; do
    ip=$(curl -4 -fsS --max-time 8 "$u" 2>/dev/null | tr -d '[:space:]') || true
    [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && { echo "$ip"; return; }
  done
  echo ""
}

# 检测公网 IPv6（没有则返回空）
public_ipv6() {
  local ip
  for u in https://api64.ipify.org https://ipv6.icanhazip.com https://ifconfig.co; do
    ip=$(curl -6 -fsS --max-time 8 "$u" 2>/dev/null | tr -d '[:space:]') || true
    if [[ "$ip" == *:*:* && "$ip" != *:*:*:*:*:*:*:*:*:* ]]; then
      [[ "$ip" != fe80:* ]] && { echo "$ip"; return; }
    fi
  done
  echo ""
}

port_in_use() { ss -Htln "sport = :$1" 2>/dev/null | grep -q . ; }

pick_port() {
  local p i
  for i in $(seq 1 50); do
    p=$(( 11000 + RANDOM % 18902 ))
    port_in_use "$p" || { echo "$p"; return; }
  done
  die "找不到空闲端口,请用 -p / MIERU_PORT 手动指定"
}

rand_str() { head -c 512 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9' | cut -c1-"$1"; }

validate_port() {
  local p="$1"
  if ! [[ "$p" =~ ^[0-9]+$ ]] || [ "$p" -lt 1025 ] || [ "$p" -gt 65535 ]; then
    die "端口要在 1025-65535 之间(当前: $p)"
  fi
  if port_in_use "$p"; then
    die "端口 $p 已被占用"
  fi
  return 0
}

validate_user() {
  local u="$1"
  [[ "$u" =~ ^[A-Za-z0-9_.-]{1,64}$ ]] || die "用户名仅支持字母、数字、下划线、点、短横线(1-64位)"
}

validate_pass() {
  local pw="$1"
  [ "${#pw}" -ge 6 ] || die "密码长度至少为 6 位"
  [[ "$pw" != *$'\n'* && "$pw" != *$'\r'* ]] || die "密码不能包含换行符"
}

# 读取交互输入(优先 /dev/tty 以兼容 curl ... | bash 管道场景)
read_tty() {
  local prompt="$1" out=""
  if [ -r /dev/tty ]; then
    printf "%s" "$prompt" >/dev/tty
    IFS= read -r out </dev/tty || true
  elif [ -t 0 ]; then
    printf "%s" "$prompt"
    IFS= read -r out || true
  fi
  printf "%s" "$out"
}

# 交互式收集未通过参数/环境变量指定的配置
prompt_credentials() {
  local default_port default_user default_pass input

  default_port="${CLI_PORT:-${MIERU_PORT:-$(pick_port)}}"
  default_user="${CLI_USER:-${MIERU_USER:-u$(rand_str 7)}}"
  default_pass="${CLI_PASS:-${MIERU_PASS:-$(rand_str 24)}}"

  if [[ -n "$CLI_PORT" && -n "$CLI_USER" && -n "$CLI_PASS" ]]; then
    OPT_PORT="$CLI_PORT"
    OPT_USER="$CLI_USER"
    OPT_PASS="$CLI_PASS"
    return
  fi

  if [ ! -r /dev/tty ] && [ ! -t 0 ]; then
    OPT_PORT="$default_port"
    OPT_USER="$default_user"
    OPT_PASS="$default_pass"
    return
  fi

  echo
  info "请输入 Mieru 连接参数(直接回车使用括号内默认值)"

  if [[ -n "$CLI_PORT" ]]; then
    OPT_PORT="$CLI_PORT"
  else
    while true; do
      input=$(read_tty "  端口号 [默认: $default_port]: ")
      OPT_PORT="${input:-$default_port}"
      if [[ "$OPT_PORT" =~ ^[0-9]+$ ]] && [ "$OPT_PORT" -ge 1025 ] && [ "$OPT_PORT" -le 65535 ]; then
        if port_in_use "$OPT_PORT"; then
          red "  端口 $OPT_PORT 已被占用，请重新输入"
        else
          break
        fi
      else
        red "  端口必须是 1025-65535 之间的数字"
      fi
    done
  fi

  if [[ -n "$CLI_USER" ]]; then
    OPT_USER="$CLI_USER"
  else
    while true; do
      input=$(read_tty "  用户名 [默认: $default_user]: ")
      OPT_USER="${input:-$default_user}"
      if [[ "$OPT_USER" =~ ^[A-Za-z0-9_.-]{1,64}$ ]]; then
        break
      else
        red "  用户名仅支持字母、数字、_、.、-(1-64位)"
      fi
    done
  fi

  if [[ -n "$CLI_PASS" ]]; then
    OPT_PASS="$CLI_PASS"
  else
    while true; do
      input=$(read_tty "  密码   [默认: $default_pass]: ")
      OPT_PASS="${input:-$default_pass}"
      if [ "${#OPT_PASS}" -ge 6 ] && [[ "$OPT_PASS" != *$'\n'* && "$OPT_PASS" != *$'\r'* ]]; then
        break
      else
        red "  密码至少 6 位且不能包含换行符"
      fi
    done
  fi
  echo
}

# JSON 字符串转义辅助函数
json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf '%s' "$s"
}

# ---------- 确保安装 qrencode 以输出二维码 ----------
ensure_qrencode() {
  command -v qrencode >/dev/null 2>&1 && return 0
  if command -v apt-get >/dev/null 2>&1; then
    apt-get update -qq >/dev/null 2>&1 || true
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq qrencode >/dev/null 2>&1 || true
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y -q qrencode >/dev/null 2>&1 || true
  elif command -v yum >/dev/null 2>&1; then
    yum install -y -q qrencode >/dev/null 2>&1 || true
  fi
  command -v qrencode >/dev/null 2>&1
}

# ---------- 生成 mihomo (Clash Meta) YAML 配置 ----------
write_client_yaml() {
  # shellcheck disable=SC1090
  . "$STATE_FILE"
  umask 077

  local has_v6=false
  [[ -n "${SERVER_IP6:-}" ]] && has_v6=true

  cat >"$CLIENT_YAML" <<EOF
# mihomo(Clash Meta)客户端配置 —— 由 my-mieru.sh 生成(支持 IPv4 + IPv6)
# 这个文件里有你的密码,别发给别人。
mixed-port: 7890
allow-lan: false
mode: rule
log-level: info
ipv6: true

dns:
  enable: true
  enhanced-mode: fake-ip
  nameserver:
    - https://dns.alidns.com/dns-query
    - https://doh.pub/dns-query
  fake-ip-filter:
    - "+.lan"
    - "+.local"

proxies:
  - name: my-mieru-v4
    type: mieru
    server: $SERVER_IP
    port: $PORT
    transport: TCP
    username: $USERNAME
    password: $PASSWORD
    multiplexing: MULTIPLEXING_LOW
EOF

  if $has_v6; then
    cat >>"$CLIENT_YAML" <<EOF
  - name: my-mieru-v6
    type: mieru
    server: $SERVER_IP6
    port: $PORT
    transport: TCP
    username: $USERNAME
    password: $PASSWORD
    multiplexing: MULTIPLEXING_LOW
EOF
  fi

  cat >>"$CLIENT_YAML" <<EOF

proxy-groups:
  - name: PROXY
    type: select
    proxies:
      - my-mieru-v4
EOF

  if $has_v6; then
    cat >>"$CLIENT_YAML" <<EOF
      - my-mieru-v6
EOF
  fi

  cat >>"$CLIENT_YAML" <<EOF
      - DIRECT

rules:
  - GEOIP,LAN,DIRECT,no-resolve
  - GEOSITE,cn,DIRECT
  - GEOIP,CN,DIRECT
  - MATCH,PROXY
EOF
}

# ---------- 生成 sing-box JSON 配置 (适配 sing-box 1.12+ 规范) ----------
write_client_json() {
  # shellcheck disable=SC1090
  . "$STATE_FILE"
  umask 077

  local has_v6=false
  [[ -n "${SERVER_IP6:-}" ]] && has_v6=true

  local esc_user esc_pass
  esc_user=$(json_escape "$USERNAME")
  esc_pass=$(json_escape "$PASSWORD")

  cat >"$CLIENT_JSON" <<EOF
{
  "log": {
    "level": "info",
    "timestamp": true
  },
  "dns": {
    "servers": [
      {
        "tag": "remote",
        "type": "tls",
        "server": "8.8.8.8"
      },
      {
        "tag": "local",
        "type": "udp",
        "server": "223.5.5.5"
      }
    ],
    "rules": [
      {
        "rule_set": "geosite-cn",
        "server": "local"
      }
    ],
    "final": "remote"
  },
  "inbounds": [
    {
      "type": "mixed",
      "tag": "mixed-in",
      "listen": "127.0.0.1",
      "listen_port": 7890
    }
  ],
  "outbounds": [
    {
      "type": "selector",
      "tag": "PROXY",
      "outbounds": [
        "my-mieru-v4"$(if $has_v6; then printf ',\n        "my-mieru-v6"'; fi),
        "direct"
      ],
      "default": "my-mieru-v4"
    },
    {
      "type": "mieru",
      "tag": "my-mieru-v4",
      "server": "$SERVER_IP",
      "server_port": $PORT,
      "transport": "TCP",
      "username": "$esc_user",
      "password": "$esc_pass",
      "multiplexing": "MULTIPLEXING_LOW"
    }$(if $has_v6; then cat <<V6EOF
,
    {
      "type": "mieru",
      "tag": "my-mieru-v6",
      "server": "$SERVER_IP6",
      "server_port": $PORT,
      "transport": "TCP",
      "username": "$esc_user",
      "password": "$esc_pass",
      "multiplexing": "MULTIPLEXING_LOW"
    }
V6EOF
fi),
    {
      "type": "direct",
      "tag": "direct"
    }
  ],
  "route": {
    "rules": [
      {
        "action": "sniff"
      },
      {
        "protocol": "dns",
        "action": "hijack-dns"
      },
      {
        "ip_is_private": true,
        "outbound": "direct"
      },
      {
        "rule_set": [
          "geosite-cn",
          "geoip-cn"
        ],
        "outbound": "direct"
      }
    ],
    "rule_set": [
      {
        "tag": "geosite-cn",
        "type": "remote",
        "format": "binary",
        "url": "https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-cn.srs",
        "download_detour": "PROXY"
      },
      {
        "tag": "geoip-cn",
        "type": "remote",
        "format": "binary",
        "url": "https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set/geoip-cn.srs",
        "download_detour": "PROXY"
      }
    ],
    "final": "PROXY",
    "auto_detect_interface": true,
    "default_domain_resolver": "local"
  }
}
EOF
}

show_client() {
  [ -f "$STATE_FILE" ] || die "还没安装过(找不到 $STATE_FILE)"
  write_client_yaml
  write_client_json
  # shellcheck disable=SC1090
  . "$STATE_FILE"

  local link_v4 link_v6
  link_v4="mierus://$USERNAME:$PASSWORD@$SERVER_IP?profile=my-mieru-v4&port=$PORT&protocol=TCP&multiplexing=MULTIPLEXING_LOW#my-mieru-v4"
  if [[ -n "${SERVER_IP6:-}" ]]; then
    link_v6="mierus://$USERNAME:$PASSWORD@[$SERVER_IP6]?profile=my-mieru-v6&port=$PORT&protocol=TCP&multiplexing=MULTIPLEXING_LOW#my-mieru-v6"
  fi

  echo
  green "================ 客户端需要填的内容 ================"
  echo "  协议      mieru"
  echo "  端口      $PORT"
  echo "  传输      TCP"
  echo "  用户名    $USERNAME"
  echo "  密码      $PASSWORD"
  echo "  多路复用  低(MULTIPLEXING_LOW)"
  echo
  echo "  IPv4 服务器: $SERVER_IP"
  if [[ -n "${SERVER_IP6:-}" ]]; then
    echo "  IPv6 服务器: $SERVER_IP6"
  else
    echo "  IPv6 服务器: (未检测到公网 IPv6)"
  fi
  green "===================================================="
  echo
  echo "分享链接(Throne / 小火箭 / Hiddify 可直接导入):"
  echo "  [IPv4] $link_v4"
  if [[ -n "${SERVER_IP6:-}" ]]; then
    echo "  [IPv6] $link_v6"
  fi
  echo
  green "================ 客户端配置文件位置 ================"
  echo "  Clash Meta (mihomo) YAML 配置: $CLIENT_YAML"
  echo "  sing-box JSON 配置           : $CLIENT_JSON"
  echo "  (可通过 cat 查看内容，或使用 scp 下载到本地客户端导入)"
  green "===================================================="
  echo
  if [[ -n "${SERVER_IP6:-}" ]]; then
    green "已自动生成 IPv4 + IPv6 双节点，客户端可自由选择或做 url-test/fallback。"
  else
    red "当前未检测到公网 IPv6。如需双栈，请先确保 VPS 已分配公网 IPv6 并重新运行脚本。"
  fi
  echo

  if ensure_qrencode; then
    green "================ Throne 扫描二维码 (IPv4) ================"
    qrencode -t ANSIUTF8 -m 1 "$link_v4"
    if [[ -n "${SERVER_IP6:-}" ]]; then
      echo
      green "================ Throne 扫描二维码 (IPv6) ================"
      qrencode -t ANSIUTF8 -m 1 "$link_v6"
    fi
    green "=========================================================="
  else
    red "未能自动安装 qrencode，无法渲染终端二维码，请直接复制上方的 mierus:// 链接导入 Throne。"
  fi
  echo
}

# ---------- 卸载 ----------
uninstall() {
  if [ -f "$STATE_FILE" ]; then
    info "停止并卸载 mita"
    if command -v mita >/dev/null 2>&1; then mita stop >/dev/null 2>&1 || true; fi
    systemctl disable --now mita >/dev/null 2>&1 || true
    case "$(detect_pkg)" in
      deb) dpkg -P mita >/dev/null 2>&1 || true ;;
      rpm) rpm -e mita >/dev/null 2>&1 || true ;;
    esac
    # shellcheck disable=SC1090
    . "$STATE_FILE"
    if [ "${FW:-}" = ufw ]; then
      ufw delete allow "$PORT/tcp" >/dev/null 2>&1 || true
    fi
    if [ "${FW:-}" = firewalld ]; then
      firewall-cmd --permanent --remove-port="$PORT/tcp" >/dev/null 2>&1 || true
      firewall-cmd --reload >/dev/null 2>&1 || true
    fi
  else
    info "未检测到安装状态文件，跳过 mita 服务卸载，直接清理残留文件..."
  fi

  info "清理所有生成文件及脚本自身"
  rm -rf "$STATE_DIR" "$CLIENT_YAML" "$CLIENT_JSON" /etc/sysctl.d/99-mieru-bbr.conf /etc/mita
  [ -f "./my-mieru.sh" ] && rm -f "./my-mieru.sh"
  [ -f "/root/my-mieru.sh" ] && rm -f "/root/my-mieru.sh"
  if [ -n "${SCRIPT_PATH:-}" ] && [ -f "$SCRIPT_PATH" ]; then
    rm -f "$SCRIPT_PATH"
  fi
  green "已彻底卸载并删除所有相关文件及 my-mieru.sh 脚本。"
}

# ---------- 安装 ----------
install() {
  if [ -f "$STATE_FILE" ]; then
    info "检测到之前已经装过,直接打印配置(要重装请先执行 bash my-mieru.sh uninstall)"
    show_client; exit 0
  fi
  if command -v mita >/dev/null 2>&1 && mita describe config 2>/dev/null | grep -q '"users"'; then
    die "这台机器上已经有 mita 在用了(且不是本脚本装的)。为避免覆盖现有配置,脚本退出。"
  fi

  prompt_credentials

  local pkg arch ver port user pass ip ip6 file url fw=none
  pkg=$(detect_pkg); arch=$(detect_arch)
  ver="${CLI_VER:-${MITA_VERSION:-$(latest_version)}}"
  port="$OPT_PORT"
  user="$OPT_USER"
  pass="$OPT_PASS"

  validate_port "$port"
  validate_user "$user"
  validate_pass "$pass"

  info "安装 mita v$ver($pkg / $arch)"
  if [ "$pkg" = deb ]; then
    file="mita_${ver}_${arch}.deb"
  else
    [ "$arch" = amd64 ] && file="mita-${ver}-1.x86_64.rpm" || file="mita-${ver}-1.aarch64.rpm"
  fi
  url="https://github.com/enfein/mieru/releases/download/v${ver}/${file}"
  local tmp; tmp=$(mktemp -d)
  curl -fsSL --retry 3 -o "$tmp/$file" "$url" || die "下载失败:$url"
  if curl -fsSL --retry 3 -o "$tmp/$file.sha256.txt" "$url.sha256.txt"; then
    (cd "$tmp" && sha256sum -c "$file.sha256.txt" >/dev/null) || die "安装包校验失败,可能下载不完整,请重试"
  fi
  if [ "$pkg" = deb ]; then dpkg -i "$tmp/$file" >/dev/null; else rpm -Uvh --force "$tmp/$file" >/dev/null; fi
  rm -rf "$tmp"

  for _ in $(seq 1 20); do mita status >/dev/null 2>&1 && break; sleep 1; done

  info "写入配置(端口 $port, 用户名 $user, 双栈 DNS)"
  local cfg; cfg=$(mktemp)
  cat >"$cfg" <<EOF
{
  "portBindings": [ { "port": $port, "protocol": "TCP" } ],
  "users": [ { "name": "$user", "password": "$pass" } ],
  "loggingLevel": "INFO",
  "dns": { "dualStack": "USE_FIRST_IP" }
}
EOF
  mita replace config "$cfg" >/dev/null || { rm -f "$cfg"; die "mita 拒绝了配置"; }
  rm -f "$cfg"
  mita start >/dev/null
  for _ in $(seq 1 10); do mita status 2>/dev/null | grep -q RUNNING && break; sleep 1; done
  mita status 2>/dev/null | grep -q RUNNING || die "mita 没能启动,看看 journalctl -u mita -n 50"

  info "开启 BBR"
  if modprobe tcp_bbr 2>/dev/null || grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
    printf 'net.core.default_qdisc=fq\nnet.ipv4.tcp_congestion_control=bbr\n' >/etc/sysctl.d/99-mieru-bbr.conf
    sysctl -p /etc/sysctl.d/99-mieru-bbr.conf >/dev/null 2>&1 || red "  BBR 写入失败(容器类 VPS 常见),不影响使用"
  else
    red "  内核不支持 BBR,跳过(不影响使用)"
  fi

  info "检查时间同步(服务器时间偏差超过 2 分钟会连不上)"
  if command -v timedatectl >/dev/null 2>&1; then
    timedatectl set-ntp true >/dev/null 2>&1 || true
    sleep 2
    if [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = yes ]; then
      echo "  时间已同步"
    else
      red "  时间同步未确认。装一下 chrony:apt install -y chrony 或 dnf install -y chrony"
    fi
  fi

  info "放行防火墙端口 (IPv4 + IPv6)"
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow "$port/tcp" >/dev/null && fw=ufw && echo "  ufw 已放行 $port/tcp (同时覆盖 IPv4/IPv6)"
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --permanent --add-port="$port/tcp" >/dev/null && firewall-cmd --reload >/dev/null && fw=firewalld \
      && echo "  firewalld 已放行 $port/tcp"
  else
    echo "  系统防火墙未启用,无需处理"
  fi
  echo "  ⚠️ 如果服务商控制台有「安全组 / 防火墙」(阿里云、AWS、Oracle 等),请同时放行 TCP $port 的 IPv4 和 IPv6 (::/0)"

  info "检测公网 IP"
  ip=$(public_ipv4)
  ip6=$(public_ipv6)
  if [[ -z "$ip" ]]; then
    red "  未能检测到公网 IPv4，将使用占位符，请稍后手动修改"
    ip="你的服务器IPv4"
  else
    echo "  IPv4: $ip"
  fi
  if [[ -n "$ip6" ]]; then
    echo "  IPv6: $ip6"
  else
    echo "  IPv6: 未检测到公网 IPv6（如需双栈请先开启 VPS 的 IPv6）"
  fi

  mkdir -p "$STATE_DIR"; chmod 700 "$STATE_DIR"
  umask 077
  cat >"$STATE_FILE" <<EOF
SERVER_IP=$ip
SERVER_IP6=$ip6
PORT=$port
USERNAME=$user
PASSWORD=$pass
FW=$fw
EOF
  green "安装完成,mita 正在运行。"
  show_client
}

# ---------- 参数解析 ----------
ACTION="install"
CLI_PORT=""
CLI_USER=""
CLI_PASS=""
CLI_VER=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --install|install)      ACTION="install"; shift ;;
    --show|show)            ACTION="show"; shift ;;
    --uninstall|uninstall)  ACTION="uninstall"; shift ;;
    -h|--help)              ACTION="help"; shift ;;
    -p|--port)              [ "${2:-}" ] || die "$1 需要参数"; CLI_PORT="$2"; shift 2 ;;
    --port=*)               CLI_PORT="${1#*=}"; shift ;;
    -u|--user)              [ "${2:-}" ] || die "$1 需要参数"; CLI_USER="$2"; shift 2 ;;
    --user=*)               CLI_USER="${1#*=}"; shift ;;
    -w|--pass)              [ "${2:-}" ] || die "$1 需要参数"; CLI_PASS="$2"; shift 2 ;;
    --pass=*)               CLI_PASS="${1#*=}"; shift ;;
    -v|--version)           [ "${2:-}" ] || die "$1 需要参数"; CLI_VER="$2"; shift 2 ;;
    --version=*)            CLI_VER="${1#*=}"; shift ;;
    *)                      die "未知参数:$1(可用:show / uninstall / -p / -u / -w / -v / --help)" ;;
  esac
done

case "$ACTION" in
  install)   install ;;
  show)      show_client ;;
  uninstall) uninstall ;;
  help)      sed -n '2,18p' "$0" ;;
esac