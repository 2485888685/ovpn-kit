#!/bin/sh
# ovpn-kit.sh - OpenWrt / mwrt OpenVPN 自诊断自愈工具包
#
# 子命令:
#   doctor   只诊断，输出问题清单，不做任何修改
#   fix      诊断 + 幂等修复 + 验收（失败自动回滚）
#   watch    看门狗：巡检隧道、按需重启、跟踪 DDNS 变化（供 cron 调用）
#   install  把工具包装到路由器并注册 cron
#   uninstall 卸载并回滚
#   status   快速状态摘要
#   backup   手工备份
#
# 兼容: busybox ash / OpenWrt / mwrt(iKuai 4.x 同源固件)

OVPN_KIT_VERSION="1.4.3"

# ---------- 路径与配置加载 ----------
SELF="$0"
case "$SELF" in
  /*) ;;
  *) SELF="$(pwd)/$SELF" ;;
esac
SELF_DIR="$(dirname "$SELF")"

CONF_FILE="${OVPN_KIT_CONF:-}"
if [ -z "$CONF_FILE" ]; then
  if [ -f "$SELF_DIR/ovpn-kit.conf" ]; then
    CONF_FILE="$SELF_DIR/ovpn-kit.conf"
  elif [ -f "/etc/ovpn-kit/ovpn-kit.conf" ]; then
    CONF_FILE="/etc/ovpn-kit/ovpn-kit.conf"
  fi
fi
[ -f "$CONF_FILE" ] && . "$CONF_FILE"

# 本机私有配置：与主配置同名的 .local 后缀文件在其之后加载，覆盖模板里的值。
# 这样仓库里的 ovpn-kit.conf 可以只放通用默认值，真实域名 / 内网地址
# 写在 ovpn-kit.conf.local 里且不进版本库。
if [ -n "$CONF_FILE" ] && [ -f "${CONF_FILE}.local" ]; then
  . "${CONF_FILE}.local"
fi
# 路由器上无论从哪个目录启动，/etc/ovpn-kit 下的私有配置都生效
if [ -f /etc/ovpn-kit/ovpn-kit.conf.local ]; then
  . /etc/ovpn-kit/ovpn-kit.conf.local
fi

# ---------- UCI 配置（LuCI 插件写入 /etc/config/ovpn-kit）----------
# 优先级：环境变量 > UCI > ovpn-kit.conf > 内置默认
# 这样 LuCI 里改的配置能生效，同时脚本不装插件也能独立跑
ucfg() { uci -q get "ovpn-kit.main.$1" 2>/dev/null; }
uci_or() {
  _uo_v=$(ucfg "$1")
  if [ -n "$_uo_v" ]; then printf '%s' "$_uo_v"; else printf '%s' "$2"; fi
}
if [ -f /etc/config/ovpn-kit ] && command -v uci >/dev/null 2>&1; then
  OVPN_DOMAIN=$(uci_or domain "${OVPN_DOMAIN:-}")
  OVPN_PORT=$(uci_or port "${OVPN_PORT:-}")
  OVPN_TUN=$(uci_or tun "${OVPN_TUN:-}")
  OVPN_UCI_SECTION=$(uci_or section "${OVPN_UCI_SECTION:-}")
  OVPN_USE_HOSTNAME=$(uci_or use_hostname "${OVPN_USE_HOSTNAME:-}")
  OVPN_REMOTE_FAMILY=$(uci_or remote_family "${OVPN_REMOTE_FAMILY:-}")
  HOME_PROBE=$(uci_or home_probe "${HOME_PROBE:-}")
  WATCHDOG_INTERVAL=$(uci_or watchdog_interval "${WATCHDOG_INTERVAL:-}")
  WATCHDOG_MODE=$(uci_or mode "${WATCHDOG_MODE:-}")
  DAEMON_INTERVAL=$(uci_or daemon_interval "${DAEMON_INTERVAL:-}")
  MAX_RESTARTS_PER_HOUR=$(uci_or max_restarts "${MAX_RESTARTS_PER_HOUR:-}")
  PROBE_FAIL_THRESHOLD=$(uci_or fail_threshold "${PROBE_FAIL_THRESHOLD:-}")
  OPENCLASH=$(uci_or openclash "${OPENCLASH:-}")
  OPENCLASH_FORCE_DOH=$(uci_or force_doh "${OPENCLASH_FORCE_DOH:-}")
  FAKE_FILTER_DOMAIN=$(uci_or fake_filter_domain "${FAKE_FILTER_DOMAIN:-}")
  UPDATE_REPO=$(uci_or update_repo "${UPDATE_REPO:-}")
fi

# ---------- 默认值 ----------
OVPN_UCI_SECTION="${OVPN_UCI_SECTION:-vpn}"
OVPN_CONF="${OVPN_CONF:-}"
OVPN_DOMAIN="${OVPN_DOMAIN:-}"
OVPN_PORT="${OVPN_PORT:-}"
OVPN_TUN="${OVPN_TUN:-tun0}"
OVPN_REMOTE_FAMILY="${OVPN_REMOTE_FAMILY:-auto}"
OVPN_USE_HOSTNAME="${OVPN_USE_HOSTNAME:-1}"
HOME_PROBE="${HOME_PROBE:-}"
HOME_LAN_CIDR="${HOME_LAN_CIDR:-}"
DOH_URL="${DOH_URL:-https://dns.alidns.com/resolve}"
DOH_FALLBACK="${DOH_FALLBACK:-https://doh.pub/dns-query}"
DNSSQ_CNF_DIR="${DNSSQ_CNF_DIR:-/etc/dnsmasq.d}"
DNSSQ_OVERRIDE_FILE="${DNSSQ_OVERRIDE_FILE:-00-vpn-ddns.conf}"
OPENCLASH="${OPENCLASH:-0}"
OPENCLASH_YAML="${OPENCLASH_YAML:-/etc/openclash/config.yaml}"
OPENCLASH_FAKE_FILTER="${OPENCLASH_FAKE_FILTER:-/etc/openclash/custom/openclash_custom_fake_filter.list}"
OPENCLASH_FORCE_DOH="${OPENCLASH_FORCE_DOH:-1}"
FAKE_FILTER_DOMAIN="${FAKE_FILTER_DOMAIN:-}"
# GitHub 仓库 slug（owner/repo），供 update check 用。
# 这是本项目的发布地址；fork 后改界面里的「仓库地址」或 uci set ovpn-kit.main.update_repo。
UPDATE_REPO="${UPDATE_REPO:-2485888685/ovpn-kit}"
VPN_ZONE_NAME="${VPN_ZONE_NAME:-vpn}"
LAN_ZONE_NAME="${LAN_ZONE_NAME:-lan}"
WATCHDOG_INTERVAL="${WATCHDOG_INTERVAL:-5}"
# 监控模式：cron = 定时巡检（最小 1 分钟）；daemon = procd 常驻（秒级）
WATCHDOG_MODE="${WATCHDOG_MODE:-cron}"
DAEMON_INTERVAL="${DAEMON_INTERVAL:-30}"
MAX_RESTARTS_PER_HOUR="${MAX_RESTARTS_PER_HOUR:-6}"
PROBE_FAIL_THRESHOLD="${PROBE_FAIL_THRESHOLD:-2}"
INSTALL_DIR="${INSTALL_DIR:-/usr/share/ovpn-kit}"
STATE_DIR="${STATE_DIR:-/etc/ovpn-kit}"
# 运行时目录（tmpfs）：异步任务日志、诊断结果缓存
RUN_DIR="${RUN_DIR:-/var/run/ovpn-kit}"

# ---------- 输出 ----------
# OUTPUT_MODE: text = 人读文本（默认）；json = 结构化输出，供 LuCI / 其它程序消费
OUTPUT_MODE=text
# 结构化收集：每行 "分组<US>等级<US>文本"，US = 0x1F，正常文本里不会出现
JSON_SEP=$(printf '\037')
JSON_GROUPS=""
JSON_CUR_GROUP=""
JSON_ENV=""
FIX_JSON=""

if [ -t 1 ]; then
  C_R=$'\033[31m'; C_G=$'\033[32m'; C_Y=$'\033[33m'; C_C=$'\033[36m'; C_RST=$'\033[0m'
else
  C_R=""; C_G=""; C_Y=""; C_C=""; C_RST=""
fi

# 把任意字符串转成 JSON 值内容：压平换行/制表符，转义反斜杠与双引号
jesc() {
  printf '%s' "$1" | tr '\n\r\t' '   ' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

# 统一出口：文本模式打印 + 收集结构化结果；JSON 模式只收集不打印
#
# 两种模式都要收集。后台异步诊断（LuCI 的「重新诊断」走 run doctor）跑的是
# 文本模式，只打印不收集的话，结果永远写不进缓存，页面就一直是「还没有诊断结果」。
emit() {
  _lv="$1"; shift
  _tx="$*"
  JSON_GROUPS="${JSON_GROUPS}$(jesc "$JSON_CUR_GROUP")${JSON_SEP}${_lv}${JSON_SEP}$(jesc "$_tx")
"
  [ "$OUTPUT_MODE" = "json" ] && return 0
  case "$_lv" in
    ok)   printf '  %s[ OK ]%s %s\n' "$C_G" "$C_RST" "$_tx" ;;
    warn) printf '  %s[WARN]%s %s\n' "$C_Y" "$C_RST" "$_tx" ;;
    fail) printf '  %s[FAIL]%s %s\n' "$C_R" "$C_RST" "$_tx" ;;
    *)    printf '  %s[INFO]%s %s\n' "$C_C" "$C_RST" "$_tx" ;;
  esac
}

say()  { [ "$OUTPUT_MODE" = "json" ] && return 0; printf '%s\n' "$*"; }
ok()   { CHK_OK=$((CHK_OK+1));   emit ok "$@"; }
warn() { CHK_WARN=$((CHK_WARN+1)); emit warn "$@"; }
bad()  { CHK_FAIL=$((CHK_FAIL+1)); emit fail "$@"; }
inf()  { emit info "$@"; }
hdr()  {
  JSON_CUR_GROUP="$*"
  # 记录分组顺序：某些分组在当前环境下可能一条检查都没有，前端仍要按序显示
  case "$JSON_GROUP_ORDER" in
    *"|$*|"*) ;;
    *) JSON_GROUP_ORDER="${JSON_GROUP_ORDER}$*|" ;;
  esac
  [ "$OUTPUT_MODE" = "json" ] && return 0
  printf '\n%s== %s ==%s\n' "$C_C" "$*" "$C_RST"
}

has() { command -v "$1" >/dev/null 2>&1; }
ucig() { uci -q get "$1" 2>/dev/null; }
ucis() { uci -q show "$1" 2>/dev/null; }

DRY_RUN=0
# 选项预处理：--json / --dry-run 可出现在任意位置。
# 重建位置参数时不能用空格拼接：config set 的值里可能带空格，
# 按空白重排会把一个参数拆成多个（实测含换行的值会被拆断）。
# 这里用 ASCII 0x1E（记录分隔符）作分隔，再把 IFS 临时设成它来还原。
_SEP=$(printf '\036')
_NARGS=""
for _a in "$@"; do
  case "$_a" in
    --json)    OUTPUT_MODE=json ;;
    --dry-run) DRY_RUN=1 ;;
    *)         _NARGS="$_NARGS$_SEP$_a" ;;
  esac
done
_NARGS="${_NARGS#"$_SEP"}"
_OLD_IFS="$IFS"
IFS="$_SEP"
# shellcheck disable=SC2086
set -- $_NARGS
IFS="$_OLD_IFS"

runcmd() {
  if [ "$DRY_RUN" = "1" ]; then
    printf '    [dry-run] %s\n' "$*"
    return 0
  fi
  "$@"
}
dosh() {
  if [ "$DRY_RUN" = "1" ]; then
    printf '    [dry-run] sh -c %s\n' "$*"
    return 0
  fi
  sh -c "$*"
}

# ---------- DNS 解析（走 DoH，绕开本地 fake-ip 污染） ----------
doh_raw() {
  _d="$1"; _t="$2"; _raw=""
  if has curl; then
    _raw=$(curl -s -m 10 -H 'accept: application/dns-json' "${DOH_URL}?name=${_d}&type=${_t}" 2>/dev/null)
    [ -z "$_raw" ] && _raw=$(curl -s -m 10 -H 'accept: application/dns-json' "${DOH_FALLBACK}?name=${_d}&type=${_t}" 2>/dev/null)
  elif has wget; then
    _raw=$(wget -qO- -T 10 --header='accept: application/dns-json' "${DOH_URL}?name=${_d}&type=${_t}" 2>/dev/null)
    [ -z "$_raw" ] && _raw=$(wget -qO- -T 10 --header='accept: application/dns-json' "${DOH_FALLBACK}?name=${_d}&type=${_t}" 2>/dev/null)
  fi
  [ -z "$_raw" ] && return 1
  # busybox awk: 以 " 分割后 "data":"value" 的三段依次为 data / : / value
  printf '%s' "$_raw" | awk -F'"' '{for(i=1;i<=NF;i++) if($i=="data"){print $(i+2); exit}}'
}
resolve_v6() {
  doh_raw "$1" AAAA 2>/dev/null | grep ':' | grep -v ':$' | head -n1
}
resolve_v4() {
  doh_raw "$1" A 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n1
}
# 判断是否为 IP 字面量（IPv4/IPv6），域名不算
is_ip_literal() {
  printf '%s' "$1" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' && return 0
  printf '%s' "$1" | grep -Eq '^[0-9A-Fa-f:]*:[0-9A-Fa-f:]*$' && return 0
  return 1
}
# 本地 dnsmasq 视角的解析（用于判断是否被 fake-ip 污染）
resolve_local() {
  if has nslookup; then
    nslookup "$1" 127.0.0.1 2>/dev/null | awk '/^Address: /{print $2}' | grep -v '^$' | head -n1
  fi
}

# ---------- 配置探测 ----------
detect_config() {
  if [ -z "$OVPN_CONF" ]; then
    OVPN_CONF=$(ucig "openvpn.${OVPN_UCI_SECTION}.config")
  fi
  if [ -z "$OVPN_CONF" ] || [ ! -f "$OVPN_CONF" ]; then
    for c in /etc/openvpn/*.ovpn; do
      [ -f "$c" ] && { OVPN_CONF="$c"; break; }
    done
  fi
  if [ -f "$OVPN_CONF" ]; then
    _r=$(grep -E '^[[:space:]]*remote[[:space:]]' "$OVPN_CONF" 2>/dev/null | head -n1)
    [ -n "$_r" ] && {
      # 用 awk 提取，避免 set -- 污染位置参数
      _host=$(printf '%s' "$_r" | awk '{print $2}')
      _port=$(printf '%s' "$_r" | awk '{print $3}')
      is_ip_literal "$_host" || OVPN_DOMAIN="$_host"
      [ -n "$_port" ] && OVPN_PORT="$_port"
    }
    _d=$(grep -E '^[[:space:]]*dev[[:space:]]' "$OVPN_CONF" 2>/dev/null | head -n1 | awk '{print $2}')
    [ -n "$_d" ] && OVPN_TUN="$_d"
    _p=$(grep -E '^[[:space:]]*proto[[:space:]]' "$OVPN_CONF" 2>/dev/null | head -n1 | awk '{print $2}')
    [ -n "$_p" ] && CUR_PROTO="$_p"
  fi
  [ -z "$OVPN_PORT" ] && OVPN_PORT="1194"
  if [ -z "$FAKE_FILTER_DOMAIN" ] && [ -n "$OVPN_DOMAIN" ]; then
    FAKE_FILTER_DOMAIN="+.${OVPN_DOMAIN#*.}"
  fi
}

# ---------- 诊断 ----------
CHK_FAIL=0
CHK_WARN=0
CHK_OK=0
FIX_LIST=""

addfix() {
  FIX_LIST="$FIX_LIST
$1"
  FIX_JSON="${FIX_JSON}$(jesc "$1")${JSON_SEP}$(jesc "$2")
"
  [ "$OUTPUT_MODE" = "json" ] && return 0
  printf '%s\n' "    -> 将修复: $2"
}

# 把收集到的条目拼成 JSON 对象数组（扁平，前端按 g 字段聚合成分组）
json_items() {
  [ -z "$JSON_GROUPS" ] && return 0
  _first=1
  printf '%s' "$JSON_GROUPS" | while IFS= read -r _jl; do
    [ -z "$_jl" ] && continue
    _jg=${_jl%%"$JSON_SEP"*}; _jr=${_jl#*"$JSON_SEP"}
    _jlvl=${_jr%%"$JSON_SEP"*}; _jt=${_jr#*"$JSON_SEP"}
    _sep=","
    if [ "$_first" = "1" ]; then _sep=""; _first=0; fi
    printf '%s{"g":"%s","l":"%s","t":"%s"}' "$_sep" "$_jg" "$_jlvl" "$_jt"
  done
}

json_fixes() {
  [ -z "$FIX_JSON" ] && return 0
  _ffirst=1
  printf '%s' "$FIX_JSON" | while IFS= read -r _fl; do
    [ -z "$_fl" ] && continue
    _fid=${_fl%%"$JSON_SEP"*}; _fd=${_fl#*"$JSON_SEP"}
    _sep=","
    if [ "$_ffirst" = "1" ]; then _sep=""; _ffirst=0; fi
    printf '%s{"id":"%s","desc":"%s"}' "$_sep" "$_fid" "$_fd"
  done
}

# 组装最终 JSON
json_result() {
  _jr_at=$(date '+%Y-%m-%dT%H:%M:%S%z' 2>/dev/null)
  _jr_groups=$(printf '%s' "$JSON_GROUP_ORDER" | sed 's/|$//')
  printf '{"version":"%s","generated_at":"%s","mode":"%s","env":{%s},"summary":{"ok":%s,"warn":%s,"fail":%s},"groups":"%s","items":[%s],"fixes":[%s]}\n' \
    "$OVPN_KIT_VERSION" "$_jr_at" "$1" "$JSON_ENV" \
    "$CHK_OK" "$CHK_WARN" "$CHK_FAIL" "$_jr_groups" \
    "$(json_items)" "$(json_fixes)"
}

doctor() {
  detect_config
  _fw=$(cat /etc/openwrt_release 2>/dev/null | grep -E '^DISTRIB_DESCRIPTION' | cut -d= -f2 | tr -d "'")
  JSON_ENV="\"firmware\":\"$(jesc "$_fw")\",\"conf\":\"$(jesc "${OVPN_CONF:-}")\",\"tun\":\"$(jesc "$OVPN_TUN")\",\"remote\":\"$(jesc "${OVPN_DOMAIN:-}")\",\"port\":\"$(jesc "${OVPN_PORT:-}")\",\"section\":\"$(jesc "$OVPN_UCI_SECTION")\""
  hdr "环境"
  inf "固件: $(cat /etc/openwrt_release 2>/dev/null | grep -E 'DISTRIB_RELEASE|DISTRIB_DESCRIPTION' | tr '\n' ' ')"
  inf "配置: ${OVPN_CONF:-<未找到>}   隧道接口: ${OVPN_TUN}   远端: ${OVPN_DOMAIN:-<无域名>}:${OVPN_PORT}"
  inf "OVPN-KIT ${OVPN_KIT_VERSION}   配置来源: ${CONF_FILE:-<内置默认>}"

  # --- 1. 程序本体 ---
  hdr "1. OpenVPN 程序本体"
  if [ -x /usr/sbin/openvpn ]; then
    ok "openvpn 二进制存在 ($(ls -l /usr/sbin/openvpn 2>/dev/null | awk '{print $5}') 字节)"
  else
    bad "openvpn 二进制缺失 —— 固件升级后常见：LuCI 前端还在，程序被删"
    addfix install_pkg "安装 openvpn-openssl"
  fi
  if [ -x /etc/init.d/openvpn ]; then
    ok "启动脚本 /etc/init.d/openvpn 存在"
  else
    bad "启动脚本缺失"
    addfix install_pkg "安装 openvpn-openssl"
  fi
  if has /usr/libexec/package-manager-call; then
    inf "包管理器: package-manager-call (mwrt)"
  elif has opkg; then
    inf "包管理器: opkg"
  elif has apk; then
    inf "包管理器: apk"
  else
    warn "未发现已知包管理器，无法自动补装缺失组件"
  fi

  # --- 2. UCI 实例 ---
  hdr "2. UCI 实例"
  _en=$(ucig "openvpn.${OVPN_UCI_SECTION}.enabled")
  if [ "$_en" = "1" ]; then
    ok "openvpn.${OVPN_UCI_SECTION}.enabled = 1"
  else
    bad "openvpn.${OVPN_UCI_SECTION}.enabled = ${_en:-<未设置>}"
    addfix enable_svc "启用 UCI 实例并开机自启"
  fi
  if [ -x /etc/init.d/openvpn ] && /etc/init.d/openvpn enabled 2>/dev/null; then
    ok "已注册开机自启 (/etc/rc.d)"
  else
    warn "未注册开机自启，重启后 VPN 不会自动恢复"
    addfix enable_svc "注册开机自启"
  fi

  # --- 3. 客户端配置 ---
  hdr "3. 客户端配置"
  if [ -n "$OVPN_CONF" ] && [ -f "$OVPN_CONF" ]; then
    ok "配置文件存在: $OVPN_CONF"
    _proto=$(grep -E '^[[:space:]]*proto[[:space:]]' "$OVPN_CONF" | head -n1 | awk '{print $2}')
    _rem=$(grep -E '^[[:space:]]*remote[[:space:]]' "$OVPN_CONF" | head -n1 | awk '{print $2}')
    inf "proto=${_proto:-<未设置>}  remote=${_rem:-<未设置>}"
    if [ -n "$OVPN_DOMAIN" ]; then
      V6=$(resolve_v6 "$OVPN_DOMAIN")
      V4=$(resolve_v4 "$OVPN_DOMAIN")
      inf "DoH 解析 $OVPN_DOMAIN -> AAAA=${V6:-无}  A=${V4:-无}"
      LOC=$(resolve_local "$OVPN_DOMAIN")
      inf "本地 dnsmasq 解析 -> ${LOC:-<无应答>}"
      case "$LOC" in
        198.18.*|198.19.*)
          bad "本地解析被 fake-ip 污染 ($LOC)，OpenVPN 会连到不存在的地址"
          addfix dns_override "dnsmasq 层写入真实 AAAA 直答" ;;
        "")
          warn "本地解析无应答"
          addfix dns_override "dnsmasq 层写入真实 AAAA 直答" ;;
        *)
          if [ -n "$V6" ] && [ "$LOC" != "$V6" ]; then
            warn "本地解析结果与真实 AAAA 不一致 ($LOC vs $V6)"
            addfix dns_override "刷新 dnsmasq AAAA 直答"
          else
            ok "本地解析为真实地址 ($LOC)"
          fi ;;
      esac
      # 协议族一致性
      case "$_proto" in
        udp6|tcp6-client|tcp6)
          if [ -z "$V6" ]; then
            bad "proto=$_proto 但域名没有 AAAA 记录"
          else
            ok "proto=$_proto 与域名 AAAA 记录一致"
          fi ;;
        udp|tcp-client|tcp)
          if [ -n "$V6" ] && [ -z "$V4" ]; then
            bad "proto=$_proto 是 IPv4，但服务端只有 IPv6 记录 —— 这就是连不上的直接原因"
            addfix fix_proto "proto 改为 udp6"
          else
            ok "proto=$_proto 与域名记录匹配"
          fi ;;
        *)
          bad "proto 取值异常: ${_proto:-<未设置>}";;
      esac
      # remote 是否写死 IP
      if is_ip_literal "$_rem"; then
        if [ "$OVPN_USE_HOSTNAME" = "1" ] && [ -n "$OVPN_DOMAIN" ]; then
          warn "remote 写死了 IP ($_rem)，DDNS 换前缀后必然断"
          addfix fix_proto "remote 改回域名并加 resolv-retry infinite"
        else
          inf "remote 按配置保持写死 IP ($_rem)"
        fi
      else
        ok "remote 使用域名 ($_rem)，可跟随 DDNS"
      fi
      grep -qE '^[[:space:]]*resolv-retry[[:space:]]+infinite' "$OVPN_CONF" \
        || { warn "缺少 resolv-retry infinite，断线后不会自动重解析域名"; addfix fix_proto "补 resolv-retry infinite"; }
    else
      warn "没有可用域名，无法校验 DNS 与协议族"
    fi
    if [ -f /etc/openvpn/vpn.auth ]; then
      ok "凭据文件存在 (/etc/openvpn/vpn.auth)"
    else
      warn "未找到 /etc/openvpn/vpn.auth，认证可能失败"
    fi
  else
    bad "客户端配置文件不存在，服务端无法连接"
  fi

  # --- 4. 防火墙 ---
  hdr "4. 防火墙"
  _vz=$(ucig "firewall.vpn.name"); [ -z "$_vz" ] && _vz=$(ucis firewall | grep -E "name='${VPN_ZONE_NAME}'" | head -n1 | cut -d= -f1 | cut -d. -f2)
  _vdev=$(ucig "firewall.${_vz}.device")
  _vnet=$(ucig "firewall.${_vz}.network")
  if [ -n "$_vz" ]; then
    ok "存在 ${VPN_ZONE_NAME} 区段 (${_vz}) device=${_vdev:-<无>} network=${_vnet:-<无>}"
    [ -n "$_vdev" ] || [ -n "$_vnet" ] || { bad "${VPN_ZONE_NAME} 区段未绑定任何接口，不会匹配隧道流量"; addfix fw_zone "重建 ${VPN_ZONE_NAME} 区段"; }
    _vin=$(ucig "firewall.${_vz}.input"); _vfwd=$(ucig "firewall.${_vz}.forward")
    [ "$_vin" = "ACCEPT" ] || { warn "${VPN_ZONE_NAME} 区段 input=${_vin:-<未设置>}"; }
    [ "$_vfwd" = "ACCEPT" ] || { warn "${VPN_ZONE_NAME} 区段 forward=${_vfwd:-<未设置>}"; }
  else
    bad "缺少 ${VPN_ZONE_NAME} 防火墙区段，隧道流量会被默认策略丢弃"
    addfix fw_zone "创建 ${VPN_ZONE_NAME} 区段并放行转发"
  fi
  _fwd_ok=0
  for f in $(ucis firewall | grep '=forwarding' | cut -d. -f2 | cut -d= -f1); do
    [ "$(ucig firewall.$f.src)" = "$LAN_ZONE_NAME" ] && [ "$(ucig firewall.$f.dest)" = "$VPN_ZONE_NAME" ] && _fwd_ok=1
  done
  if [ "$_fwd_ok" = "1" ]; then
    ok "转发规则 ${LAN_ZONE_NAME} -> ${VPN_ZONE_NAME} 存在"
  else
    bad "缺少转发规则 ${LAN_ZONE_NAME} -> ${VPN_ZONE_NAME}，内网设备无法经隧道访问家里"
    addfix fw_zone "补 ${LAN_ZONE_NAME} -> ${VPN_ZONE_NAME} 转发"
  fi
  # 区段重叠检测：同一接口被多个区段纳管
  _tun_net=""
  for n in $(ucis network | grep '=interface' | cut -d. -f2 | cut -d= -f1); do
    [ "$(ucig network.$n.device)" = "$OVPN_TUN" ] && _tun_net="$n"
  done
  if [ -n "$_tun_net" ]; then
    _clash=""
    for z in $(ucis firewall | grep '=zone' | cut -d. -f2 | cut -d= -f1); do
      _zn=$(ucig firewall.$z.name); _znet=$(ucig firewall.$z.network); _zdev=$(ucig firewall.$z.device)
      case " $_znet " in *" $_tun_net "*) [ "$_zn" != "$VPN_ZONE_NAME" ] && _clash="$_clash $_zn(network)";; esac
      [ "$_zdev" = "$OVPN_TUN" ] && [ "$_zn" != "$VPN_ZONE_NAME" ] && _clash="$_clash $_zn(device)"
    done
    if [ -n "$_clash" ]; then
      bad "接口 ${OVPN_TUN} 被多个防火墙区段同时纳管:${_clash} —— 归属不确定，策略可能互相覆盖"
      addfix fw_dedup "从其它区段移除 ${OVPN_TUN} 归属"
    else
      ok "接口 ${OVPN_TUN} 只被 ${VPN_ZONE_NAME} 区段纳管"
    fi
  fi
  _fwd=$(sysctl -n net.ipv4.ip_forward 2>/dev/null)
  [ "$_fwd" = "1" ] && ok "IPv4 转发已开启" || { bad "net.ipv4.ip_forward=${_fwd:-<读取失败>}"; addfix sysctl_fwd "开启 IPv4 转发"; }

  # --- 5. 代理干扰 ---
  hdr "5. 代理与路由干扰"
  if has nft; then
    _n6=$(nft list ruleset 2>/dev/null | grep -c 'tproxy ip6')
    _n4=$(nft list ruleset 2>/dev/null | grep -c 'tproxy ip to')
    _mk=$(nft list ruleset 2>/dev/null | grep -c 'meta mark set')
    inf "nft tproxy 规则: ip4=${_n4} ip6=${_n6}  标记规则=${_mk}"
    if [ "$_n6" -gt 0 ]; then
      bad "存在 IPv6 tproxy 规则，隧道流量可能被代理劫持"
      addfix nft_bypass "为隧道远端加入 nft 直连规则"
    else
      ok "无 IPv6 tproxy 规则，隧道流量不经代理"
    fi
    _gu=$(nft list ruleset 2>/dev/null | grep -E 'meta l4proto udp meta mark set' | head -n1)
    if [ -n "$_gu" ]; then
      warn "存在不限 daddr 的全局 UDP tproxy 规则 —— 任何 IPv4 UDP 出口都会被接管"
      inf "  规则: $_gu"
    fi
  fi
  _r1=$(ip rule 2>/dev/null | grep -c fwmark)
  [ "$_r1" -gt 0 ] && inf "存在 ${_r1} 条 fwmark 策略路由（代理常规做法），隧道走 IPv6 时不受影响"
  for p in passwall passwall2 openclash; do
    [ -x /etc/init.d/$p ] && /etc/init.d/$p enabled 2>/dev/null && inf "$p 已注册开机自启"
  done

  # --- 6. DNS 链路 ---
  hdr "6. DNS 链路"
  if [ "$(ucig dhcp.@dnsmasq[0].confdir)" = "$DNSSQ_CNF_DIR" ]; then
    ok "dnsmasq confdir = $DNSSQ_CNF_DIR"
  else
    bad "dnsmasq 未加载 $DNSSQ_CNF_DIR，域名直答规则不会生效"
    addfix dns_override "开启 dnsmasq confdir"
  fi
  if [ -f "$DNSSQ_CNF_DIR/$DNSSQ_OVERRIDE_FILE" ]; then
    ok "存在直答规则 $DNSSQ_OVERRIDE_FILE"
    grep -q "$OVPN_DOMAIN" "$DNSSQ_CNF_DIR/$DNSSQ_OVERRIDE_FILE" 2>/dev/null || \
      { warn "直答规则里没有 $OVPN_DOMAIN"; }
  else
    [ -n "$OVPN_DOMAIN" ] && { bad "缺少 $DNSSQ_CNF_DIR/$DNSSQ_OVERRIDE_FILE"; addfix dns_override "生成域名 AAAA 直答"; }
  fi
  if [ "$OPENCLASH" = "1" ] && [ -f "$OPENCLASH_YAML" ]; then
    _mode=$(grep -E '^[[:space:]]*enhanced-mode:' "$OPENCLASH_YAML" | head -n1 | awk '{print $2}')
    _v6dns=$(grep -E '^[[:space:]]*ipv6:' "$OPENCLASH_YAML" | head -n1 | awk '{print $2}')
    inf "OpenClash 模式=${_mode:-<未知>}  dns.ipv6=${_v6dns:-<未知>}"
    if [ "$_mode" = "fake-ip" ]; then
      if grep -qF "$FAKE_FILTER_DOMAIN" "$OPENCLASH_FAKE_FILTER" 2>/dev/null; then
        ok "fake-ip 过滤表已包含 $FAKE_FILTER_DOMAIN"
      else
        warn "fake-ip 过滤表缺少 $FAKE_FILTER_DOMAIN"
        addfix fake_filter "写入 fake-ip 过滤条目"
      fi
    fi
    if [ "$OPENCLASH_FORCE_DOH" = "1" ]; then
      _ns=$(grep -A6 '^[[:space:]]*nameserver:' "$OPENCLASH_YAML" | grep -cE 'https://')
      [ "$_ns" -gt 0 ] && ok "上游 nameserver 已使用 DoH (${_ns} 条)" || { warn "上游 nameserver 未使用 DoH"; addfix force_doh "切换上游为 DoH"; }
    fi
  fi

  # --- 7. 运行时 ---
  hdr "7. 隧道运行时"
  _alive=0
  if pgrep -f "[o]penvpn" >/dev/null 2>&1; then
    _alive=1
    ok "openvpn 进程运行中 (pid $(pgrep -f '[o]penvpn' | head -n1))"
  else
    bad "openvpn 进程未运行"
    addfix restart_ovpn "启动 openvpn"
  fi
  _ifup=0
  if ip link show "$OVPN_TUN" >/dev/null 2>&1; then
    ok "隧道接口 ${OVPN_TUN} 存在"
    if ip -4 addr show "$OVPN_TUN" 2>/dev/null | grep -q 'inet '; then
      _ifup=1
      ok "隧道已获取 IPv4 地址: $(ip -4 addr show "$OVPN_TUN" | grep 'inet ' | awk '{print $2}')"
    else
      warn "隧道接口没有 IPv4 地址"
    fi
  else
    bad "隧道接口 ${OVPN_TUN} 不存在"
  fi
  if [ -n "$HOME_PROBE" ]; then
    # 填成路由器自己的 lan 地址时，ping 必然通，判定会静默退化成两维
    _self_lan=$(ucig network.lan.ipaddr)
    if [ -n "$_self_lan" ] && [ "$HOME_PROBE" = "$_self_lan" ]; then
      warn "「家里网关」${HOME_PROBE} 是路由器自身地址，探测恒通，健康判定会退化为「进程 + 接口」两维；请改成隧道对端内网的网关（可点「自动探测」）"
    elif ping -c 2 -W 3 "$HOME_PROBE" >/dev/null 2>&1; then
      ok "到家里 ${HOME_PROBE} 连通"
    elif [ "$_alive" = "1" ] && [ "$_ifup" = "1" ]; then
      # 隧道接口本身是好的，探测不通多半是内网网段换了地址
      warn "到家里 ${HOME_PROBE} 不通，但隧道接口正常 —— 内网网段可能已变更，请在设置里更新「家里网关」或点「自动探测」"
    else
      bad "到家里 ${HOME_PROBE} 不通"
    fi
  else
    inf "未设置「家里网关」，跳过可达性探测（仅按进程 + 接口判定）"
  fi
  # 进程活着 != 连的是有效地址。openvpn 会跨软重启缓存已解析的 remote，
  # DDNS 换前缀后它可能一直连着旧地址 —— 从日志反查当前实际远端。
  _logremote=""
  if has logread; then
    _logremote=$(logread 2>/dev/null | grep -i "openvpn(${OVPN_UCI_SECTION})" | grep -oE 'link remote: \[AF_INET6\][0-9a-fA-F:]+' | tail -n1 | sed 's/.*\]//')
  fi
  # 日志里的地址带 :端口 后缀，比对前剥掉
  _logremote=${_logremote%:*}
  if [ -n "$_logremote" ] && [ -n "$OVPN_DOMAIN" ]; then
    _realv6=$(resolve_v6 "$OVPN_DOMAIN")
    if [ -n "$_realv6" ]; then
      if [ "$_logremote" = "$_realv6" ]; then
        ok "openvpn 实际连接的远端地址与当前 AAAA 一致 (${_logremote})"
      else
        bad "openvpn 连的是过期地址 ${_logremote}，当前 AAAA 已是 ${_realv6}"
        addfix restart_ovpn "强杀 openvpn 让它重新解析域名（openvpn 会缓存 remote 地址）"
      fi
    fi
  fi
  # --- 8. 看门狗 ---
  hdr "8. 自愈机制"
  if crontab -l 2>/dev/null | grep -q 'ovpn-kit.sh watch'; then
    ok "cron 看门狗已注册: $(crontab -l 2>/dev/null | grep 'ovpn-kit.sh watch')"
  else
    warn "cron 看门狗未注册，故障不会自动修复"
    addfix install_cron "注册看门狗 cron"
  fi

  hdr "结论"
  say "  OK=${CHK_OK}  WARN=${CHK_WARN}  FAIL=${CHK_FAIL}"
  if [ -n "$FIX_LIST" ] && [ "$OUTPUT_MODE" != "json" ]; then
    say ""
    say "  待修项:"
    printf '%s\n' "$FIX_LIST" | sed '/^$/d' | sed 's/^/    /'
  fi
  say ""
  # 缓存整轮诊断结果：文本模式和 JSON 模式都写。
  # LuCI 首屏读的是这份缓存；后台异步诊断也靠它把结果交回页面。
  mkdir -p "$RUN_DIR" 2>/dev/null
  _res=$(json_result doctor)
  [ "$OUTPUT_MODE" = "json" ] && printf '%s\n' "$_res"
  if printf '%s\n' "$_res" > "$RUN_DIR/doctor.json.tmp" 2>/dev/null; then
    mv -f "$RUN_DIR/doctor.json.tmp" "$RUN_DIR/doctor.json" 2>/dev/null
  fi
}

# ---------- 备份 / 回滚 ----------
BACKUP_DIR=""
backup_all() {
  BACKUP_DIR="$STATE_DIR/backup-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$BACKUP_DIR" 2>/dev/null || return 1
  uci export firewall > "$BACKUP_DIR/firewall.uci" 2>/dev/null
  uci export dhcp    > "$BACKUP_DIR/dhcp.uci" 2>/dev/null
  uci export openvpn > "$BACKUP_DIR/openvpn.uci" 2>/dev/null
  [ -f "$OVPN_CONF" ] && cp -f "$OVPN_CONF" "$BACKUP_DIR/" 2>/dev/null
  [ -f "$DNSSQ_CNF_DIR/$DNSSQ_OVERRIDE_FILE" ] && cp -f "$DNSSQ_CNF_DIR/$DNSSQ_OVERRIDE_FILE" "$BACKUP_DIR/" 2>/dev/null
  [ -f "$OPENCLASH_FAKE_FILTER" ] && cp -f "$OPENCLASH_FAKE_FILTER" "$BACKUP_DIR/fake_filter.list" 2>/dev/null
  [ -f "$OPENCLASH_YAML" ] && cp -f "$OPENCLASH_YAML" "$BACKUP_DIR/openclash.yaml" 2>/dev/null
  say "备份完成: $BACKUP_DIR"
}

restore_all() {
  [ -z "$BACKUP_DIR" ] && return 1
  [ -f "$BACKUP_DIR/firewall.uci" ] && { uci import firewall < "$BACKUP_DIR/firewall.uci"; uci commit firewall; }
  [ -f "$BACKUP_DIR/dhcp.uci" ]    && { uci import dhcp < "$BACKUP_DIR/dhcp.uci"; uci commit dhcp; }
  [ -f "$BACKUP_DIR/openvpn.uci" ] && { uci import openvpn < "$BACKUP_DIR/openvpn.uci"; uci commit openvpn; }
  [ -f "$BACKUP_DIR/$DNSSQ_OVERRIDE_FILE" ] && cp -f "$BACKUP_DIR/$DNSSQ_OVERRIDE_FILE" "$DNSSQ_CNF_DIR/" 2>/dev/null
  [ -f "$BACKUP_DIR/fake_filter.list" ] && cp -f "$BACKUP_DIR/fake_filter.list" "$OPENCLASH_FAKE_FILTER" 2>/dev/null
  [ -f "$BACKUP_DIR/openclash.yaml" ] && cp -f "$BACKUP_DIR/openclash.yaml" "$OPENCLASH_YAML" 2>/dev/null
  for f in "$BACKUP_DIR"/*.ovpn; do
    [ -f "$f" ] && cp -f "$f" "$OVPN_CONF" 2>/dev/null
  done
  say "已回滚到 $BACKUP_DIR"
}

# ---------- 修复动作 ----------
install_pkg() {
  say "  安装 openvpn-openssl ..."
  if has /usr/libexec/package-manager-call; then
    /usr/libexec/package-manager-call install openvpn-openssl >/dev/null 2>&1
  elif has opkg; then
    opkg update >/dev/null 2>&1
    opkg install openvpn-openssl >/dev/null 2>&1
  elif has apk; then
    apk add --no-cache openvpn >/dev/null 2>&1
  fi
  if [ -x /usr/sbin/openvpn ]; then
    ok "openvpn 安装成功"
  else
    bad "openvpn 安装失败"
    return 1
  fi
}

enable_svc() {
  uci set "openvpn.${OVPN_UCI_SECTION}.enabled=1" 2>/dev/null
  uci commit openvpn 2>/dev/null
  [ -x /etc/init.d/openvpn ] && { /etc/init.d/openvpn enable 2>/dev/null; }
  ok "服务已启用并注册开机自启"
}

fix_proto() {
  [ -f "$OVPN_CONF" ] || return 1
  _family="$OVPN_REMOTE_FAMILY"
  if [ "$_family" = "auto" ]; then
    if [ -n "$OVPN_DOMAIN" ]; then
      V6=$(resolve_v6 "$OVPN_DOMAIN")
      V4=$(resolve_v4 "$OVPN_DOMAIN")
      if [ -n "$V6" ] && [ -z "$V4" ]; then _family=6
      elif [ -n "$V4" ] && [ -z "$V6" ]; then _family=4
      elif [ -n "$V6" ]; then _family=6
      else _family=4
      fi
    else
      _family=4
    fi
  fi
  _proto_cur=$(grep -E '^[[:space:]]*proto[[:space:]]' "$OVPN_CONF" | head -n1 | awk '{print $2}')
  if [ "$_family" = "6" ]; then
    case "$_proto_cur" in
      udp6) ;;
      *) sed -i "s|^[[:space:]]*proto[[:space:]].*|proto udp6|" "$OVPN_CONF"; ok "proto -> udp6" ;;
    esac
  else
    case "$_proto_cur" in
      udp) ;;
      *) sed -i "s|^[[:space:]]*proto[[:space:]].*|proto udp|" "$OVPN_CONF"; ok "proto -> udp" ;;
    esac
  fi
  if [ "$OVPN_USE_HOSTNAME" = "1" ] && [ -n "$OVPN_DOMAIN" ]; then
    grep -qE "^[[:space:]]*remote[[:space:]]+${OVPN_DOMAIN}[[:space:]]" "$OVPN_CONF" || {
      sed -i "s|^[[:space:]]*remote[[:space:]].*|remote ${OVPN_DOMAIN} ${OVPN_PORT}|" "$OVPN_CONF"
      ok "remote -> ${OVPN_DOMAIN} ${OVPN_PORT}"
    }
  fi
  grep -qE '^[[:space:]]*resolv-retry[[:space:]]+infinite' "$OVPN_CONF" || {
    grep -qE '^[[:space:]]*resolv-retry' "$OVPN_CONF" \
      && sed -i "s|^[[:space:]]*resolv-retry[[:space:]].*|resolv-retry infinite|" "$OVPN_CONF" \
      || printf 'resolv-retry infinite\n' >> "$OVPN_CONF"
    ok "resolv-retry infinite"
  }
  grep -qE '^[[:space:]]*script-security[[:space:]]' "$OVPN_CONF" || printf 'script-security 2\n' >> "$OVPN_CONF"
}

dns_override() {
  [ -n "$OVPN_DOMAIN" ] || return 1
  V6=$(resolve_v6 "$OVPN_DOMAIN")
  if [ -z "$V6" ]; then
    warn "$OVPN_DOMAIN 暂时查不到 AAAA，跳过直答写入"
    return 0
  fi
  mkdir -p "$DNSSQ_CNF_DIR" 2>/dev/null
  [ "$(ucig dhcp.@dnsmasq[0].confdir)" != "$DNSSQ_CNF_DIR" ] && {
    uci set "dhcp.@dnsmasq[0].confdir=$DNSSQ_CNF_DIR"
    uci commit dhcp
    ok "dnsmasq confdir 已启用"
  }
  _cur=$(grep -oE "address=/${OVPN_DOMAIN}/[0-9a-fA-F:]+" "$DNSSQ_CNF_DIR/$DNSSQ_OVERRIDE_FILE" 2>/dev/null | head -n1)
  if [ "$_cur" != "address=/${OVPN_DOMAIN}/${V6}" ]; then
    printf 'address=/%s/%s\n' "$OVPN_DOMAIN" "$V6" > "$DNSSQ_CNF_DIR/$DNSSQ_OVERRIDE_FILE"
    ok "直答规则更新为 ${V6}"
    # 关键：dnsmasq 的 reload(SIGHUP) 只重读配置，不清已有缓存。
    # 这里必须 restart 才能让新地址立即生效，否则解析仍返回旧 AAAA。
    /etc/init.d/dnsmasq restart >/dev/null 2>&1
    sleep 2
    _chk=$(resolve_local "$OVPN_DOMAIN")
    [ "$_chk" = "$V6" ] && ok "dnsmasq 已重启并生效 (${_chk})" \
      || warn "dnsmasq 重启后仍返回 ${_chk:-空}，可能缓存未刷新"
  fi
}

fake_filter() {
  [ "$OPENCLASH" = "1" ] || return 0
  [ -f "$OPENCLASH_FAKE_FILTER" ] || return 0
  grep -qF "$FAKE_FILTER_DOMAIN" "$OPENCLASH_FAKE_FILTER" && return 0
  # 末尾补换行，避免与上一行注释粘连
  _last=$(tail -n1 "$OPENCLASH_FAKE_FILTER")
  case "$_last" in
    '') ;;
    *) printf '\n' >> "$OPENCLASH_FAKE_FILTER" ;;
  esac
  printf '%s\n' "$FAKE_FILTER_DOMAIN" >> "$OPENCLASH_FAKE_FILTER"
  ok "fake-ip 过滤已加入 $FAKE_FILTER_DOMAIN"
}

force_doh() {
  [ "$OPENCLASH" = "1" ] || return 0
  [ -f "$OPENCLASH_YAML" ] || return 0
  uci set openclash.config.enable_custom_dns="1" 2>/dev/null
  uci commit openclash 2>/dev/null
  # 关闭所有明文 udp 上游
  for i in $(uci show openclash 2>/dev/null | grep '@dns_servers' | grep "=dns_servers" | cut -d. -f2 | cut -d= -f1); do
    t=$(ucig "openclash.$i.type")
    e=$(ucig "openclash.$i.enabled")
    [ "$t" = "udp" ] && [ "$e" != "0" ] && uci set "openclash.$i.enabled=0" 2>/dev/null
  done
  uci commit openclash 2>/dev/null
  # 确保有 DoH 上游被启用
  _have=0
  for i in $(uci show openclash 2>/dev/null | grep '@dns_servers' | grep "=dns_servers" | cut -d. -f2 | cut -d= -f1); do
    t=$(ucig "openclash.$i.type"); e=$(ucig "openclash.$i.enabled")
    case "$t" in https|tls) [ "$e" = "1" ] && _have=1 ;; esac
  done
  if [ "$_have" = "0" ]; then
    uci add openclash dns_servers >/dev/null 2>&1
    uci set "openclash.@dns_servers[-1].type=https" 2>/dev/null
    uci set "openclash.@dns_servers[-1].ip=doh.pub/dns-query" 2>/dev/null
    uci set "openclash.@dns_servers[-1].enabled=1" 2>/dev/null
    uci set "openclash.@dns_servers[-1].group=nameserver" 2>/dev/null
    uci set "openclash.@dns_servers[-1].disable_ipv6=0" 2>/dev/null
    uci commit openclash 2>/dev/null
    ok "已补入 DoH 上游"
  else
    ok "DoH 上游已启用"
  fi
}

fw_zone() {
  # 删除所有重名的 vpn 区段，再重建一个干净的
  for z in $(ucis firewall | grep '=zone' | cut -d. -f2 | cut -d= -f1); do
    [ "$(ucig firewall.$z.name)" = "$VPN_ZONE_NAME" ] && uci delete "firewall.$z" 2>/dev/null
  done
  # 判断：是否存在绑定隧道设备的 network 接口（如 network.vpn）
  _tun_net=""
  for n in $(ucis network | grep '=interface' | cut -d. -f2 | cut -d= -f1); do
    [ "$(ucig network.$n.device)" = "$OVPN_TUN" ] && _tun_net="$n"
  done
  uci add firewall zone >/dev/null 2>&1
  uci set "firewall.@zone[-1].name=$VPN_ZONE_NAME"
  uci set "firewall.@zone[-1].input=ACCEPT"
  uci set "firewall.@zone[-1].output=ACCEPT"
  uci set "firewall.@zone[-1].forward=ACCEPT"
  uci set "firewall.@zone[-1].masq=1"
  uci set "firewall.@zone[-1].mtu_fix=1"
  if [ -n "$_tun_net" ]; then
    # 用 network 绑定，语义更准确（OpenWrt 推荐做法）
    uci set "firewall.@zone[-1].network=$_tun_net"
    ok "${VPN_ZONE_NAME} 区段绑定 network=${_tun_net}"
  else
    # 无对应 network 接口时退回 device 绑定
    uci set "firewall.@zone[-1].device=$OVPN_TUN"
    ok "${VPN_ZONE_NAME} 区段绑定 device=${OVPN_TUN}"
  fi
  uci commit firewall 2>/dev/null
  # 转发
  _found=0
  for f in $(ucis firewall | grep '=forwarding' | cut -d. -f2 | cut -d= -f1); do
    [ "$(ucig firewall.$f.src)" = "$LAN_ZONE_NAME" ] && [ "$(ucig firewall.$f.dest)" = "$VPN_ZONE_NAME" ] && _found=1
  done
  [ "$_found" = "0" ] && {
    uci add firewall forwarding >/dev/null 2>&1
    uci set "firewall.@forwarding[-1].src=$LAN_ZONE_NAME"
    uci set "firewall.@forwarding[-1].dest=$VPN_ZONE_NAME"
    uci commit firewall 2>/dev/null
    ok "转发规则 ${LAN_ZONE_NAME} -> ${VPN_ZONE_NAME} 已补"
  }
  ok "${VPN_ZONE_NAME} 区段重建完成"
}

fw_dedup() {
  # 把隧道接口/网络从非 vpn 区段里摘掉，保证归属唯一
  _tun_net=""
  for n in $(ucis network | grep '=interface' | cut -d. -f2 | cut -d= -f1); do
    [ "$(ucig network.$n.device)" = "$OVPN_TUN" ] && _tun_net="$n"
  done
  for z in $(ucis firewall | grep '=zone' | cut -d. -f2 | cut -d= -f1); do
    _zn=$(ucig firewall.$z.name)
    [ "$_zn" = "$VPN_ZONE_NAME" ] && continue
    _znet=$(ucig firewall.$z.network)
    if [ -n "$_tun_net" ]; then
      case " $_znet " in
        *" $_tun_net "*)
          # 必须用 UCI list 语法保留其余成员，否则会被压成空格分隔字符串
          _new=$(printf '%s' "$_znet" | tr ' ' '\n' | grep -v "^$_tun_net$" | grep -v '^$' | tr '\n' ' ')
          _new=$(printf '%s' "$_new" | sed 's/[[:space:]]*$//')
          if [ -n "$_new" ]; then
            uci set "firewall.$z.network=$_new" 2>/dev/null
          else
            uci delete "firewall.$z.network" 2>/dev/null
          fi
          ok "已从区段 $_zn 移除网络 $_tun_net (剩余: ${_new:-无})"
          ;;
      esac
    fi
    [ "$(ucig firewall.$z.device)" = "$OVPN_TUN" ] && {
      uci delete "firewall.$z.device" 2>/dev/null
      ok "已从区段 $_zn 移除设备 $OVPN_TUN"
    }
  done
  uci commit firewall 2>/dev/null
  # 自验证：确认只剩一个区段纳管
  _n=0
  for z in $(ucis firewall | grep '=zone' | cut -d. -f2 | cut -d= -f1); do
    _zn=$(ucig firewall.$z.name)
    _znet=$(ucig firewall.$z.network)
    _zdev=$(ucig firewall.$z.device)
    [ -n "$_tun_net" ] && case " $_znet " in *" $_tun_net "*) _n=$((_n+1));; esac
    [ "$_zdev" = "$OVPN_TUN" ] && _n=$((_n+1))
  done
  [ "$_n" -le 1 ] && ok "隧道接口归属已唯一" || bad "隧道接口仍被 $_n 个区段纳管"
}

sysctl_fwd() {
  sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1
  mkdir -p /etc/sysctl.d 2>/dev/null
  grep -q 'net.ipv4.ip_forward' /etc/sysctl.conf 2>/dev/null || printf 'net.ipv4.ip_forward=1\n' >> /etc/sysctl.conf
  ok "IPv4 转发已开启"
}

nft_bypass() {
  has nft || return 0
  [ -n "$OVPN_DOMAIN" ] || return 0
  V6=$(resolve_v6 "$OVPN_DOMAIN")
  [ -n "$V6" ] || return 0
  # 优先走 openclash 自带的规则文件
  if [ -d /etc/openclash/rule_provider ]; then
    mkdir -p /etc/openclash/rule_provider 2>/dev/null
  fi
  # 用独立的 fw4 include 规则
  mkdir -p /etc/firewall.d 2>/dev/null
  _f="/etc/firewall.d/ovpn-kit-bypass.nft"
  if ! grep -qF "$V6" "$_f" 2>/dev/null; then
    {
      printf 'table inet ovpn_kit\n'
      printf 'delete table inet ovpn_kit\n'
      printf 'table inet ovpn_kit {\n'
      printf '  chain prerouting {\n'
      printf '    ip6 daddr %s accept\n' "$V6"
      printf '  }\n'
      printf '}\n'
    } > "$_f"
    ok "已写入 IPv6 直连规则 $_f"
  fi
}

restart_ovpn() {
  [ -x /etc/init.d/openvpn ] || return 1
  # 关键：openvpn 会跨软重启缓存已解析的 remote 地址
  # （日志 "Preserving recently used remote address"）。
  # DDNS 换前缀后若不换进程，它会一直连旧地址。
  # 因此这里 stop + 杀进程 + start，强制重新解析域名。
  _oldpid=$(pgrep -f "[o]penvpn" | head -n1)
  /etc/init.d/openvpn stop >/dev/null 2>&1
  sleep 2
  for p in $(pgrep -f "[o]penvpn"); do kill -9 "$p" 2>/dev/null; done
  sleep 1
  /etc/init.d/openvpn start >/dev/null 2>&1

  # 等待隧道真正 up（OpenVPN 建连约 8~15 秒）
  _i=0
  while [ "$_i" -lt 40 ]; do
    if ip link show "$OVPN_TUN" >/dev/null 2>&1 && ip -4 addr show "$OVPN_TUN" 2>/dev/null | grep -q 'inet '; then
      break
    fi
    sleep 1
    _i=$((_i+1))
  done
  # 再等路由推送完成
  sleep 3
  _newpid=$(pgrep -f "[o]penvpn" | head -n1)
  if [ -z "$_newpid" ]; then
    bad "openvpn 重启后未运行"
    return 1
  fi
  if [ -n "$_oldpid" ] && [ "$_oldpid" = "$_newpid" ]; then
    warn "openvpn PID 未变化 ($_newpid)，可能未真正重启"
  else
    ok "openvpn 已重启 (pid ${_oldpid:-无} -> ${_newpid})"
  fi
}

# 等待家里网段真正可达（多次重试，覆盖隧道收敛时间）
wait_home_reachable() {
  _tries="${1:-5}"
  _i=0
  while [ "$_i" -lt "$_tries" ]; do
    ping -c 2 -W 3 "$HOME_PROBE" >/dev/null 2>&1 && { ok "到家里 ${HOME_PROBE} 连通"; return 0; }
    sleep 2
    _i=$((_i+1))
  done
  bad "到家里 ${HOME_PROBE} 不通（已重试 ${_tries} 次）"
  return 1
}

install_cron() {
  mkdir -p "$INSTALL_DIR" 2>/dev/null
  # 已经在安装目录里运行时不要自我复制：部分 cp 实现会先截断目标，
  # 源和目标同一个文件时会把脚本清空。
  if [ "$SELF" != "$INSTALL_DIR/ovpn-kit.sh" ]; then
    cp -f "$SELF" "$INSTALL_DIR/ovpn-kit.sh" 2>/dev/null
  fi
  chmod +x "$INSTALL_DIR/ovpn-kit.sh" 2>/dev/null
  [ -f "$SELF_DIR/ovpn-kit.conf" ] && { mkdir -p "$STATE_DIR"; cp -f "$SELF_DIR/ovpn-kit.conf" "$STATE_DIR/ovpn-kit.conf"; }
  _line="*/${WATCHDOG_INTERVAL} * * * * ${INSTALL_DIR}/ovpn-kit.sh watch >> /var/log/ovpn-kit.log 2>&1"
  # 直接重写 /etc/crontabs/root，避开 crontab -l 与临时文件的管道坑
  _crontab=/etc/crontabs/root
  _tmp="${_crontab}.ovpnkit.$$"
  if [ -f "$_crontab" ]; then
    grep -v 'ovpn-kit\.sh watch' "$_crontab" > "$_tmp" 2>/dev/null
  else
    : > "$_tmp"
  fi
  printf '%s\n' "$_line" >> "$_tmp"
  cp -f "$_tmp" "$_crontab"
  rm -f "$_tmp"
  /etc/init.d/cron restart >/dev/null 2>&1
  # 自验证：确认 cron 里确实存在且路径可执行
  if grep -q 'ovpn-kit\.sh watch' "$_crontab" && [ -x "${INSTALL_DIR}/ovpn-kit.sh" ]; then
    ok "看门狗 cron 已注册: $_line"
  else
    bad "看门狗 cron 注册失败"
    return 1
  fi
}

