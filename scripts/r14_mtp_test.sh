#!/bin/bash
cd ~/s80-runs/ppqmma-20261220
LOG=~/s80-runs/ppqmma-20261220/r14_mtp_q4km.log
BIN=~/llama.cpp/build-musa/bin/llama-server
M=~/models/Qwen3.5-27B-UD-Q2_K_XL.gguf
D=~/models/Qwen3.5-27B-MTP-ONLY-Q4_K_M.gguf
rm -f $LOG
bash ~/s80-scripts/s80-llama.sh $BIN -m $M -md $D --spec-type draft-mtp -fa on -ngl 99 -ngld 99 -c 2048 --host 127.0.0.1 --port 8099 > $LOG 2>&1 &
SPID=$!
ok=0
for i in $(seq 1 150); do
  sleep 2
  if curl -s -m 2 http://127.0.0.1:8099/health 2>/dev/null | grep -q '"status":"ok"'; then ok=1; break; fi
  if grep -qE "GGML_ABORT|out of memory|failed to load" $LOG 2>/dev/null; then break; fi
  if ! kill -0 $SPID 2>/dev/null; then break; fi
done
if [ $ok = 1 ]; then
  echo "=== ready: gen test 1 (128 tok) ==="
  curl -s -m 240 http://127.0.0.1:8099/v1/chat/completions -H "Content-Type: application/json" -d '{"messages":[{"role":"user","content":"用三句话介绍一下春天的雨"}],"max_tokens":128,"temperature":0}' -o /tmp/mtp1.json
  python3 -c "
import json
d = json.load(open('/tmp/mtp1.json'))
t = d.get('timings', {})
print('prompt:', t.get('prompt_n'), 'gen:', t.get('predicted_n'), 'tps:', t.get('predicted_per_second'))
if 'choices' in d:
    print('output:', d['choices'][0]['message']['content'][:100].replace(chr(10),' '))
else:
    print(d)
"
  echo "=== gen test 2 (256 tok) ==="
  curl -s -m 240 http://127.0.0.1:8099/v1/chat/completions -H "Content-Type: application/json" -d '{"messages":[{"role":"user","content":"介绍一下长城的历史"}],"max_tokens":256,"temperature":0}' -o /tmp/mtp2.json
  python3 -c "
import json
d = json.load(open('/tmp/mtp2.json'))
t = d.get('timings', {})
print('prompt:', t.get('prompt_n'), 'gen:', t.get('predicted_n'), 'tps:', t.get('predicted_per_second'))
"
  echo "=== spec stats ==="
  grep -iE "accepted|draft|spec" $LOG | tail -6
else
  echo "=== not ready ==="
  grep -iE "GGML_ABORT|out of memory|failed|error" $LOG | head -5
  tail -3 $LOG
fi
kill $SPID 2>/dev/null; wait $SPID 2>/dev/null
echo done
