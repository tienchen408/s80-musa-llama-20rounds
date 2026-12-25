#!/usr/bin/env bash
# S80 MUSA 启动封装：统一 LD_LIBRARY_PATH、graphs 默认 ON、-ub 256、KV 档位与 -fa 1。
# 用法:
#   s80-llama.sh [--mode short|long] <llama-cli|llama-server|llama-bench|二进制路径> [llama 参数...]
# 环境变量:
#   S80_MODEL       未显式传 -m 时使用的模型（默认 ~/models/Qwen-free-Q4_0_std.gguf）
#   S80_LLAMA_ROOT  build-musa/bin 目录（默认 ~/llama.cpp/build-musa/bin）
# 说明:
#   -fa 1（默认）: MUSA 混合图——prefill（n_tokens>64）走 GEMM 路径，decode 走 FA tile；
#                  显式传 -fa 0 可关闭。阈值可用 GGML_MUSA_FA_MAX_TOKENS 调整（默认 64）。
#   short（默认）: -ngl 99 -ub 256 -ctk f16  -ctv f16 -fa 1
#   long         : 兼容别名，当前与 short 相同（f16 KV）。混合图下 FA 只编译 f16 tile，
#                  q8_0 K 每步要转 f16 缓冲，d8192 tg 9.58 vs f16 13.11（-27%）；32k f16 KV
#                  实测显存 Used 9862 MiB 够用。超过 ~48k 上下文可显式 -ctk q8_0 换显存。
#   graphs 默认 ON（无需设置）；异常时可 export GGML_CUDA_DISABLE_GRAPHS=1 回退。
set -uo pipefail

ROOT="${S80_LLAMA_ROOT:-$HOME/llama.cpp/build-musa/bin}"
MODEL="${S80_MODEL:-$HOME/models/Qwen-free-Q4_0_std.gguf}"
MODE="short"

if [ "${1:-}" = "--mode" ]; then
    MODE="${2:-}"
    shift 2
fi
if [ $# -lt 1 ]; then
    echo "用法: $0 [--mode short|long] <llama-cli|llama-server|llama-bench|路径> [参数...]" >&2
    exit 2
fi
case "$MODE" in
    short|long) ;;
    *) echo "未知 mode: $MODE（可选 short|long）" >&2; exit 2 ;;
esac

TOOL="$1"; shift
if [ -x "$TOOL" ]; then
    BIN="$TOOL"
elif [ -x "$ROOT/$TOOL" ]; then
    BIN="$ROOT/$TOOL"
else
    echo "找不到可执行文件: $TOOL（ROOT=$ROOT）" >&2
    exit 127
fi

has_flag() {
    local needle="$1"; shift
    local a
    for a in "$@"; do
        [ "$a" = "$needle" ] && return 0
    done
    return 1
}

ARGS=("$@")
BASE="$(basename "$BIN")"
case "$BASE" in
    llama-cli|llama-server|llama-bench|llama-perplexity|llama-simple)
        has_flag -m "$@"   || ARGS+=(-m "$MODEL")
        has_flag -ngl "$@" || ARGS+=(-ngl 99)
        has_flag -ub "$@"  || ARGS+=(-ub 256)
        if ! has_flag -ctk "$@" && ! has_flag -ctv "$@"; then
            ARGS+=(-ctk f16 -ctv f16)
        fi
        if ! has_flag -fa "$@" && ! has_flag --flash-attn "$@"; then
            ARGS+=(-fa 1)
        fi
        ;;
esac

export LD_LIBRARY_PATH="/usr/lib/x86_64-linux-gnu:${LD_LIBRARY_PATH:-}"
echo "[s80-llama] mode=$MODE bin=$BIN" >&2
exec "$BIN" "${ARGS[@]}"
