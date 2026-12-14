#!/bin/bash
set -euo pipefail

echo "=== 1. 光盘与封盘状态 (drutil status) ==="
STATUS_OUT=$(drutil status 2>&1 || true)
echo "$STATUS_OUT"

echo ""
echo "=== 2. 目录表校验 (drutil toc) ==="
TOC_OUT=$(drutil toc 2>&1 || true)
echo "$TOC_OUT"

echo ""
echo "=== 3. 轨道健康度 (drutil trackinfo) ==="
TRACK_OUT=$(drutil trackinfo 2>&1 || true)
echo "$TRACK_OUT"

DEV_NODE=$(echo "$STATUS_OUT" | sed -n 's/.*Name:[[:space:]]*\(\/dev\/disk[0-9]*\).*/\1/p' | head -n 1)
if [[ -n "$DEV_NODE" ]]; then
  TARGET_NODE="$DEV_NODE"
  if [[ -e "${DEV_NODE}s0" ]]; then
    TARGET_NODE="${DEV_NODE}s0"
  fi
  echo ""
  echo "=== 4. 文件系统格式 ($TARGET_NODE) ==="
  diskutil info "$TARGET_NODE" | grep -E "File System Personality|Type \(Bundle\)|Volume Name|Partition Type" || true
  echo "--- hdiutil fsid ---"
  hdiutil fsid "$TARGET_NODE" 2>&1 | grep -E "Analyzing|ISO9660|Apple_|UDF|HFS|APFS" || true
fi
