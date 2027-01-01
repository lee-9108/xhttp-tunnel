#!/usr/bin/env bash
# xhttp-argo: one-shot installer for
#   1) VLESS + XHTTP + Reality        (direct, public port)
#   2) VLESS + XHTTP + TLS via a fixed Cloudflare Argo tunnel (localhost only)
#
# Design choices:
#   - Official Xray-core and cloudflared binaries only, SHA-256 verified.
#   - No third-party scripts are downloaded or executed.
#   - The Argo origin inbound listens on 127.0.0.1 only, so it cannot be
#     reached directly from the internet even without firewall rules.
#   - Secrets (UUIDs, Reality private key, tunnel token) are stored in
#     root-only files (mode 600). The token is passed via environment file,
#     not on the command line.
#
# Usage:
#   sudo bash install.sh
# Non-interactive (all optional except the three marked *):
#   SNI=www.example.com ARGO_TOKEN=... CF_DOMAIN=x.example.com sudo -E bash install.sh
#   REALITY_PORT=443 ARGO_PORT=8443 NODE_NAME=my-vps
#   MODE=both|reality|argo       (which nodes to install, default: both)
#   ENC=none|argo|reality|both   (VLESS Encryption, default: argo)
#   XMUX=y|n                     (include xmux extra in share links, default: n)
#   HY2=y|n                      (add Hysteria2 UDP node in same Xray, default: n)
#   HY2_PORT / HY2_SNI           (Hysteria2 UDP port / masquerade SNI)
# Uninstall:
#   sudo bash install.sh uninstall          (keep xray/cloudflared binaries)
#   sudo bash install.sh uninstall --purge  (also remove the binaries)
set -euo pipefail
umask 077

# ---------------------------------------------------------------- prompts
ask() { # ask VAR "prompt" "default"
  local var="$1" prompt="$2" def="${3:-}" val="${!1:-}" eflag=()
  [ -t 0 ] && eflag=(-e)   # readline editing: backspace/arrows work
  if [ -z "$val" ]; then
    if [ -n "$def" ]; then read -r "${eflag[@]}" -p "$prompt [$def]: " val; val="${val:-$def}"
    else read -r "${eflag[@]}" -p "$prompt: " val; fi
  fi
  printf -v "$var" '%s' "$val"
}
ask_secret() { # ask_secret VAR "prompt"
  local var="$1" prompt="$2" val="${!1:-}"
  if [ -z "$val" ]; then read -r -s -p "$prompt: " val; echo; fi
  printf -v "$var" '%s' "$val"
}

DIR=/usr/local/etc/xhttp-argo

uninstall() {
  local purge=0
  [ "${1:-}" = "--purge" ] && purge=1
  [ "$(id -u)" -eq 0 ] || { echo "请用 root 运行: sudo bash install.sh uninstall" >&2; exit 1; }
  if [ ! -d "$DIR" ] && [ ! -f /etc/systemd/system/xhttp-argo-xray.service ]; then
    echo "未检测到 xhttp-tunnel 安装, 无需卸载。"
    return 0
  fi
  echo "将停止并删除: xhttp-argo-xray / xhttp-argo-cloudflared 服务, $DIR (含节点链接与 Token)"
  [ "$purge" -eq 1 ] && echo "并删除二进制: /usr/local/bin/xray /usr/local/bin/cloudflared"
  if [ "${FORCE:-}" != "1" ]; then
    read -r -e -p "确认卸载? [y/N]: " ans
    case "$ans" in y|Y|yes|YES) ;; *) echo "已取消。"; return 0 ;; esac
  fi
  if command -v systemctl >/dev/null; then
    systemctl disable --now xhttp-argo-xray.service xhttp-argo-cloudflared.service 2>/dev/null || true
  fi
  rm -f /etc/systemd/system/xhttp-argo-xray.service \
        /etc/systemd/system/xhttp-argo-cloudflared.service
  command -v systemctl >/dev/null && systemctl daemon-reload 2>/dev/null || true
  rm -rf "$DIR"
  rm -f /usr/local/bin/xa /usr/local/bin/XA
  if [ "$purge" -eq 1 ]; then
    rm -f /usr/local/bin/xray /usr/local/bin/cloudflared
  else
    echo "已保留 /usr/local/bin/xray 与 cloudflared (可能被其他程序使用); 彻底删除用 uninstall --purge"
  fi
  echo "卸载完成。Cloudflare 后台的 Tunnel 本身未删除, 不再需要请到 Zero Trust 里手动删。"
}