# 清理早期手工部署遗留的重复看门狗（/etc/openvpn/update-remote.sh + 其 cron）。
# 它们与 ovpn-kit 功能重叠，且用的是 dnsmasq reload（不清缓存），会互相干扰。
cleanup_legacy() {
  _legacy=/etc/openvpn/update-remote.sh
  if [ -f "$_legacy" ]; then
    rm -f "$_legacy"
    ok "已移除遗留脚本 $_legacy"
  fi
  _ct=/etc/crontabs/root
  if [ -f "$_ct" ] && grep -q 'update-remote' "$_ct" 2>/dev/null; then
    _t="${_ct}.legacy.$$"
    grep -v 'update-remote' "$_ct" > "$_t" 2>/dev/null
    cp -f "$_t" "$_ct"
    rm -f "$_t"
    /etc/init.d/cron restart >/dev/null 2>&1
    ok "已移除遗留 cron 条目 (update-remote)"
  fi
}

# ---------- fix ----------
cmd_fix() {
  detect_config
  say "=== OVPN-KIT fix 开始 ==="
  backup_all
  doctor

  hdr "执行修复"
  # 幂等修复：每一项都可重复执行
  [ -x /usr/sbin/openvpn ] || { install_pkg || true; }
  enable_svc
  fix_proto
  dns_override
  fake_filter
  force_doh
  fw_zone
  fw_dedup
  sysctl_fwd
  nft_bypass
  install_cron
  cleanup_legacy

  # 重载服务
  /etc/init.d/firewall reload >/dev/null 2>&1
  [ "$OPENCLASH" = "1" ] && [ -f "$OPENCLASH_YAML" ] && { /etc/init.d/openclash restart >/dev/null 2>&1; sleep 20; }
  restart_ovpn || true

  hdr "验收"
  if pgrep -f "[o]penvpn" >/dev/null 2>&1; then ok "openvpn 运行中"; else bad "openvpn 未运行"; fi
  if [ -n "$HOME_PROBE" ]; then
    wait_home_reachable 5
  fi
  if [ -n "$OVPN_DOMAIN" ]; then
    LOC=$(resolve_local "$OVPN_DOMAIN")
    V6=$(resolve_v6 "$OVPN_DOMAIN")
    [ -n "$LOC" ] && [ "$LOC" = "$V6" ] && ok "域名解析正确: ${LOC}" || bad "域名解析异常: 本地=${LOC:-无} 真实=${V6:-无}"
  fi
  # 二次巡检，确认修复项确实生效
  hdr "复检"
  _dedup_bad=0
  _tun_net=""
  for n in $(ucis network | grep '=interface' | cut -d. -f2 | cut -d= -f1); do
    [ "$(ucig network.$n.device)" = "$OVPN_TUN" ] && _tun_net="$n"
  done
  for z in $(ucis firewall | grep '=zone' | cut -d. -f2 | cut -d= -f1); do
    _zn=$(ucig firewall.$z.name); _znet=$(ucig firewall.$z.network); _zdev=$(ucig firewall.$z.device)
    [ -n "$_tun_net" ] && case " $_znet " in *" $_tun_net "*) [ "$_zn" != "$VPN_ZONE_NAME" ] && _dedup_bad=1;; esac
    [ "$_zdev" = "$OVPN_TUN" ] && [ "$_zn" != "$VPN_ZONE_NAME" ] && _dedup_bad=1
  done
  [ "$_dedup_bad" = "0" ] && ok "隧道接口归属唯一" || bad "隧道接口仍被多个区段纳管"
  grep -q 'ovpn-kit\.sh watch' /etc/crontabs/root 2>/dev/null && ok "看门狗 cron 已注册" || bad "看门狗 cron 未注册"
  say ""
  say "备份位置: $BACKUP_DIR"
  say "回滚命令: $0 rollback $BACKUP_DIR"
  say "=== fix 结束 ==="
}

