#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# 交叉编译内置纯 Rust 远控引擎 `shun-desktop-core`（Apache-2.0）为 Android arm64-v8a 动态库，
# 并强制启用 16 KiB 内存页对齐（`-Wl,-z,max-page-size=16384`，ADR-16 §5.2）。
#
# 用法（在 shun/ 仓库根目录先 source ../.toolchain/env.sh）：
#   ./android/build-desktop-core.sh
#
# 可选环境变量：
#   SHUN_DESKTOP_CORE_MANIFEST  指向 shun-desktop-core/Cargo.toml（默认 ../../../xshun/crates/shun-desktop-core/Cargo.toml）
#   ANDROID_NDK_HOME            指向 Android NDK r28+（默认 $ANDROID_HOME/ndk/28.2.13676358）
#
# 产物：
#   android/app/build-native/jniLibs/arm64-v8a/libshun_desktop_core.so（由 git 忽略，随 APK 打包）

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
MANIFEST="${SHUN_DESKTOP_CORE_MANIFEST:-$HERE/../../../xshun/crates/shun-desktop-core/Cargo.toml}"
if [[ ! -f "$MANIFEST" ]]; then
  echo "找不到 shun-desktop-core Cargo.toml：$MANIFEST（可通过 SHUN_DESKTOP_CORE_MANIFEST 指定）" >&2
  exit 1
fi

NDK="${ANDROID_NDK_HOME:-${ANDROID_HOME:-}/ndk/28.2.13676358}"
if [[ ! -d "$NDK" ]]; then
  echo "找不到 Android NDK：$NDK（请先 source ../.toolchain/env.sh 或设置 ANDROID_NDK_HOME）" >&2
  exit 1
fi

HOST_TAG="darwin-x86_64"
if [[ ! -d "$NDK/toolchains/llvm/prebuilt/$HOST_TAG" ]]; then
  case "$(uname -s)-$(uname -m)" in
    Linux-x86_64) HOST_TAG="linux-x86_64" ;;
    Darwin-*)     HOST_TAG="darwin-x86_64" ;;
  esac
fi
TC="$NDK/toolchains/llvm/prebuilt/$HOST_TAG"
[[ -d "$TC" ]] || { echo "找不到 NDK LLVM 工具链：$TC" >&2; exit 1; }

API=24
TRIPLE="aarch64-linux-android"
CLANG="$TC/bin/${TRIPLE}${API}-clang"
AR="$TC/bin/llvm-ar"
STRIP="$TC/bin/llvm-strip"
READELF="$TC/bin/llvm-readelf"

if ! rustup target list --installed | grep -qx "$TRIPLE"; then
  echo "当前 Rust 工具链尚未安装 Android 目标 $TRIPLE，请先在联网环境执行：" >&2
  echo "  rustup target add $TRIPLE" >&2
  exit 1
fi

OUT_DIR="$HERE/app/build-native/jniLibs/arm64-v8a"
TARGET_DIR="${CARGO_TARGET_DIR:-$HERE/../../.toolchain/desktop-core-target}"
mkdir -p "$OUT_DIR" "$TARGET_DIR"

# 16 KiB 页面对齐（Android 15/16+ 16 KiB 页面设备硬性要求，ADR-16 §5.2）
export CC_aarch64_linux_android="$CLANG"
export AR_aarch64_linux_android="$AR"
export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$CLANG"
export CARGO_TARGET_AARCH64_LINUX_ANDROID_RUSTFLAGS="-C link-arg=-Wl,-z,max-page-size=16384 -C link-arg=-Wl,-z,common-page-size=16384 -C link-arg=-landroid -C link-arg=-llog"

cargo build --manifest-path "$MANIFEST" \
  --target "$TRIPLE" \
  --target-dir "$TARGET_DIR" \
  --release

SO_SRC="$TARGET_DIR/$TRIPLE/release/libshun_desktop_core.so"
SO_DST="$OUT_DIR/libshun_desktop_core.so"
cp "$SO_SRC" "$SO_DST"
"$STRIP" --strip-unneeded "$SO_DST"

# ELF 架构、16 KiB LOAD 段对齐与最小系统库依赖校验
HDR=$("$READELF" -h "$SO_DST")
[[ "$HDR" == *AArch64* ]] || { echo "产物不是 AArch64 ELF" >&2; exit 1; }

ALIGNS=$("$READELF" -lW "$SO_DST" | awk '$1=="LOAD"{print $NF}' | sort -u)
if [[ "$ALIGNS" != "0x4000" ]]; then
  echo "存在非 16 KiB（0x4000）对齐的 LOAD 段：" >&2
  "$READELF" -lW "$SO_DST" >&2
  exit 1
fi

NEEDED=$("$READELF" -dW "$SO_DST" | awk '/NEEDED/{gsub(/[\[\]]/,"",$NF); print $NF}' | sort | tr '\n' ' ')
for lib in $NEEDED; do
  case "$lib" in
    libc.so|libm.so|libdl.so|libandroid.so|liblog.so) ;;
    *)
      echo "发现预期之外的动态依赖（严禁混入第三方/传染性动态库）：$lib" >&2
      exit 1
      ;;
  esac
done

echo "libshun_desktop_core.so 构建与 16 KiB 对齐核验通过：$(shasum -a 256 "$SO_DST" | cut -c1-16)…  $(du -h "$SO_DST" | cut -f1)  依赖：$NEEDED"
