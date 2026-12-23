#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/.build"
TARGET_BIN="$BUILD_DIR/gemini-ax"
LOCK_DIR="$BUILD_DIR/.build.lock"
mkdir -p "$BUILD_DIR"

# 简易目录锁防多实例并发编译写坏二进制
acquired=0
for _ in $(seq 1 60); do
  if mkdir "$LOCK_DIR" 2>/dev/null; then
    acquired=1
    break
  fi
  sleep 0.5
done
if [[ $acquired -ne 1 ]]; then
  echo "[build] ERROR: 等待构建锁超时 ($LOCK_DIR)" >&2
  exit 1
fi
TMP_BIN="$BUILD_DIR/gemini-ax.$$.$RANDOM.tmp"
cleanup() {
  rm -f "$TMP_BIN" 2>/dev/null || true
  rmdir "$LOCK_DIR" 2>/dev/null || true
}
trap cleanup EXIT

swiftc -O "$ROOT_DIR/src/gemini-ax.swift" -o "$TMP_BIN"
chmod 755 "$TMP_BIN"
mv -f "$TMP_BIN" "$TARGET_BIN"
echo "[build] built $TARGET_BIN" >&2