cmd_rollback() {
  BACKUP_DIR="${1:-$(ls -1dt $STATE_DIR/backup-* 2>/dev/null | head -n1)}"
  [ -z "$BACKUP_DIR" ] && { bad "找不到备份目录"; return 1; }
  restore_all
  /etc/init.d/firewall reload >/dev/null 2>&1
  /etc/init.d/dnsmasq reload >/dev/null 2>&1
  restart_ovpn || true
}

# ---------- 看门狗 ----------
cmd_watch() {
  detect_config
  watch_once
}

# 单次巡检：cron 与常驻守护共用同一套判定，避免两处逻辑漂移
watch_once() {
  mkdir -p "$STATE_DIR" 2>/dev/null
  _cf="$STATE_DIR/watchdog.state"
  _now=$(date +%s)
  _fails=0; _restarts=0; _cnt=0; _last_restart=""
  [ -f "$_cf" ] && . "$_cf"

  # 1) DDNS 变化 -> 更新直答 + 重启 dnsmasq 清缓存 + 重建隧道
  if [ -n "$OVPN_DOMAIN" ]; then
    V6=$(resolve_v6 "$OVPN_DOMAIN")
    if [ -n "$V6" ]; then
      _cur=$(grep -oE "address=/${OVPN_DOMAIN}/[0-9a-fA-F:]+" "$DNSSQ_CNF_DIR/$DNSSQ_OVERRIDE_FILE" 2>/dev/null | head -n1)
      _curv=${_cur##*/}
      if [ -n "$_curv" ] && [ "$_curv" != "$V6" ]; then
        say "[$(date '+%F %T')] DDNS 变化: ${_curv} -> ${V6}"
        printf 'address=/%s/%s\n' "$OVPN_DOMAIN" "$V6" > "$DNSSQ_CNF_DIR/$DNSSQ_OVERRIDE_FILE"
        # reload 不清 dnsmasq 缓存，必须 restart 才能让新 AAAA 立即生效
        /etc/init.d/dnsmasq restart >/dev/null 2>&1
        sleep 2
        _now_local=$(resolve_local "$OVPN_DOMAIN")
        if [ "$_now_local" = "$V6" ]; then
          say "[$(date '+%F %T')] dnsmasq 已重启，新 AAAA 已生效"
        else
          say "[$(date '+%F %T')] 警告: dnsmasq 仍返回 ${_now_local:-空}"
        fi
        _restarts=1
      fi
    fi
  fi

  # 2) 隧道健康：进程存在 != 隧道可用，必须同时满足三项
  #    a) openvpn 进程在
  #    b) 隧道接口有 IPv4 地址（说明 TAP 已建好）
  #    c) 到家里网段实际可达（说明路由已推送、转发已通）
  _alive=0; _ifup=0; _reach=1
  pgrep -f "[o]penvpn" >/dev/null 2>&1 && _alive=1
  ip -4 addr show "$OVPN_TUN" 2>/dev/null | grep -q 'inet ' && _ifup=1
  if [ -n "$HOME_PROBE" ]; then
    ping -c 2 -W 3 "$HOME_PROBE" >/dev/null 2>&1 || _reach=0
  fi
  _healthy=1
  [ "$_alive" = "1" ] || _healthy=0
  [ "$_ifup" = "1" ] || _healthy=0
  [ "$_reach" = "1" ] || _healthy=0

  if [ "$_healthy" != "1" ]; then
    _fails=$((_fails + 1))
  else
    _fails=0
    # 恢复正常 -> 限流计数清零，避免"曾经坏过"导致后续长期躺平
    _cnt=0
  fi

  if [ "$_fails" -ge "$PROBE_FAIL_THRESHOLD" ] || [ "$_restarts" = "1" ]; then
    # 滑动窗口限流：距上次重启超过窗口则计数重置为 1
    _cnt=1
    if [ -n "$_last_restart" ] && [ "$_last_restart" -gt 0 ] 2>/dev/null; then
      _win=$((_now - _last_restart))
      [ "$_win" -lt 3600 ] && _cnt=$((_cnt + 1))
    fi
    if [ "$_cnt" -le "$MAX_RESTARTS_PER_HOUR" ]; then
      if [ "$_restarts" = "1" ]; then
        say "[$(date '+%F %T')] DDNS 已更新，重建隧道 (滑动窗口第 $_cnt 次)"
      else
        _hint=""
        # 接口正常但探测目标不通，最常见的原因是家里换过内网网段，
        # 这种误判会导致无谓重启，日志里点明方便排查
        if [ "$_alive" = "1" ] && [ "$_ifup" = "1" ] && [ "$_reach" = "0" ]; then
          _hint="；隧道接口正常但探测目标 ${HOME_PROBE} 不可达，若家里改过内网网段请更新「家里网关」"
        fi
        say "[$(date '+%F %T')] 隧道异常 (alive=$_alive ifup=$_ifup reach=$_reach fails=$_fails)，执行自愈重启 (滑动窗口第 $_cnt 次)${_hint}"
      fi
      /etc/init.d/firewall reload >/dev/null 2>&1
      # 用 restart_ovpn 而不是 init.d restart：确保换 PID 重新解析域名
      restart_ovpn || true
      _last_restart="$_now"
      _fails=0
      # 重启后复检：隧道建连需 8~15 秒，最多等 30 秒
      _post_reach=1
      _p=0
      while [ "$_p" -lt 10 ]; do
        if [ -n "$HOME_PROBE" ]; then
          ping -c 2 -W 3 "$HOME_PROBE" >/dev/null 2>&1 && { _post_reach=1; break; }
          _post_reach=0
        else
          break
        fi
        sleep 3
        _p=$((_p+1))
      done
      if [ "$_post_reach" != "1" ]; then
        say "[$(date '+%F %T')] 重启后仍不可达，检查服务端是否在线 / IPv6 前缀是否变更 / 家里内网网段是否改过"
      else
        say "[$(date '+%F %T')] 自愈成功，隧道已恢复连通"
      fi
    else
      say "[$(date '+%F %T')] 滑动窗口内重启已达上限 ${MAX_RESTARTS_PER_HOUR} 次，暂停重启以防雪崩（窗口 1 小时，窗口过后自动恢复）"
    fi
  fi

  cat > "$_cf" <<EOF
_fails=${_fails}
_last_restart=${_last_restart:-}
_cnt=${_cnt:-0}
EOF
}

# 常驻守护（由 procd 拉起）：秒级巡检，比 cron 的分钟粒度响应更快
cmd_daemon() {
  detect_config
  _iv="${DAEMON_INTERVAL:-30}"
  # 巡检间隔下限 5 秒，避免配置写错把 CPU 跑满
  [ "$_iv" -lt 5 ] 2>/dev/null && _iv=5

  say "[$(date '+%F %T')] ovpn-kit 守护启动，巡检间隔 ${_iv}s，线程 $$" 
  while true; do
    watch_once
    sleep "$_iv"
  done
}

# ---------- install / uninstall ----------
cmd_install() {
  detect_config
  say "=== 安装 OVPN-KIT ==="
  mkdir -p "$INSTALL_DIR" "$STATE_DIR" 2>/dev/null
  if [ "$SELF" != "$INSTALL_DIR/ovpn-kit.sh" ]; then
    cp -f "$SELF" "$INSTALL_DIR/ovpn-kit.sh" 2>/dev/null
  fi
  chmod +x "$INSTALL_DIR/ovpn-kit.sh" 2>/dev/null
  [ -f "$SELF_DIR/ovpn-kit.conf" ] && cp -f "$SELF_DIR/ovpn-kit.conf" "$STATE_DIR/ovpn-kit.conf"
  install_cron
  cleanup_legacy
  say "安装完成。"
  say "  诊断: $INSTALL_DIR/ovpn-kit.sh doctor"
  say "  修复: $INSTALL_DIR/ovpn-kit.sh fix"
  say "  日志: /var/log/ovpn-kit.log"
}

cmd_uninstall() {
  say "=== 卸载 OVPN-KIT ==="
  crontab -l 2>/dev/null | grep -v 'ovpn-kit.sh watch' > /tmp/ovpn-cron.$$
  cat /tmp/ovpn-cron.$$ > /etc/crontabs/root 2>/dev/null
  rm -f /tmp/ovpn-cron.$$
  /etc/init.d/cron restart >/dev/null 2>&1
  rm -rf "$INSTALL_DIR" 2>/dev/null
  rm -f "$STATE_DIR/watchdog.state" 2>/dev/null
  say "已移除 cron、脚本与状态文件。"
  say "注：OpenVPN 本体与防火墙规则未改动，如需一并撤销用: $0 rollback <备份目录>"
}

cmd_status() {
  detect_config
  JSON_ENV="\"tun\":\"$(jesc "$OVPN_TUN")\",\"remote\":\"$(jesc "${OVPN_DOMAIN:-}")\",\"port\":\"$(jesc "${OVPN_PORT:-}")\""
  if pgrep -f "[o]penvpn" >/dev/null 2>&1; then ok "openvpn 运行中"; else bad "openvpn 未运行"; fi
  ip link show "$OVPN_TUN" >/dev/null 2>&1 && ok "隧道接口 ${OVPN_TUN} 在线" || bad "隧道接口 ${OVPN_TUN} 不存在"
  [ -n "$HOME_PROBE" ] && { ping -c 2 -W 3 "$HOME_PROBE" >/dev/null 2>&1 && ok "家里 ${HOME_PROBE} 可达" || bad "家里 ${HOME_PROBE} 不可达"; }
  [ -n "$OVPN_DOMAIN" ] && { inf "$OVPN_DOMAIN 本地解析: $(resolve_local "$OVPN_DOMAIN")  真实 AAAA: $(resolve_v6 "$OVPN_DOMAIN")"; }
  crontab -l 2>/dev/null | grep -q 'ovpn-kit.sh watch' && ok "看门狗已注册" || warn "看门狗未注册"
  [ "$OUTPUT_MODE" = "json" ] && json_result status
}

# ---------- 异步任务（供 LuCI 等 RPC 前端调用）----------
# LuCI 的 fs.exec 走 rpcd，长任务会被 RPC 超时掐断。
# 这里把耗时操作丢后台，调用方立刻拿到 job id，之后轮询 job status / log。
cmd_run() {
  case "${1:-}" in
    doctor|fix|status|update) ;;
    *) say "不支持的异步命令: ${1:-}（仅 doctor|fix|status|update）"; return 1 ;;
  esac
  # 参数最终会被拼进 sh -c，只放行字母、数字与 - . / _ ，
  # 否则任何 shell 元字符（; | $ ` 等）都是命令注入
  for _a in "$@"; do
    case "$_a" in
      *[!a-zA-Z0-9./_-]*)
        say "非法参数: $_a"
        return 1 ;;
    esac
  done
  mkdir -p "$RUN_DIR" 2>/dev/null || { say "无法创建 $RUN_DIR"; return 1; }
  _id="$(date +%s)$$"
  _log="$RUN_DIR/$_id.log"
  _st="$RUN_DIR/$_id.status"
  _cmd="$*"
  printf 'running\n' > "$_st"
  # stdin/stdout/stderr 全部脱离 RPC 管道，否则 rpcd 会一直等到后台进程结束才返回
  nohup sh -c "sh '$SELF' $_cmd > '$_log' 2>&1; echo done:\$? > '$_st'" >/dev/null 2>&1 < /dev/null &
  # 清理两小时前的旧任务，避免 tmpfs 被日志占满
  find "$RUN_DIR" -name '*.log' -mmin +120 -delete 2>/dev/null
  find "$RUN_DIR" -name '*.status' -mmin +120 -delete 2>/dev/null
  printf '%s\n' "$_id"
}

