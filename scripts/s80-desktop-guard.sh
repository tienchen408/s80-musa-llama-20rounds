#!/usr/bin/env bash
# S80 桌面守卫（systemd 用户定时器 s80-desktop-guard.timer 每 15 秒跑一次）
#
# 目标：保证本机 GNOME 桌面随时能登录。
# 事实（2026-12-25 实测）：llama-server 占着 ~11GB 显存时，gnome-shell 用户会话一启动就在
#   mtgpu_dri.so 里 SEGV（空指针），输完密码 ~1 秒弹回 GDM；显存空着时同一会话一次就进。
# 规则：若本用户已经没有 gnome-shell（已注销 / 停在登录界面），而 llama-server 还在跑 →
#   连续两次检查都如此（≈30 秒，避开 gnome-shell 重启的瞬时窗口）就停掉 llama-server 让出显存，
#   这样下一次登录必然能进桌面。
# 日志：~/s80-runs/desktop-guard.log
# 测试钩子：RUN/LOG/PIDF/STRIKE/STOPPER/NO_SHELL/LLAMA_PROC/DRY_RUN（仅测试用，生产不用设）
set -u

RUN=${RUN:-$HOME/s80-runs}
LOG=${LOG:-$RUN/desktop-guard.log}
PIDF=${PIDF:-$RUN/llama-server-9b-q8.pid}
STRIKE=${STRIKE:-$RUN/.desktop-guard-strikes}
STOPPER=${STOPPER:-$HOME/s80-scripts/s80-9b-server.sh}
PROC=${LLAMA_PROC:-llama-server}
ts() { date '+%F %T'; }

shell_up() {
    [ "${NO_SHELL:-0}" = "1" ] && return 1   # 仅测试用
    pgrep -u "$(id -u)" -x gnome-shell >/dev/null 2>&1
}

llama_pids() {
    local p=""
    [ -f "$PIDF" ] && p=$(cat "$PIDF" 2>/dev/null || true)
    { { [ -n "$p" ] && kill -0 "$p" 2>/dev/null && echo "$p"; } || true
      pgrep -u "$(id -u)" -x "$PROC" 2>/dev/null || true; } | sort -u
}

if shell_up; then
    rm -f "$STRIKE"
    exit 0
fi

pids=$(llama_pids)
if [ -z "$pids" ]; then
    rm -f "$STRIKE"
    exit 0
fi

n=$(cat "$STRIKE" 2>/dev/null || echo 0)
case "$n" in ''|*[!0-9]*) n=0;; esac
n=$((n + 1))
echo "$n" > "$STRIKE"

# 连续两次都确认没桌面才动手
[ "$n" -ge 2 ] || exit 0

if [ "${DRY_RUN:-0}" = "1" ]; then
    echo "[dry-run] would stop $PROC: $(echo $pids | tr '\n' ' ')"
    rm -f "$STRIKE"
    exit 0
fi

echo "$(ts) 无本用户 gnome-shell（连续 $n 次检查），停 $PROC 让出显存: pid=$(echo $pids | tr '\n' ' ')" >> "$LOG"
PIDF="$PIDF" bash "$STOPPER" stop >> "$LOG" 2>&1
# 兜底：PIDF 之外的裸进程
for p in $pids; do
    kill -0 "$p" 2>/dev/null && kill "$p" 2>/dev/null
done
rm -f "$STRIKE"
