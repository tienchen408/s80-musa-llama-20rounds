#!/usr/bin/env bash
# S80 生产启动脚本 — R17 定稿（np 并发 + MTP 常态化叠加）
# 用法: bash s80-prod-server.sh [NP] [PORT]
#   NP   : 并发槽位数，默认 4（R17 实测最优；显存不足可降 2）
#   PORT : 监听端口，默认 8080
set -u
NP=${1:-4}
PORT=${2:-8080}
BIN=~/llama.cpp/build-musa/bin/llama-server
M=~/models/Qwen3.5-27B-UD-Q2_K_XL.gguf
D=~/models/Qwen3.5-27B-MTP-ONLY-Q4_K_M.gguf
LOG=~/s80-runs/ppqmma-20261220/prod_server_np${NP}.log

pkill -f "llama-serve[r]" 2>/dev/null; sleep 2
nohup bash ~/s80-scripts/s80-llama.sh $BIN \
  -m $M -md $D --spec-type draft-mtp \
  -fa on -ngl 99 -ngld 99 \
  -c $((NP*1024)) -np $NP -ub 256 -ctk f16 -ctv f16 \
  --host 0.0.0.0 --port $PORT > "$LOG" 2>&1 &
echo "started pid=$! log=$LOG"

for i in $(seq 1 180); do
  if curl -s -m 2 http://127.0.0.1:$PORT/health 2>/dev/null | grep -q '"status":"ok"'; then
    echo "READY after ${i}s  (np=$NP port=$PORT, MTP Q4_K_M GPU draft)"
    exit 0
  fi
  if ! pgrep -f "llama-serve[r].*--port $PORT" >/dev/null 2>&1; then
    echo "SERVER EXITED EARLY"; tail -12 "$LOG"; exit 1
  fi
  sleep 1
done
echo "TIMEOUT waiting health"; tail -12 "$LOG"; exit 1