case "${1:-}" in
  uninstall) uninstall "${2:-}"; exit 0 ;;
  show|nodes|cat)
    if [ -f "$DIR/nodes.txt" ]; then cat "$DIR/nodes.txt"
    else echo "未找到节点链接 ($DIR/nodes.txt), 可能尚未安装。"; exit 1; fi
    exit 0 ;;
  -h|--help)
    echo "用法: sudo bash install.sh            # 安装 (交互)"
    echo "      sudo bash install.sh uninstall [--purge]"
    echo "      xa show    # 查看节点链接"
    exit 0 ;;
  "") ;;
  *) echo "未知参数: $1 (可用: uninstall, --help)" >&2; exit 1 ;;
esac

[ "$(id -u)" -eq 0 ] || { echo "请用 root 运行: sudo bash install.sh" >&2; exit 1; }
command -v systemctl >/dev/null || { echo "需要 systemd。" >&2; exit 1; }

# Already installed? Offer reinstall / uninstall / exit instead of silently
# overwriting the existing nodes.
if [ -f "$DIR/config.json" ] && [ -z "${SNI:-}${CF_DOMAIN:-}${ARGO_TOKEN:-}" ]; then
  echo "检测到已有安装 ($DIR)。"
  echo "  1) 重新安装 (生成新的 UUID/密钥/路径, 旧链接失效)"
  echo "  2) 卸载"
  echo "  3) 退出"
  read -r -e -p "请选择 [3]: " menu_choice
  case "${menu_choice:-3}" in
    1) ;;
    2) uninstall; exit 0 ;;
    *) echo "已退出。"; exit 0 ;;
  esac
fi

if [ -z "${MODE:-}" ]; then
  echo "安装哪些节点?"
  echo "  1) 两个都装: Reality 直连 + Argo 固定隧道 (默认)"
  echo "  2) 只装 Reality 直连"
  echo "  3) 只装 Argo 固定隧道"
  read -r -e -p "请选择 [1]: " mode_choice
  case "${mode_choice:-1}" in
    1) MODE=both ;; 2) MODE=reality ;; 3) MODE=argo ;;
    *) echo "无效选择: $mode_choice" >&2; exit 1 ;;
  esac
fi
case "$MODE" in both|reality|argo) ;; *) echo "MODE 须为 both|reality|argo: $MODE" >&2; exit 1 ;; esac
WANT_REALITY=0; WANT_ARGO=0
[ "$MODE" = "both" ] || [ "$MODE" = "reality" ] && WANT_REALITY=1
[ "$MODE" = "both" ] || [ "$MODE" = "argo" ] && WANT_ARGO=1

CF_DOMAIN="${CF_DOMAIN:-}"; ARGO_TOKEN="${ARGO_TOKEN:-}"
if [ "$WANT_REALITY" -eq 1 ]; then
  ask SNI "Reality 伪装 SNI (须支持 TLS1.3/H2, 如 www.analog.com)" "www.analog.com"
  ask REALITY_PORT "Reality 直连端口" "443"
fi
if [ "$WANT_ARGO" -eq 1 ]; then
  ask        CF_DOMAIN  "Cloudflare 隧道域名 (如 x.example.com, 须已在 Zero Trust 里指向 https://127.0.0.1:ARGO_PORT)"
  ask_secret ARGO_TOKEN "Argo 固定隧道 Token (输入不回显)"
  ask        ARGO_PORT  "Argo 源站本地端口" "8443"
fi
ask NODE_NAME "节点名前缀" "$(hostname -s 2>/dev/null || echo vps)"
# Defaults for the node type not being installed (unused, but keep set -u happy)
SNI="${SNI:-www.analog.com}"; REALITY_PORT="${REALITY_PORT:-443}"; ARGO_PORT="${ARGO_PORT:-8443}"

