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

# NDK 的 "编译器" 分两层:
#   bin/aarch64-linux-android24-clang  是 shell 包装脚本
#   bin/clang                          才是真正的 clang driver
# 包装脚本内部通过 $(dirname $0) 去找同目录的 clang，所以：
#   一旦把它软链到别处，$0 变了，它就找不到 clang（实测失败）。
# 解决方式: 直接调用真正的 bin/clang 并显式给 --target + --sysroot。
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

# ── 造 x264 需要的交叉编译前缀（用 wrapper 脚本，不用软链）──
# x264 的 configure 只会拼 "${cross_prefix}${host}-gcc"，
# 并且习惯性调用 ${CC}（通过 cross_prefix 得到）。
# 这里生成真正的 sh 包装脚本，显式带 --target/--sysroot，避免 $0 解析问题。
SHIM="$DEST-toolchain-shim"
mkdir -p "$SHIM"

make_wrapper() {
    _path="$1"; _real="$2"; shift 2
    cat > "$_path" <<WRAPEOF
#!/bin/sh
exec "$_real" --target=$TARGET --sysroot=$SYSROOT "\$@"
WRAPEOF
    chmod +x "$_path"
}

make_wrapper "$SHIM/aarch64-linux-android-gcc"   "$REAL_CLANG"
make_wrapper "$SHIM/aarch64-linux-android-g++"   "$REAL_CLANGXX"
make_wrapper "$SHIM/aarch64-linux-android-clang" "$REAL_CLANG"

# 其余 binutils 是真正的 ELF，可以直接软链
for t in ar ranlib strip nm objcopy; do
    ln -sf "$TOOLCHAIN/bin/llvm-$t" "$SHIM/aarch64-linux-android-$t"
done

echo "=== shim 内容 ==="
ls -la "$SHIM"
echo "=== gcc wrapper 内容 ==="
cat "$SHIM/aarch64-linux-android-gcc"

# 验证 wrapper 编译器可用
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
        # x264 交叉编译要点:
        #   --cross-prefix 指向 wrapper 目录（拼出 aarch64-linux-android-gcc）
        #   --host          目标三元组
        #   --extra-cflags  再兜一层 -target/--sysroot（wrapper 已带，双保险）
        #   不传 --disable-shared（x264 无此选项）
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

./configure \
    --prefix="$DEST" \
    --extra-version=bvc2-android \
    --target-os=android \
    --arch=aarch64 \
    --cpu=armv8-a \
    --enable-cross-compile \
    --cc="$SHIM/aarch64-linux-android-gcc" \
    --cxx="$SHIM/aarch64-linux-android-g++" \
    --strip="$TOOLCHAIN/bin/llvm-strip" \
    --sysroot="$SYSROOT" \
    --extra-cflags="-O2 -fPIC -I$X264_PREFIX/include" \
    --extra-ldflags="-L$X264_PREFIX/lib" \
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
"$TOOLCHAIN/bin/llvm-readelf" -h "$BIN" 2>/dev/null | grep -E 'Machine|Class' || true

if strings "$BIN" | grep -qx 'bvc2'; then
    echo "bvc2 解码器: 已内置"
else
    echo "错误: 二进制里找不到 bvc2" >&2
    exit 1
fi

if strings "$BIN" | grep -qx 'libx264'; then
    echo "libx264 编码器: 已内置"
else
    echo "警告: 找不到 libx264，只能解码不能转码" >&2
fi

echo "=== 完成 ==="
ls -lh "$BIN"