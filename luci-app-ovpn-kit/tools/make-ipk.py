#!/usr/bin/env python3
"""
make-ipk.py —— 不依赖 OpenWrt SDK，直接构造 opkg 可安装的 .ipk

实测确认的现代 ipk 结构（OpenWrt 21.02+ / 24.10 官方源一致）：

    gzip(
      tar(
        ./debian-binary      内容 "2.0\\n"
        ./data.tar.gz        实际文件树
        ./control.tar.gz     control / postinst / prerm / conffiles
      )
    )

三点必须同时满足，错任何一点 opkg 都会报 "Malformed package file"：
  1. 最外层必须是 gzip；裸 ar 归档会被新版 opkg 拒收
  2. 外层容器是 tar（ustar），不是 ar
  3. 成员顺序 debian-binary -> data.tar.gz -> control.tar.gz

因为 luci-app-* 都是 PKGARCH=all 的纯文件包，无需交叉编译。
"""

import gzip
import io
import os
import shutil
import sys
import tarfile
import tempfile
import time

# opkg 会直接 execve 这些脚本，必须带可执行位，否则返回 126 / Permission denied
BASE_EXEC = ("postinst", "prerm")
TEXT_EXT = (".sh", ".js", ".json", ".conf", ".md", ".txt", ".py", ".lua", ".css", ".html")
TEXT_NAMES = ("control", "postinst", "prerm", "conffiles")


def _is_text(name: str) -> bool:
    base = os.path.basename(name)
    if base in TEXT_NAMES:
        return True
    if "/etc/config/" in name:
        # UCI 配置文件没有扩展名，但在 data.tar.gz 里同样是文本
        return True
    return os.path.splitext(base)[1].lower() in TEXT_EXT


def _exec_mode(name: str) -> int:
    """
    注意用 basename 做匹配时不能再带前导斜杠：
    basename("postinst") 是 "postinst"，endswith("/postinst") 永远为假。
    """
    base = os.path.basename(name)
    if base.endswith(".sh") or base in BASE_EXEC:
        return 0o755
    if "/init.d/" in name:
        # init.d 下的服务脚本文件名不带 .sh，必须单独放行，否则 procd 拉不起来
        return 0o755
    return 0o644


def _add_path(tf, fs_path: str, arcname: str) -> None:
    """逐文件写入 tar：自己控制内容与权限，不用 tf.add。"""
    if os.path.isdir(fs_path):
        info = tarfile.TarInfo(arcname + "/")
        info.type = tarfile.DIRTYPE
        info.mode = 0o755
        info.uid = 0
        info.gid = 0
        info.uname = "root"
        info.gname = "root"
        info.mtime = int(time.time())
        tf.addfile(info)

        for child in sorted(os.listdir(fs_path)):
            _add_path(tf, os.path.join(fs_path, child), arcname + "/" + child)
        return

    with open(fs_path, "rb") as f:
        data = f.read()

    # Windows 工作区可能带 CRLF。control 里一旦出现 \r，
    # opkg 解析出的 Architecture 就是 "all\r"，判定架构不兼容；
    # shell 脚本带 \r 则 shebang 失效，装上也无法执行。
    if _is_text(arcname):
        data = data.replace(b"\r\n", b"\n")

    info = tarfile.TarInfo(arcname)
    info.size = len(data)
    # 用归档路径判断权限：fs_path 在 Windows 上是反斜杠，
    # "/init.d/" 这类判断会永远为假，导致服务脚本被写成 644
    info.mode = _exec_mode(arcname)
    info.uid = 0
    info.gid = 0
    info.uname = "root"
    info.gname = "root"
    info.mtime = int(time.time())
    tf.addfile(info, io.BytesIO(data))


def tar_gz(src_dir: str) -> bytes:
    """
    把一个目录打成 ./ 开头的 tar.gz。

    两个必须点：
    1. USTAR 格式 —— Python 默认的 PAX 会为每个成员额外写一个 @PaxHeader
       （typeflag 'x'），opkg 报 "get_header_tar: Unknown typeflag: 0x78"
    2. 逐文件写入而非 tf.add —— 行尾规范化和权限控制都在这里做
    """
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz", format=tarfile.USTAR_FORMAT) as tf:
        for name in sorted(os.listdir(src_dir)):
            _add_path(tf, os.path.join(src_dir, name), "./" + name)
    return buf.getvalue()


