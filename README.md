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
| `run <cmd>` | 后台执行 doctor/fix/status，立刻返回任务 ID（供 LuCI 等 RPC 前端调用） |
| `job status\|log <id>` | 查询后台任务状态与日志 |
| `result` | 输出上一次诊断的缓存结果（JSON），用于界面首屏秒开 |
| `watchdog on\|off\|status` | 启停 cron 看门狗，不改脚本本体 |
| `capabilities` | 探测固件、包管理器、LuCI 世代、OpenClash 等环境能力 |
| `probe-scan` | 从隧道路由与 ovpn 配置反推家里网关候选，逐个 ping 后返回可达列表 |
| `config show\|get\|set` | 读写 `/etc/config/ovpn-kit`，供界面使用（绕过 LuCI 的 uci 模块差异） |
| `update check\|install\|status\|auto` | 从 GitHub Release 检查/安装新版本，可挂每日自动更新 |

**全局开关**：任意子命令后加 `--json` 输出结构化结果，加 `--dry-run` 只打印不执行。例如：

```sh
ovpn-kit.sh doctor --json      # 机器可读，供界面渲染
ovpn-kit.sh fix --dry-run      # 看看会改什么，不真改
```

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

### 私有配置放 `ovpn-kit.conf.local`

仓库里的 `ovpn-kit.conf` 只含通用默认值，**不要往里写真实域名和内网地址**（会被提交、会进入 git 历史）。

真实值写在同目录的 `ovpn-kit.conf.local`，它在主配置之后加载，同名变量覆盖：

```sh
cp ovpn-kit.conf.local.example ovpn-kit.conf.local
vi ovpn-kit.conf.local      # 填域名、内网网段、端口
```

这个文件已被 `.gitignore` 排除，`deploy.sh` 会把它一并推到路由器 `/etc/ovpn-kit/ovpn-kit.conf.local`（权限 600），引擎无论从哪个目录启动都会加载它。

> 参数其实大多能自动探测：`detect_config` 每次运行都从 `/etc/openvpn/*.ovpn` 的 `remote` / `dev` 行重新推导域名、端口、接口名，所以换设备或改配置后通常不用手工同步。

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

> **「家里网关」是可配置项**，LuCI 页面上能直接改，也支持点「自动探测」：它会从隧道路由和 `vpn.ovpn` 里的 `route` 指令反推候选网段，逐个 ping 验证后填入可达的那个。
>
> **留空是合法状态**，此时退化为两维判定（进程 + 接口）。这样即使家里换了内网网段、旧地址不再可达，也不会被误判成隧道故障而反复重启。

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

## 八、LuCI 插件（图形界面）

命令行版本适合自己用，给别人用就需要界面。`luci-app-ovpn-kit/` 把上面这套能力做成了 LuCI 里的一个页面，装在路由器上，用浏览器就能诊断和修复，不用记命令。

### 界面结构

菜单「服务 → OpenVPN 自愈」下分三页，页面顶部有切换标签：

| 页面 | 路径 | 内容 |
|---|---|---|
| 状态与诊断 | `/admin/services/ovpn-kit` | 健康度总览、分组诊断卡片、一键修复与实时日志 |
| 设置 | `/admin/services/ovpn-kit/settings` | 看门狗开关、监控模式、巡检间隔、家里网关、仓库地址、高级项 |
| 版本与升级 | `/admin/services/ovpn-kit/upgrade` | 当前/最新版本、检查更新、立即升级、升级日志 |

配置读写不走 LuCI 的 `uci` JS 模块，而是调引擎的 `config` 子命令。原因是各固件的 `uci` 模块 API 不一致——有的版本没有 `uci.commit()`，页面里调它会抛 `TypeError: uci.commit is not a function`，设置根本存不下去。走引擎只依赖 `uci` 命令本身，跨固件版本稳定。

页面代码是 `overview.js` / `settings.js` / `upgrade.js` 三个文件，每个页面完全自包含（样式、工具函数各带一份），不做跨模块 `require`。这是刻意为之：新版 LuCI（25.x）的模块加载器要求被 `require` 的模块必须返回 `baseclass` 子类，返回普通对象的模块会直接抛 `TypeError: "xxx" factory yields invalid constructor`，整页加载失败。三个文件互不依赖，任何一个出问题都不牵连其他页面。