# VLESS Encryption (enc): extra end-to-end layer inside VLESS.
# Most valuable on the Argo node, where Cloudflare terminates TLS.
if [ -z "${ENC:-}" ]; then
  if [ "$MODE" = "both" ]; then
    echo "是否启用 VLESS Encryption (enc)? 需较新 Xray/mihomo 客户端, sing-box 系多不支持。"
    echo "  1) 只给 Argo 节点加 (推荐: 防 Cloudflare 看到明文 UUID/目标)"
    echo "  2) 两个节点都加"
    echo "  3) 只给 Reality 节点加"
    echo "  4) 都不加"
    read -r -e -p "请选择 [1]: " enc_choice
    case "${enc_choice:-1}" in
      1) ENC=argo ;; 2) ENC=both ;; 3) ENC=reality ;; 4) ENC=none ;;
      *) echo "无效选择: $enc_choice" >&2; exit 1 ;;
    esac
  else
    read -r -e -p "是否启用 VLESS Encryption (enc)? 需较新 Xray/mihomo 客户端 [y/N]: " enc_yn
    case "$enc_yn" in y|Y|yes|YES) ENC="$MODE" ;; *) ENC=none ;; esac
  fi
fi

if [ -z "${HY2:-}" ]; then
  read -r -e -p "是否加装 Hysteria2 节点 (UDP, 同一 Xray 核心, 晚高峰丢包备用)? [y/N]: " hy2_yn
  case "$hy2_yn" in y|Y|yes|YES) HY2=y ;; *) HY2=n ;; esac
fi
case "$HY2" in y|n) ;; *) echo "HY2 须为 y|n: $HY2" >&2; exit 1 ;; esac
if [ "$HY2" = "y" ]; then
  ask HY2_PORT "Hysteria2 UDP 端口" "8443"
  ask HY2_SNI "Hysteria2 伪装域名 SNI (自签证书 CN)" "www.bing.com"
  if [ -z "${HY2_HOP:-}" ]; then
    read -r -e -p "是否启用端口跳跃 (一段 UDP 端口转发到主端口, 绕运营商限速)? [y/N]: " hop_yn
    case "$hop_yn" in y|Y|yes|YES) HY2_HOP=y ;; *) HY2_HOP=n ;; esac
  fi
  if [ "$HY2_HOP" = "y" ]; then
    ask HY2_HOP_RANGE "跳跃端口范围 (起-止)" "20000-30000"
  fi
  if [ -z "${HY2_OBFS:-}" ]; then
    read -r -e -p "是否启用 Salamander 混淆 (obfs)? [y/N]: " obfs_yn
    case "$obfs_yn" in y|Y|yes|YES) HY2_OBFS=y ;; *) HY2_OBFS=n ;; esac
  fi
  ask HY2_UP "Hysteria2 上行带宽 Mbps (Brutal, 留空不限制)" ""
  ask HY2_DOWN "Hysteria2 下行带宽 Mbps (Brutal, 留空不限制)" ""
fi
HY2_PORT="${HY2_PORT:-8443}"; HY2_SNI="${HY2_SNI:-www.bing.com}"
HY2_HOP="${HY2_HOP:-n}"; HY2_HOP_RANGE="${HY2_HOP_RANGE:-20000-30000}"
HY2_OBFS="${HY2_OBFS:-n}"; HY2_UP="${HY2_UP:-}"; HY2_DOWN="${HY2_DOWN:-}"

if [ -z "${XMUX:-}" ]; then
  read -r -e -p "分享链接是否包含 xmux 连接池参数 (extra)? v2rayN/v2rayNG 实测可正常导入 [y/N]: " xmux_yn
  case "$xmux_yn" in y|Y|yes|YES) XMUX=y ;; *) XMUX=n ;; esac