def scan_bad_headers(raw: bytes) -> list:
    """
    按 512 字节块扫原始 tar，找出 opkg 不认的扩展头。
    直接扫字节，不用 tarfile——它会静默吞掉 PaxHeader，看不到真实情况。
    """
    bad = []
    pos = 0
    while pos + 512 <= len(raw):
        hdr = raw[pos:pos + 512]
        if hdr == b"\x00" * 512:
            break
        tf = hdr[156:157]
        if tf in (b"x", b"g", b"L", b"K"):
            bad.append(hdr[0:100].rstrip(b"\x00").decode("utf-8", "replace"))
        size_field = hdr[124:136].strip(b"\x00 ")
        try:
            size = int(size_field, 8) if size_field else 0
        except ValueError:
            size = 0
        pos += 512 + ((size + 511) // 512) * 512
    return bad


def assert_clean(label: str, tar_gz_bytes: bytes) -> None:
    """构建期自检：任何一个内层 tar 里出现扩展头就立刻失败。"""
    bad = scan_bad_headers(gzip.decompress(tar_gz_bytes))
    if bad:
        print(f"  自检失败：{label} 含 {len(bad)} 个 PAX 扩展头，opkg 会拒绝安装")
        for b in bad[:5]:
            print(f"    - {b}")
        sys.exit(1)


def assert_no_cr(label: str, tar_gz_bytes: bytes) -> None:
    """
    构建期自检：文本文件不得含 CRLF。
    control 里出现 \\r 会让 opkg 解析出 "all\\r"，判定架构不兼容；
    脚本带 \\r 则 shebang 失效，装上也无法执行。
    """
    tf = tarfile.open(fileobj=io.BytesIO(tar_gz_bytes))
    for m in tf.getmembers():
        if not m.isfile():
            continue
        payload = tf.extractfile(m).read()
        n = payload.count(b"\r\n")
        if n:
            print(f"  自检失败：{label} 中 {m.name} 含 {n} 处 CRLF 行尾")
            sys.exit(1)


def build_ipk(debian_binary: bytes, data_gz: bytes, control_gz: bytes) -> bytes:
    """
    外层用 tar(ustar) 包住三个成员，再整体 gzip。
    顺序按实测的官方包：debian-binary -> data.tar.gz -> control.tar.gz。
    """
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.USTAR_FORMAT) as tf:
        for name, payload in (
            ("./debian-binary", debian_binary),
            ("./data.tar.gz", data_gz),
            ("./control.tar.gz", control_gz),
        ):
            info = tarfile.TarInfo(name)
            info.size = len(payload)
            info.mode = 0o644
            info.uid = 0
            info.gid = 0
            info.uname = "root"
            info.gname = "root"
            info.mtime = int(time.time())
            tf.addfile(info, io.BytesIO(payload))
    return gzip.compress(buf.getvalue(), compresslevel=9, mtime=0)


def assert_exec_modes(label: str, tar_gz_bytes: bytes) -> None:
    """
    构建期自检：所有需要可执行的文件必须带 x 位。
    opkg 直接 execve postinst/prerm，缺 x 位返回 126；
    init.d 脚本缺 x 位则 procd 拉不起来。
    """
    tf = tarfile.open(fileobj=io.BytesIO(tar_gz_bytes))
    for m in tf.getmembers():
        if m.isdir():
            continue
        base = os.path.basename(m.name)
        need = base in BASE_EXEC or base.endswith(".sh") or "/init.d/" in m.name
        if need and (m.mode & 0o111) == 0:
            print(f"  自检失败：{label} 中 {m.name} 缺可执行位（{oct(m.mode)}）")
            sys.exit(1)


