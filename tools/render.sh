#!/bin/bash
# 从原片一键生成壁纸用的 60fps 灰度循环视频。
# 用法：tools/render.sh <原片.mp4> <中间文件目录> <宽> <高> <输出.mp4> [码率]
# 依赖：python3（opencv-python、numpy）、Xcode 命令行工具（swiftc）。中间文件约 2×宽×高×240 字节。
set -euo pipefail
SRC=$1 WORK=$2 W=$3 H=$4 OUT=$5 RATE=${6:-120000000}
T=$(cd "$(dirname "$0")" && pwd -P)
mkdir -p "$WORK"
export OMP_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1 MKL_NUM_THREADS=1 VECLIB_MAXIMUM_THREADS=1
swiftc -O "$T/interp.swift" -o "$WORK/interp"
echo "== 1/3 稳定 + 无缝循环"; python3 -I -u "$T/stabilize.py" "$SRC" "$WORK/stab30.raw" "$W" "$H"
echo "== 2/3 ML 插帧";        "$WORK/interp" mids "$WORK/stab30.raw" "$W" "$H" "$WORK/mids.raw"
echo "== 3/3 合成 60fps 并编码"
python3 -I -u "$T/compose60.py" "$WORK/stab30.raw" "$WORK/mids.raw" "$W" "$H" | "$WORK/interp" encode "$W" "$H" 60 "$OUT" "$RATE"
