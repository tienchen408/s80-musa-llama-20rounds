#!/usr/bin/env bash
# S80 生产服务：Qwen3.5-9B Q8_0（内置 MTP 推测解码，OpenAI 兼容接口）
# 实测基线（2026-12-21，live 库 97290264…，-ub 256，f16 KV，graphs ON）：
#   无 MTP：pp512 307 t/s、tg128 20.0 t/s、d8192 tg128 18.3 t/s（-fa 1 明显优于 -fa 0 的 13.4）
#   有 MTP：-fa 1 + n-max 4 + c8192 → 41.6 t/s（接受率 65%）；c32768 → 41.6；c65536 同样 41.7
#   显存：c8192 峰值 ~10.3G；c32768 峰值 ~11.2G；c65536 峰值 ~13.5G（16G 卡上限建议 64k）
#
# 用法:
#   s80-9b-server.sh start|stop|restart|status
# 环境变量（覆盖默认配置）:
#   PORT=8080  HOST=0.0.0.0  CTX=32768  NP=1  MTP_NMAX=4
#   FA=1  UB=256  CTK=f16  CTV=f16  API_KEY=""（为空则不鉴权）  EXTRA=""（追加到 llama-server 的参数）
#   MODEL=...  LOG=...
# 示例:
#   PORT=8081 CTX=65536 s80-9b-server.sh start     # 长文档场景，显存更紧
#   API_KEY=sk-xxx s80-9b-server.sh start           # 开启鉴权
#   MTP_NMAX=0 s80-9b-server.sh start               # 关闭 MTP（纯自回归）
set -u

MODE=${1:-status}
CONF=${S80_9B_CONF:-$HOME/s80-scripts/s80-9b.conf}
# shellcheck disable=SC1090
[ -f "$CONF" ] && . "$CONF"

MODEL=${MODEL:-$HOME/models/Qwen3.5-9B-Q8_0.gguf}
HOST=${HOST:-0.0.0.0}
PORT=${PORT:-8080}
CTX=${CTX:-32768}
NP=${NP:-1}
MTP_NMAX=${MTP_NMAX:-4}
FA=${FA:-1}
UB=${UB:-256}
CTK=${CTK:-f16}
CTV=${CTV:-f16}
API_KEY=${API_KEY:-}
CORS_ORIGINS=${CORS_ORIGINS:-localhost}
EXTRA=${EXTRA:-}
ALIAS=${ALIAS:-qwen3.5-9b-q8_0}
LOG=${LOG:-$HOME/s80-runs/llama-server-9b-q8.log}
PIDF=${PIDF:-$HOME/s80-runs/llama-server-9b-q8.pid}
BIN=${BIN:-$HOME/llama.cpp/build-musa/bin/llama-server}
WRAP=$HOME/s80-scripts/s80-llama.sh
URL="http://127.0.0.1:${PORT}"

pid_alive() {
    [ -f "$PIDF" ] || return 1
    local p; p=$(cat "$PIDF" 2>/dev/null)
    [ -n "$p" ] && kill -0 "$p" 2>/dev/null
}

healthy() {
    curl -sf --max-time 2 "$URL/health" 2>/dev/null | grep -q '"status":"ok"'
}

gpu_line() { mthreads-gmi 2>&1 | sed -n '8p' | sed 's/  */ /g'; }

do_stop() {
    if pid_alive; then
        local p; p=$(cat "$PIDF")
        kill "$p" 2>/dev/null
        for _ in $(seq 1 20); do kill -0 "$p" 2>/dev/null || break; sleep 0.5; done
        kill -0 "$p" 2>/dev/null && kill -9 "$p" 2>/dev/null
        echo "[stopped] pid=$p"
    else
        echo "[stop] not running"
    fi
    rm -f "$PIDF"
}

do_start() {
    [ -f "$MODEL" ] || { echo "model not found: $MODEL" >&2; exit 1; }
    if healthy; then
        echo "[start] already healthy on $URL (pid=$(cat "$PIDF" 2>/dev/null))"; return 0
    fi
    # 桌面守卫：没有本用户的 gnome-shell（还没登录桌面 / 已注销回到 GDM）时拒绝抢显存。
    # 原因：llama-server 占 ~11GB 时 gnome-shell 用户会话会在 mtgpu_dri.so 里 SEGV，登录被弹回 GDM。
    # 确认没人用桌面时可用 ALLOW_HEADLESS=1 跳过（之后要在本机登录，必须先停服务）。
    if [ "${ALLOW_HEADLESS:-0}" != "1" ] && ! pgrep -u "$(id -u)" -x gnome-shell >/dev/null 2>&1; then
        echo "[blocked] 本用户没有运行中的 gnome-shell：请先在桌面登录，再启动 9B。" >&2
        echo "          （纯无头场景加 ALLOW_HEADLESS=1；但之后在本机登录前要先停服务，否则 gnome-shell 会崩）" >&2
        exit 3
    fi
    do_stop >/dev/null 2>&1
    [ -f "$LOG" ] && mv -f "$LOG" "$LOG.prev"
    local args=(-m "$MODEL" --alias "$ALIAS"
        -c "$CTX" -np "$NP" -ngl 99 -ub "$UB"
        -fa "$FA" -ctk "$CTK" -ctv "$CTV"
        --host "$HOST" --port "$PORT" --metrics)
    if [ "$MTP_NMAX" != "0" ]; then
        args+=(--spec-type draft-mtp --spec-draft-n-max "$MTP_NMAX")
    fi
    [ -n "$API_KEY" ] && args+=(--api-key "$API_KEY")
    [ -n "$CORS_ORIGINS" ] && args+=(--cors-origins "$CORS_ORIGINS")
    # shellcheck disable=SC2086
    nohup bash "$WRAP" "$BIN" "${args[@]}" $EXTRA > "$LOG" 2>&1 &
    echo $! > "$PIDF"
    local pid; pid=$(cat "$PIDF")
    for i in $(seq 1 90); do
        if healthy; then
            echo "[ok] Qwen3.5-9B Q8_0 ready in ~${i}s  pid=$pid"
            echo "     chat : $URL/v1/chat/completions   (model: $ALIAS)"
            echo "     base : http://<本机IP>:$PORT/v1  (Tailscale 用 <TAILSCALE_IP>)"
            echo "     cfg  : ctx=$CTX np=$NP mtp_nmax=$MTP_NMAX fa=$FA ub=$UB kv=$CTK/$CTV"
            echo "     gpu  : $(gpu_line)"
            echo "     log  : $LOG"
            return 0
        fi
        if ! kill -0 "$pid" 2>/dev/null; then
            echo "[fail] server exited early"; tail -15 "$LOG"; rm -f "$PIDF"; return 1
        fi
        sleep 1
    done
    echo "[fail] timeout waiting for health"; tail -15 "$LOG"; return 1
}

do_status() {
    echo "pid file: $PIDF ($(pid_alive && cat "$PIDF" || echo none))"
    echo "health  : $(healthy && echo OK || echo DOWN)  $URL/health"
    echo "gpu     : $(gpu_line)"
    [ -f "$LOG" ] && echo "log     : $LOG"
}

case "$MODE" in
    start)   do_start ;;
    stop)    do_stop ;;
    restart) do_stop; sleep 1; do_start ;;
    status)  do_status ;;
    *) echo "用法: $0 start|stop|restart|status" >&2; exit 2 ;;
esac
