#!/bin/bash
# Fetch pinned Termux proot + deps (aarch64) and stage as jniLibs .so files.
# PRoot is GPL-2.0 (termux/proot), libtalloc LGPL, libandroid-shmem BSD-ish.
# Binaries are unmodified Termux packages, SHA256 pinned from repo index.
set -euo pipefail
BASE=https://packages.termux.dev/apt/termux-main
OUT=android-host/app/src/main/jniLibs/arm64-v8a
mkdir -p "$OUT" /tmp/proot-debs
fetch() { # path sha256
  f=/tmp/proot-debs/$(basename "$1")
  curl -fL "$BASE/$1" -o "$f"
  echo "$2  $f" | sha256sum -c -
  mkdir -p /tmp/proot-debs/x && cd /tmp/proot-debs/x && ar x "$f" && tar xf data.tar.* && cd - >/dev/null
}
fetch pool/main/p/proot/proot_5.1.107.107_aarch64.deb 5436ecca1fa271ec1dfb8e48dd5df9bd2a6eba4e29c7f5066a07bddc7906beb3
fetch pool/main/libt/libtalloc/libtalloc_2.6.0_aarch64.deb 9e1a28ccd53d96cf3f45ee51275f006f642cada4ee551dc38a1a96d4978d753d
fetch pool/main/liba/libandroid-shmem/libandroid-shmem_0.7_aarch64.deb 0da3a24d558b93c92bcf8d611e0826a99ff96e396b148e6cdf33b47c47c57ff6
find /tmp/proot-debs/x -type f | sort
P=$(find /tmp/proot-debs/x -path '*/bin/proot' -type f | head -1)
L=$(find /tmp/proot-debs/x -path '*/proot/loader' -type f | head -1)
L32=$(find /tmp/proot-debs/x -path '*/proot/loader32' -type f | head -1 || true)
T=$(find /tmp/proot-debs/x -name 'libtalloc.so.*' -type f | head -1)
S=$(find /tmp/proot-debs/x -name 'libandroid-shmem.so*' -type f | head -1)
test -n "$P" && test -n "$L" && test -n "$T" && test -n "$S"
cp "$P" "$OUT/libproot.so"; cp "$L" "$OUT/libprootloader.so"
[ -n "$L32" ] && cp "$L32" "$OUT/libprootloader32.so" || cp "$L" "$OUT/libprootloader32.so"
cp "$T" "$OUT/libtalloc.so"; cp "$S" "$OUT/libandroidshmem.so"
chmod +x "$OUT"/*.so; ls -lh "$OUT"; file "$OUT"/*.so
