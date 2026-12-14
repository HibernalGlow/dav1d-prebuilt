#!/usr/bin/env bash
# 从官方 dav1d 源码交叉编译 Android arm64 静态库，产出可直接解压到
# third_party/android_sysroot/ 的 tarball + manifest.json + SHA256。
#
# 设计要点：
#   - 不维护 dav1d fork：固定 tag 拉官方源码，构建时不改一行源码。
#   - 可重定位：meson 写出的 .pc 里 prefix 是构建机绝对路径，下载方用不了，
#     这里统一改成 ${pcfiledir}/../.. （.pc 在 <prefix>/lib/pkgconfig 下，
#     上溯两级就是 <prefix>），解压到任意仓库路径后 pkg-config 都能用。
#   - libpthread.so：bionic 把 pthread 并进了 libc，而 dav1d.pc 带 -pthread，
#     rustc 翻成 -lpthread 会让 ld.lld 报找不到库；放一个 INPUT(-lc) 链接脚本。
set -euo pipefail

# ---- 固定版本（由 workflow 注入；默认值与本仓 CI 对齐，便于本地复现）----
DAV1D_TAG="${DAV1D_TAG:-1.5.0}"
NDK_VERSION="${NDK_VERSION:-29.0.14206865}"
API="${API:-21}"
TRIPLE=aarch64-linux-android
ABI=arm64-v8a

repo_root="$(cd "$(dirname "$0")" && pwd)"
ANDROID_HOME="${ANDROID_HOME:-$HOME/Android/Sdk}"
NDK="$ANDROID_HOME/ndk/$NDK_VERSION"

# NDK 的 host tag 在不同 runner 上不同（linux-x86_64 / darwin-x86_64 / darwin-arm64）。
shopt -s nullglob
for bin in "$NDK"/toolchains/llvm/prebuilt/*/bin; do
  [[ -x "$bin/llvm-ar" ]] && break
done
[[ -n "${bin:-}" && -x "$bin/llvm-ar" ]] || {
  echo "找不到 NDK $NDK_VERSION 的 LLVM 工具链（期望 $NDK/toolchains/llvm/prebuilt/*/bin）" >&2
  exit 1
}

command -v meson >/dev/null || { echo "需要 meson" >&2; exit 1; }
command -v ninja >/dev/null || { echo "需要 ninja" >&2; exit 1; }
command -v nasm  >/dev/null || { echo "需要 nasm" >&2; exit 1; }

work="$repo_root/.build"
src="$work/dav1d-src"
stage="$work/stage/$TRIPLE"
out="$repo_root/out"
rm -rf "$work" "$out"
mkdir -p "$work" "$stage" "$out"

# ---- 1. 拉官方源码（固定 tag，不改源码）----
git clone --depth 1 --branch "$DAV1D_TAG" https://code.videolan.org/videolan/dav1d.git "$src"
DAV1D_COMMIT="$(git -C "$src" rev-parse HEAD)"

# ---- 2. meson 交叉编译 ----
cat > "$work/cross.ini" <<EOF
[binaries]
c = '$bin/${TRIPLE}${API}-clang'
cpp = '$bin/${TRIPLE}${API}-clang++'
ar = '$bin/llvm-ar'
strip = '$bin/llvm-strip'
ranlib = '$bin/llvm-ranlib'
pkgconfig = 'pkg-config'

[properties]
sys_root = '$bin/../sysroot'
needs_exe_wrapper = true

[host_machine]
system = 'android'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'
EOF

meson setup "$src/build-cross" "$src" \
  --cross-file "$work/cross.ini" \
  --prefix "/__dav1d_prebuilt_root__" \
  --libdir lib \
  --default-library=static \
  -Denable_tests=false -Denable_examples=false -Denable_tools=false \
  -Dbitdepths="['8', '16']"
ninja -C "$src/build-cross"
# 用 ninja install（与 Venire/Rossi 现有 build_dav1d_android.sh 及 CI 同一写法）。
# DESTDIR 把前缀 /__dav1d_prebuilt_root__ 重定向到 stage 下。
# 不重定向输出：CI 上若 install 失败要能看到真实报错，而不是裸 exit code。
DESTDIR="$stage" ninja -C "$src/build-cross" install

