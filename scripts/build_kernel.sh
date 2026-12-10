#!/usr/bin/env bash
# 编译嵌进应用的 AgentKernel。在 Mac 上跑，需要 Rust 和 iOS 编译目标：
#   rustup target add aarch64-apple-ios aarch64-apple-ios-sim
# 用法：scripts/build_kernel.sh [ios] [sim] [host]   不带参数等于 ios host
#   ios  → app/ios/Kernel/iphoneos/libdi_ak.a          真机
#   sim  → app/ios/Kernel/iphonesimulator/libdi_ak.a   模拟器
#   host → app/native/di_ak/target/release/            本机动态库，test/engine_test.dart 用
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REV=661ff84   # AgentKernel 的版本，升级内核时改这里
SRC="$ROOT/app/native/AgentKernel"

if [ ! -d "$SRC/crates" ]; then
  git clone https://github.com/cih1996/AgentKernel.git "$SRC"
  git -C "$SRC" checkout -q "$REV"
fi

cd "$ROOT/app/native/di_ak"
[ $# -eq 0 ] && set -- ios host
for what in "$@"; do
  case "$what" in
    ios)
      cargo build --release --target aarch64-apple-ios
      mkdir -p "$ROOT/app/ios/Kernel/iphoneos"
      cp target/aarch64-apple-ios/release/libdi_ak.a "$ROOT/app/ios/Kernel/iphoneos/" ;;
    sim)
      cargo build --release --target aarch64-apple-ios-sim
      mkdir -p "$ROOT/app/ios/Kernel/iphonesimulator"
      cp target/aarch64-apple-ios-sim/release/libdi_ak.a "$ROOT/app/ios/Kernel/iphonesimulator/" ;;
    host)
      cargo build --release ;;
    *) echo "不认识的目标：$what"; exit 1 ;;
  esac
done
echo "内核编译完成：$*"