### 安装

**方式 1：从 Release 下载（最省事）**

打开 **[Releases 页面](https://github.com/2485888685/ovpn-kit/releases)**，在最新版本下的 `Assets` 里下载 `luci-app-ovpn-kit_<版本>-<release>_all.ipk`，然后 LuCI → 系统 → 软件包 → 上传软件包，装完刷新页面。

> Releases 入口在仓库首页**右侧边栏**，不在顶部导航栏。直接访问 `https://github.com/2485888685/ovpn-kit/releases` 也可以。

也可以在路由器上直接装：

```sh
wget -O /tmp/okv.ipk 'https://github.com/2485888685/ovpn-kit/releases/download/v1.4.2/luci-app-ovpn-kit_1.4.2-1_all.ipk'
opkg install /tmp/okv.ipk
```

**方式 2：从 PC 推送**

```sh
tar xzf luci-app-ovpn-kit-1.4.2.tar.gz
cd luci-app-ovpn-kit-1.4.2
sh install.sh 192.168.1.1
```

**方式 3：已经在路由器上**

```sh
sh install.sh local
```

装完访问：`http://<路由器IP>/cgi-bin/luci/admin/services/ovpn-kit`

菜单没出现就强制刷新一次（Ctrl+F5），或执行 `rm -f /tmp/luci-indexcache*`。

### 升级

> **从 1.2.x 及更早版本升级，必须先手动装一次。** `update` 子命令是 1.3.0 才加的，旧版本里没有这个命令，无法用它升级自己。手动装到 1.3.0 或更高之后，后续升级就能一条命令完成。

先在配置里写上仓库地址（界面「版本与升级」区域可直接改，或 `/etc/config/ovpn-kit` 的 `update_repo`）：

```sh
uci set ovpn-kit.main.update_repo='你的GitHub用户名/ovpn-kit'
uci commit ovpn-kit
```

#### 一条命令升级

```sh
/usr/share/ovpn-kit/ovpn-kit.sh update install
```

它做四件事，任一步失败就中止，**不会拿半个文件去 `opkg install`**：

1. 查最新 Release，与本地版本按点分段比较
2. 下载 ipk 到 `/tmp`
3. 校验，两道：
   - 结构：`tar tzf` 的**退出码**必须为 0，且能列出 `debian-binary`。只看「有没有列出 debian-binary」不够——截断的 gzip 里前几个成员照样能列出来，必须看退出码
   - 完整性：比对 Release 附带的 `SHA256SUMS.txt`
4. 交给 `opkg install`，完成后清掉 `/etc/config/ovpn-kit-opkg`，服务在跑就重启

两道校验缺失时的行为是明确的，不会静默放行：

| 情况 | 行为 |
|---|---|
| 有 `SHA256SUMS.txt` 且哈希一致 | 打印 `校验和 <hash> 一致`，继续安装 |
| 有 `SHA256SUMS.txt` 但哈希不符 | 中止，提示期望值与实际值 |
| 有 `SHA256SUMS.txt` 但本机无 `sha256sum`/`openssl` | 告警「无法核对校验和，只做了结构校验」，继续 |
| Release 未附带 `SHA256SUMS.txt` | 告警，只做结构校验 |

#### 升级失败时的诊断

`update check` / `update install` 失败会先分清是「没有 HTTPS 能力」还是「网络不通」，因为这两者处置完全不同：

```
[WARN] HTTP 可通但 HTTPS 不通：curl 缺少 TLS 支持
[WARN] 这是固件裁剪导致的，不是网络问题
[INFO] 解决：opkg update && opkg install libustream-openssl ca-bundle
```

裁剪过的固件里 busybox 的 `wget` 常常没有 TLS，这时 HTTPS 一律失败而 HTTP 正常。装 `libustream-*` 或完整版 `curl` 即可。

只查不装：

```sh
/usr/share/ovpn-kit/ovpn-kit.sh update check
```

版本查询有两条通道，任一可用即可：

| 顺序 | 通道 | 说明 |
|---|---|---|
| 1 | `api.github.com` | 返回结构化 JSON，最精确；但未认证请求**每小时只有 60 次配额** |
| 2 | `github.com` 网页 | 用 `releases.atom`（约 2KB）取版本号，再用 `expanded_assets` 取下载地址和校验和地址 |

限流（`API rate limit exceeded`）会自动切到第二条通道，功能不受影响。只有当两条通道都不可用时，才会报错。

#### 在 LuCI 里升级

打开「服务 → OpenVPN 自愈」时，页面会在后台自动检查一次更新，不需要先点按钮：

- 检查结果缓存 6 小时，期间再次打开页面直接读缓存，不重复请求 GitHub
- 发现新版本时，**页面顶部出现蓝色横幅**「有新版本可用：vX.Y.Z（当前 vA.B.C）」，带「立即升级」按钮
- 自动检查失败不弹错误框——用户没主动操作，不该被打扰；手动点「检查更新」才会显示失败原因

页面下方「版本与升级」区域可以看当前版本、最新版本、上次检查时间，以及自动更新的开关。

升级走异步任务，日志实时滚动，不会因为 `opkg` 耗时而被 RPC 超时掐断。

#### 自动更新

```sh
# 每天 04:17 检查，有新版本只写日志
/usr/share/ovpn-kit/ovpn-kit.sh update auto on check
# 每天 04:17 检查并自动安装
/usr/share/ovpn-kit/ovpn-kit.sh update auto on install

# 查看当前设置 / 关闭
/usr/share/ovpn-kit/ovpn-kit.sh update auto status
/usr/share/ovpn-kit/ovpn-kit.sh update auto off
```

日志在 `/etc/ovpn-kit/update.log`。默认是关闭的，需要手动开。LuCI 页面「版本与升级」区域同样可以设置。

自动安装仍然是先校验再安装，校验失败只是这一轮跳过，不会破坏现有安装。

#### 两个域名，两条路

版本查询优先走 `api.github.com`，失败则自动改用 `github.com` 的 `releases.atom`。这不是冗余设计——实测有网络环境下 `api.github.com` 被代理拦截（`CONNECT tunnel failed, 502`）而 `github.com` 正常，只依赖 API 会导致检查永远失败。

Atom 源只有约 2KB，比发布页（约 190KB）轻一百倍，慢链路上也能拉完。

#### 升级只动程序文件

**不会动** `/etc/config/ovpn-kit`（界面里改的配置）和 `ovpn-kit.conf.local`（你的域名与内网地址）。

#### 升级时的 `resolve_conffiles` 提示

`/etc/config/ovpn-kit` 在包里被声明为 conffile（用户可改配置）。只要你改过它（首次安装的自动探测就会改），升级时 opkg 会报：

```
* resolve_conffiles: Existing conffile /etc/config/ovpn-kit is different from
  the conffile in the new package. The new conffile will be placed at
  /etc/config/ovpn-kit-opkg.
```

**这不是错误，是 opkg 在保护你的配置**：它保留你现有的那份，把包里的默认版本另存为 `/etc/config/ovpn-kit-opkg`。升级本身已经成功。

那个 `-opkg` 后缀的文件是残留，删掉即可，每次都只会生成一个，不会累积：

```sh
rm -f /etc/config/ovpn-kit-opkg
```

### 界面能做什么

- **健康度总览**：一眼看出正常 / 注意 / 故障，带 OK/WARN/FAIL 计数和环境信息
- **分组诊断结果**：8 大类检查逐条列出，每条标注等级
- **一键修复**：二次确认后异步执行，日志实时滚动，不会卡住页面
- **看门狗开关**：勾选即注册 cron，改间隔立即生效，不用碰命令行

### 两种监控模式

界面上的「监控模式」决定异常多久被发现：

| 模式 | 机制 | 巡检间隔 | 掉线到自愈 | 适用 |
|---|---|---|---|---|
| 定时巡检 | cron 调 `watch` | 1~60 分钟 | 最坏一个间隔 | 省资源，日常够用 |
| **常驻守护** | procd 托管 `daemon` | 5~300 秒（默认 30） | 最坏一个间隔 | 要求快速恢复 |

常驻守护由 `/etc/init.d/ovpn-kit` 托管，进程异常退出后 procd 会在 5 秒后重拉。两种模式互斥，切换时会自动清理另一种的注册项，不会重复巡检。

判定口径两种模式完全一致（同一份 `watch_once` 代码）：**进程存在 + 接口拿到 IPv4 地址 + 家里网关 ping 通**，三项同时满足才算健康。任一不满足即触发重启，并受滑动窗口限流保护。

### 关键设计

**为什么要有 `run` / `job` 这套异步机制**：`fix` 最坏要跑 60 秒以上（等隧道建连、等 OpenClash 重启），而 LuCI 的 `fs.exec` 走 rpcd，长任务会被超时掐断。所以界面点按钮后只是启动一个后台任务拿到 ID，再每 1.2 秒轮询日志，直到状态文件出现 `done:`。

**为什么页面能秒开**：`doctor` 要跑 20~30 秒（DoH 查询 + ping 探测），所以每次诊断结果会缓存到 `/var/run/ovpn-kit/doctor.json`。页面首屏直接读缓存，没有缓存时才自动触发一次后台诊断。

**配置为什么放在 UCI**：`/etc/config/ovpn-kit`，这样 LuCI 能直接读写，也让配置在固件升级后能被 `conffiles` 保护。引擎优先读 UCI，没有才回退到 `ovpn-kit.conf`，所以脚本单独扔上去一样能跑。

### 兼容性说明

- 页面按 **LuCI 现代 JS 视图**写（OpenWrt 19.07.4+ 支持，22.03+ 是唯一形式）
- 安装包 `Architecture: all`，纯文件包，不挑 CPU 架构，不需要 OpenWrt SDK 编译
- 依赖 `luci-base`；`rpcd` 必须支持 `file.exec`（21.02+ 默认可用）
- 24.10 及以前用 opkg 装 `.ipk`；25.12 起转向 apk，需要另出 `.apk`

### 从源码重新打包

```sh
cd luci-app-ovpn-kit
sh build.sh
```

产物在 `dist/`：一个是 `tar.gz`（解压即用的绿色包），一个是 `.ipk`（LuCI 上传安装）。ipk 由 `tools/make-ipk.py` 直接构造，不依赖 buildroot。

> 现代 ipk 是 `gzip → tar → debian-binary + data.tar.gz + control.tar.gz` 三层结构，**不是**传统的裸 ar 归档。用 ar 生成会被 opkg 报 `pkg_init_from_file: Malformed package file`，这是实测确认过的。

---

## 九、文件清单

```
ovpn-kit/
├── ovpn-kit.sh                 主程序（doctor/fix/watch/daemon/install/uninstall/
│                               rollback/status/run/job/result/watchdog/capabilities/
│                               probe-scan/update-check）
├── ovpn-kit.conf               配置模板（只放通用默认值，不含真实域名 / 内网地址）
├── ovpn-kit.conf.local.example 私有配置示例，复制成 ovpn-kit.conf.local 后填真实值
├── deploy.sh                   本机一键部署脚本
├── .github/workflows/release.yml  打 tag 自动构建并发布 ipk
└── luci-app-ovpn-kit/          LuCI 插件
    ├── build.sh                打包：产出 dist/*.tar.gz 与 dist/*.ipk
    ├── install.sh              安装器（local 模式 / 远端推送模式）
    ├── Makefile                进 OpenWrt 源码树编译时用
    ├── tools/
    │   └── make-ipk.py         不依赖 SDK 构造 ipk
    ├── root/                   按路由器绝对路径铺开的文件
    │   ├── etc/config/ovpn-kit                 UCI 默认配置
    │   ├── etc/uci-defaults/99-luci-app-ovpn-kit  首次安装自动探测参数
    │   ├── etc/init.d/ovpn-kit                 procd 常驻守护
    │   ├── usr/share/luci/menu.d/…             菜单入口
    │   ├── usr/share/rpcd/acl.d/…              RPC 权限
    │   └── usr/share/ovpn-kit/ovpn-kit.sh      引擎（构建时注入）
    └── htdocs/luci-static/resources/view/ovpn-kit/
        ├── overview.js         状态与诊断
        ├── settings.js         设置
        └── upgrade.js          版本与升级
```

> `ovpn-kit.conf.local`、`dist/`、`*.tar.gz` 都在 `.gitignore` 里，不会进版本库。
