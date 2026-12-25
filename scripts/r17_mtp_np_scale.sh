#!/usr/bin/env bash
# R17: MTP x np 并发叠加实测（应用层落地）
# 目的：验证 R16 预测的 "MTP(2x) + np=4(3.16x) 叠加可期 ~30+ t/s" 聚合吞吐
# 用法: bash r17_mtp_np_scale.sh [NTOK] [PORT]
set -u
NTOK=${1:-192}
PORT=${2:-8756}
PROMPT="请用三句话介绍一下长江。"
BASE=http://127.0.0.1:$PORT
BIN=llama-server
M=~/models/Qwen3.5-27B-UD-Q2_K_XL.gguf
D=~/models/Qwen3.5-27B-MTP-ONLY-Q4_K_M.gguf
OUT=~/s80-runs/ppqmma-20261220
SUMMARY=$OUT/r17_mtp_np_summary.txt
: > "$SUMMARY"

run_case () {
  local tag=$1 np=$2 mtp=$3 ncli=$4
  local extra=""
  if [ "$mtp" = "on" ]; then
    extra="-md $D --spec-type draft-mtp -ngld 99"
  fi
  local LOG=$OUT/r17_${tag}.log
  pkill -f "llama-serve[r].*--port $PORT" 2>/dev/null; sleep 2
  bash ~/s80-scripts/s80-llama.sh $BIN \
    -m $M -fa on -ngl 99 -c $((np*1024)) -np $np $extra \
    --host 127.0.0.1 --port $PORT > "$LOG" 2>&1 &
  local SPID=$!
  local OK=0
  for i in $(seq 1 180); do
    local H=$(curl -s -m 2 $BASE/health 2>/dev/null)
    if echo "$H" | grep -q '"status":"ok"'; then OK=1; break; fi
    if ! kill -0 $SPID 2>/dev/null; then break; fi
    sleep 1
  done
  if [ $OK -ne 1 ]; then
    echo "[$tag] SERVER FAILED"
    grep -iE "error|abort|out of memory|failed|invalid|assert" "$LOG" | tail -8
    kill $SPID 2>/dev/null; sleep 2; return 1
  fi
  echo "[$tag] ready np=$np mtp=$mtp clients=$ncli tok=$NTOK"
  local T0=$(date +%s.%N)
  local CPIDS=""
  for i in $(seq 1 $ncli); do
    curl -s -m 900 $BASE/v1/chat/completions -H "Content-Type: application/json" \
      -d "{\"messages\":[{\"role\":\"user\",\"content\":\"$PROMPT\"}],\"max_tokens\":$NTOK,\"temperature\":0}" \
      -o /tmp/r17_${tag}_$i.json &
    CPIDS="$CPIDS $!"
  done
  for p in $CPIDS; do wait $p; done
  local T1=$(date +%s.%N)
  local TOT=0
  for i in $(seq 1 $ncli); do
    local U=$(python3 -c "import json;d=json.load(open('/tmp/r17_${tag}_$i.json'));print(d['usage']['completion_tokens'])" 2>/dev/null || echo 0)
    TOT=$((TOT+U))
  done
  local DT=$(echo "$T1 $T0" | awk '{print $1-$2}')
  local AGG=$(python3 -c "print(f'{$TOT/$DT:.2f}')")
  local ACC=$(grep -iE "acceptance|accepted|draft" "$LOG" | tail -1)
  echo "[$tag] total_tokens=$TOT wall=$(printf '%.1f' $DT)s agg_tps=$AGG"
  echo "$tag np=$np mtp=$mtp clients=$ncli total=$TOT wall=$DT agg_tps=$AGG | $ACC" >> "$SUMMARY"
  kill $SPID 2>/dev/null; wait $SPID 2>/dev/null; sleep 2
}

echo "=== R17 MTP×np matrix start $(date +%T) NTOK=$NTOK PORT=$PORT ==="
run_case np1_base 1 off 1
run_case np1_mtp  1 on  1
run_case np2_mtp  2 on  2
run_case np4_base 4 off 4
run_case np4_mtp  4 on  4
pkill -f "llama-serve[r]" 2>/dev/null
echo "=== DONE $(date +%T) ==="
cat "$SUMMARY"