def main():
    if len(sys.argv) != 6:
        print("用法: make-ipk.py <文件树目录> <输出.ipk> <版本> <包名> <依赖>")
        sys.exit(1)

    src, out_path, version, pkg_name, depends = sys.argv[1:6]

    # release 号：每次功能更新都要提，否则同版本重传会被 opkg
    # 判定为「已是最新」而跳过安装
    release = os.environ.get("IPK_RELEASE", "1")

    # 临时目录放系统 temp，避免污染 dist/
    work = tempfile.mkdtemp(prefix="ipk-work-")
    ctrl_dir = os.path.join(work, "control")
    os.makedirs(ctrl_dir, exist_ok=True)

    # 统计体积（KB），供 opkg 估算
    total = 0
    for root, _dirs, files in os.walk(src):
        for f in files:
            total += os.path.getsize(os.path.join(root, f))
    size_kb = max(1, total // 1024)

    control = f"""Package: {pkg_name}
Version: {version}-{release}
Depends: {depends}
Section: luci
Priority: optional
Maintainer: ovpn-kit
Architecture: all
Installed-Size: {size_kb}
Description: OpenVPN 自愈（诊断 / 修复 / 看门狗）
 图形化诊断并修复 OpenWrt 上 OpenVPN 客户端的常见故障，
 含 cron 看门狗持续自愈。
"""

    with open(os.path.join(ctrl_dir, "control"), "w", encoding="utf-8", newline="\n") as f:
        f.write(control)

    with open(os.path.join(ctrl_dir, "conffiles"), "w", encoding="utf-8", newline="\n") as f:
        f.write("/etc/config/ovpn-kit\n")

    with open(os.path.join(ctrl_dir, "postinst"), "w", encoding="utf-8", newline="\n") as f:
        f.write(
            "#!/bin/sh\n"
            '[ -n "${IPKG_INSTROOT}" ] && exit 0\n'
            "# 早期版本 control 脚本权限错误，会让卸载/升级卡在 126。\n"
            "# 这里主动修一次，避免下次再撞。\n"
            "chmod 755 /usr/lib/opkg/info/luci-app-ovpn-kit.prerm 2>/dev/null\n"
            "chmod 755 /usr/lib/opkg/info/luci-app-ovpn-kit.postinst 2>/dev/null\n"
            "# 1.4.0 把公共函数放在 view/ovpn-kit/common.js，1.4.1 改成三个页面\n"
            "# 各自内联（新版 LuCI 的模块加载器不接受普通对象模块）。opkg 升级\n"
            "# 不会删除已被新包移除的文件，这里定向清理，避免旧模块继续残留在\n"
            "# 页面上被 require 到，重现 factory yields invalid constructor。\n"
            "rm -f /www/luci-static/resources/view/ovpn-kit/common.js 2>/dev/null\n"
            "sh /etc/uci-defaults/99-luci-app-ovpn-kit 2>/dev/null || true\n"
            "rm -f /etc/uci-defaults/99-luci-app-ovpn-kit\n"
            "# /etc/config/ovpn-kit 是 conffile，老用户升级时 opkg 会保留旧文件，\n"
            "# 包里新增的字段进不来，界面就会显示「未配置仓库」。\n"
            "# 这里补上 update_repo：它是纯新增项，不存在覆盖用户意图的问题。\n"
            "if command -v uci >/dev/null 2>&1; then\n"
            "  _okv_repo=$(uci -q get ovpn-kit.main.update_repo 2>/dev/null)\n"
            "  if [ -z \"$_okv_repo\" ]; then\n"
            "    uci -q set ovpn-kit.main.update_repo='2485888685/ovpn-kit'\n"
            "    uci -q commit ovpn-kit\n"
            "  fi\n"
            "fi\n"
            "/etc/init.d/rpcd restart >/dev/null 2>&1 || true\n"
            "rm -f /tmp/luci-indexcache* 2>/dev/null || true\n"
            "exit 0\n"
        )

    with open(os.path.join(ctrl_dir, "prerm"), "w", encoding="utf-8", newline="\n") as f:
        f.write(
            "#!/bin/sh\n"
            "rm -f /tmp/luci-indexcache* 2>/dev/null || true\n"
            "exit 0\n"
        )

    os.chmod(os.path.join(ctrl_dir, "postinst"), 0o755)
    os.chmod(os.path.join(ctrl_dir, "prerm"), 0o755)

    control_gz = tar_gz(ctrl_dir)
    data_gz = tar_gz(src)

    # 构建期自检：opkg 的 tar 解析器只认 ustar，任何扩展头都会让安装直接失败
    assert_clean("control.tar.gz", control_gz)
    assert_clean("data.tar.gz", data_gz)
    # 行尾自检：CRLF 会让 opkg 字段解析出错、shell 脚本失效
    assert_no_cr("control.tar.gz", control_gz)
    assert_no_cr("data.tar.gz", data_gz)
    # 权限自检：control 脚本与 init.d 服务缺 x 位都会被拒绝执行
    assert_exec_modes("control.tar.gz", control_gz)
    assert_exec_modes("data.tar.gz", data_gz)

    blob = build_ipk(b"2.0\n", data_gz, control_gz)

    # 外层容器也校验一遍
    outer_bad = scan_bad_headers(gzip.decompress(blob))
    if outer_bad:
        print(f"  自检失败：外层 tar 含 {len(outer_bad)} 个扩展头")
        sys.exit(1)

    with open(out_path, "wb") as f:
        f.write(blob)

    shutil.rmtree(work, ignore_errors=True)

    print(f"  已生成 {os.path.basename(out_path)}  ({len(blob) / 1024:.1f} KB, 归档内 {size_kb} KB)")


if __name__ == "__main__":
    main()
