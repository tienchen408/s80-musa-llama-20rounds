#!/usr/bin/env bash
# s80-tg128-watch.sh —— 摩尔线程驱动/runtime 更新后的 tg128 回归监视
#
# 背景：R16 定性 decode 侧瓶颈是 libmusa 用户态的 futex 忙等（用户态不可干预）。
#       厂商若优化 runtime，tg 有望 +60~90%。此脚本在每次驱动更新后跑一次 tg128，
#       自动记录「驱动指纹 + 吞吐」形成可比历史序列——驱动一变就能看出收益。
#
# 用法:
#   s80-tg128-watch.sh [标签]     跑 bench 并记一行（标签可选，如 "drv-4.3.1"）
#   s80-tg128-watch.sh --check    只对比当前驱动指纹与上次记录，不跑 bench（秒级）
#   s80-tg128-watch.sh --history  打印历史 CSV
#
# 环境:
#   WATCH_REPS=N   每个 test 的重复次数，默认 3（模型只加载一次，取中位数）
#   WATCH_BASE=F   基线 tg128，默认 5.36（R16/R19 干净部署值）
# 依赖: mthreads-gmi, ldconfig, readlink, md5sum, awk, llama-bench, s80-llama.sh
set -uo pipefail

WRAP="$HOME/s80-scripts/s80-llama.sh"
BIN="$HOME/llama.cpp/build-musa/bin/llama-bench"
MODEL="$HOME/models/Qwen3.5-27B-UD-Q2_K_XL.gguf"
RUNS="$HOME/s80-runs"
LOGDIR="$RUNS/tg128-watch"
CSV="$RUNS/tg128-watch.csv"
REPS="${WATCH_REPS:-3}"
BASE="${WATCH_BASE:-5.36}"

mkdir -p "$LOGDIR"

# ---------- 驱动指纹：gmi版本 | driver版本 | libmusa真实版本 | libmusa md5前12 ----------
fingerprint() {
    local gmi drv libreal libver md5
    gmi=$(mthreads-gmi 2>/dev/null | grep -oE 'mthreads-gmi:[0-9.]+' | head -1 | cut -d: -f2)
    drv=$(mthreads-gmi 2>/dev/null | grep -oE 'Driver Version:[0-9.]+' | head -1 | cut -d: -f2)
    libreal=$(readlink -f "$(ldconfig -p 2>/dev/null | awk '/libmusa\.so\./ {print $NF; exit}')" 2>/dev/null)
    libver=$(basename "$libreal" 2>/dev/null)
    md5=$(md5sum "$libreal" 2>/dev/null | awk '{print $1}')
    printf '%s|%s|%s|%s\n' "${gmi:-?}" "${drv:-?}" "${libver:-?}" "${md5:0:12}"
}

# ---------- 中位数（3 位小数） ----------
median() {
    printf '%s\n' "$@" | sort -n | awk '{a[NR]=$1} END {
        if (NR==0) {printf "0.000"; exit}
        if (NR%2) printf "%.3f", a[(NR+1)/2]; else printf "%.3f", (a[NR/2]+a[NR/2+1])/2
    }'
}

delta_pct() { awk -v c="$1" -v b="$2" 'BEGIN{ if (b+0==0) printf "n/a"; else printf "%+.1f%%", (c-b)/b*100 }'; }

last_row() { [ -f "$CSV" ] && tail -1 "$CSV" || echo ""; }
last_fp()  { last_row | awk -F, '{print $3}'; }
last_tps() { last_row | awk -F, '{print $8}'; }

MODE="${1:-run}"
case "$MODE" in
  --history)
    if [ -f "$CSV" ]; then cat "$CSV"; else echo "无历史记录（$CSV 不存在）"; fi
    exit 0 ;;
  --check)
    fp=$(fingerprint); lfp=$(last_fp)
    echo "当前指纹: $fp"
    echo "上次记录: ${lfp:-（无）}"
    if   [ -z "$lfp" ];     then echo "→ 尚无基线，请跑一次: $0 baseline"
    elif [ "$fp" = "$lfp" ]; then echo "→ 驱动/runtime 未变化，无需重测"
    else echo "→ ⚠ 驱动/runtime 已变化，建议跑一次: $0"; fi
    exit 0 ;;
  --*) echo "未知选项: $MODE" >&2; exit 2 ;;
