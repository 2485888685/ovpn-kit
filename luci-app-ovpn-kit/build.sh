#!/bin/sh
# build.sh —— 组装 luci-app-ovpn-kit 并产出可分发安装包
#
# 产物：
#   dist/luci-app-ovpn-kit-<ver>.tar.gz        解压后 sh install.sh <IP> 即可
#   dist/luci-app-ovpn-kit_<ver>_all.ipk       LuCI「系统-软件包-上传」直接装
#
# 不需要 OpenWrt SDK：luci-app 是纯文件包，ipk 由 tools/make-ipk.py 直接构造。

set -e

HERE=$(cd "$(dirname "$0")" && pwd)
ENGINE_DIR=$(cd "$HERE/.." && pwd)
NAME=luci-app-ovpn-kit

VERSION=$(grep -m1 '^OVPN_KIT_VERSION=' "$ENGINE_DIR/ovpn-kit.sh" | cut -d'"' -f2)
[ -n "$VERSION" ] || { echo "无法从 ovpn-kit.sh 读取版本号"; exit 1; }

# release 号：同版本代码重新发布时提一档，opkg 才会当作升级重新配置
RELEASE=${IPK_RELEASE:-1}
IPK_VER="${VERSION}-${RELEASE}"
export IPK_RELEASE="$RELEASE"

PY=python3
command -v python3 >/dev/null 2>&1 || PY=python

echo "==> 构建 $NAME $IPK_VER"

BUILD="$HERE/.build"
DIST="$HERE/dist"
rm -rf "$BUILD"
mkdir -p "$BUILD"

echo "    1/4 收集插件文件"
cp -R "$HERE/root/." "$BUILD/files/"
# 页面不止一个文件（overview / settings / upgrade / common），必须整目录收，
# 写死单个文件名会让新页面上线后 404。
mkdir -p "$BUILD/files/www/luci-static/resources/view/ovpn-kit"
cp -f "$HERE/htdocs/luci-static/resources/view/ovpn-kit/"*.js \
      "$BUILD/files/www/luci-static/resources/view/ovpn-kit/"
_njs=$(ls -1 "$BUILD/files/www/luci-static/resources/view/ovpn-kit/"*.js 2>/dev/null | wc -l)
[ "$_njs" -ge 1 ] || { echo "页面文件收集失败：$BUILD/files/www/... 下没有 .js"; exit 1; }
echo "         页面文件 $_njs 个"

echo "    2/4 放入引擎脚本"
mkdir -p "$BUILD/files/usr/share/ovpn-kit"
cp -f "$ENGINE_DIR/ovpn-kit.sh" "$BUILD/files/usr/share/ovpn-kit/ovpn-kit.sh"
chmod 755 "$BUILD/files/usr/share/ovpn-kit/ovpn-kit.sh" 2>/dev/null || true

echo "    3/4 打 tar.gz 分发包"
rm -rf "$DIST"
mkdir -p "$DIST"
PKGDIR="$BUILD/$NAME-$VERSION"
mkdir -p "$PKGDIR"
cp -R "$BUILD/files" "$PKGDIR/files"
cp -f "$HERE/install.sh" "$PKGDIR/install.sh"
[ -f "$HERE/README.md" ] && cp -f "$HERE/README.md" "$PKGDIR/README.md"
tar czf "$DIST/$NAME-$VERSION.tar.gz" -C "$BUILD" "$NAME-$VERSION"

echo "    4/4 打 ipk 安装包"
$PY "$HERE/tools/make-ipk.py" \
    "$BUILD/files" \
    "$DIST/${NAME}_${IPK_VER}_all.ipk" \
    "$VERSION" "$NAME" "luci-base"

echo ""
echo "==> 构建完成"
ls -lh "$DIST" | tail -n +2 | awk '{printf "    %-42s %s\n", $9, $5}'
echo ""
echo "用法："
echo "  PC 推送安装:   解压 tar.gz 后  sh install.sh <路由器IP>"
echo "  路由器本地装:  上传后在路由器上  sh install.sh local"
echo "  LuCI 上传安装: 系统 - 软件包 - 上传 ${NAME}_${IPK_VER}_all.ipk"
