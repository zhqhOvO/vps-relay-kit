# 落地机与中转机 SS 配置脚本

脚本先在落地机上运行。它会自动检测本机公网 IPv4 地址，并生成随机 SS 密码。若公网地址无法自动检测，脚本才会要求手动输入。密码会显示一次，请复制保存，稍后在中转机提示时粘贴。

## 一键运行

在落地机的 root shell 中运行：

```sh
(curl -fsSL https://raw.githubusercontent.com/zhqhOvO/ss-landing-relay-setup/main/setup-ss-landing-relay.sh -o /tmp/setup-ss-landing-relay.sh || wget -qO /tmp/setup-ss-landing-relay.sh https://raw.githubusercontent.com/zhqhOvO/ss-landing-relay-setup/main/setup-ss-landing-relay.sh) && sh /tmp/setup-ss-landing-relay.sh
```

按提示输入落地 SS 端口和中转机 VLESS 入站端口。脚本显示自动生成的随机密码和中转机配置块后，将配置块复制到中转机的 root shell 执行，再粘贴刚才显示的密码。若自动检测到的公网地址不可从中转机访问，可通过 `LANDING_HOST=公网地址 sh /tmp/setup-ss-landing-relay.sh` 指定落地机地址。

落地机支持 Alpine/OpenRC 或 Debian、Ubuntu/systemd。中转机需要已有 sing-box 配置、Python 3 和 systemd。中转机的入站配置和服务沿用现有部署。

默认端口均为 `8443`。脚本不会修改系统或云平台防火墙规则。
