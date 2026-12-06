#!/bin/sh
# deploy.sh - 把 ovpn-kit 部署到路由器并执行诊断
#
# 用法:
#   sh deploy.sh <路由器IP>        # 从本机(PC)推送到路由器
#   sh deploy.sh <路由器IP> <密码> # 密码直接给出(会进 shell 历史)
#   sh deploy.sh local             # 就在路由器上执行, 本地安装不走 SSH
#
# 自动识别:
#   - 目标 IP 就是本机时, 自动切换为本地安装, 不再 SSH 自己
#   - OpenSSH / dropbear 的参数差异自动适配

set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
TARGET="${1:-}"
[ -z "$TARGET" ] && { echo "用法: sh deploy.sh <路由器IP|local> [密码]"; exit 1; }

# ---------- 判断目标是否为本机 ----------
local_ip() {
  # 取本机在 LAN 上的 IPv4
  if command -v uci >/dev/null 2>&1; then
    _ip=$(uci -q get network.lan.ipaddr 2>/dev/null || true)
    [ -n "$_ip" ] && [ "$_ip" != "0.0.0.0" ] && { echo "$_ip"; return; }
  fi
  ip -4 addr show 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1 | head -n1
}

IS_LOCAL=0
case "$TARGET" in
  local|localhost|self) IS_LOCAL=1; TARGET="$(local_ip)" ;;
  *)
    _self="$(local_ip)"
    [ -n "$_self" ] && [ "$_self" = "$TARGET" ] && IS_LOCAL=1
    # 目标等于默认网关(常见：本机就是路由器本身)
    _gw="$(ip route show default 2>/dev/null | awk '/default/{print $3; exit}')"
    [ -n "$_gw" ] && [ "$_gw" = "$TARGET" ] && IS_LOCAL=1
    ;;
esac

# ---------- SSH 实现差异适配 ----------
SSH_VER="$(ssh -V 2>&1 || true)"
case "$SSH_VER" in
  *OpenSSH*)
    SSHOPT="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 -o PreferredAuthentications=password -o PubkeyAuthentication=no"
    # OpenSSH 9+ 默认走 sftp，OpenWrt 固件常缺 sftp-server，强制旧 SCP 协议
    SCPOPT="-O" ;;
  *)
    # dropbear：只认少数选项，其余会报 "Ignoring unknown configuration option"
    SSHOPT="-o StrictHostKeyChecking=no"
    SCPOPT="" ;;
esac

remote_install() {
  _tg="$1"
  if [ "$IS_LOCAL" = "1" ]; then
    echo "==> 检测到目标就是本机 (${_tg})，改为本地安装"
    mkdir -p /usr/share/ovpn-kit /etc/ovpn-kit
    cp -f "$HERE/ovpn-kit.sh" /usr/share/ovpn-kit/ovpn-kit.sh
    chmod +x /usr/share/ovpn-kit/ovpn-kit.sh
    [ -f "$HERE/ovpn-kit.conf" ] && { cp -f "$HERE/ovpn-kit.conf" /etc/ovpn-kit/ovpn-kit.conf; chmod 644 /etc/ovpn-kit/ovpn-kit.conf; }
    # 私有配置（真实域名/内网地址）单独放，不进版本库
    [ -f "$HERE/ovpn-kit.conf.local" ] && { cp -f "$HERE/ovpn-kit.conf.local" /etc/ovpn-kit/ovpn-kit.conf.local; chmod 600 /etc/ovpn-kit/ovpn-kit.conf.local; }
    echo "==> 安装完成"
    sh /usr/share/ovpn-kit/ovpn-kit.sh install
    sh /usr/share/ovpn-kit/ovpn-kit.sh doctor
    return 0
  fi

  if [ $# -ge 2 ]; then
    PASS="$2"
  else
    printf "路由器 root 密码: "
    stty -echo 2>/dev/null || true
    read -r PASS
    stty echo 2>/dev/null || true
    printf "\n"
  fi

  ASKPASS="$(mktemp)"
  cat > "$ASKPASS" <<EOF
#!/bin/sh
echo "$PASS"
EOF
  chmod +x "$ASKPASS"
  export SSH_ASKPASS="$ASKPASS"
  export SSH_ASKPASS_REQUIRE=force
  export DISPLAY="${DISPLAY:-:0}"
  trap 'rm -f "$ASKPASS"' EXIT

  echo "==> 1/4 目标连通性"
  ssh $SSHOPT root@"$_tg" "echo OK" < /dev/null 2>&1 | grep -q OK || { echo "SSH 失败"; exit 1; }

  echo "==> 2/4 上传文件"
  if ! scp $SCPOPT $SSHOPT "$HERE/ovpn-kit.sh" "$HERE/ovpn-kit.conf" root@"$_tg":/tmp/ < /dev/null 2>&1; then
    # 少数环境 -O 不被支持，退回默认协议再试
    echo "    (-O 失败，改用默认协议重试)"
    scp $SSHOPT "$HERE/ovpn-kit.sh" "$HERE/ovpn-kit.conf" root@"$_tg":/tmp/ < /dev/null 2>&1
  fi
  # 私有配置可选：不存在时路由器沿用上次的，不会被覆盖成空值
  if [ -f "$HERE/ovpn-kit.conf.local" ]; then
    scp $SSHOPT "$HERE/ovpn-kit.conf.local" root@"$_tg":/tmp/ < /dev/null 2>&1 || true
  fi

  echo "==> 3/4 安装到系统"
  ssh $SSHOPT root@"$_tg" <<'EOS' < /dev/null 2>&1 | tail -20
set -e
mkdir -p /usr/share/ovpn-kit /etc/ovpn-kit
cp -f /tmp/ovpn-kit.sh /usr/share/ovpn-kit/ovpn-kit.sh
chmod +x /usr/share/ovpn-kit/ovpn-kit.sh
cp -f /tmp/ovpn-kit.conf /etc/ovpn-kit/ovpn-kit.conf
chmod 644 /etc/ovpn-kit/ovpn-kit.conf
if [ -f /tmp/ovpn-kit.conf.local ]; then
  cp -f /tmp/ovpn-kit.conf.local /etc/ovpn-kit/ovpn-kit.conf.local
  chmod 600 /etc/ovpn-kit/ovpn-kit.conf.local
  rm -f /tmp/ovpn-kit.conf.local
fi
rm -f /tmp/ovpn-kit.sh /tmp/ovpn-kit.conf
echo "已安装:"
ls -l /usr/share/ovpn-kit/ /etc/ovpn-kit/
EOS

  echo "==> 4/4 执行诊断"
  ssh $SSHOPT root@"$_tg" "/usr/share/ovpn-kit/ovpn-kit.sh doctor" < /dev/null 2>&1
}

remote_install "$TARGET" "$@"

echo ""
echo "完成。后续在路由器上执行:"
echo "  诊断:  sh /usr/share/ovpn-kit/ovpn-kit.sh doctor"
echo "  修复:  sh /usr/share/ovpn-kit/ovpn-kit.sh fix"
echo "  自愈:  已注册 cron，看门狗每 5 分钟自检一次"
