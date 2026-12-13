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

# runner 上 NDK 路径变量名有几种可能，逐个探测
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

CC_BIN="$TOOLCHAIN/bin/aarch64-linux-android${API}-clang"
CXX_BIN="$TOOLCHAIN/bin/aarch64-linux-android${API}-clang++"
[ -x "$CC_BIN" ] || {
    echo "错误: 找不到编译器 $CC_BIN" >&2
    ls "$TOOLCHAIN/bin" | grep -E 'aarch64.*clang$' | head -20 >&2 || true
    exit 1
}

echo "NDK: $ANDROID_NDK_LATEST_HOME"
echo "CC : $CC_BIN"
echo "API: $API"

# ── 1. 交叉编译 libx264（静态、arm64）──
# 没有 x264 只能解码不能编码，无法转码成通用 mp4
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
            --cross-prefix="$TOOLCHAIN/bin/llvm-" \
            --prefix="$X264_PREFIX" \
            --enable-static \
            --disable-shared \
            --disable-cli \
            --disable-opencl \
            --disable-asm \
            --extra-cflags="-target aarch64-linux-android$API -O2 -fPIC" \
            --extra-ldflags="-target aarch64-linux-android$API"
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
    --cc="$CC_BIN" \
    --cxx="$CXX_BIN" \
    --strip="$TOOLCHAIN/bin/llvm-strip" \
    --sysroot="$TOOLCHAIN/sysroot" \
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
# 注意: Android aarch64 二进制在 x86_64 runner 上无法执行，
# 所以只能用静态检查，不能跑 ./ffmpeg -decoders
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