cmd_job() {
  _act="${1:-}"; _id="${2:-}"
  if [ -z "$_act" ] || [ -z "$_id" ]; then say "用法: $0 job status|log <id>"; return 1; fi
  # id 只允许数字，杜绝路径穿越
  case "$_id" in
    *[!0-9]*) say "非法任务 id"; return 1 ;;
  esac
  case "$_act" in
    status)
      _s=$(cat "$RUN_DIR/$_id.status" 2>/dev/null)
      printf '%s\n' "${_s:-unknown}" ;;
    log)
      cat "$RUN_DIR/$_id.log" 2>/dev/null ;;
    *)
      say "未知操作: $_act"; return 1 ;;
  esac
}

# 上一次 doctor 的缓存结果，LuCI 首屏用它秒开，不用等 30 秒重跑
cmd_result() {
  if [ -f "$RUN_DIR/doctor.json" ]; then
    cat "$RUN_DIR/doctor.json"
  else
    printf '{"version":"%s","mode":"doctor","items":[],"fixes":[],"summary":{"ok":0,"warn":0,"fail":0},"cached":false}\n' "$OVPN_KIT_VERSION"
  fi
}

# 能力探测：插件据此决定哪些功能要隐藏或降级，也是"分享给别人"时的自检入口
cmd_capabilities() {
  detect_config
  _pkgmgr="none"
  if [ -x /usr/libexec/package-manager-call ]; then _pkgmgr="mwrt"
  elif has opkg; then _pkgmgr="opkg"
  elif has apk; then _pkgmgr="apk"
  fi
  _luci="none"; _luci_desc="未检测到 LuCI"
  if [ -d /www/luci-static/resources ]; then
    _luci="js"; _luci_desc="现代 LuCI（JS 视图）"
  elif [ -d /usr/lib/lua/luci ]; then
    _luci="lua"; _luci_desc="旧版 LuCI（Lua）"
  fi
  _oc=0; [ -d /etc/openclash ] && _oc=1
  _fw4=0; has nft && [ -d /etc/firewall.d ] && _fw4=1
  _rel="unknown"
  [ -f /etc/openwrt_release ] && _rel=$(grep -E '^DISTRIB_DESCRIPTION' /etc/openwrt_release 2>/dev/null | cut -d= -f2 | tr -d "'")
  if [ "$OUTPUT_MODE" = "json" ]; then
    printf '{"version":"%s","firmware":"%s","pkgmgr":"%s","luci":"%s","luci_desc":"%s","openclash":%s,"firewall4":%s,"has_nft":%s,"has_uci":%s,"has_curl":%s,"has_wget":%s,"has_logread":%s,"uci_section":"%s","tun":"%s"}\n' \
      "$OVPN_KIT_VERSION" "$(jesc "$_rel")" "$_pkgmgr" "$_luci" "$(jesc "$_luci_desc")" \
      "$_oc" "$_fw4" \
      "$(has nft && echo 1 || echo 0)" "$(has uci && echo 1 || echo 0)" \
      "$(has curl && echo 1 || echo 0)" "$(has wget && echo 1 || echo 0)" "$(has logread && echo 1 || echo 0)" \
      "$(jesc "$OVPN_UCI_SECTION")" "$(jesc "$OVPN_TUN")"
  else
    say "OVPN-KIT      $OVPN_KIT_VERSION"
    say "固件          ${_rel:-unknown}"
    say "包管理器      $_pkgmgr"
    say "LuCI          $_luci（$_luci_desc）"
    if [ "$_oc" = "1" ]; then say "OpenClash     已安装"; else say "OpenClash     未安装"; fi
    say "防火墙        fw4=$_fw4"
    say "UCI 段名      $OVPN_UCI_SECTION"
    say "隧道接口      $OVPN_TUN"
  fi
}

