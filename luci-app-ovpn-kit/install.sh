#!/bin/sh
# install.sh —— luci-app-ovpn-kit 安装器
#
# 用法：
#   sh install.sh local           在路由器上执行（当前目录含 files/）
#   sh install.sh 192.168.1.1    从 PC 推送到路由器，按提示输入密码
#
# 两种模式都会：铺文件 -> 首次安装时探测参数 -> 刷新 rpcd 与 LuCI 缓存。

set -e

HERE=$(cd "$(dirname "$0")" && pwd)
TARGET="${1:-}"

[ -z "$TARGET" ] && { echo "用法: sh install.sh <路由器IP|local>"; exit 1; }

# ---------- 本机安装 ----------
install_local() {
	SRC="$HERE/files"
	[ -d "$SRC" ] || { echo "错误：找不到 $SRC，请先执行 build.sh 生成分发包"; exit 1; }

	echo "==> 1/5 铺设文件"
	mkdir -p /usr/share/ovpn-kit \
	         /usr/share/luci/menu.d \
	         /usr/share/rpcd/acl.d \
	         /www/luci-static/resources/view/ovpn-kit \
	         /etc/uci-defaults \
	         /etc/init.d \
	         /etc/config

	cp -f "$SRC/usr/share/ovpn-kit/ovpn-kit.sh" /usr/share/ovpn-kit/ovpn-kit.sh
	chmod 755 /usr/share/ovpn-kit/ovpn-kit.sh

	# procd 常驻守护（可选，界面上开启才启用）
	if [ -f "$SRC/etc/init.d/ovpn-kit" ]; then
		cp -f "$SRC/etc/init.d/ovpn-kit" /etc/init.d/ovpn-kit
		chmod 755 /etc/init.d/ovpn-kit
	fi

	# 兜底：从 Windows 传过来的文件可能带 CRLF，脚本带 \r 会 shebang 失效
	_clean_cr() {
		[ -f "$1" ] || return 0
		tr -d '\r' < "$1" > "$1.tmp.$$" 2>/dev/null && mv "$1.tmp.$$" "$1"
		chmod "$2" "$1" 2>/dev/null
		return 0
	}
	_clean_cr /usr/share/ovpn-kit/ovpn-kit.sh 755
	_clean_cr /etc/init.d/ovpn-kit 755

	cp -f "$SRC/usr/share/luci/menu.d/luci-app-ovpn-kit.json" /usr/share/luci/menu.d/
	cp -f "$SRC/usr/share/rpcd/acl.d/luci-app-ovpn-kit.json" /usr/share/rpcd/acl.d/
	# 页面是多文件模块（overview / settings / upgrade / common），整目录拷
	cp -f "$SRC/www/luci-static/resources/view/ovpn-kit/"*.js \
	      /www/luci-static/resources/view/ovpn-kit/

	echo "==> 2/5 配置文件"
	if [ -f /etc/config/ovpn-kit ]; then
		mkdir -p /etc/ovpn-kit
		cp -f /etc/config/ovpn-kit "/etc/ovpn-kit/uci.bak.$(date +%Y%m%d-%H%M%S)" 2>/dev/null || true
		echo "    已存在，保留原配置（旧版已备份到 /etc/ovpn-kit/）"
	else
		cp -f "$SRC/etc/config/ovpn-kit" /etc/config/ovpn-kit
		chmod 600 /etc/config/ovpn-kit
		echo "    已写入默认配置"
	fi
	_clean_cr /etc/config/ovpn-kit 600

	echo "==> 3/5 自动探测参数"
	cp -f "$SRC/etc/uci-defaults/99-luci-app-ovpn-kit" /etc/uci-defaults/ 2>/dev/null || true
	if [ -f /etc/uci-defaults/99-luci-app-ovpn-kit ]; then
		sh /etc/uci-defaults/99-luci-app-ovpn-kit || true
		rm -f /etc/uci-defaults/99-luci-app-ovpn-kit
	fi

	echo "==> 4/5 刷新服务"
	/etc/init.d/rpcd restart >/dev/null 2>&1 || true
	rm -f /tmp/luci-indexcache* 2>/dev/null || true
	rm -rf /tmp/luci-modulecache/* 2>/dev/null || true

	echo "==> 5/5 自检"
	if [ -x /usr/share/ovpn-kit/ovpn-kit.sh ]; then
		echo "    引擎: $(/usr/share/ovpn-kit/ovpn-kit.sh version)"
	else
		echo "    引擎: 不可执行，安装异常"
		exit 1
	fi
	_pages=""
	for _p in overview settings upgrade common; do
		[ -f "/www/luci-static/resources/view/ovpn-kit/$_p.js" ] && _pages="$_pages $_p"
	done
	if [ "$_pages" = " overview settings upgrade common" ]; then
		echo "    页面: 4 个文件已就位"
	else
		echo "    页面: 缺失，实际只有 [$_pages ]，请检查打包是否完整"
		exit 1
	fi
	[ -f /usr/share/rpcd/acl.d/luci-app-ovpn-kit.json ] && echo "    权限: 已就位"
	[ -x /etc/init.d/ovpn-kit ] && echo "    守护: 已就位（常驻模式用，默认不启动）"

	echo ""
	echo "安装完成。用浏览器打开："
	echo "  http://<路由器IP>/cgi-bin/luci/admin/services/ovpn-kit"
	echo ""
	echo "若菜单没出现，强制刷新一次（Ctrl+F5）或执行： rm -f /tmp/luci-indexcache*"
}

# ---------- 远端推送 ----------
if [ "$TARGET" = "local" ] || [ "$TARGET" = "localhost" ] || [ "$TARGET" = "self" ]; then
	install_local
	exit 0
fi

if [ ! -d "$HERE/files" ]; then
	echo "错误：找不到 $HERE/files，请先执行 build.sh"
	exit 1
fi

SSH_VER=$(ssh -V 2>&1 || true)
case "$SSH_VER" in
	*OpenSSH*)
		SSHOPT="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 -o PreferredAuthentications=password -o PubkeyAuthentication=no"
		SCPOPT="-O" ;;
	*)
		SSHOPT="-o StrictHostKeyChecking=no"
		SCPOPT="" ;;
esac

if [ $# -ge 2 ]; then
	PASS="$2"
else
	printf "路由器 root 密码: "
	stty -echo 2>/dev/null || true
	read -r PASS
	stty echo 2>/dev/null || true
	printf "\n"
fi

ASKPASS=$(mktemp)
printf '#!/bin/sh\necho "%s"\n' "$PASS" > "$ASKPASS"
chmod +x "$ASKPASS"
export SSH_ASKPASS="$ASKPASS"
export SSH_ASKPASS_REQUIRE=force
export DISPLAY="${DISPLAY:-:0}"
trap 'rm -f "$ASKPASS" /tmp/okv-dist.$$' EXIT

echo "==> 1/3 打包并上传"
tar czf "/tmp/okv-dist.$$" -C "$HERE" files install.sh
scp $SCPOPT $SSHOPT "/tmp/okv-dist.$$" root@"$TARGET":/tmp/okv-dist.tgz < /dev/null 2>&1

echo "==> 2/3 远端解包安装"
ssh $SSHOPT root@"$TARGET" <<'EOS' < /dev/null 2>&1
set -e
rm -rf /tmp/okv-inst
mkdir -p /tmp/okv-inst
tar xzf /tmp/okv-dist.tgz -C /tmp/okv-inst
sh /tmp/okv-inst/install.sh local
rm -rf /tmp/okv-inst
EOS

echo "==> 3/3 完成"
echo ""
echo "浏览器打开: http://$TARGET/cgi-bin/luci/admin/services/ovpn-kit"
