# 路由器增强面板（MiWiFi Enhanced Panel）

为小米 / 红米原厂固件（已测试 Redmi AX6000 / RB06，系统 1.0.73）补充官方后台缺少的功能。
面板运行在**路由器本机**：`uhttpd` + Lua CGI，配置直接读写路由器原生 UCI，**重启后依然有效**。

## 快速安装（SSH 到路由器后）

`sh
mkdir -p /data/miwifi-panel
cd /data/miwifi-panel
# 把仓库里的 api.lua index.html start.sh boot.sh dnat.lua dnat-run.sh relay.lua relay-run.sh 传到这里
chmod 755 api.lua start.sh boot.sh dnat.lua dnat-run.sh relay.lua relay-run.sh
sh start.sh
# 开机自启：防火墙 include + cron（见“开机自启”）
`

首次使用需在防火墙 include 中注册 irewall.miwifi_panel 指向 /data/miwifi-panel/boot.sh，并添加 cron 定时任务，详见下文。
## 访问

- 地址：<http://192.168.31.1:8088/>
- 密码：路由器管理密码 / root 密码（与 SSH root 密码相同）
- 登录会话保存在路由器内存中（12 小时有效，重启后需重新登录）

> 面板只监听 LAN 地址 `192.168.31.1:8088`，外网访问不到。

## 功能

| 模块 | 说明 |
|---|---|
| 总览 | 型号/系统版本、WAN/LAN IPv4 与 IPv6 地址、运行负载、内存、服务状态、快速开关 |
| 端口转发 | **IPv6 端口转发**：把公网 IPv6 的端口转发到局域网设备 IPv6 地址；目标用 DHCPv6 稳定后缀自动跟随 LAN 前缀；支持 TCP/UDP、端口范围、目标端口映射、启停、编辑、删除、手动同步。支持**直接 DNAT** 与**兼容硬件加速（中继模式）**两种转发方式，可一键切换 |
| IPv6 防火墙 | 官方总开关（`ipv6.settings.firewall`）+ **自定义端口放行规则**：TCP/UDP/两者、单个/多个/范围端口、可选目标 IPv6 地址、启停、编辑、删除 |
| 域名重定向 | 等价于 dnsmasq `address=/域名/IP`，支持 IPv4 / IPv6 目标；新增、覆盖更新、删除 |
| 设备列表 | DHCP 租约 + 静态绑定 + 邻居表在线状态，可按名称 / IP / MAC 搜索 |
| 网络诊断 | Ping v4/v6、DNS（路由器 / 阿里 223.5.5.5）、路由追踪 v4/v6、HTTP/HTTPS 探测 |
| 快速维护 | 重启 dnsmasq、重载防火墙 |

## IPv6 防火墙规则如何生效

- 总开关开启后，WAN 入站 IPv6 流量默认被拒绝（`firewall.@defaults[0].disable_ipv6='0'` 且 `ipv6.settings.firewall='1'`）。
- 面板添加的每条规则写入 `firewall` 配置，节名 `mpv6_xxxxxxxxxx`，字段：
  ```
  config rule 'mpv6_xxxxxxxxxx'
      option name 'MP: <名称>'
      option family 'ipv6'
      option src 'wan'
      option dest 'lan'
      option proto 'tcp udp'
      option dest_port '8123'
      option target 'ACCEPT'
      option enabled '1'
  ```
- 每次保存后自动执行 `/etc/init.d/firewall reload`，通过 `ip6tables` 的 `zone_wan_forward` 链立即生效。
- 目标 IPv6 地址留空 = 对所有局域网设备放行该端口；填写后只放行该地址。

## 部署文件（路由器上）

```
/data/miwifi-panel/
├── api.lua      # Lua CGI 后端（登录、读取、UCI 写入、诊断）
├── index.html   # 单页前端（无外部依赖）
├── start.sh     # 启动 uhttpd（幂等），同时同步一次 DNAT
├── boot.sh      # 防火墙 include 入口，开机/重载时拉起面板并同步 DNAT
├── dnat.lua     # IPv6 DNAT 规则同步脚本（ip6tables nat/filter）
├── relay.lua    # 中继模式 TCP/UDP 转发进程（LuaSocket），仅中继模式且有生效规则时运行
└── dnat.json    # DNAT 规则定义（由面板 API 读写）
```

源码仓库：<https://github.com/nesror/miwifi-panel>。

## 开机自启

1. **防火墙 include**（主机制）：`firewall.miwifi_panel`（`/data/miwifi-panel/boot.sh`），每次防火墙启动/重载时后台拉起面板，启动顺序不会阻塞防火墙。
2. **cron 看门狗**：`/etc/crontabs/root` 中 `*/5 * * * * sh /data/miwifi-panel/start.sh`，每 5 分钟检查一次进程是否存活。
3. **前缀跟随 / 规则同步**：`/etc/crontabs/root` 中 `* * * * * sh /data/miwifi-panel/dnat-run.sh >/dev/null 2>&1`，每分钟检查 WAN/LAN 前缀、设备后缀和规则，变化时自动重写 ip6tables 规则并维护中继进程；防火墙重载时 `boot.sh` 也会触发同步。

## IPv6 端口转发（DNAT）如何生效

- 规则保存在 `dnat.json`，例如：
  ```json
  {"rules":[{"id":"dnat_xxx","name":"hass","enabled":true,"proto":"tcp",
    "ports":"1111","target_port":"1111","target_mac":"aa:bb:cc:dd:ee:7e",
    "suffix":":70f","target_mode":"suffix"}]}
  ```
