#!/usr/bin/env bash
# R20 — MTP 参数微调矩阵（纯 LLM 服务层，零源码改动）
# 铁律：只信墙钟（curl 墙钟聚合 + server timings.predicted_per_second），不信 msys trace Time%
# 用法: bash r20_mtp_tune.sh [phase] [ntok]
#   phase: a(n-max扫) b(p-split扫) c(p-min扫) d(sampling扫) e(np2聚合验证) all(默认)
# 环境继承: BEST_NMAX/BEST_PSPLIT/BEST_PMIN/BEST_SAMPLING 可覆盖自动挑选
# 每阶段结束自动从 summary 挑 tps 最优标签，继承给下一阶段
set -u
PHASE=${1:-all}
NTOK=${2:-128}
PORT=8757
BASE=http://127.0.0.1:$PORT
BIN=~/llama.cpp/build-musa/bin/llama-server
M=~/models/Qwen3.5-27B-UD-Q2_K_XL.gguf
D=~/models/Qwen3.5-27B-MTP-ONLY-Q4_K_M.gguf
OUT=~/s80-runs/ppqmma-20261220
SUM=$OUT/r20_mtp_tune_summary.csv
PROMPT="请用三句话介绍一下长江。"

mkdir -p "$OUT"
if [ ! -f "$SUM" ]; then
  echo "phase,tag,nmax,psplit,pmin,sampling,np,ntok,tps_med,agg_tps,accept,mean_len,notes" > "$SUM"
fi

tps_of() {
  python3 -c "import json,sys;d=json.load(open(sys.argv[1]));t=d.get('timings',{});print('%.2f'%(t.get('predicted_per_second') or 0))" "$1" 2>/dev/null || echo 0
}
tok_of() {
  python3 -c "import json,sys;d=json.load(open(sys.argv[1]));print(d.get('usage',{}).get('completion_tokens',0))" "$1" 2>/dev/null || echo 0
}
# 从某阶段挑 tps_med 最高的 tag
pick_best() {
  awk -F, -v ph="$1" '$1==ph && $9+0>0 {if($9+0>m){m=$9+0;v=$2}} END{print v}' "$SUM"
}

run_case() {
  local phase=$1 tag=$2 nmax=$3 psplit=$4 pmin=$5 sampling=$6 np=$7 ncli=$8
  local extra="--spec-draft-n-max $nmax --spec-draft-p-split $psplit --spec-draft-p-min $pmin --spec-draft-sampling $sampling"
  local LOG=$OUT/r20_${tag}.log
  pkill -f "llama-serve[r].*--port $PORT" 2>/dev/null; sleep 2
  bash ~/s80-scripts/s80-llama.sh $BIN \
    -m $M -md $D --spec-type draft-mtp -fa on -ngl 99 -ngld 99 \
    -c $((np*1024)) -np $np -ub 256 -ctk f16 -ctv f16 $extra \
    --host 127.0.0.1 --port $PORT > "$LOG" 2>&1 &
  local SPID=$!
  local OK=0
  for i in $(seq 1 180); do
    if curl -s -m 2 $BASE/health 2>/dev/null | grep -q '"status":"ok"'; then OK=1; break; fi
    kill -0 $SPID 2>/dev/null || break
    sleep 1
  done
  if [ $OK -ne 1 ]; then
    echo "[$tag] SERVER FAILED"
    grep -iE "error|abort|out of memory|failed|invalid|assert|unknown" "$LOG" | tail -6
    echo "$phase,$tag,$nmax,$psplit,$pmin,$sampling,$np,$NTOK,0,0,0,0,START_FAIL" >> "$SUM"
    kill $SPID 2>/dev/null; sleep 2; return 1
  fi
  echo "[$tag] ready nmax=$nmax psplit=$psplit pmin=$pmin sampling=$sampling np=$np"
  local T0=$(date +%s.%N)
  for r in 1 2 3; do
    local CPIDS=""
    for c in $(seq 1 $ncli); do
      curl -s -m 600 $BASE/v1/chat/completions -H "Content-Type: application/json" \
        -d "{\"messages\":[{\"role\":\"user\",\"content\":\"$PROMPT\"}],\"max_tokens\":$NTOK,\"temperature\":0}" \
        -o /tmp/r20_${tag}_${r}_${c}.json &
      CPIDS="$CPIDS $!"
    done
    for p in $CPIDS; do wait $p; done
  done
  local T1=$(date +%s.%N)
  local DT=$(echo "$T1 $T0" | awk '{printf "%.1f",$1-$2}')
  local TOT=0 TPS=""
  for r in 1 2 3; do
    for c in $(seq 1 $ncli); do
      TOT=$((TOT+$(tok_of /tmp/r20_${tag}_${r}_${c}.json)))
      TPS="$TPS $(tps_of /tmp/r20_${tag}_${r}_${c}.json)"
    done
  done
  local MT=$(echo $TPS | tr ' ' '\n' | grep -v '^0$' | sort -n | awk '{a[NR]=$1}END{if(NR>0)print a[int((NR+1)/2)];else print 0}')
  local AGG=$(python3 -c "print(f'{$TOT/$DT:.2f}')")
  local ACC=$(grep "draft acceptance =" "$LOG" | tail -3)
  local ACCV=$(echo "$ACC" | sed -n 's/.*draft acceptance = \([0-9.]*\).*/\1/p' | tail -1)
  local MLEN=$(echo "$ACC" | sed -n 's/.*mean len = *\([0-9.]*\).*/\1/p' | tail -1)
  echo "[$tag] tps_med=$MT agg=$AGG wall=$DT accept=$ACCV mean=$MLEN detail=[$TPS]"
  echo "$phase,$tag,$nmax,$psplit,$pmin,$sampling,$np,$NTOK,$MT,$AGG,$ACCV,$MLEN,ok" >> "$SUM"
  kill $SPID 2>/dev/null; wait $SPID 2>/dev/null; sleep 2
}