# DESTDIR 安装后真实前缀是 $stage/__dav1d_prebuilt_root__，把它摊平到 $stage。
root="$stage/__dav1d_prebuilt_root__"
[[ -d "$root/lib" && -d "$root/include" ]] || {
  echo "meson 安装产物结构异常：找不到 $root/{lib,include}" >&2
  find "$stage" -maxdepth 3 -type d >&2
  exit 1
}
mv "$root/lib" "$root/include" "$stage/"
# 移走 lib/include 后 root 只剩空壳，删掉避免打进 tarball。
rmdir "$root" 2>/dev/null || true

# ---- 3. .pc 改成可重定位前缀 ----
pc="$stage/lib/pkgconfig/dav1d.pc"
[[ -f "$pc" ]] || { echo "缺少 $pc" >&2; exit 1; }
sed -i.bak 's|^prefix=.*|prefix=${pcfiledir}/../..|' "$pc"
rm -f "$pc.bak"
grep -q '^prefix=${pcfiledir}/../..$' "$pc" || {
  echo ".pc prefix 改写失败" >&2; exit 1;
}

# ---- 4. libpthread.so 转发脚本 ----
printf 'INPUT(-lc)\n' > "$stage/lib/libpthread.so"

# ---- 5. 架构校验（必须真是 AArch64，不能让宿主架构蒙混过关）----
FIRST="$(find "$stage/lib" -name '*.a' -o -name '*.o' | head -1)"
# 先落盘再解析：awk 里用 exit + set -o pipefail 会让上游 llvm-readelf 吃 SIGPIPE，
# 在非 0 管道退出码 + set -e 下脚本会在此静默退出（实测裸 exit 74），难以定位。
"$bin/llvm-readelf" -h "$FIRST" > "$work/readelf.txt" 2>/dev/null
MACHINE="$(awk -F: '/Machine:/{gsub(/^[ \t]+/,"",$2); print $2; exit}' "$work/readelf.txt")"
case "$(printf '%s' "$MACHINE" | tr '[:upper:]' '[:lower:]')" in
  *aarch64*) ;;
  *) echo "libdav1d.a 架构是 '$MACHINE'，不是 AArch64" >&2; exit 1 ;;
esac

# ---- 6. 打包 + 校验和 + manifest ----
# stage 已经是 $work/stage/$TRIPLE/{lib,include}，以 $TRIPLE 为顶层打进去，
# 下载方解压到 third_party/android_sysroot/ 就得到正确路径。
# 产物名固定 dav1d-android-arm64.tar.gz，与 release.yml 和 Venire 下载端一致。
TARBALL="dav1d-android-arm64.tar.gz"
tar -czf "$out/$TARBALL" -C "$work/stage" "$TRIPLE"

# Linux runner 用 sha256sum，macOS 本地复现用 shasum -a 256，两者兼容。
if command -v sha256sum >/dev/null 2>&1; then
  SHA256="$(sha256sum "$out/$TARBALL" | awk '{print $1}')"
else
  SHA256="$(shasum -a 256 "$out/$TARBALL" | awk '{print $1}')"
fi
printf '%s  %s\n' "$SHA256" "$TARBALL" > "$out/$TARBALL.sha256"

cat > "$out/manifest.json" <<EOF
{
  "schema": 1,
  "dav1d": {
    "tag": "$DAV1D_TAG",
    "commit": "$DAV1D_COMMIT",
    "source": "https://code.videolan.org/videolan/dav1d.git",
    "license": "BSD-2-Clause"
  },
  "toolchain": {
    "ndk_version": "$NDK_VERSION",
    "api": $API,
    "rust_target": "$TRIPLE",
    "abi": "$ABI",
    "machine": "$MACHINE"
  },
  "artifacts": [
    {
      "file": "$TARBALL",
      "sha256": "$SHA256",
      "layout": "$TRIPLE/{lib,include}",
      "extract_to": "third_party/android_sysroot/"
    }
  ]
}
EOF

echo "✅ 产物："
ls -lh "$out"
echo "✅ dav1d $DAV1D_TAG @ $DAV1D_COMMIT / NDK $NDK_VERSION / $MACHINE"