fi
case "$XMUX" in y|n) ;; *) echo "XMUX 须为 y|n: $XMUX" >&2; exit 1 ;; esac
EXTRA_PARAM=""
if [ "$XMUX" = "y" ]; then
  EXTRA_PARAM='&extra=%7B%22xmux%22%3A%7B%22maxConcurrency%22%3A%228-16%22%2C%22hMaxReusableSecs%22%3A%221800-3600%22%7D%7D'
fi

# ---------------------------------------------------------------- validate
domain_re='^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$'
if [ "$WANT_REALITY" -eq 1 ]; then
  [[ "$SNI" =~ $domain_re ]] || { echo "SNI 格式不正确: $SNI" >&2; exit 1; }
fi
if [ "$WANT_ARGO" -eq 1 ]; then
  [[ "$CF_DOMAIN" =~ $domain_re ]] || { echo "域名格式不正确: $CF_DOMAIN" >&2; exit 1; }
  [ -n "$ARGO_TOKEN" ] || { echo "Argo Token 不能为空。" >&2; exit 1; }
fi
for p in "$REALITY_PORT" "$ARGO_PORT" "$HY2_PORT"; do
  [[ "$p" =~ ^[0-9]+$ ]] && [ "$p" -ge 1 ] && [ "$p" -le 65535 ] || { echo "端口不正确: $p" >&2; exit 1; }
done
if [ "$MODE" = "both" ]; then
  [ "$REALITY_PORT" != "$ARGO_PORT" ] || { echo "两个端口不能相同。" >&2; exit 1; }
fi
case "$ENC" in none|argo|reality|both) ;; *) echo "ENC 须为 none|argo|reality|both: $ENC" >&2; exit 1 ;; esac
if [ "$HY2" = "y" ]; then
  [[ "$HY2_SNI" =~ $domain_re ]] || { echo "HY2 SNI 格式不正确: $HY2_SNI" >&2; exit 1; }
  case "$HY2_HOP" in y|n) ;; *) echo "HY2_HOP 须为 y|n: $HY2_HOP" >&2; exit 1 ;; esac
  case "$HY2_OBFS" in y|n) ;; *) echo "HY2_OBFS 须为 y|n: $HY2_OBFS" >&2; exit 1 ;; esac
  for bw in "$HY2_UP" "$HY2_DOWN"; do
    [ -z "$bw" ] || [[ "$bw" =~ ^[0-9]+$ ]] || { echo "带宽须为整数 Mbps: $bw" >&2; exit 1; }
  done
  if [ "$HY2_HOP" = "y" ]; then
    [[ "$HY2_HOP_RANGE" =~ ^[0-9]+-[0-9]+$ ]] || { echo "跳跃端口范围格式不正确: $HY2_HOP_RANGE" >&2; exit 1; }
    HOP_LO="${HY2_HOP_RANGE%%-*}"; HOP_HI="${HY2_HOP_RANGE##*-}"
    [ "$HOP_LO" -ge 1024 ] && [ "$HOP_HI" -le 65535 ] && [ "$HOP_LO" -lt "$HOP_HI" ] \
      || { echo "跳跃端口范围不正确: $HY2_HOP_RANGE" >&2; exit 1; }
  fi
fi

case "$(uname -m)" in
  x86_64)        XRAY_ASSET="Xray-linux-64.zip";        CF_ASSET="cloudflared-linux-amd64" ;;
  aarch64|arm64) XRAY_ASSET="Xray-linux-arm64-v8a.zip"; CF_ASSET="cloudflared-linux-arm64" ;;
  *) echo "不支持的架构: $(uname -m)" >&2; exit 1 ;;
esac

# ---------------------------------------------------------------- deps
export DEBIAN_FRONTEND=noninteractive
if command -v apt-get >/dev/null; then
  apt-get update -qq
  apt-get install -y -qq curl unzip openssl ca-certificates jq >/dev/null
elif command -v dnf >/dev/null; then
  dnf install -y -q curl unzip openssl ca-certificates jq >/dev/null
else
  echo "仅支持 Debian/Ubuntu/CentOS 系 (apt/dnf)。" >&2; exit 1
fi

