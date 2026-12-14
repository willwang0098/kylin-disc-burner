#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TEST_MODE=0
EJECT_MODE=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --test|-test)
      TEST_MODE=1
      shift
      ;;
    --eject|-eject)
      EJECT_MODE=1
      shift
      ;;
    -h|--help)
      echo "用法: $0 [--test] [--eject] <文件或文件夹路径> [英文卷标,默认DATA_日期] [刻录倍速,默认10]"
      exit 0
      ;;
    *)
      break
      ;;
  esac
done

if [[ $# -lt 1 ]]; then
  echo "用法: $0 [--test] [--eject] <文件或文件夹路径> [英文卷标,默认DATA_日期] [刻录倍速,默认10]"
  exit 1
fi

SRC_PATH="$1"
VOL_NAME="${2:-DATA_$(date +%Y%m%d)}"
SPEED="${3:-10}"

if [[ ! -e "$SRC_PATH" ]]; then
  echo "错误: 找不到路径 $SRC_PATH"
  exit 1
fi

STAGING_DIR="$(mktemp -d -t kylin_burn_staging)"
ISO_TMP_DIR="$(mktemp -d -t kylin_burn_iso)"
OUT_ISO="$ISO_TMP_DIR/${VOL_NAME}.iso"
cleanup() {
  rm -rf "$STAGING_DIR" "$ISO_TMP_DIR"
}
trap cleanup EXIT

echo "[1/5] 清理 Mac 隐藏文件并准备暂存目录..."
if [[ -d "$SRC_PATH" ]]; then
  rsync -a \
    --exclude='.DS_Store' \
    --exclude='._*' \
    --exclude='.Spotlight-V100' \
    --exclude='.Trashes' \
    --exclude='.fseventsd' \
    "$SRC_PATH/" "$STAGING_DIR/"
else
  cp -p "$SRC_PATH" "$STAGING_DIR/"
fi

echo "[2/5] 检查单文件大小上限 (ISO9660 单文件须小于 4GB)..."
OVERSIZED=$(find "$STAGING_DIR" -type f -size +4294967295c 2>/dev/null || true)
if [[ -n "$OVERSIZED" ]]; then
  echo "错误: 检测到超过 4GB 的文件，ISO9660+Joliet 无法直接写入："
  echo "$OVERSIZED"
  exit 2
fi

echo "[3/5] 生成纯净 ISO9660 + Joliet 镜像 (卷标: $VOL_NAME)..."
hdiutil makehybrid -iso -joliet -default-volume-name "$VOL_NAME" -ov -o "$OUT_ISO" "$STAGING_DIR"

echo "[4/5] 调用原生 DiscRecording (drutil burn) 刻录..."
echo "提示: 若访达弹出空白光盘对话框，请直接点【忽略】；强烈建议光驱直连 Mac 机身接口。"
if [[ "$TEST_MODE" -eq 1 ]]; then
  echo "当前为模拟空刻测试模式 (-test)，不写入真实数据，不消耗空白盘..."
  drutil burn -test -noappendable -noverify -mount -speed "$SPEED" "$OUT_ISO"
  echo "[5/5] 模拟空刻测试完成！空白盘未受到消耗，如需正式写入请去掉 --test 重试。"
  exit 0
fi

drutil burn -notest -noappendable -verify -mount -speed "$SPEED" "$OUT_ISO"

echo "[5/5] 执行刻后体检验收 (check_disc.sh)..."
"$SCRIPT_DIR/check_disc.sh"

if [[ "$EJECT_MODE" -eq 1 ]]; then
  drutil tray eject
  echo "完成并已弹出！可带去单位银河麒麟 V10 读取。"
else
  echo "完成！光盘已留盘验收。确认无误后可运行 drutil tray eject 弹出。"
fi
