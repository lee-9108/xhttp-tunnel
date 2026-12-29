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
  - Service：`https://127.0.0.1:8443`（端口与安装时填写的 Argo 源站端口一致）
  - Additional settings → TLS → 打开 **No TLS Verify**（源站是自签证书）
- 防火墙 / 云安全组放行 Reality 端口（默认 TCP 443）

## 安装

```bash
curl -fsSL https://raw.githubusercontent.com/lee-9108/xhttp-tunnel/main/install.sh -o install.sh
sudo bash install.sh
```

安装时会依次询问：Reality 伪装 SNI、Cloudflare 隧道域名、Argo Token（不回显）、两个端口、节点名前缀。也可以非交互运行：

```bash
SNI=www.analog.com CF_DOMAIN=x.example.com ARGO_TOKEN=<token> sudo -E bash install.sh
```

装完输出两条分享链接，同时保存在 `/usr/local/etc/xhttp-argo/nodes.txt`（600）。

## 安全设计

- 只下载官方 Xray-core 与 cloudflared，且用 GitHub API 提供的 SHA-256 摘要校验后才安装；不执行任何第三方脚本。
- Argo 源站入站只监听 `127.0.0.1`，外部无法绕过隧道直连源站，无需额外防火墙规则。
- 两个节点使用不同 UUID：Argo 节点的 UUID 会暴露给 Cloudflare，泄露只影响备用节点。
- 配置、私钥、Token 均为 root-only（600）；Token 通过 EnvironmentFile 传递，不出现在进程命令行里。
- 客户端连 Argo 节点时走 Cloudflare 正规证书，不要开启跳过证书验证。

## 常用操作

```bash
systemctl status xhttp-argo-xray xhttp-argo-cloudflared
journalctl -u xhttp-argo-cloudflared -f   # 看隧道是否连上
cat /usr/local/etc/xhttp-argo/nodes.txt   # 找回分享链接
```

卸载：

```bash
systemctl disable --now xhttp-argo-xray xhttp-argo-cloudflared
rm -rf /usr/local/etc/xhttp-argo /etc/systemd/system/xhttp-argo-*.service
systemctl daemon-reload
```

重装会生成新的 UUID / 密钥 / 路径（旧配置自动备份为 `config.json.bak.<时间>`），旧链接随之失效。
