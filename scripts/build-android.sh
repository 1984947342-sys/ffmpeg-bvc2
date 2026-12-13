#!/bin/sh
# 构建「jellyfin-ffmpeg + bytevc2」Android arm64 (arm64-v8a) 可执行文件。
#
# 用法: build-android.sh <源目录> <输出目录>
#
# 环境变量:
#   ANDROID_NDK_LATEST_HOME   GitHub ubuntu-latest runner 自带
#   API                       目标 Android API level（默认 24 = Android 7.0）
set -eu

SRC="${1:?用法: build-android.sh <源目录> <输出目录>}"
DEST="${2:?用法: build-android.sh <源目录> <输出目录>}"
API="${API:-24}"

# NDK 路径探测
if [ -z "${ANDROID_NDK_LATEST_HOME:-}" ]; then
    for c in "${ANDROID_NDK_HOME:-}" "${ANDROID_NDK:-}" \
             "$ANDROID_SDK_ROOT/ndk-bundle" "$ANDROID_HOME/ndk-bundle"; do
        [ -n "$c" ] && [ -d "$c" ] && { ANDROID_NDK_LATEST_HOME="$c"; break; }
    done
fi
[ -n "${ANDROID_NDK_LATEST_HOME:-}" ] || {
    echo "错误: 找不到 Android NDK" >&2
    exit 1
}

TOOLCHAIN="$ANDROID_NDK_LATEST_HOME/toolchains/llvm/prebuilt/linux-x86_64"
[ -d "$TOOLCHAIN" ] || {
    echo "错误: NDK toolchain 不存在: $TOOLCHAIN" >&2
    ls -la "$ANDROID_NDK_LATEST_HOME" >&2 || true
    exit 1
}

# NDK 的 aarch64-linux-androidNN-clang 是 shell 包装脚本，内部用 $(dirname $0)
# 找同目录的 clang，软链到别处就会失效。所以直接调用真正的 bin/clang。
REAL_CLANG="$TOOLCHAIN/bin/clang"
REAL_CLANGXX="$TOOLCHAIN/bin/clang++"
SYSROOT="$TOOLCHAIN/sysroot"
TARGET="aarch64-linux-android$API"

for f in "$REAL_CLANG" "$REAL_CLANGXX"; do
    [ -x "$f" ] || { echo "错误: 找不到 $f" >&2; ls "$TOOLCHAIN/bin" | head -30 >&2; exit 1; }
done
[ -d "$SYSROOT" ] || { echo "错误: 找不到 sysroot $SYSROOT" >&2; exit 1; }

echo "NDK    : $ANDROID_NDK_LATEST_HOME"
echo "clang  : $REAL_CLANG"
echo "target : $TARGET"
echo "sysroot: $SYSROOT"

# ── 造 x264 / ffmpeg 需要的交叉编译前缀 ──
# x264 的 configure 会拼 "${cross_prefix}${host}-gcc" 以及
# "${cross_prefix}${host}-strings"、"-ar"、"-ranlib" 等等，
# 所以 shim 目录里必须把整套工具都备齐。这里自动扫描 NDK 的 llvm-* 工具，
# 逐个建 aarch64-linux-android-XXX 的链接，避免再一个个漏。
SHIM="$DEST-toolchain-shim"
mkdir -p "$SHIM"

# 编译器用 wrapper 脚本（保留 --target/--sysroot）
make_wrapper() {
    _path="$1"
    _real="$2"
    cat > "$_path" <<WRAPEOF
#!/bin/sh
exec "$_real" --target=$TARGET --sysroot=$SYSROOT "\$@"
WRAPEOF
    chmod +x "$_path"
}

make_wrapper "$SHIM/aarch64-linux-android-gcc"   "$REAL_CLANG"
make_wrapper "$SHIM/aarch64-linux-android-g++"   "$REAL_CLANGXX"
make_wrapper "$SHIM/aarch64-linux-android-clang" "$REAL_CLANG"

# binutils 全是真 ELF，直接软链；自动覆盖 NDK 里所有 llvm-<tool>
for f in "$TOOLCHAIN"/bin/llvm-*; do
    [ -e "$f" ] || continue
    name="$(basename "$f")"
    tool="${name#llvm-}"
    ln -sf "$f" "$SHIM/aarch64-linux-android-$tool" 2>/dev/null || true