# ---------------------------------------------------------------- download helpers
# Resolve a release asset's download URL and sha256 digest from the GitHub API.
gh_asset() { # gh_asset OWNER/REPO ASSET_NAME -> "url sha256"
  curl -fsSL "https://api.github.com/repos/$1/releases/latest" \
    | jq -r --arg n "$2" '.assets[] | select(.name==$n)
        | "\(.browser_download_url) \(.digest // "" | sub("^sha256:";""))"'
}
fetch_verified() { # fetch_verified OWNER/REPO ASSET DEST
  local line url sha
  line="$(gh_asset "$1" "$2")"
  url="${line%% *}"; sha="${line##* }"
  [ -n "$url" ] && [ -n "$sha" ] || { echo "无法取得 $2 的下载地址/摘要。" >&2; exit 1; }
  curl -fsSL -o "$3" "$url"
  echo "$sha  $3" | sha256sum -c - >/dev/null || { echo "$2 SHA-256 校验失败, 已中止。" >&2; exit 1; }
  echo "已下载并校验: $2"
}

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
fetch_verified "XTLS/Xray-core" "$XRAY_ASSET" "$TMP/xray.zip"
if [ "$WANT_ARGO" -eq 1 ]; then
  fetch_verified "cloudflare/cloudflared" "$CF_ASSET" "$TMP/cloudflared"
fi
unzip -q -o "$TMP/xray.zip" xray geoip.dat geosite.dat -d "$TMP"
install -m 0755 "$TMP/xray" /usr/local/bin/xray
if [ "$WANT_ARGO" -eq 1 ]; then
  install -m 0755 "$TMP/cloudflared" /usr/local/bin/cloudflared
fi

# ---------------------------------------------------------------- generate secrets
mkdir -p "$DIR"; chmod 700 "$DIR"
install -m 0644 "$TMP/geoip.dat" "$TMP/geosite.dat" "$DIR/"

UUID_REALITY="$(/usr/local/bin/xray uuid)"
UUID_ARGO="$(/usr/local/bin/xray uuid)"
KEYS="$(/usr/local/bin/xray x25519)"
PRIV="$(awk -F': ' '/PrivateKey|Private key/{print $2}' <<<"$KEYS")"
PUB="$(awk -F': ' '/PublicKey|Public key|Password/{print $2}' <<<"$KEYS")"
[ -n "$PRIV" ] && [ -n "$PUB" ] || { echo "生成 Reality 密钥失败。" >&2; exit 1; }
SID="$(openssl rand -hex 4)"
PATH_REALITY="/$(openssl rand -hex 6)"
PATH_ARGO="/$(openssl rand -hex 6)"

# VLESS Encryption key pairs (one per node, never shared between nodes).
# `xray vlessenc` prints two pairs (X25519 auth, then ML-KEM-768 auth);
# we take the X25519 pair: ephemeral exchange is post-quantum either way,
# and the client string stays short enough for share links.
gen_enc() { # gen_enc -> "decryption encryption"
  /usr/local/bin/xray vlessenc | awk -F'"' '
    /"decryption"/ && !d { d=$4 }
    /"encryption"/ && !e { e=$4 }
    END { if (d && e) print d, e }'
}
DEC_REALITY="none"; ENC_REALITY="none"; DEC_ARGO="none"; ENC_ARGO="none"
if [ "$ENC" = "reality" ] || [ "$ENC" = "both" ]; then
  read -r DEC_REALITY ENC_REALITY <<<"$(gen_enc)"
  [ -n "${DEC_REALITY:-}" ] && [ -n "${ENC_REALITY:-}" ] || { echo "生成 enc 密钥失败 (Reality)。" >&2; exit 1; }
fi
if [ "$ENC" = "argo" ] || [ "$ENC" = "both" ]; then
  read -r DEC_ARGO ENC_ARGO <<<"$(gen_enc)"
  [ -n "${DEC_ARGO:-}" ] && [ -n "${ENC_ARGO:-}" ] || { echo "生成 enc 密钥失败 (Argo)。" >&2; exit 1; }
fi