# ---------- 配置读写 ----------
# LuCI 的 uci JS 模块在各固件上 API 不一致：有的版本没有 uci.commit()，
# 页面里调它会抛 "uci.commit is not a function"，设置根本存不下去。
# 界面把写配置统一交给这里，只依赖 uci 命令本身，跨版本稳定。
CONFIG_KEYS="enabled watchdog_interval mode daemon_interval max_restarts fail_threshold home_probe openclash force_doh fake_filter_domain update_repo"

_cfg_key_ok() {
  for _ck in $CONFIG_KEYS; do [ "$_ck" = "$1" ] && return 0; done
  return 1
}

_cfg_get() { uci -q get "ovpn-kit.main.$1" 2>/dev/null; }

cmd_config() {
  _act="${1:-show}"
  [ $# -gt 0 ] && shift

  case "$_act" in
    show)
      if [ "$OUTPUT_MODE" = "json" ]; then
        _out=""
        for _ck in $CONFIG_KEYS; do
          _out="$_out${_out:+,}\"$_ck\":\"$(jesc "$(_cfg_get "$_ck")")\""
        done
        printf '{%s}\n' "$_out"
      else
        for _ck in $CONFIG_KEYS; do
          printf '%-20s %s\n' "$_ck" "$(_cfg_get "$_ck")"
        done
      fi ;;
    get)
      _k="${1:-}"
      if [ -z "$_k" ]; then say "用法: $0 config get <key>"; return 1; fi
      if ! _cfg_key_ok "$_k"; then
        warn "不支持的配置项: $_k"
        inf "可用项: $CONFIG_KEYS"
        return 1
      fi
      _v=$(_cfg_get "$_k")
      if [ "$OUTPUT_MODE" = "json" ]; then
        printf '{"%s":"%s"}\n' "$_k" "$(jesc "$_v")"
      else
        printf '%s\n' "$_v"
      fi ;;
    set)
      if [ $# -eq 0 ]; then say "用法: $0 config set key=value ..."; return 1; fi
      if ! command -v uci >/dev/null 2>&1; then warn "本机没有 uci 命令，无法写配置"; return 1; fi
      _n=0; _bad=""
      for _kv in "$@"; do
        _k="${_kv%%=*}"
        _v="${_kv#*=}"
        if ! _cfg_key_ok "$_k"; then _bad="$_bad $_k"; continue; fi
        # 值里带换行会把 /etc/config/ovpn-kit 写成多行，uci 解析后不可预期
        case "$_v" in
          *"
"*) _bad="$_bad ${_k}(含换行)"; continue ;;
        esac
        if uci -q set "ovpn-kit.main.$_k=$_v" 2>/dev/null; then
          _n=$((_n+1))
        else
          _bad="$_bad ${_k}(写入失败)"
        fi
      done
      if [ "$_n" -gt 0 ]; then
        if ! uci -q commit ovpn-kit 2>/dev/null; then
          warn "uci commit 失败，配置未生效"
          return 1
        fi
      fi
      if [ -n "$_bad" ]; then
        warn "以下项未写入:$_bad"
        [ "$_n" -gt 0 ] || return 1
      fi
      if [ "$OUTPUT_MODE" = "json" ]; then
        printf '{"saved":%s}\n' "$_n"
      else
        inf "已保存 $_n 项配置"
      fi ;;
    *)
      say "用法: $0 config {show [--json]|get <key>|set key=value ...}"
      return 1 ;;
  esac
}

