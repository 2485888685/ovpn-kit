# ovpn-kit — OpenWrt / mwrt OpenVPN 自诊断自愈工具包

把 2026-12-06 那次 OpenVPN 故障的排查与修复过程封装成可重复执行的程序包。
丢到路由器上跑一次即可完成诊断 + 修复，并留下 cron 看门狗持续自愈。

适用：OpenWrt / ImmortalWrt / mwrt(iKuai 同源固件) / Padavanonly，busybox ash。

---

## 一、覆盖的故障场景

| 场景 | 症状 | 工具包的处置 |
|---|---|---|
| 固件升级后 OpenVPN 主程序被删 | LuCI 有界面，程序不存在 | 检测 `/usr/sbin/openvpn` + `/etc/init.d/openvpn`，缺失则自动装包 |
| 服务未启用 / 未开机自启 | 重启后不会自动恢复 | `uci enabled=1` + `init.d enable` |
| 协议族与地址记录不匹配 | 服务端只有 IPv6 记录，客户端写 `proto udp` | 查真实 AAAA/A 记录，自动选 `udp6` / `udp` |
| remote 写死 IP | DDNS 换前缀后必断 | 自动改回域名 + `resolv-retry infinite` |
| DNS 被 fake-ip 污染 | 域名解析成 `198.18.x.x` 假地址 | dnsmasq `confdir` + `address=/域名/真实AAAA` 直答 |
| OpenClash fake-ip 未放行 | 假地址拦截 | 写入 `openclash_custom_fake_filter.list` |
| OpenClash 上游是明文 DNS | 查询可被篡改 | 强制切 DoH（doh.pub / dns.alidns.com） |
| 缺少防火墙 vpn 区段 | 隧道流量被默认策略丢弃 | 重建 `vpn` 区段（input/output/forward ACCEPT、masq、mtu_fix） |
| 缺少 lan→vpn 转发 | 内网设备无法经隧道访问家里 | 补转发规则 |
| **隧道接口被多个区段纳管** | `wan` 和 `vpn` 同时抢 tun0，归属不确定 | 从其它区段摘除，保证归属唯一 |
| IPv4 转发未开启 | 路由存在但不通 | `sysctl net.ipv4.ip_forward=1` |
| 代理劫持隧道流量 | OpenClash tproxy 抢走流量 | 检测 IPv6 tproxy 规则，必要时写入直连规则 |
| DDNS 地址漂移 | 家里 IPv6 前缀变了，直答还是旧的 | 看门狗每 5 分钟比对真实 AAAA，变了自动更新并重建隧道 |
| **dnsmasq `reload` 不清缓存** | 直答文件已更新，解析仍返回旧 AAAA | 改直答后用 `restart` 而非 `reload`，并回读校验 |
| **openvpn 缓存 remote 地址** | 进程活着但一直连已失效的旧地址（日志 `Preserving recently used remote address`） | 重启时 `stop` + 强杀 + `start` 换 PID 强制重新解析，并校验 PID 变化 |
| **看门狗限流永久锁死** | 计数只增不减，触顶后整小时躺平 | 改滑动窗口限流，且恢复健康即清零 |
| 隧道进程挂了 / 路由推错 | 内网访问不到家 | 看门狗按"进程 + 接口地址 + 实际可达"三维判定，异常自动重启 |

---

## 二、快速使用

### 方式 A：从本机一键部署（推荐）

**在本机 PC 的终端里执行**（Git Bash / WSL / Linux 均可）：

```sh
sh deploy.sh 192.168.1.1
```

提示输入 root 密码后自动完成：上传 → 安装到 `/usr/share/ovpn-kit` → 注册 cron → 跑一次诊断。

### 方式 A-1：已经在路由器上时（不要跑 deploy.sh）

`deploy.sh` 是**从外部推送**用的脚本。如果你已经 SSH 进了路由器，直接用装好的主程序：

```sh
sh /usr/share/ovpn-kit/ovpn-kit.sh doctor     # 诊断
sh /usr/share/ovpn-kit/ovpn-kit.sh fix        # 修复
sh /usr/share/ovpn-kit/ovpn-kit.sh status     # 快速状态
```

若确实想在路由器上跑 `deploy.sh`（比如包也放在路由器里），用 `local` 模式，它会自动跳过 SSH 直接本地安装：

```sh
sh deploy.sh local
```

`deploy.sh` 会自动识别「目标 IP 就是本机」的情况并切换到本地安装，不会出现用 dropbear 的 ssh 去连自己然后报 `Ignoring unknown configuration option` 的问题。

### 方式 B：手动上传

```sh
scp -O ovpn-kit.sh ovpn-kit.conf root@192.168.1.1:/tmp/
ssh root@192.168.1.1 'mkdir -p /usr/share/ovpn-kit /etc/ovpn-kit && \
  cp /tmp/ovpn-kit.sh /usr/share/ovpn-kit/ && chmod +x /usr/share/ovpn-kit/ovpn-kit.sh && \
  cp /tmp/ovpn-kit.conf /etc/ovpn-kit/ && \
  /usr/share/ovpn-kit/ovpn-kit.sh fix'
```

