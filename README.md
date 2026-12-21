# 落地机与中转机 SS 配置脚本

脚本先在落地机上运行。它会配置并启动 Shadowsocks，然后输出一段可复制到中转机 root 终端执行的配置命令。密码不会写入输出命令，执行时需要在两台机器上分别输入同一条密码。

## 一键运行

在落地机的 root shell 中运行：

```sh
(curl -fsSL https://raw.githubusercontent.com/zhqhOvO/ss-landing-relay-setup/main/setup-ss-landing-relay.sh -o /tmp/setup-ss-landing-relay.sh || wget -qO /tmp/setup-ss-landing-relay.sh https://raw.githubusercontent.com/zhqhOvO/ss-landing-relay-setup/main/setup-ss-landing-relay.sh) && sh /tmp/setup-ss-landing-relay.sh
```

按提示输入落地机公网地址、落地 SS 端口、中转机 VLESS 入站端口，以及至少 32 位的共用密码。脚本显示中转机配置块后，将整块复制到中转机的 root shell 执行，并再次输入相同密码。

落地机支持 Alpine/OpenRC 或 Debian、Ubuntu/systemd。中转机需要已有 sing-box 配置、Python 3 和 systemd。中转机的入站配置和服务沿用现有部署。

默认端口均为 `8443`。脚本不会修改系统或云平台防火墙规则。
