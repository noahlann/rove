#!/usr/bin/env bash
set -euo pipefail
native="${DEVECO_ROOT:-/mnt/c/Program Files/Huawei/DevEco Studio}/sdk/default/openharmony/native"
triple="${ROVE_OHOS_ARCH:-aarch64}-linux-ohos"
lib="$native/sysroot/usr/lib/$triple"
runtime="$native/llvm/lib/clang/15.0.4/lib/$triple"
exec clang --target="$triple" -fuse-ld=lld -nostdlib \
  --sysroot="$native/sysroot" -L"$lib" -L"$native/llvm/lib/$triple" \
  "$lib/crti.o" "$runtime/clang_rt.crtbegin.o" "$@" \
  -lunwind "$runtime/libclang_rt.builtins.a" -lc "$runtime/clang_rt.crtend.o" "$lib/crtn.o"
