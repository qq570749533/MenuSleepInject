#!/bin/sh
# 免 brew / 免 dpkg-deb：从 theos staging 用 tar(xz) + 手写 ar 组装 deb。
# 供 macos-15-intel 入口使用（那边 brew 装 dpkg/ldid 太慢），参考 CCDataRateMerge。
# 环境变量：STAGE=staging 目录（默认 .theos/_）；DEB_SUFFIX=deb 文件名后缀（可选，如 -xz）。
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

STAGE=${STAGE:-.theos/_}
[ -d "$STAGE" ] || { echo "缺少 ${STAGE}，先 make all/stage"; exit 1; }

# control 来源：根目录 control 优先，其次 layout/DEBIAN/control，最后 staging 内的
if [ -f control ]; then
    CONTROL_SRC=control
elif [ -f layout/DEBIAN/control ]; then
    CONTROL_SRC=layout/DEBIAN/control
elif [ -f "$STAGE/DEBIAN/control" ]; then
    CONTROL_SRC="$STAGE/DEBIAN/control"
else
    echo "找不到 control 文件"; exit 1
fi

PACKAGE=$(awk '/^Package:/{print $2; exit}' "$CONTROL_SRC")
VERSION=$(awk '/^Version:/{print $2; exit}' "$CONTROL_SRC")
ARCH=$(awk '/^Architecture:/{print $2; exit}' "$CONTROL_SRC")
[ -n "$ARCH" ] || ARCH=iphoneos-arm64e
PKG="${PACKAGE}_${VERSION}_${ARCH}${DEB_SUFFIX:-}.deb"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/root" "$WORK/pkg"
cp -R "$STAGE/." "$WORK/root/"

# 摊平 var/jb 前缀（rootless staging 带前缀；本仓默认 scheme 无前缀，此步无副作用）
if [ -d "$WORK/root/var/jb" ]; then
    (cd "$WORK/root/var/jb" && find . -mindepth 1 -maxdepth 1 -exec cp -R {} "$WORK/root/" \;)
    rm -rf "$WORK/root/var"
fi

# control：保留源码 control 原文（含 Architecture），仅刷新 Installed-Size
mkdir -p "$WORK/root/DEBIAN"
cp "$CONTROL_SRC" "$WORK/root/DEBIAN/control"
sed -e '/^Installed-Size:/d' "$WORK/root/DEBIAN/control" > "$WORK/root/DEBIAN/control.new"
mv "$WORK/root/DEBIAN/control.new" "$WORK/root/DEBIAN/control"
grep -q '^Architecture:' "$WORK/root/DEBIAN/control" || printf 'Architecture: %s\n' "$ARCH" >> "$WORK/root/DEBIAN/control"
printf 'Installed-Size: %s\n' "$(du -sk "$WORK/root" | cut -f1)" >> "$WORK/root/DEBIAN/control"
chmod 0755 "$WORK/root/DEBIAN"
chmod 0644 "$WORK/root/DEBIAN/control"

# ad-hoc 重签 dylib（系统 codesign，sha256，替代 ldid）
find "$WORK/root" -name '*.dylib' -type f | while read -r f; do
    codesign -f -s - --digest-algorithm sha256 -i "$(basename "$f")" "$f"
done

if tar --version 2>/dev/null | grep -q 'GNU tar'; then
    TAR_OWN="--owner=0 --group=0"
else
    TAR_OWN="--uid 0 --gid 0"
fi
printf '2.0\n' > "$WORK/pkg/debian-binary"
# control.tar.xz：DEBIAN 下全部文件（control 及可能存在的维护脚本）
(cd "$WORK/root/DEBIAN" && set -- && for e in $(ls -A); do set -- "$@" "./$e"; done \
    && COPYFILE_DISABLE=1 tar $TAR_OWN --format=ustar -cJf "$WORK/pkg/control.tar.xz" "$@")
# data.tar.xz：除 DEBIAN 外的全部顶层目录（Library 等），xz 压缩替代 dpkg-deb -Zxz/-Zzstd
(cd "$WORK/root" && set -- && for e in $(ls -A); do [ "$e" = DEBIAN ] || set -- "$@" "./$e"; done \
    && [ $# -gt 0 ] && COPYFILE_DISABLE=1 tar $TAR_OWN --format=ustar -cJf "$WORK/pkg/data.tar.xz" "$@")

mkdir -p packages
rm -f "packages/$PKG"
# 手写 ar 归档：macOS 的 ar 会写 BSD 扩展名，dpkg 不认
python3 - "$ROOT/packages/$PKG" "$WORK/pkg/debian-binary" "$WORK/pkg/control.tar.xz" "$WORK/pkg/data.tar.xz" <<'PY_AR'
import sys, os
out, members = sys.argv[1], sys.argv[2:]
with open(out, 'wb') as fp:
    fp.write(b'!<arch>\n')
    for path in members:
        data = open(path, 'rb').read()
        name = os.path.basename(path)
        header = ('%-16s%-12d%-6d%-6d%-8s%-10d`\n' % (name, 0, 0, 0, '100644', len(data))).encode()
        assert len(header) == 60, header
        fp.write(header)
        fp.write(data)
        if len(data) % 2:
            fp.write(b'\n')
PY_AR
echo "已生成 packages/$PKG"
ls -la packages/