# ---------- 升级检查 ----------
# 只查询 GitHub Release 的最新版本并给出下载地址，不下载、不安装。
# 安装仍走 opkg，避免绕过包管理器造成文件状态不一致。
http_get() {
  # 不加 -f：404 时也要拿到响应体，才能把 GitHub 的错误原因转述给用户
  if has curl; then curl -sSL --max-time 20 "$1" 2>/dev/null; return; fi
  if has uclient-fetch; then uclient-fetch -q -O - -T 20 "$1" 2>/dev/null; return; fi
  if has wget; then wget -q -O - -T 20 "$1" 2>/dev/null; return; fi
  return 1
}

# ver_gt A B：A 严格大于 B 时返回 0（按点分段数值比较，忽略前导 v）
ver_gt() {
  awk -v a="${1#v}" -v b="${2#v}" 'BEGIN{
    na = split(a, x, "."); nb = split(b, y, ".")
    n = (na > nb) ? na : nb
    for (i = 1; i <= n; i++) {
      xi = x[i] + 0; yi = y[i] + 0
      if (xi > yi) exit 0
      if (xi < yi) exit 1
    }
    exit 1
  }'
}

# ---------- 升级：检查 / 安装 / 自动 ----------
# 只从 GitHub Release 取 ipk。下载后先校验外层结构与 SHA256，
# 任一步失败即中止，绝不拿半个文件去 opkg install。

