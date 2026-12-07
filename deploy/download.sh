#!/usr/bin/env bash
# 权重下载脚本（默认档 = Qwen4-35B-A3B，Mac 国内直连魔搭）
# 量化档位：Unsloth UD-Q4_K_XL（n-gram 表内嵌，MTP 内嵌）+ mmproj 视觉投影
# 经验沉淀自 3.8 那套：清代理 + 国内直连 + -L 跟随重定向 + 前台串行 + 自愈续传 + GGUF 魔数校验
#
# ▸ 换模型 / 换量化档 / 换下载源 = 覆盖这些变量（不设即用 35B 魔搭默认值，行为不变）：
#     MODEL_REPO      权重仓库 base URL（魔搭国内直连；HF 源改这里 + 去掉下方清代理行）
#     MAIN_FILES      主权重「仓库内相对路径」清单（空格分隔；多分片全列；换模型改这里）
#     MM_FILE         视觉投影相对路径；none = 纯文本模型不下
#     ENGRAM_FILE     可选 n-gram 独立表相对路径；none = 无
#     NEED_G          必下磁盘阈值(G，默认 42)
#     NEED_G_ENGRAM   含 engram 时磁盘阈值(G，默认 54)
#   例 qwen4-27B（魔搭另仓、纯文本无 MTP 表）：
#     MODEL_REPO="https://modelscope.cn/models/<owner>/Qwen4-27B-GGUF/resolve/master" \
#     MAIN_FILES="UD-Q4_K_XL/qwen4-27b-UD-Q4_K_XL-00001-of-00002.gguf" MM_FILE=none \
#     NEED_G=10 bash deploy/download.sh
#
# 35B 魔搭真实结构（2026-12-04 探测确认）：
#   [必下 37.14G]
#   UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf   24.72G (自带默认 n-gram 表)
#   UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00002-of-00002.gguf   11.52G
#   mmproj-BF16.gguf                                            0.90G (视觉投影)
#   [可选 ~11.5G, 想再省内存/换 engram 精度才下, 用 engram/set_split.py 配对]
#   engram/Qwen4-35B-A3B-engram-IQ4_NL.gguf_file               11.52G
# 说明: 官方 XL 主分片已打包默认 n-gram 表(所以才 36G), 运行时 --lazy-mode 把它 offload 到 SSD,
#       常驻内存只有 ~24.7G。engram 独立版是"mix-n-match 换装"件, 非运行必需。
set -uo pipefail

# ---- 权重落点 + 下载配置（35B 默认；换模型覆盖上方变量）----
DEST="${DEST:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/weights}"
MODEL_REPO="${MODEL_REPO:-https://modelscope.cn/models/unsloth/Qwen4-35B-A3B-GGUF/resolve/master}"
MAIN_FILES="${MAIN_FILES:-UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00002-of-00002.gguf}"
MM_FILE="${MM_FILE:-mmproj-BF16.gguf}"
# engram 位置参数兼容（老用法：bash download.sh engram）+ 新旋钮 ENGRAM_FILE
WANT_ENGRAM="${1:-}"
ENGRAM_FILE="${ENGRAM_FILE:-none}"
[ -n "$WANT_ENGRAM" ] && [ "$ENGRAM_FILE" = "none" ] && ENGRAM_FILE="engram/Qwen4-35B-A3B-engram-IQ4_NL.gguf_file"
NEED_G="${NEED_G:-42}"
NEED_G_ENGRAM="${NEED_G_ENGRAM:-54}"
mkdir -p "$DEST"
cd "$DEST"

# 清代理，走国内直连（魔搭直连最快 ~15MB/s）。若 MODEL_REPO 换成 HF/海外，删掉这一行改走代理。
export HTTP_PROXY= HTTPS_PROXY= http_proxy= https_proxy= ALL_PROXY= all_proxy= NO_PROXY= no_proxy=

# ---- 下载前磁盘检查（必下 + 余量；阈值 NEED_G，含 engram 用 NEED_G_ENGRAM）----
AVAIL_GIB=$(df -g /Users | awk 'NR==2{print $4}')
NEED="$NEED_G"
[ "$ENGRAM_FILE" != "none" ] && NEED="$NEED_G_ENGRAM"
echo "可用磁盘: ${AVAIL_GIB}G（必下阈值 ${NEED}G${ENGRAM_FILE:+, 含 engram}）"
if [ "$AVAIL_GIB" -lt "$NEED" ]; then
  echo "⚠️  可用空间 < ${NEED}G，继续可能导致系统 swap 不足。"
  read -r -p "确认继续下载？(y/N) " ans; [ "$ans" = "y" ] || exit 1
fi

# 逐个文件：前台串行拉（-sL 跟随 CDN 重定向；-C - 断点续传，魔搭不响应 Range 则清掉重来）
download_one() {
  local url="$1" out="$2"
  echo "▶ 下载 $(basename "$url") ..."
  if [ -s "$out" ]; then
    echo "   已存在 $(du -h "$out"|cut -f1)，跳过（删掉重下请先 rm）"
    return 0
  fi
  # 自愈循环：最多 5 次，每次 -C - 续传，断了自动重来
  for i in 1 2 3 4 5; do
    echo "   第 $i 次尝试..."
    curl -sL --max-time 600 -C - -o "$out" "$url"
    # 魔搭不响应 Range，若 -C - 失败则清掉重来
    if [ ! -s "$out" ]; then rm -f "$out"; fi
    echo "   当前 $(du -h "$out" 2>/dev/null | cut -f1)"
  done
}

# 主权重：遍历 MAIN_FILES（仓库相对路径 → 落到 DEST 根，输出文件名 = basename）
for rel in $MAIN_FILES; do
  download_one "$MODEL_REPO/$rel" "$(basename "$rel")"
done
# 视觉投影：纯文本模型 MM_FILE=none 时跳过
if [ "$MM_FILE" != "none" ]; then
  download_one "$MODEL_REPO/$MM_FILE" "$(basename "$MM_FILE")"
fi
# 可选 n-gram 独立表：ENGRAM_FILE=none 时跳过
if [ "$ENGRAM_FILE" != "none" ]; then
  download_one "$MODEL_REPO/$ENGRAM_FILE" "$(basename "$ENGRAM_FILE")"
fi

# ---- 下载完成，校验（GGUF 魔数应输出 GGUF）----
echo "=== 下载完成，校验 ==="
ls -lh
echo "校验 GGUF 魔数（应输出 GGUF）："
downloaded=""; for rel in $MAIN_FILES; do downloaded="$downloaded $(basename "$rel")"; done
for f in $downloaded; do
  [ -f "$f" ] && { printf "%-45s " "$f"; head -c 4 "$f" 2>/dev/null; echo; }
done
[ "$MM_FILE" != "none" ] && { printf "%-45s " "$MM_FILE"; head -c 4 "$MM_FILE" 2>/dev/null; echo; }
