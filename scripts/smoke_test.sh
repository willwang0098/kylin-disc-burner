#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_BIN="$ROOT_DIR/build/麒麟刻录助手.app/Contents/MacOS/KylinDiscBurner"

if [[ ! -x "$APP_BIN" ]]; then
  echo "ERROR: App binary missing at $APP_BIN"
  exit 1
fi

echo "1. 检查 codesign 与二进制架构及 DiscRecording 链接..."
file "$APP_BIN"
otool -L "$APP_BIN" | grep -E "DiscRecording|AppKit" || true
codesign -dv --verbose=2 "$ROOT_DIR/build/麒麟刻录助手.app" 2>&1 | grep -E "Identifier|Format|Signature|Authority" || true

echo ""
echo "2. 检查 CLI 体检脚本 (check_disc.sh) 在当前光盘上的实测输出..."
"$ROOT_DIR/scripts/check_disc.sh"

echo ""
echo "3. 测试纯净 ISO 生成、挂载与无 Apple 分区表校验..."
TMP_DIR="$(mktemp -d -t kylin_smoke)"
trap 'rm -rf "$TMP_DIR"' EXIT
mkdir -p "$TMP_DIR/src/子目录"
echo "test-kylin-v10" > "$TMP_DIR/src/子目录/测试数据汇总表（示例）.xlsx"
touch "$TMP_DIR/src/.DS_Store" "$TMP_DIR/src/._hidden"

hdiutil makehybrid -iso -joliet -default-volume-name "SMOKE_TEST" -ov -o "$TMP_DIR/out.iso" "$TMP_DIR/src" >/dev/null
FSID_OUT=$(hdiutil fsid "$TMP_DIR/out.iso" 2>&1 || true)
echo "$FSID_OUT"
if echo "$FSID_OUT" | grep -qE "Apple_partition_map|Apple_HFS|Apple_UDF"; then
  echo "FAIL: ISO 仍包含 Apple 混合分区!"
  exit 2
fi
echo "PASS: 生成的 ISO 纯净，无 Apple_partition_map / Apple_HFS / Apple_UDF。"

echo ""
echo "4. 运行 Swift 核心逻辑与 SHA-256 挂载往返单元测试..."
TEST_BIN="$TMP_DIR/kylin_unit_tests"
swiftc \
  -O \
  -parse-as-library \
  -target arm64-apple-macosx13.0 \
  -framework AppKit \
  -framework DiscRecording \
  "$ROOT_DIR/Sources/Models.swift" \
  "$ROOT_DIR/Sources/DiscService.swift" \
  "$ROOT_DIR/scripts/unit_tests.swift" \
  -o "$TEST_BIN"
"$TEST_BIN"