- `dnat.lua` 读取当前 LAN 前缀（如 `2001:db8:1:2::/64`）和后缀 `:70f` 拼出设备地址，在 `ip6tables -t nat` 写入：
  - `PREROUTING / MP_DNAT`：`-i pppoe-wan --dport 1111 -j DNAT --to-destination [设备IPv6]:1111`
  - `PREROUTING / MP_DNAT`：内网回环（LAN 客户端访问 WAN 地址时同样 DNAT）
  - `POSTROUTING / MP_DNAT_POST`：`-o br-lan -m conntrack --ctstate DNAT -j MASQUERADE`（回环）
  - `filter FORWARD / MP_DNAT_FWD`：`-m conntrack --ctstate DNAT -j ACCEPT`（放行已 DNAT 的流量）
- **仍需在“IPv6 防火墙”开启总开关并放行对应端口**（`zone_wan_forward` 的 ACCEPT 规则）。
- 外网 DNS（如 Cloudflare 上的 `ha.example.com`）需指向路由器 WAN 的 IPv6（DDNS 自动更新）。局域网内可再加一条域名重定向到目标设备内网 IP，直接走局域网。
- 指纹机制：配置/前缀未变化且链仍在时不重复写入 ip6tables；前缀变化、规则增删改或防火墙重载后自动重建。

## 中继模式（兼容硬件加速）

Redmi AX6000 的 MTK 网卡驱动带有 IPv6 硬件转发加速（HNAT，`mtkhnat`）。硬件加速会绕过 IPv6 的反向 NAT，直接 DNAT 到局域网设备的连接会出现“能握手但传不了数据”，且该驱动只提供整体开关、不支持按连接排除。因此面板提供两种转发方式（页面下方开关「兼容硬件加速（中继模式）」）：

- **直接 DNAT（默认）**：`ip6tables -t nat` 直接 DNAT 到设备 IPv6。为保证可用，有生效规则时面板会自动关闭 IPv6 硬件加速（`/sys/kernel/debug/hnat/ipv6_toggle` = 0），IPv4 硬件加速不受影响；规则全部停用/删除后自动恢复。
- **中继模式**：`ip6tables` 把 WAN 端口的流量 `REDIRECT` 到路由器本机，由路由器的 `relay.lua`（LuaSocket 用户态 TCP/UDP 中继）转发到设备 IPv6 地址和端口；`INPUT` 链放行被重定向的连接。连接在路由器本机终结，不经过 IPv6 硬件转发，因此 **IPv6 硬件加速保持开启**，只有被转发的端口由 CPU 处理。适用于对上 IPv6 转发带宽不敏感、但希望其他 IPv6 流量继续硬件加速的场景。

中继模式要点：

- 规则文件 `/tmp/miwifi-panel/relay.rules` 由 `dnat.lua` 生成（含每个端口的监听端口、目标地址、目标端口、协议）；`relay.lua` 每秒检查一次变化并热加载监听端口，日志在 `/tmp/miwifi-panel/relay.log`。
- 中继进程由 `dnat.lua` 启动（`start-stop-daemon -m` 写 pid 到 `/tmp/miwifi-panel/relay.pid`），切换到直接 DNAT、停用全部规则或删除规则时会自动停止。
- `relay.log` 位于内存盘 `/tmp/miwifi-panel/relay.log`，超过 256 KiB 自动轮转为 `relay.log.1`，不会持续占用内存。
- HNAT 的 `ipv6_toggle` 只在所需状态与上次写入不同时才写（状态记录在 `dnat.state` 的 `hnat_written` 字段），避免 cron 每分钟触发驱动的 hook 重新启用与内核日志。
- 中继模式同样支持内网客户端访问 WAN 地址（`MP_DNAT` 中有 hairpin REDIRECT 规则），并同样按前缀自动更新目标地址。
- 模式保存在 `dnat.json` 的 `"mode"` 字段（`"dnat"` / `"relay"`），重启和防火墙重载后保持。

## 实现要点 / 注意

- uhttpd 的 Lua CGI 环境**不提供 `HTTP_*` 请求头**，后端通过 `CONTENT_TYPE` 判断是否为写请求，并自行实现 JSON 编码（保证空列表序列化为 `[]`）。
- 写 UCI 用 `uci` 命令行（libuci Lua 版没有 `get_list`）；读用 `libuci` 游标。
- `domains/save` 与 `domains/delete` 在 dnsmasq 重启失败时会自动回滚 UCI。
- 解析邻居表、BusyBox `timeout -t`、`ip -o` 的 PPPoE 行格式等均按本机固件差异做了适配。
- `uhttpd` 的 stdout/stderr 重定向到内存盘 `/tmp/miwifi-panel/uhttpd.log`，不写闪存；面板源码与配置在 `/data/miwifi-panel`，只有通过面板保存规则时才会写闪存。
- 页面样式与交互：深色侧栏 + 浅色卡片、响应式（手机可用）、开关/弹窗/确认框/Toast 提示。

## 安全

- 写操作需要已登录会话 + JSON Content-Type；所有写接口的输入都有白名单/格式校验，命令注入防护（仅固定命令模板，参数经正则白名单或单引号转义）。
- 面板以 root 运行（读写 UCI、ip6tables 必需），仅绑定 LAN 地址，请勿把 8088 端口转发到外网。
- 登录失败会延时 1 秒；连续错误无锁定（路由器本地使用场景）。