http_download() {
  if has curl; then curl -fsSL --max-time 90 -o "$2" "$1" 2>/dev/null; return $?; fi
  if has uclient-fetch; then uclient-fetch -q -O "$2" -T 90 "$1" 2>/dev/null; return $?; fi
  if has wget; then wget -q -O "$2" -T 90 "$1" 2>/dev/null; return $?; fi
  return 1
}

# 升级失败时区分「没有 HTTPS 能力」和「网络不通」。
# 这两者的处置完全不同：前者要装 libustream / wget-ssl，后者查 DNS 和路由。
# 只在失败路径调用，不给首屏增加延迟。
_https_diagnose() {
  _tool="none"
  has curl && _tool="curl"
  [ "$_tool" = "none" ] && has uclient-fetch && _tool="uclient-fetch"
  [ "$_tool" = "none" ] && has wget && _tool="wget"

  if [ "$_tool" = "none" ]; then
    warn "本机没有 curl / uclient-fetch / wget，无法联网检查更新"
    inf "安装其一：opkg update && opkg install curl"
    return 1
  fi

  # 明文 HTTP 能通、HTTPS 不通 => 缺 TLS 支持，而不是网络问题
  _plain=0; _tls=0
  if has curl; then
    curl -sS -o /dev/null --max-time 8 "http://github.com/" 2>/dev/null && _plain=1
    curl -sS -o /dev/null --max-time 8 "https://github.com/" 2>/dev/null && _tls=1
  else
    http_get "http://github.com/" > /dev/null 2>&1 && _plain=1
    http_get "https://github.com/" > /dev/null 2>&1 && _tls=1
  fi

  if [ "$_tls" = "1" ]; then
    inf "HTTPS 可用（$_tool），失败原因应为 GitHub 侧或 DNS 解析"
    return 0
  fi
  if [ "$_plain" = "1" ]; then
    warn "HTTP 可通但 HTTPS 不通：$_tool 缺少 TLS 支持"
    warn "这是固件裁剪导致的，不是网络问题"
    inf "解决：opkg update && opkg install libustream-openssl ca-bundle"
    inf "或装完整版 curl：opkg install curl"
    inf "装好后重跑 update check 即可"
    return 1
  fi
  warn "HTTP 与 HTTPS 都不通：检查 DNS、默认路由或上游网络"
  inf "可先试 ping 223.5.5.5 与 nslookup github.com"
  return 1
}

_sha256_of() {
  if has sha256sum; then sha256sum "$1" 2>/dev/null | awk '{print $1}'; return 0; fi
  if has openssl; then openssl dgst -sha256 "$1" 2>/dev/null | awk '{print $NF}'; return 0; fi
  return 1
}

