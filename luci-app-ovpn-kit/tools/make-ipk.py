#!/usr/bin/env python3
"""
make-ipk.py —— 不依赖 OpenWrt SDK，直接构造 opkg 可安装的 .ipk

ipk 本质是 ar 归档，内含：
  debian-binary   内容为 "2.0\n"
  control.tar.gz  ./control ./postinst ./prerm ./conffiles
  data.tar.gz     以 ./ 开头的实际文件树

因为 luci-app-* 都是 PKGARCH=all 的纯文件包，所以无需交叉编译。
"""

import gzip
import io
import os
import shutil
import sys
import tarfile
import tempfile
import time

EXEC_SUFFIX = (".sh", "/postinst", "/prerm", "ovpn-kit.sh")


def norm(info: tarfile.TarInfo) -> tarfile.TarInfo:
    """统一归档内文件属主与权限，避免 Windows 上打包丢失可执行位。"""
    info.uid = 0
    info.gid = 0
    info.uname = "root"
    info.gname = "root"

    if info.isdir():
        info.mode = 0o755
    elif info.name.endswith(EXEC_SUFFIX):
        info.mode = 0o755
    else:
        info.mode = 0o644
    return info


def tar_gz(src_dir: str) -> bytes:
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as tf:
        for name in sorted(os.listdir(src_dir)):
            path = os.path.join(src_dir, name)
            tf.add(path, arcname="./" + name, recursive=True, filter=norm)
    return buf.getvalue()


def ar_archive(members) -> bytes:
    out = io.BytesIO()
    out.write(b"!<arch>\n")
    for name, data in members:
        field = (name + "/")[:16].ljust(16)
        header = (
            f"{field}"
            f"{int(time.time()):<12}"
            f"{'0':<6}{'0':<6}"
            f"{'100644':<8}"
            f"{len(data):<10}"
            "`\n"
        )
        out.write(header.encode("ascii"))
        out.write(data)
        if len(data) % 2:
            out.write(b"\n")
    return out.getvalue()


def main():
    if len(sys.argv) != 6:
        print("用法: make-ipk.py <文件树目录> <输出.ipk> <版本> <包名> <依赖>")
        sys.exit(1)

    src, out_path, version, pkg_name, depends = sys.argv[1:6]

    # 临时目录放在系统 temp，避免污染 dist/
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
Version: {version}-1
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

    with open(os.path.join(ctrl_dir, "control"), "w", encoding="utf-8") as f:
        f.write(control)

    with open(os.path.join(ctrl_dir, "conffiles"), "w", encoding="utf-8") as f:
        f.write("/etc/config/ovpn-kit\n")

    with open(os.path.join(ctrl_dir, "postinst"), "w", encoding="utf-8") as f:
        f.write(
            "#!/bin/sh\n"
            '[ -n "${IPKG_INSTROOT}" ] && exit 0\n'
            "sh /etc/uci-defaults/99-luci-app-ovpn-kit 2>/dev/null || true\n"
            "rm -f /etc/uci-defaults/99-luci-app-ovpn-kit\n"
            "/etc/init.d/rpcd restart >/dev/null 2>&1 || true\n"
            "rm -f /tmp/luci-indexcache* 2>/dev/null || true\n"
            "exit 0\n"
        )

    with open(os.path.join(ctrl_dir, "prerm"), "w", encoding="utf-8") as f:
        f.write(
            "#!/bin/sh\n"
            "rm -f /tmp/luci-indexcache* 2>/dev/null || true\n"
            "exit 0\n"
        )

    os.chmod(os.path.join(ctrl_dir, "postinst"), 0o755)
    os.chmod(os.path.join(ctrl_dir, "prerm"), 0o755)

    ctrl_tar = tar_gz(ctrl_dir)
    data_tar = tar_gz(src)

    blob = ar_archive([
        ("debian-binary", b"2.0\n"),
        ("control.tar.gz", ctrl_tar),
        ("data.tar.gz", data_tar),
    ])

    with open(out_path, "wb") as f:
        f.write(blob)

    shutil.rmtree(work, ignore_errors=True)

    print(f"  已生成 {os.path.basename(out_path)}  ({len(blob) / 1024:.1f} KB, 归档内 {size_kb} KB)")


if __name__ == "__main__":
    main()
