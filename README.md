# ss-landing-relay-setup

线路机中转、落地机出站的一键部署脚本，直接在两台 Linux VPS 上完成配置。

```text
客户端
  └─ VLESS + REALITY + Vision → 线路机公网 TCP/443
       └─ nftables DNAT + WireGuard（UDP/51820）
            └─ 落地机 Xray（只监听 WireGuard 地址 10.77.0.2:443）
                 └─ 落地机访问目标网站
```

线路机负责公网入口与加密中转，REALITY 在落地机终结，访问目标网站的流量由落地机发出。落地机的公网出口 IP 可以是动态的：隧道由落地机主动向线路机建立并定时 keepalive，出口 IP 改变后 WireGuard 会自动漫游，不需要修改客户端配置。

## 适用环境

- 线路机：Debian 13 x86_64，systemd，root。
- 落地机：Alpine Linux x86_64，OpenRC，root，可位于 NAT 后，只需线路机能通过 SSH 登录它。
- 客户端：支持 VLESS + REALITY + Vision 的 Xray-core 或兼容客户端。

脚本只为当前拓扑创建自己的配置：

- 线路机：`wg0`、`/etc/systemd/system/dsh-wg0.service`、`/etc/systemd/system/dsh-relay-nat.service`、nftables 表 `ip dsh_relay`。
- 落地机：`wg0`（OpenRC `wg-quick.wg0`）、`/usr/local/bin/xray`、`/etc/xray/config.json`、OpenRC `xray`。
- 不修改已有的 sing-box、Shadowsocks 或 SSH 配置。

## 使用方法

脚本由线路机执行，并通过 SSH 自动配置落地机。需要 root 权限，不需要 Windows 或本机客户端参与部署。

### 1. 上传到线路机

把 `deploy-vps.sh` 放到线路机的 `/root/dsh-deploy.sh`：

```sh
chmod 700 /root/dsh-deploy.sh
```

### 2. 首次授权线路机到落地机的 SSH 密钥

脚本使用独立的管理密钥 `/etc/dsh-relay/ssh/id_ed25519`，不存在时会自动生成。先执行：

```sh
sh /root/dsh-deploy.sh public-key
```

把输出的整行公钥加入落地机的 `/root/.ssh/authorized_keys`（权限 600），然后执行部署：

```sh
sh /root/dsh-deploy.sh all
```

如果尚未授权，`all` 会打印需要添加的公钥并退出，不会修改落地机。

### 3. 可选参数

脚本默认值对应作者当前的两台 VPS；其他环境可以通过环境变量覆盖：

```sh
RELAY_HOST=你的线路机公网地址 \
LANDING_HOST=落地机SSH入口地址 \
LANDING_PORT=落地机SSH端口 \
CLIENT_PORT=18081 \
sh /root/dsh-deploy.sh all
```

- `RELAY_HOST`：客户端连接的线路机公网 IP 或域名。
- `LANDING_HOST` / `LANDING_PORT`：线路机通过 SSH 连接落地机时使用的入口。
- `CLIENT_PORT`：生成的客户端配置中，本机 SOCKS5 监听端口，默认 `18081`。
- `DSH_CLIENT_DIR`：客户端配置在线路机上的输出目录，默认 `/root/vps-relay-client`。

## 脚本做了什么

1. 在线路机检查或安装 WireGuard，生成或复用本机密钥。
2. 通过 SSH 在落地机安装 WireGuard，生成或复用落地机密钥。
3. 配置线路机 WireGuard、IPv4 转发、nftables TCP/443 转发及开机自启服务。
4. 在落地机下载官方 Xray-core `v26.11.9`，校验发布包 SHA-256。
5. 在落地机生成或复用 VLESS + REALITY + Vision 凭据并验证服务端配置。
6. 配置落地机 WireGuard 与 Xray 的 OpenRC 开机自启，等待跨公网握手成功。
7. 在线路机生成客户端配置，权限设为 `0600`：

```text
/root/vps-relay-client/xray-client.json
/root/vps-relay-client/vless-reality-uri.txt
```

客户端 JSON 使用本地 SOCKS5 `127.0.0.1:18081`，可交给 Xray-core 或支持导入 Xray 配置的客户端。分享链接可以导入支持 VLESS + REALITY 的客户端。

## 幂等与安全

- 可重复执行：已有 WireGuard / Xray 密钥和有效配置会复用，配置未变化时不会重启正常运行的服务，只补齐或修正缺失项。
- 线路机到落地机使用独立 SSH 密钥；脚本本身不包含密码、SSH 私钥、REALITY 私钥或客户端 UUID。
- 落地机的 REALITY 私钥仅保存在落地机 root-only 配置中，脚本输出到线路机的只有客户端所需的公钥、UUID 等参数。
- 仓库中不包含真实客户端配置或分享链接。部署后生成的 `/root/vps-relay-client/*` 含有访问凭据，不要提交到公开仓库。
- 落地机 Xray 只监听 WireGuard 地址，不应把服务端监听地址改成 `0.0.0.0`，除非另有防火墙隔离。
- 如不再需要线路机免密管理落地机，可从落地机 `authorized_keys` 删除注释为 `dsh-relay-deploy` 的公钥；已部署的代理服务不受影响。

## 常用检查

在线路机：

```sh
systemctl status dsh-wg0.service dsh-relay-nat.service
wg show wg0
nft list table ip dsh_relay
```

在落地机：

```sh
rc-service wg-quick.wg0 status
rc-service xray status
wg show wg0
tail -n 20 /var/log/xray/error.log
```

端到端验证可在线路机生成的客户端配置上查看出口：

```sh
curl --socks5-hostname 127.0.0.1:18081 https://www.cloudflare.com/cdn-cgi/trace
```

输出中的 `ip=` 应是落地机当时的出口 IP。落地机使用动态出口 IP 时，该值变化是正常的。
