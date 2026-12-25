#!/usr/bin/env bash
# R16-E9b v2: parallel-slot decode scaling test via llama-server
set -u
NP=${1:-4}
NTOK=${2:-192}
NCLI=${3:-$NP}
PROMPT="请用三句话介绍一下长江。"
BASE=http://127.0.0.1:8755

pkill -f llama-server 2>/dev/null; sleep 2
bash ~/s80-scripts/s80-llama.sh llama-server -m ~/models/Qwen3.5-27B-UD-Q2_K_XL.gguf \
  -fa on -ngl 99 -c $((NP*1024)) -np $NP --port 8755 > /tmp/r16srv_$NP.log 2>&1 &
SRVPID=$!

# wait until health says slots ready (503 while loading)
OK=0
for i in $(seq 1 180); do
  H=$(curl -s -m 2 $BASE/health 2>/dev/null)
  if echo "$H" | grep -q '"status":"ok"'; then OK=1; break; fi
  sleep 1
done
[ $OK -eq 1 ] || { echo "server failed: $H"; kill $SRVPID; exit 1; }
sleep 2

echo "=== np=$NP, $NCLI clients, $NTOK tok each ==="
T0=$(date +%s.%N)
CPIDS=""
for i in $(seq 1 $NCLI); do
  curl -s -m 900 $BASE/v1/chat/completions -H "Content-Type: application/json" \
    -d "{\"messages\":[{\"role\":\"user\",\"content\":\"$PROMPT\"}],\"max_tokens\":$NTOK,\"temperature\":0}" \
    -o /tmp/r16out_$i.json &
  CPIDS="$CPIDS $!"
done
for p in $CPIDS; do wait $p; done
T1=$(date +%s.%N)

TOT=0
for i in $(seq 1 $NCLI); do
  U=$(python3 -c "import json;d=json.load(open('/tmp/r16out_$i.json'));print(d['usage']['completion_tokens'])" 2>/dev/null || echo 0)
  TOT=$((TOT+U))
done
DT=$(echo "$T1 $T0" | awk '{print $1-$2}')
echo "total_tokens=$TOT wall=$(printf '%.1f' $DT)s agg_tps=$(python3 -c "print(f'{$TOT/$DT:.2f}')")"
kill $SRVPID 2>/dev/null
sleep 2
pkill -f llama-server 2>/dev/null
