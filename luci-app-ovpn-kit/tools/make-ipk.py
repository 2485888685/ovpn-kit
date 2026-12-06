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

EXEC_SUFFIX = (".sh", "/postinst", "/prerm", "ovpn-kit.sh")


def norm(info: tarfile.TarInfo) -> tarfile.TarInfo:
    """统一归档内文件属主与权限，避免 Windows 上打包丢失可执行位。"""
    info.uid = 0
    info.gid = 0
    info.uname = "root"
    info.gname = "root"

    if info.isdir():
        info.mode = 0o755
    elif info.name.endswith(EXEC_SUFFIX) or "/init.d/" in info.name:
        # init.d 下的服务脚本文件名不带 .sh，必须单独放行，否则 procd 拉不起来
        info.mode = 0o755
    else:
        info.mode = 0o644
    return info


def tar_gz(src_dir: str) -> bytes:
    """
    把一个目录打成 ./ 开头的 tar.gz。

    必须用 USTAR 格式：Python 默认的 PAX 会为每个成员额外写一个
    @PaxHeader（typeflag 'x'），opkg 的 tar 解析器不认，直接报
    "get_header_tar: Unknown typeflag: 0x78"。
    """
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz", format=tarfile.USTAR_FORMAT) as tf:
        for name in sorted(os.listdir(src_dir)):
            path = os.path.join(src_dir, name)
            tf.add(path, arcname="./" + name, recursive=True, filter=norm)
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


def main():
    if len(sys.argv) != 6:
        print("用法: make-ipk.py <文件树目录> <输出.ipk> <版本> <包名> <依赖>")
        sys.exit(1)

    src, out_path, version, pkg_name, depends = sys.argv[1:6]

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

    control_gz = tar_gz(ctrl_dir)
    data_gz = tar_gz(src)

    # 构建期自检：opkg 的 tar 解析器只认 ustar，任何扩展头都会让安装直接失败
    assert_clean("control.tar.gz", control_gz)
    assert_clean("data.tar.gz", data_gz)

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