done

# 显式兜底几个 configure 常用的（防止 NDK 某些版本命名不同）
for tool in strings ar ranlib strip nm objcopy readelf size ld addr2line as; do
    if [ ! -e "$SHIM/aarch64-linux-android-$tool" ]; then
        if [ -x "$TOOLCHAIN/bin/llvm-$tool" ]; then
            ln -sf "$TOOLCHAIN/bin/llvm-$tool" "$SHIM/aarch64-linux-android-$tool"
        elif [ -x "$TOOLCHAIN/bin/$tool" ]; then
            ln -sf "$TOOLCHAIN/bin/$tool" "$SHIM/aarch64-linux-android-$tool"
        fi
    fi
done

echo "=== shim 内容 ==="
ls -la "$SHIM"
echo "=== gcc wrapper 内容 ==="
cat "$SHIM/aarch64-linux-android-gcc"

# 关键工具存在性断言
for tool in gcc strings ar ranlib strip nm; do
    [ -e "$SHIM/aarch64-linux-android-$tool" ] || {
        echo "错误: shim 缺少 $tool" >&2
        exit 1
    }
done
echo "shim 工具齐全"

# 验证编译器可用
PROBE_C="/tmp/probe_$$.c"
PROBE_ERR="/tmp/probe_err_$$"
PROBE_BIN="/tmp/probe_$$"
printf 'int main(void){return 0;}\n' > "$PROBE_C"
if "$SHIM/aarch64-linux-android-gcc" "$PROBE_C" -o "$PROBE_BIN" 2>"$PROBE_ERR"; then
    echo "shim 编译器: 可用"
    file "$PROBE_BIN" || true
else
    echo "错误: shim 编译器不可用:" >&2
    cat "$PROBE_ERR" >&2
    exit 1
fi
rm -f "$PROBE_C" "$PROBE_ERR" "$PROBE_BIN" || true

# ── 1. 交叉编译 libx264（静态、arm64）──
X264_PREFIX="$DEST-x264"
if [ ! -f "$X264_PREFIX/lib/libx264.a" ]; then
    echo "==> 编译 libx264 (arm64)"
    X264_SRC="$(dirname "$SRC")/x264"
    if [ ! -d "$X264_SRC" ]; then
        git clone --depth 1 https://code.videolan.org/videolan/x264.git "$X264_SRC"
    fi
    (
        cd "$X264_SRC"
        ./configure \
            --host=aarch64-linux-android \
            --cross-prefix="$SHIM/aarch64-linux-android-" \
            --prefix="$X264_PREFIX" \
            --enable-static \
            --disable-cli \
            --disable-opencl \
            --disable-asm \
            --extra-cflags="-target $TARGET --sysroot=$SYSROOT -O2 -fPIC" \
            --extra-ldflags="-target $TARGET --sysroot=$SYSROOT"
        make -j"$(nproc)"
        make install
    )
else
    echo "==> libx264 已存在，跳过"
fi

[ -f "$X264_PREFIX/lib/libx264.a" ] || {
    echo "错误: libx264 交叉编译失败" >&2
    exit 1
}
echo "libx264 产物检查:"
file "$X264_PREFIX/lib/libx264.a" || true

# ── 2. 配置并编译 ffmpeg ──
cd "$SRC"
chmod +x ./configure 2>/dev/null || true

# ffmpeg 的 --enable-libx264 走 pkg-config 探测，
# 必须让 pkg-config 能找到我们刚装的 x264.pc。
export PKG_CONFIG_PATH="$X264_PREFIX/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
# 交叉编译时 pkg-config 不能去宿主机默认路径瞎找
export PKG_CONFIG_LIBDIR="$X264_PREFIX/lib/pkgconfig"

echo "=== x264.pc 内容 ==="
cat "$X264_PREFIX/lib/pkgconfig/x264.pc" || true
echo "=== pkg-config 探测 ==="
pkg-config --exists x264 && echo "pkg-config 找到 x264: $(pkg-config --modversion x264)" \
    || echo "警告: pkg-config 仍未找到 x264，将依赖 --extra-cflags/--extra-ldflags"

