#!/usr/bin/env bash
# 重编 ggml-musa（导出 S80 编译环境），日志写到指定路径
set -u
export MUSA_PATH="$HOME/MUSA_SDK_4.3.0.CC2.1/MUSA_Toolkits_4.3.0/musa_toolkits_4.3.0"
export PATH=$MUSA_PATH/bin:$HOME/.local/bin:$PATH
export CPLUS_INCLUDE_PATH=/usr/include/c++/11:/usr/include/x86_64-linux-gnu/c++/11:/usr/include/c++/11/backward:${CPLUS_INCLUDE_PATH:-}
export LIBRARY_PATH=/usr/lib/gcc/x86_64-linux-gnu/11:${LIBRARY_PATH:-}
export LD_LIBRARY_PATH=/usr/lib/x86_64-linux-gnu:${LD_LIBRARY_PATH:-}
LOG=${1:-$HOME/s80-runs/stage3-20261217/build.log}
T0=$(date +%s)
( cd $HOME/llama.cpp/build-musa && cmake --build . --target ggml-musa -j4 ) > "$LOG" 2>&1
rc=$?
echo "BUILD rc=$rc elapsed=$(( $(date +%s) - T0 ))s"
tail -3 "$LOG"
exit $rc
