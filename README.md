# xhttp-tunnel

一台 VPS 上同时装两个 VLESS + XHTTP 节点，官方核心、零第三方脚本：

| 节点 | 入口 | 用途 |
| --- | --- | --- |
| VLESS + XHTTP + Reality | 服务器 IP:443（可改） | 主力直连，速度与隐私最好 |
| VLESS + XHTTP + TLS + 固定 Argo 隧道 | 你的 Cloudflare 域名:443 | 备用，源站 IP 被封时仍可用 |

## 前置条件

- Debian / Ubuntu / CentOS 系 VPS，root，systemd，x86_64 或 arm64
- 一个已托管到 Cloudflare 的域名
- 在 Cloudflare Zero Trust → Networks → Tunnels 建好一个 Tunnel，记下 Token，并添加 Public Hostname：
  - Subdomain/Domain：你的域名，如 `x.example.com`
  - Service 类型选 **HTTPS**（不要选 HTTP，否则 cloudflared 用明文连源站 TLS 端口，客户端表现为 `closed pipe`），URL 填 `127.0.0.1:8443`（端口与安装时填写的 Argo 源站端口一致），路径留空
  - Additional settings → TLS → 打开 **No TLS Verify**（源站是自签证书）
- 防火墙 / 云安全组放行 Reality 端口（默认 TCP 443）

## 安装

```bash
curl -fsSL https://raw.githubusercontent.com/lee-9108/xhttp-tunnel/main/install.sh -o install.sh
sudo bash install.sh
```

安装时先选装哪些节点：两个都装（默认）/ 只装 Reality / 只装 Argo，非交互用 `MODE=both|reality|argo`。只装一个时不会问另一个的参数（只装 Reality 不需要域名和 Token，也不下载 cloudflared）。然后依次询问：Reality 伪装 SNI、Cloudflare 隧道域名、Argo Token（不回显）、两个端口、节点名前缀，以及是否启用 VLESS Encryption（enc）。也可以非交互运行：

```bash
SNI=www.analog.com CF_DOMAIN=x.example.com ARGO_TOKEN=<token> sudo -E bash install.sh
```

enc 是 VLESS 层的端到端加密（`mlkem768x25519plus`）。安装时四选一：只给 Argo 节点加（默认，推荐——Cloudflare 终结 TLS 后也看不到明文 UUID 和目标地址）、两个都加、只给 Reality 加、都不加。非交互用 `ENC=none|argo|reality|both`。注意 enc 需要较新的 Xray / mihomo 客户端，sing-box 系客户端多不支持。

装完自动显示节点链接，同时保存在 `/usr/local/etc/xhttp-argo/nodes.txt`（600）。

## 安全设计

- 只下载官方 Xray-core 与 cloudflared，且用 GitHub API 提供的 SHA-256 摘要校验后才安装；不执行任何第三方脚本。
- Argo 源站入站只监听 `127.0.0.1`，外部无法绕过隧道直连源站，无需额外防火墙规则。
- 两个节点使用不同 UUID，enc 密钥对也各自独立；默认给 Argo 节点启用 enc，Cloudflare 看不到明文 UUID 与目标地址。
- 配置、私钥、Token 均为 root-only（600）；Token 通过 EnvironmentFile 传递，不出现在进程命令行里。
- 客户端连 Argo 节点时走 Cloudflare 正规证书，不要开启跳过证书验证。
- Argo 节点的 XHTTP 模式是 `packet-up`（服务端 `auto`）：`stream-one`/`stream-up` 形似 gRPC，Cloudflare Tunnel 的 Public Hostname 不支持，会表现为客户端 `closed pipe`；packet-up 是普通 GET/POST 请求，可以穿过隧道。Reality 直连节点仍用 `stream-one`。
- 安装时会问分享链接是否包含 xmux 的 `extra` 参数（默认不包含，非交互用 `XMUX=y|n`）。v2rayN/v2rayNG 实测均可正常导入带 extra 的链接 `{"xmux":{"maxConcurrency":"8-16","hMaxReusableSecs":"1800-3600"}}`；不要再开客户端的旧式 Mux 开关。

## 常用操作

```bash
systemctl status xhttp-argo-xray xhttp-argo-cloudflared
journalctl -u xhttp-argo-cloudflared -f   # 看隧道是否连上
cat /usr/local/etc/xhttp-argo/nodes.txt   # 找回分享链接
```

安装后脚本会把自己装成快捷命令 `xa`（大写 `XA` 同样可用）：

- `xa` — 打开菜单（重装 / 卸载 / 退出）
- `xa show` — 显示已安装的节点链接（等同 `cat /usr/local/etc/xhttp-argo/nodes.txt`）
- `xa uninstall [--purge]` — 卸载

卸载：

```bash
sudo bash install.sh uninstall          # 停服务、删配置与 Token, 保留 xray/cloudflared 二进制
sudo bash install.sh uninstall --purge  # 连二进制一起删
```

卸载不会删 Cloudflare 后台的 Tunnel 本身，不再需要请到 Zero Trust 里手动删。再次运行 `install.sh` 时若检测到已有安装，会先让你选重新安装 / 卸载 / 退出，不会直接覆盖。

重装会生成新的 UUID / 密钥 / 路径，不备份旧配置，旧链接随之失效。

## Hysteria2 可选第三节点

安装时会问是否加装 Hysteria2 节点（默认不加，非交互 `HY2=y|n`，端口 `HY2_PORT` 默认 8443，伪装 SNI `HY2_SNI` 默认 www.bing.com）。它和双节点跑在同一个官方 Xray 核心里，不需要 sing-box；自签证书，分享链接带 `pinSHA256` 指纹固定。防火墙/安全组需放行对应 **UDP** 端口。可选 Salamander 混淆（`HY2_OBFS=y`，链接带 obfs 参数）和 Brutal 带宽（`HY2_UP`/`HY2_DOWN`，单位 Mbps，留空不限制）。可选端口跳跃（`HY2_HOP=y`，范围 `HY2_HOP_RANGE` 默认 20000-30000）：脚本用 iptables 把该段 UDP 端口转发到主端口并写入 systemd 服务的 ExecStartPre 持久化，分享链接带 `mport` 参数，安全组需同时放行跳跃范围。适合晚高峰丢包时作备用，日常主力仍建议 Reality/Argo。