# 加固: 若 pkg-config 仍探测不到（常见于 x264.pc 的 prefix 是安装时的临时路径、
# 或 Libs.private 缺项），直接重写一份限定到我们这个 prefix 的 .pc。
if ! pkg-config --exists x264 2>/dev/null; then
    echo "==> 重写 x264.pc 以匹配当前 prefix"
    cat > "$X264_PREFIX/lib/pkgconfig/x264.pc" <<PCEOF
prefix=$X264_PREFIX
exec_prefix=\${prefix}
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: x264
Description: H.264 (MPEG4 AVC) encoder library
Version: 164
Libs: -L\${libdir} -lx264
Libs.private: -lm -ldl
Cflags: -I\${includedir}
PCEOF
    pkg-config --exists x264 && echo "重写后 pkg-config 找到 x264: $(pkg-config --modversion x264)" \
        || { echo "错误: pkg-config 仍找不到 x264" >&2; exit 1; }
fi

./configure \
    --prefix="$DEST" \
    --extra-version=bvc2-android \
    --target-os=android \
    --arch=aarch64 \
    --cpu=armv8-a \
    --enable-cross-compile \
    --cc="$SHIM/aarch64-linux-android-gcc" \
    --cxx="$SHIM/aarch64-linux-android-g++" \
    --strip="$SHIM/aarch64-linux-android-strip" \
    --sysroot="$SYSROOT" \
    --pkg-config-flags=--static \
    --extra-cflags="-O2 -fPIC -I$X264_PREFIX/include" \
    --extra-ldflags="-L$X264_PREFIX/lib" \
    --extra-libs="-lm" \
    --enable-static \
    --disable-shared \
    --disable-doc \
    --disable-debug \
    --enable-gpl \
    --enable-version3 \
    --enable-libx264 \
    --enable-pic \
    --enable-small \
    --disable-ffplay \
    --disable-network \
    --disable-autodetect \
    --disable-iconv \
    --disable-sdl2 \
    --disable-zlib \
    --disable-bzlib \
    --disable-lzma \
    --disable-xlib \
    --disable-libxcb \
    --enable-decoder=bvc2,vvc,h264,hevc,aac,mp3,flac,ac3,eac3,opus,vorbis,pcm_s16le,pcm_s16be,pcm_f32le \
    --enable-encoder=libx264,aac \
    --enable-parser=h264,hevc,vvc,aac \
    --enable-demuxer=mov,matroska,mpegts,mp3,wav,flac,ogg \
    --enable-muxer=mp4,matroska,mpegts,null,mp3,wav \
    --enable-protocol=file,pipe \
    --enable-bsf=h264_mp4toannexb,hevc_mp4toannexb,vvc_mp4toannexb,aac_adtstoasc,h264_metadata,hevc_metadata \
    --enable-filter=scale,format,aresample,atrim,trim,crop,transpose,null,fps,setpts \
    --enable-swscale \
    --enable-swresample \
    --enable-avfilter

echo "=== bvc2 开关 ==="
grep -E 'CONFIG_(BVC2_DECODER|CBS_BVC2)\b' ffbuild/config.mak | sort -u || true

if ! grep -q 'CONFIG_BVC2_DECODER=yes' ffbuild/config.mak; then
    echo "错误: CONFIG_BVC2_DECODER 没有启用" >&2
    exit 1
fi

make -j"$(nproc)"
make install

# ── 3. 产物自检 ──
# Android aarch64 二进制在 x86_64 runner 上无法执行，只能静态检查
echo "=== 产物检查 ==="
BIN="$DEST/bin/ffmpeg"
[ -f "$BIN" ] || { echo "错误: 没有生成 $BIN" >&2; exit 1; }

file "$BIN" 2>/dev/null || true
"$SHIM/aarch64-linux-android-readelf" -h "$BIN" 2>/dev/null | grep -E 'Machine|Class' || true

if "$SHIM/aarch64-linux-android-strings" "$BIN" | grep -qx 'bvc2'; then
    echo "bvc2 解码器: 已内置"
else
    echo "错误: 二进制里找不到 bvc2" >&2
    exit 1
fi

if "$SHIM/aarch64-linux-android-strings" "$BIN" | grep -qx 'libx264'; then
    echo "libx264 编码器: 已内置"
else
    echo "警告: 找不到 libx264，只能解码不能转码" >&2
fi

echo "=== 完成 ==="
ls -lh "$BIN"