> `scp -O` 必须加。这台路由器的 dropbear 缺 `sftp-server`，默认的 scp 用 sftp 协议会失败。

### 方式 C：LuCI 文件管理

把 `ovpn-kit.sh` 和 `ovpn-kit.conf` 传到路由器任意目录（如 `/tmp`），SSH 进去执行：

```sh
sh /tmp/ovpn-kit.sh install
sh /tmp/ovpn-kit.sh fix
```

---

## 三、子命令

| 命令 | 作用 |
|---|---|
| `doctor` | 只诊断，输出 8 大类问题清单，不做任何修改 |
| `fix` | 诊断 + 幂等修复 + 验收 + 复检；修改前自动备份 |
| `watch` | 看门狗：巡检、DDNS 纠偏、异常重启。cron 每 5 分钟调一次 |
| `install` | 安装到 `/usr/share/ovpn-kit`，注册 cron |
| `uninstall` | 移除 cron 与脚本（不动 OpenVPN 本体和防火墙规则） |
| `rollback [目录]` | 回滚到指定备份目录 |
| `status` | 快速状态摘要 |
| `backup` | 手工备份 |
| `version` | 版本号 |

---

## 四、配置（`ovpn-kit.conf`）

复制到 `/etc/ovpn-kit/ovpn-kit.conf` 后按需修改。关键项：

```sh
OVPN_DOMAIN=vpn.example.com      # 家里服务端的 DDNS 域名
OVPN_PORT=1194                 # 服务端端口
OVPN_TUN=tun0                  # 隧道接口名
OVPN_USE_HOSTNAME=1            # 1=remote 用域名跟随 DDNS，0=写死 IP
HOME_PROBE=192.168.1.1         # 家里网关，用于健康探测
WATCHDOG_INTERVAL=5             # 看门狗 cron 间隔（分钟）
PROBE_FAIL_THRESHOLD=1         # 连续失败几次判定断线
MAX_RESTARTS_PER_HOUR=6         # 滑动窗口内最多重启几次，防雪崩（恢复健康即清零）
OPENCLASH_FORCE_DOH=1           # 是否强制 OpenClash 上游切 DoH
```

改完配置重启看门狗：

```sh
/etc/init.d/cron restart
```

---

## 五、自愈机制说明

看门狗每 5 分钟跑一次，判定**同时满足三项**才算健康：

1. openvpn 进程存在
2. 隧道接口拿到 IPv4 地址（说明 TAP 已建好）
3. `HOME_PROBE` 实际 ping 通（说明路由已推送、转发已通）

任一不满足即触发重启，并遵循两级保护：

- **失败阈值** `PROBE_FAIL_THRESHOLD`：容忍单次网络抖动
- **限流** `MAX_RESTARTS_PER_HOUR`：一小时超限则暂停重启，避免服务完全挂掉时反复刷日志

DDNS 纠偏独立于健康判定：每轮都用 DoH 查真实 AAAA，与 dnsmasq 直答值比对，变了立即更新并重建隧道。

---

## 六、备份与回滚

每次 `fix` 前自动备份到 `/etc/ovpn-kit/backup-<时间戳>/`：

```
firewall.uci  dhcp.uci  openvpn.uci
vpn.ovpn  00-vpn-ddns.conf  fake_filter.list  openclash.yaml
```

回滚：

```sh
/usr/share/ovpn-kit/ovpn-kit.sh rollback /etc/ovpn-kit/backup-20261206-021005
```

或只回滚最近一次：

```sh
/usr/share/ovpn-kit/ovpn-kit.sh rollback
```

---

## 七、注意事项

- **必须用 root**。脚本要改 uci、reload 防火墙、装包。
- **不会碰证书和私钥**。`vpn.ovpn` 里的内嵌证书、`/etc/openvpn/vpn.auth` 只读取不改写（除非需要改 proto/remote 关键字）。
- **不会改 OpenClash 的 `ipv6_dns` 开关**。全局打开会让所有域名返回 AAAA，原本被代理的流量会变成明文直连，等于把分流关掉。工具包只在 dnsmasq 层对目标域名做精准直答。
- **`nft_bypass` 写的是独立规则文件**，不修改 OpenClash 生成的规则，重启不丢失。
- 卸载只清自己的东西，OpenVPN 本体和防火墙规则保持原样；想彻底撤销用 `rollback`。

---

## 八、文件清单

```
ovpn-kit/
├── ovpn-kit.sh      主程序（doctor/fix/watch/install/uninstall/rollback/status）
├── ovpn-kit.conf    配置文件
└── deploy.sh        本机一键部署脚本
```