# Argo inbound XHTTP mode is "auto" server-side and the share link uses
# packet-up: stream-one/stream-up pose as gRPC, which Cloudflare Tunnel
# public hostnames do not support; packet-up is ordinary GET/POST and passes.
# Reality stays stream-one (direct connection, no intermediary).
# Self-signed origin cert for the Argo inbound (Cloudflare side: No TLS Verify).
if [ "$WANT_ARGO" -eq 1 ]; then
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -keyout "$DIR/argo.key" -out "$DIR/argo.crt" -subj "/CN=$CF_DOMAIN" \
    -addext "subjectAltName=DNS:$CF_DOMAIN" >/dev/null 2>&1
  chmod 600 "$DIR/argo.key" "$DIR/argo.crt"
fi

# Hysteria2 (optional third node, same Xray core): self-signed cert, client pins SHA-256.
HY2_PASSWORD=""; HY2_PIN=""; HY2_OBFS_PASSWORD=""
if [ "$HY2" = "y" ]; then
  HY2_PASSWORD="${HY2_PASSWORD:-$(openssl rand -hex 16)}"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
    -keyout "$DIR/hy2.key" -out "$DIR/hy2.crt" -subj "/CN=$HY2_SNI" \
    -addext "subjectAltName=DNS:$HY2_SNI" >/dev/null 2>&1
  chmod 600 "$DIR/hy2.key" "$DIR/hy2.crt"
  HY2_PIN="$(openssl x509 -in "$DIR/hy2.crt" -noout -fingerprint -sha256 | cut -d= -f2 | tr -d ':' | tr 'A-F' 'a-f')"
  [ "$HY2_OBFS" = "y" ] && HY2_OBFS_PASSWORD="$(openssl rand -hex 16)"
fi

jq -n \
  --argjson rp "$REALITY_PORT" --argjson ap "$ARGO_PORT" \
  --arg ur "$UUID_REALITY" --arg ua "$UUID_ARGO" \
  --arg sni "$SNI" --arg priv "$PRIV" --arg sid "$SID" \
  --arg pr "$PATH_REALITY" --arg pa "$PATH_ARGO" \
  --arg decr "$DEC_REALITY" --arg deca "$DEC_ARGO" \
  --arg dom "$CF_DOMAIN" --arg dir "$DIR" --arg mode "$MODE" \
  --argjson hp "$HY2_PORT" --arg hy2 "$HY2" --arg hy2pw "$HY2_PASSWORD" \
  --arg hy2obfs "$HY2_OBFS_PASSWORD" --arg hy2up "$HY2_UP" --arg hy2down "$HY2_DOWN" '
{
  log: { loglevel: "warning" },
  inbounds: ([
    (if $mode != "argo" then {
      tag: "xhttp-reality", listen: "::", port: $rp, protocol: "vless",
      settings: { clients: [{ id: $ur, flow: "" }], decryption: $decr },
      streamSettings: {
        network: "xhttp", security: "reality",
        realitySettings: {
          show: false, target: ($sni + ":443"), xver: 0,
          serverNames: [$sni], privateKey: $priv, shortIds: [$sid]
        },
        xhttpSettings: { path: $pr, mode: "stream-one" }
      },
      sniffing: { enabled: true, destOverride: ["http", "tls", "quic"] }
    } else empty end),
    (if $mode != "reality" then {
      tag: "xhttp-argo", listen: "127.0.0.1", port: $ap, protocol: "vless",
      settings: { clients: [{ id: $ua, flow: "" }], decryption: $deca },
      streamSettings: {
        network: "xhttp", security: "tls",
        tlsSettings: {
          alpn: ["h2"],
          certificates: [{ certificateFile: ($dir + "/argo.crt"), keyFile: ($dir + "/argo.key") }]
        },
        xhttpSettings: { host: $dom, path: $pa, mode: "auto" }
      },
      sniffing: { enabled: true, destOverride: ["http", "tls", "quic"] }
    } else empty end),
    (if $hy2 == "y" then {
      tag: "hysteria2", listen: "::", port: $hp, protocol: "hysteria",
      settings: { version: 2, users: [{ auth: $hy2pw }] },
      streamSettings: {
        network: "hysteria", security: "tls",
        tlsSettings: {
          alpn: ["h3"],
          certificates: [{ certificateFile: ($dir + "/hy2.crt"), keyFile: ($dir + "/hy2.key") }]
        },
        hysteriaSettings: { version: 2 },
        finalmask: (
          (if $hy2obfs != "" then { udp: [{ type: "salamander", settings: { password: $hy2obfs } }] } else {} end)
          + (if ($hy2up != "" or $hy2down != "") then { quicParams: (
              { congestion: "brutal" }
              + (if $hy2up != "" then { brutalUp: ($hy2up + " mbps") } else {} end)
              + (if $hy2down != "" then { brutalDown: ($hy2down + " mbps") } else {} end)
            ) } else {} end)
        )
      },
      sniffing: { enabled: true, destOverride: ["http", "tls", "quic"] }
    } else empty end)
  ]),
  outbounds: [
    { tag: "direct", protocol: "freedom" },
    { tag: "block", protocol: "blackhole" }
  ],
  routing: { rules: [
    { type: "field", ip: ["geoip:private"], outboundTag: "block" }
  ] }
}' > "$DIR/config.json"
chmod 600 "$DIR/config.json"
XRAY_LOCATION_ASSET="$DIR" /usr/local/bin/xray run -test -c "$DIR/config.json" >/dev/null \
  || { echo "Xray 配置校验失败。" >&2; exit 1; }