echo "=== R20 MTP tune start $(date +%T) phase=$PHASE ntok=$NTOK ==="

if [ "$PHASE" = "a" ] || [ "$PHASE" = "all" ]; then
  echo "--- Phase A: n-max sweep (np=1, p-split=0.10, p-min=0, greedy) ---"
  for n in 2 3 4 5 6; do run_case a nmax${n} $n 0.10 0.00 greedy 1 1; done
  BEST_A=$(pick_best a | sed 's/^nmax//')
  echo "Phase A best n-max = ${BEST_A:-3}"
fi
BN=${BEST_NMAX:-${BEST_A:-3}}

if [ "$PHASE" = "b" ] || [ "$PHASE" = "all" ]; then
  echo "--- Phase B: p-split sweep (n-max=$BN) ---"
  for p in 0.00 0.05 0.10 0.20 0.30; do run_case b ps${p} $BN $p 0.00 greedy 1 1; done
  BEST_B=$(pick_best b | sed 's/^ps//')
  echo "Phase B best p-split = ${BEST_B:-0.10}"
fi
BP=${BEST_PSPLIT:-${BEST_B:-0.10}}

if [ "$PHASE" = "c" ] || [ "$PHASE" = "all" ]; then
  echo "--- Phase C: p-min sweep (n-max=$BN, p-split=$BP) ---"
  for m in 0.00 0.05 0.10 0.20; do run_case c pmin${m} $BN $BP $m greedy 1 1; done
  BEST_C=$(pick_best c | sed 's/^pmin//')
  echo "Phase C best p-min = ${BEST_C:-0.00}"
fi
BM=${BEST_PMIN:-${BEST_C:-0.00}}

if [ "$PHASE" = "d" ] || [ "$PHASE" = "all" ]; then
  echo "--- Phase D: sampling sweep (n-max=$BN, p-split=$BP, p-min=$BM) ---"
  for s in greedy probabilistic; do run_case d samp_${s} $BN $BP $BM $s 1 1; done
  BEST_D=$(pick_best d | sed 's/^samp_//')
  echo "Phase D best sampling = ${BEST_D:-greedy}"
fi
BS=${BEST_SAMPLING:-${BEST_D:-greedy}}

if [ "$PHASE" = "e" ] || [ "$PHASE" = "all" ]; then
  echo "--- Phase E: np=2 aggregate validation (best combo nmax=$BN psplit=$BP pmin=$BM samp=$BS) ---"
  run_case e np2_best $BN $BP $BM $BS 2 2
  echo "--- Phase E ref: np=2 with R17 default combo (nmax=3 psplit=0.10 pmin=0 greedy) ---"
  run_case e np2_ref 3 0.10 0.00 greedy 2 2
fi

pkill -f "llama-serve[r].*--port $PORT" 2>/dev/null
echo "=== R20 DONE $(date +%T) ==="
echo "--- SUMMARY CSV ---"
cat "$SUM"