esac

LABEL="$MODE"; [ "$LABEL" = "run" ] && LABEL=""

if pgrep -f "llama-bench" >/dev/null 2>&1; then
  echo "⚠ 检测到 llama-bench 正在运行，先等它结束再测（避免互相干扰）。" >&2
  exit 3
fi

FP=$(fingerprint)
IFS='|' read -r GMI DRV LIBVER MD5 <<< "$FP"
STAMP=$(date '+%Y-%m-%d %H:%M:%S')
LOG="$LOGDIR/tg128_$(date '+%Y%m%d_%H%M%S').log"

echo "[watch] 驱动指纹: $FP"
echo "[watch] 跑 tg128 × $REPS（模型只加载一次，llama-bench 聚合为 值±误差），日志: $LOG"

bash "$WRAP" "$BIN" -m "$MODEL" -fa 1 -ngl 99 -ctk f16 -ctv f16 -r "$REPS" -p 0 -n 128 > "$LOG" 2>&1

# llama-bench 数据行形如: | model | size | ... | tg128 | 5.36 ± 0.05 |
# -r N 会聚合成一行「均值 ± 标准差」，N 次重复只加载一次模型。
# 用 -F'|' 切分后 t/s 在倒数第二个字段；拆出主值与 ± 误差分别记录。
RAW=$(grep -E '\|[[:space:]]*tg128[[:space:]]*\|' "$LOG" \
  | awk -F'|' '{v=$(NF-1); gsub(/[ \t]/,"",v); n=split(v,a,"±"); printf "%s %s\n", a[1], (n>1?a[2]:"0")}' \
  | grep -E '^[0-9]+\.?[0-9]* [0-9]+\.?[0-9]*$')

if [ -z "$RAW" ]; then
  echo "✗ 未解析到 tg128 数值，bench 可能失败。日志尾部:" >&2
  tail -25 "$LOG" >&2
  exit 4
fi

mapfile -t VALS < <(echo "$RAW" | awk '{print $1}')
SAMPLES="$(echo "$RAW" | awk '{printf "%s±%s ", $1, $2}')"
MED=$(median "${VALS[@]}")
LFP=$(last_fp); LTPS=$(last_tps)
DBASE=$(delta_pct "$MED" "$BASE")
if [ -n "$LTPS" ]; then DPREV=$(delta_pct "$MED" "$LTPS"); else DPREV="n/a"; fi
if   [ -z "$LFP" ];        then CHANGED="首次建立"
elif [ "$FP" = "$LFP" ];   then CHANGED="否"
else CHANGED="是"; fi

if [ ! -f "$CSV" ]; then
  echo "date,label,fingerprint,gmi,driver,libmusa_ver,libmusa_md5,tg128,samples,delta_base,delta_prev" > "$CSV"
fi
echo "$STAMP,${LABEL:-auto},$FP,$GMI,$DRV,$LIBVER,$MD5,$MED,$SAMPLES,$DBASE,$DPREV" >> "$CSV"

echo ""
echo "========================================================"
echo " S80 tg128 驱动监视  @ $STAMP"
echo "--------------------------------------------------------"
echo " 驱动指纹   : $FP"
echo " 本次 tg128 : $MED t/s   (均值±误差: $SAMPLES)"
echo " vs R16基线 : $DBASE   (基线 $BASE)"
echo " vs 上次    : $DPREV"
echo " 驱动变化   : $CHANGED"
echo "========================================================"
[ "$CHANGED" = "是" ] && echo "⚠ 驱动/runtime 相对上次记录已变化——这条是新驱动的成绩。"
[ "$CHANGED" = "首次建立" ] && echo "✓ 已建立驱动指纹基线，作为今后对比的锚点。"
echo "日志: $LOG"
echo "历史: $CSV"