# ---------------------------------------------------------------- services
HOP_PRE=""
if [ "$HY2" = "y" ] && [ "$HY2_HOP" = "y" ]; then
  HOP_PRE="ExecStartPre=/bin/sh -c \"iptables -t nat -C PREROUTING -p udp --dport ${HY2_HOP_RANGE/-/\:} -j REDIRECT --to-ports $HY2_PORT 2>/dev/null || iptables -t nat -A PREROUTING -p udp --dport ${HY2_HOP_RANGE/-/\:} -j REDIRECT --to-ports $HY2_PORT\""
fi
cat > /etc/systemd/system/xhttp-argo-xray.service <<EOF
[Unit]
Description=Xray (VLESS+XHTTP Reality + Argo origin)
After=network-online.target
Wants=network-online.target

[Service]
Environment=XRAY_LOCATION_ASSET=$DIR
$HOP_PRE
ExecStart=/usr/local/bin/xray run -c $DIR/config.json
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF

if [ "$WANT_ARGO" -eq 1 ]; then
printf 'TUNNEL_TOKEN=%s\n' "$ARGO_TOKEN" > "$DIR/cloudflared.env"
chmod 600 "$DIR/cloudflared.env"
cat > /etc/systemd/system/xhttp-argo-cloudflared.service <<EOF
[Unit]
Description=cloudflared (fixed Argo tunnel)
After=network-online.target xhttp-argo-xray.service
Wants=network-online.target

[Service]
EnvironmentFile=$DIR/cloudflared.env
ExecStart=/usr/local/bin/cloudflared tunnel --protocol http2 --no-autoupdate run
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
fi

systemctl daemon-reload
if [ "$WANT_ARGO" -eq 1 ]; then
  systemctl enable xhttp-argo-xray.service xhttp-argo-cloudflared.service
  systemctl restart xhttp-argo-xray.service xhttp-argo-cloudflared.service
else
  systemctl disable --now xhttp-argo-cloudflared.service 2>/dev/null || true
  systemctl enable xhttp-argo-xray.service
  systemctl restart xhttp-argo-xray.service
fi

# Open the Reality port if ufw is active (Argo origin is localhost-only).
if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
  [ "$WANT_REALITY" -eq 1 ] && ufw allow "$REALITY_PORT/tcp" >/dev/null || true
  [ "$HY2" = "y" ] && ufw allow "$HY2_PORT/udp" >/dev/null || true
  if [ "$HY2" = "y" ] && [ "$HY2_HOP" = "y" ]; then ufw allow "${HY2_HOP_RANGE/-/\:}/udp" >/dev/null || true; fi
fi