# 不依赖 api.github.com 的兜底路径。
# 部分网络下 API 域名会被代理拦截，而 github.com 正常。
# 入口用 releases.atom（约 2KB），不用 /releases 页面（约 190KB，
# 慢链路上十几秒拉不完），全程 GET，busybox wget 也能跑。
_update_query_web() {
  _atom=$(http_get "https://github.com/${_u_repo}/releases.atom")
  [ -z "$_atom" ] && return 1
  _tag=$(printf '%s\n' "$_atom" | grep -oE 'releases/tag/[^"]+' | head -n1 | sed 's|.*/tag/||')
  [ -z "$_tag" ] && return 1
  _u_latest="$_tag"
  _frag=$(http_get "https://github.com/${_u_repo}/releases/expanded_assets/${_u_latest}")
  if [ -n "$_frag" ]; then
    _u_url=$(printf '%s\n' "$_frag" | grep -oE 'href="[^"]*\.ipk"' | head -n1 | sed 's/^href="//; s/"$//')
    _u_sha_url=$(printf '%s\n' "$_frag" | grep -oE 'href="[^"]*SHA256SUMS\.txt"' | head -n1 | sed 's/^href="//; s/"$//')
    case "$_u_url" in /*) _u_url="https://github.com${_u_url}" ;; esac
    case "$_u_sha_url" in /*) _u_sha_url="https://github.com${_u_sha_url}" ;; esac
  fi
  if ver_gt "$_u_latest" "$_u_cur"; then _u_new=1; fi
  return 0
}

# 查最新 Release，填充 _u_* 全局；成功返回 0
_update_query() {
  _u_repo="${1:-$UPDATE_REPO}"
  _u_cur="$OVPN_KIT_VERSION"
  _u_latest=""; _u_url=""; _u_sha_url=""; _u_err=""; _u_new=0
  if [ -z "$_u_repo" ]; then
    _u_err="未配置仓库地址（界面「设置」里填 owner/repo，或 uci set ovpn-kit.main.update_repo）"
    return 1
  fi
  _body=$(http_get "https://api.github.com/repos/${_u_repo}/releases/latest")
  if [ -z "$_body" ]; then
    # API 不可达，改走网页；两条路都失败才算失败
    _update_query_web && return 0
    _u_err="请求 GitHub 失败（API 与网页均不可达），检查网络或 DNS"
    return 1
  fi
  if printf '%s' "$_body" | grep -q '"message"'; then
    # 404 / 403 限流都会走到这里，把 GitHub 给的原因带出去
    _api_err="$(printf '%s' "$_body" | grep -o '"message": *"[^"]*"' | head -n1 | sed 's/.*"\([^"]*\)"$/\1/')"
    _api_err="GitHub 返回：${_api_err:-未知错误}"
    # 未认证的 API 每小时只有 60 次配额，限流是常态而非异常。
    # 此时响应体非空（是一段错误 JSON），不能据此判定「网络不可达」，
    # 网页通道通常仍然可用，必须先试一次。
    if _update_query_web; then
      _u_err=""
      return 0
    fi
    _u_err="$_api_err"
    return 1
  fi
  _u_latest=$(printf '%s\n' "$_body" | grep -o '"tag_name": *"[^"]*"' | head -n1 | sed 's/.*"\([^"]*\)"$/\1/')
  _u_url=$(printf '%s\n' "$_body" | grep -o '"browser_download_url": *"[^"]*\.ipk"' | head -n1 | sed 's/.*"\([^"]*\)"$/\1/')
  _u_sha_url=$(printf '%s\n' "$_body" | grep -o '"browser_download_url": *"[^"]*SHA256SUMS\.txt"' | head -n1 | sed 's/.*"\([^"]*\)"$/\1/')
  if [ -z "$_u_latest" ]; then
    _u_err="未能从响应里解析出版本号"
    return 1
  fi
  if ver_gt "$_u_latest" "$_u_cur"; then _u_new=1; fi
  return 0
}

# 把检查结果落到缓存，供 LuCI 读，避免每次刷新都去请求 GitHub
_update_cache_write() {
  mkdir -p "$RUN_DIR" 2>/dev/null || return 0
  {
    printf '{"current":"%s","latest":"%s","update_available":%s,"url":"%s","repo":"%s","error":"%s","checked_at":"%s"}\n' \
      "$(jesc "$_u_cur")" "$(jesc "$_u_latest")" "$_u_new" "$(jesc "$_u_url")" \
      "$(jesc "$_u_repo")" "$(jesc "$_u_err")" "$(date '+%Y-%m-%dT%H:%M:%S%z' 2>/dev/null)"
  } > "$RUN_DIR/update.json.tmp" 2>/dev/null && mv -f "$RUN_DIR/update.json.tmp" "$RUN_DIR/update.json" 2>/dev/null
}

cmd_update_status() {
  if [ -f "$RUN_DIR/update.json" ]; then
    # 缓存里的 current 可能是升级前写的，用当前运行的版本覆盖，
    # 避免刚升级完页面还显示旧版本号
    _st=$(sed "s/\"current\":\"[^\"]*\"/\"current\":\"$OVPN_KIT_VERSION\"/" "$RUN_DIR/update.json")
    # update_available 同样按升级前的版本算出来的。刚装上新版本、缓存还没刷新时，
    # 会出现「当前 1.3.1，有新版本 v1.3.1」这种自相矛盾，这里就地纠正。
    _lat=$(printf '%s' "$_st" | grep -o '"latest":"[^"]*"' | sed 's/.*:"//; s/"$//')
    if [ -n "$_lat" ] && ! ver_gt "$_lat" "$OVPN_KIT_VERSION"; then
      _st=$(printf '%s' "$_st" | sed 's/"update_available":1/"update_available":0/')
    fi
    printf '%s\n' "$_st"
  else
    printf '{"current":"%s","latest":"","update_available":0,"url":"","repo":"%s","error":"","checked_at":""}\n' \
      "$OVPN_KIT_VERSION" "$(jesc "${UPDATE_REPO:-}")"
  fi
}

cmd_update_check() {
  detect_config
  _update_query "$@"
  _rc=$?
  _update_cache_write

  if [ "$OUTPUT_MODE" = "json" ]; then
    cat "$RUN_DIR/update.json" 2>/dev/null || cmd_update_status
    return $_rc
  fi

  if [ -n "$_u_err" ]; then
    warn "升级检查失败：$_u_err"
    say ""
    _https_diagnose
    return 1
  fi

  inf "仓库      $_u_repo"
  inf "当前版本  $_u_cur"
  inf "最新发布  $_u_latest"
  if [ "$_u_new" = "1" ]; then
    ok "有新版本可用"
    if [ -n "$_u_url" ]; then
      inf "下载地址  $_u_url"
      say ""
      say "  一条命令升级："
      say "    $0 update install"
    else
      warn "该 Release 未附带 .ipk 资产，到 Release 页面查看"
      inf "https://github.com/${_u_repo}/releases/latest"
    fi
  else
    ok "已是最新版本"
  fi
}

cmd_update_install() {
  detect_config
  if ! _update_query "$@"; then
    [ "$OUTPUT_MODE" = "json" ] && printf '{"updated":false,"error":"%s"}\n' "$(jesc "$_u_err")"
    warn "升级失败：$_u_err"
    say ""
    _https_diagnose
    return 1
  fi

  inf "当前版本  $_u_cur"
  inf "最新发布  $_u_latest"

  if [ "$_u_new" != "1" ]; then
    ok "已是最新版本，无需升级"
    [ "$OUTPUT_MODE" = "json" ] && printf '{"updated":false,"current":"%s","latest":"%s"}\n' "$(jesc "$_u_cur")" "$(jesc "$_u_latest")"
    return 0
  fi

  if [ -z "$_u_url" ]; then
    warn "该 Release 未附带 .ipk 资产，无法自动安装"
    return 1
  fi

  _tmp="/tmp/ovpn-kit-${_u_latest}.ipk"
  inf "下载      $_u_url"
  if ! http_download "$_u_url" "$_tmp"; then
    warn "下载失败"
    say ""
    _https_diagnose
    rm -f "$_tmp"
    return 1
  fi
  if [ ! -s "$_tmp" ]; then
    warn "下载到的文件为空，已中止"
    rm -f "$_tmp"
    return 1
  fi

  # 结构校验：ipk 是 gzip(tar)。
  # 必须看 tar 自己的退出码：截断的 gzip 里前几个成员仍能被列出，
  # 用 `tar tzf | grep` 会拿到 grep 的退出码，把不完整的下载放过去。
  _members=$(tar tzf "$_tmp" 2>/dev/null)
  _tar_rc=$?
  if [ "$_tar_rc" != "0" ] || ! printf '%s\n' "$_members" | grep -q 'debian-binary'; then
    warn "下载的文件不完整或不是 ipk（gzip/tar 结构损坏），已中止，现有安装未改动"
    rm -f "$_tmp"
    return 1
  fi

  # 校验和：Release 附带 SHA256SUMS.txt 时必须匹配
  if [ -n "$_u_sha_url" ]; then
    _sums=$(http_get "$_u_sha_url")
    _base=$(basename "$_u_url")
    _want=$(printf '%s\n' "$_sums" | awk -v n="$_base" '$2 == n || $2 == "*"n {print $1}' | head -n1)
    _got=$(_sha256_of "$_tmp")
    if [ -z "$_want" ]; then
      warn "SHA256SUMS.txt 里没有 $_base，无法核对校验和"
    elif [ -z "$_got" ]; then
      # 固件缺 sha256sum / openssl 时不能静默当成通过
      warn "本机没有 sha256sum 或 openssl，无法核对校验和，只做了结构校验"
    elif [ "$_want" != "$_got" ]; then
      warn "校验和不匹配（期望 $_want 实际 $_got），已中止，现有安装未改动"
      rm -f "$_tmp"
      return 1
    else
      inf "校验和    $_got 一致"
    fi
  else
    warn "该 Release 未附带 SHA256SUMS.txt，只做了结构校验"
  fi

  inf "安装      $_tmp"
  if has opkg; then
    opkg install "$_tmp" > /tmp/ovpn-kit-opkg.log 2>&1
    _rc=$?
    tail -n 20 /tmp/ovpn-kit-opkg.log 2>/dev/null
  elif [ -x /usr/libexec/package-manager-call ]; then
    /usr/libexec/package-manager-call install "$_tmp" > /tmp/ovpn-kit-opkg.log 2>&1
    _rc=$?
    tail -n 20 /tmp/ovpn-kit-opkg.log 2>/dev/null
  else
    warn "找不到 opkg / package-manager-call，无法安装"
    rm -f "$_tmp"
    return 1
  fi
  rm -f "$_tmp" /tmp/ovpn-kit-opkg.log /etc/config/ovpn-kit-opkg

  if [ "$_rc" != "0" ]; then
    warn "opkg 返回 $_rc，升级未完成"
    return 1
  fi

  # 服务在跑就重启，让新引擎立刻生效；没启用则跳过
  if /etc/init.d/ovpn-kit enabled >/dev/null 2>&1; then
    /etc/init.d/ovpn-kit restart >/dev/null 2>&1
  fi

  ok "升级完成：$_u_cur -> $_u_latest"
  if [ "$OUTPUT_MODE" = "json" ]; then
    printf '{"updated":true,"from":"%s","to":"%s"}\n' "$(jesc "$_u_cur")" "$(jesc "$_u_latest")"
  fi
}

# 自动更新：cron 每天跑一次 auto-run
cmd_update_auto() {
  _ct=/etc/crontabs/root
  _tag='ovpn-kit\.sh update auto-run'
  case "${1:-status}" in
    on)
      _mode="${2:-check}"
      case "$_mode" in
        check|install) ;;
        *) warn "模式只能是 check（只检查）或 install（自动安装）"; return 1 ;;
      esac
      mkdir -p /etc/crontabs /etc/ovpn-kit 2>/dev/null
      [ -f "$_ct" ] || : > "$_ct"
      grep -v "$_tag" "$_ct" > "$_ct.okv" 2>/dev/null
      printf '17 4 * * * /usr/share/ovpn-kit/ovpn-kit.sh update auto-run %s >> /etc/ovpn-kit/update.log 2>&1\n' "$_mode" >> "$_ct.okv"
      mv -f "$_ct.okv" "$_ct"
      /etc/init.d/cron restart >/dev/null 2>&1
      ok "已开启每日自动更新（04:17，模式 $_mode）" ;;
    off)
      if [ -f "$_ct" ] && grep -q "$_tag" "$_ct" 2>/dev/null; then
        grep -v "$_tag" "$_ct" > "$_ct.okv" 2>/dev/null
        mv -f "$_ct.okv" "$_ct"
        /etc/init.d/cron restart >/dev/null 2>&1
        ok "已关闭自动更新"
      else
        inf "自动更新本来就没开启"
      fi ;;
    status)
      if crontab -l 2>/dev/null | grep -q 'ovpn-kit\.sh update auto-run'; then
        _m=$(crontab -l 2>/dev/null | grep 'ovpn-kit\.sh update auto-run' | awk '{print $NF}' | head -n1)
        if [ "$OUTPUT_MODE" = "json" ]; then
          printf '{"enabled":1,"mode":"%s"}\n' "$(jesc "$_m")"
        else
          ok "自动更新已开启（模式 ${_m:-check}）"
        fi
      else
        if [ "$OUTPUT_MODE" = "json" ]; then printf '{"enabled":0,"mode":""}\n'; else inf "自动更新未开启"; fi
      fi ;;
    *) say "用法: $0 update auto on check|install | off | status"; return 1 ;;
  esac
}

# cron 入口：把自己和输出都记到 /etc/ovpn-kit/update.log
cmd_update_run() {
  _mode="${1:-check}"
  detect_config
  _log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
  if ! _update_query; then
    _log "检查失败：$_u_err"
    return 1
  fi
  if [ "$_u_new" != "1" ]; then
    _log "已是最新（$_u_cur）"
    return 0
  fi
  _log "发现新版本 $_u_latest（当前 $_u_cur）"
  if [ "$_mode" = "install" ]; then
    if cmd_update_install > /dev/null 2>&1; then
      _log "自动升级完成：$_u_cur -> $_u_latest"
    else
      _log "自动升级失败，保持原版本"
      return 1
    fi
  else
    _log "仅检查模式，未安装；执行 $0 update install 可升级"
  fi
}

cmd_update() {
  _sub="${1:-check}"
  shift 2>/dev/null || true
  case "$_sub" in
    check)    cmd_update_check "$@" ;;
    install)  cmd_update_install "$@" ;;
    status)   cmd_update_status ;;
    auto)     cmd_update_auto "$@" ;;
    auto-run) cmd_update_run "$@" ;;
    *) say "用法: $0 update {check|install|status|auto on check|install|auto off|auto status}" ; return 1 ;;
  esac
}

# 从 crontab 摘掉看门狗条目；摘到了返回 0
_wd_remove_cron() {
  _ct=/etc/crontabs/root
  if [ -f "$_ct" ] && grep -q 'ovpn-kit\.sh watch' "$_ct" 2>/dev/null; then
    _t="${_ct}.wd.$$"
    grep -v 'ovpn-kit\.sh watch' "$_ct" > "$_t" 2>/dev/null
    cp -f "$_t" "$_ct"
    rm -f "$_t"
    /etc/init.d/cron restart >/dev/null 2>&1
    return 0
  fi
  return 1
}

# 停掉 procd 常驻守护
_wd_stop_daemon() {
  [ -x /etc/init.d/ovpn-kit ] || return 1
  /etc/init.d/ovpn-kit stop >/dev/null 2>&1
  /etc/init.d/ovpn-kit disable >/dev/null 2>&1
  return 0
}

# 看门狗启停：支持两种模式
#   cron   —— 定时巡检，最小 1 分钟粒度
#   daemon —— procd 常驻，秒级巡检，响应更快
cmd_watchdog() {
  _act="${1:-}"
  _mode="${2:-}"
  [ -z "$_mode" ] && _mode="${WATCHDOG_MODE:-cron}"

  case "$_act" in
    on)
      case "$_mode" in
        daemon)
          _wd_remove_cron >/dev/null 2>&1
          if [ -x /etc/init.d/ovpn-kit ]; then
            /etc/init.d/ovpn-kit enable >/dev/null 2>&1
            /etc/init.d/ovpn-kit restart >/dev/null 2>&1
            ok "常驻守护已启用（每 ${DAEMON_INTERVAL}s 巡检），cron 条目已移除"
          else
            bad "缺少 /etc/init.d/ovpn-kit，无法启用常驻模式"
            return 1
          fi ;;
        *)
          _wd_stop_daemon >/dev/null 2>&1
          install_cron ;;
      esac ;;
    off)
      _c=0; _d=0
      _wd_remove_cron >/dev/null 2>&1 && _c=1
      _wd_stop_daemon >/dev/null 2>&1 && _d=1
      if [ "$_c" = "1" ] || [ "$_d" = "1" ]; then
        ok "看门狗已停止"
      else
        inf "看门狗本来就没在运行"
      fi ;;
    status)
      _found=0; _cron=0; _daemon=0; _run=0
      if crontab -l 2>/dev/null | grep -q 'ovpn-kit\.sh watch'; then
        ok "定时巡检运行中（cron，每 ${WATCHDOG_INTERVAL} 分钟）"
        _found=1; _cron=1; _run=1
      fi
      if [ -x /etc/init.d/ovpn-kit ] && /etc/init.d/ovpn-kit enabled 2>/dev/null; then
        _found=1; _daemon=1
        if pgrep -f 'ovpn-kit.sh daemon' >/dev/null 2>&1; then
          ok "常驻守护运行中（procd，每 ${DAEMON_INTERVAL}s）"
          _run=1
        else
          warn "常驻守护已注册但进程未运行"
        fi
      fi
      [ "$_found" = "0" ] && warn "看门狗未运行"
      ;;
    *)
      say "用法: $0 watchdog on [cron|daemon] | off | status"; return 1 ;;
  esac
  # 这里不能用 json_result：它是 doctor 专用的序列化器，输出的是
  # {version,env,summary,items,fixes}，拿它回 watchdog 会让前端解析出
  # 一个没有 enabled 字段的对象，状态栏永远显示「未启用」。
  if [ "$OUTPUT_MODE" = "json" ]; then
    case "$_act" in
      status)
        _wd_mode=""
        [ "$_cron" = "1" ] && _wd_mode="cron"
        [ "$_daemon" = "1" ] && _wd_mode="daemon"
        printf '{"enabled":%s,"running":%s,"mode":"%s","cron":%s,"daemon":%s,"interval":%s,"dinterval":%s}\n' \
          "${_found:-0}" "${_run:-0}" "$_wd_mode" "${_cron:-0}" "${_daemon:-0}" \
          "$(jesc "${WATCHDOG_INTERVAL:-}")" "$(jesc "${DAEMON_INTERVAL:-}")" ;;
      *)
        printf '{"ok":1,"action":"%s","mode":"%s"}\n' "${_act:-}" "$(jesc "${_mode:-}")" ;;
    esac
  fi
}

# 自动探测「家里网关」：从隧道路由与 ovpn 配置里的 route 指令反推候选，
# 逐个 ping 验证。改了内网网段后点一下即可重新定位，不用手算。
cmd_probe_scan() {
  detect_config
  mkdir -p "$RUN_DIR" 2>/dev/null
  _t="$RUN_DIR/probe.$$"

  : > "$_t" 2>/dev/null
  # 1) 实际路由表里走隧道接口的网段
  ip route 2>/dev/null | awk -v d="$OVPN_TUN" '$0 ~ d && $1 ~ /\// {print $1}' >> "$_t" 2>/dev/null
  # 2) ovpn 配置里声明的 route
  if [ -n "$OVPN_CONF" ] && [ -f "$OVPN_CONF" ]; then
    awk '/^[[:space:]]*route[[:space:]]/ {print $2}' "$OVPN_CONF" 2>/dev/null >> "$_t"
  fi
  # 3) 隧道接口的对端地址
  ip -4 addr show "$OVPN_TUN" 2>/dev/null | sed -n 's/.*peer \([0-9.]*\).*/\1/p' >> "$_t" 2>/dev/null

  _reach=""
  for _c in $(sort -u "$_t" 2>/dev/null); do
    [ -z "$_c" ] && continue
    _ip=${_c%/*}
    case "$_ip" in
      *.*.*.*) ;;
      *) continue ;;
    esac
    # 带掩码的网段取 .1 作网关；无掩码或 /31 /32 的按原地址试
    if [ "$_ip" = "$_c" ] || [ "${_c#*/}" -ge 31 ] 2>/dev/null; then
      _cand="$_ip"
    else
      _cand=$(printf '%s' "$_ip" | awk -F. '{print $1"."$2"."$3".1"}')
    fi
    case " $_reach " in *" $_cand "*) continue ;; esac
    if ping -c 1 -W 2 "$_cand" >/dev/null 2>&1; then
      _reach="$_reach $_cand"
    fi
  done
  rm -f "$_t"

  if [ "$OUTPUT_MODE" = "json" ]; then
    _json=""
    for _r in $_reach; do
      [ -n "$_json" ] && _json="$_json,"
      _json="${_json}\"$_r\""
    done
    printf '{"current":"%s","reachable":[%s]}\n' "$(jesc "${HOME_PROBE:-}")" "$_json"
  else
    say "当前配置: ${HOME_PROBE:-<未设置>}"
    if [ -n "$_reach" ]; then
      say "可达候选:"
      for _r in $_reach; do say "  $_r"; done
    else
      say "没有探测到可达的内网网关"
      say "隧道可能未建连、服务端未推送路由，或网关不在网段的 .1 上（这种情况直接手填）"
    fi
  fi
}

# ---------- 入口 ----------
case "${1:-doctor}" in
  doctor)   doctor ;;
  fix)      cmd_fix ;;
  watch)    cmd_watch ;;
  install)  cmd_install ;;
  uninstall) cmd_uninstall ;;
  rollback) shift; cmd_rollback "$@" ;;
  status)   cmd_status ;;
  backup)   detect_config; backup_all ;;
  version)  printf 'OVPN-KIT %s\n' "$OVPN_KIT_VERSION" ;;
  run)      shift; cmd_run "$@" ;;
  job)      shift; cmd_job "$@" ;;
  result)   cmd_result ;;
  watchdog) shift; cmd_watchdog "$@" ;;
  daemon)   cmd_daemon ;;
  capabilities|cap) cmd_capabilities ;;
  probe-scan|probe) cmd_probe_scan ;;
  config)   shift; cmd_config "$@" ;;
  update-check|upgrade) shift; cmd_update_check "$@" ;;
  update)   shift; cmd_update "$@" ;;
  *)        say "用法: $0 {doctor|fix|watch|install|uninstall|rollback|status|backup|version|run|job|result|capabilities|probe-scan|config|update-check|update}"; exit 1 ;;
esac