# Shortcut command: xa / XA re-runs this installer (menu: reinstall/uninstall).
SELF="$(readlink -f "$0" 2>/dev/null || true)"
if [ -n "$SELF" ] && [ -f "$SELF" ]; then
  [ "$SELF" = "/usr/local/bin/xa" ] || install -m 0755 "$SELF" /usr/local/bin/xa
  ln -sf xa /usr/local/bin/XA
fi

# ---------------------------------------------------------------- share links
SERVER_IP=""
for _u in https://icanhazip.com https://api.ipify.org https://ifconfig.me/ip https://ipinfo.io/ip; do
  SERVER_IP="$(curl -fsS4 --max-time 5 "$_u" 2>/dev/null | tr -d '[:space:]')"
  echo "$SERVER_IP" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' && break
  SERVER_IP=""
done
[ -n "$SERVER_IP" ] || SERVER_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
[ -n "$SERVER_IP" ] || SERVER_IP="YOUR_SERVER_IP"
LINK_REALITY="vless://${UUID_REALITY}@${SERVER_IP}:${REALITY_PORT}?security=reality&encryption=${ENC_REALITY}&pbk=${PUB}&fp=chrome&type=xhttp&mode=stream-one&path=${PATH_REALITY}&sni=${SNI}&sid=${SID}${EXTRA_PARAM}#${NODE_NAME}-XHTTP-Reality"
LINK_ARGO="vless://${UUID_ARGO}@${CF_DOMAIN}:443?security=tls&encryption=${ENC_ARGO}&type=xhttp&mode=packet-up&path=${PATH_ARGO}&host=${CF_DOMAIN}&sni=${CF_DOMAIN}&fp=chrome&alpn=h2${EXTRA_PARAM}#${NODE_NAME}-XHTTP-Argo"
LINK_HY2="hysteria2://${HY2_PASSWORD}@${SERVER_IP}:${HY2_PORT}/?sni=${HY2_SNI}&insecure=1&pinSHA256=${HY2_PIN}"
[ "$HY2_HOP" = "y" ] && LINK_HY2="$LINK_HY2&mport=${HY2_HOP_RANGE}"
[ "$HY2_OBFS" = "y" ] && LINK_HY2="$LINK_HY2&obfs=salamander&obfs-password=${HY2_OBFS_PASSWORD}"
LINK_HY2="$LINK_HY2#${NODE_NAME}-Hysteria2"

echo
echo "===== 节点链接 ====="
{
  [ "$WANT_REALITY" -eq 1 ] && echo "Reality 直连: $LINK_REALITY"
  [ "$WANT_ARGO" -eq 1 ] && echo "Argo 固定隧道: $LINK_ARGO"
  [ "$HY2" = "y" ] && echo "Hysteria2: $LINK_HY2"
  true
} | tee "$DIR/nodes.txt"
chmod 600 "$DIR/nodes.txt"

echo
echo "完成 (模式: $MODE, enc: $ENC, Hysteria2: $HY2)。提醒:"
if [ "$HY2" = "y" ]; then
  echo "0. Hysteria2 连服务器 IP:$HY2_PORT (防火墙/安全组需放行 UDP $HY2_PORT, 注意是 UDP)。"
  [ "$HY2_HOP" = "y" ] && echo "   端口跳跃范围 UDP $HY2_HOP_RANGE 也需在安全组放行。"
fi
if [ "$WANT_ARGO" -eq 1 ]; then
  echo "1. Cloudflare Zero Trust 里该隧道的 Public Hostname 须为 $CF_DOMAIN,"
  echo "   Service 类型选 HTTPS, URL 填 127.0.0.1:$ARGO_PORT, 路径留空, 并打开 No TLS Verify。"
fi
if [ "$WANT_REALITY" -eq 1 ]; then
  echo "2. Reality 节点连服务器 IP:$REALITY_PORT (防火墙/安全组需放行 TCP $REALITY_PORT)。"
fi
echo "3. 链接保存在 $DIR/nodes.txt (600)。以后运行 xa 或 XA 即可重装/卸载。"
echo "   (加 --purge 连 xray/cloudflared 二进制一起删)。"
