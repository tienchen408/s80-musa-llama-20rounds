# MTT S80 内核优化项目 · FINAL 终稿（R12–R19）

> 项目：在摩尔线程 MTT S80（mp_21 / MUSA 4.3.0）上优化 llama.cpp，目标模型 Qwen3.5-27B-UD-Q2_K_XL
> 远端算力机：`<USER>@<TAILSCALE_IP>`（有 sudo） · 源码：`~/llama.cpp/ggml/src/ggml-cuda/mul-mat-q4-mma.cu`
> 归档：`~/s80-runs/ppqmma-20261220/` · 本地镜像：`remote/`
> 本终稿覆盖 R12–R19（2026-12-20 晚 ~ 12-21 傍晚）
> 收尾日期：2026-12-21

---

## 0. 一句话总结

**pp 侧优化完成（+30%），tg 侧瓶颈定性为驱动 futex 忙等（用户态不可干预），应用层 MTP×np 到顶（聚合 ~19-20 t/s），内核融合三条路线全部证伪。S80 的用户态软优化至此走到尽头。**

净成果：pp512 **71.92 → 93.49（+30%）**、pp8192 **65.63 → 82.68（+26%）**、tg128 **5.11 → 5.36（+5%）**、server+MTP 单流 **~11 t/s（2 倍）**、np2+MTP 聚合 **19.6 t/s**。

---

## 1. 成绩演进总表

| 轮次 | pp512 | pp8192 | tg128 | server tg | 关键增量 |
|---|---|---|---|---|---|
| 基线（R1 前） | 71.92 | 65.63 | 5.11 | — | 上游原版 |
| R11 归档 | 91.63 | 81.15 | 5.28 | — | q4-mma 内核 + iq2_s N=1 yield |
| R12 | 91.60 | 79.55 | — | — | 战场转移到 pp 非 qmma 部分 |
| R13 | 91.42→100.56* | →88.06* | — | — | *GDN 消去上界；MTP 首通 |
| R14 | **93.55** | **82.68** | 5.29 | **10.3~10.6** | silu float4 + MTP Q4_K_M GPU 共存 |
| R15 | 93.49 | 82.68 | 5.29 | 10.3~10.6 | chunked GDN 默认关（比 ar 慢 1%） |
| R16 | 93.49 | 82.68 | 5.29 | 10.3~10.6 | 纯诊断：定位 futex 巨兽 |
| R17 | 93.49 | 82.68 | 5.29 | 11.07@np1 | np2+MTP 聚合 19.6 / np4+MTP 18.94 |
| R18 | 93.45 | — | 5.37 | — | 融合全开 vs 全关：tg +7% |
| R19 | 5.36 | — | 5.36 | — | 7% 归属 GDN；matmul-GLU 证伪 |

**当前部署成绩（R16 后未再变动）**：
- llama-bench：pp512 **93.49** / pp8192 **82.68** / tg128 **5.29** / tg-only **5.36**
- server+MTP（Q4_K_M GPU draft）：单流 **~11 t/s**（2.15×）；np2+MTP 聚合 **19.6 t/s**；np4+MTP 聚合 **18.94 t/s**；np4 无 MTP 16.75 t/s
- 接受率 ~0.72 / mean 3.1 token

---

## 2. 逐轮结论精要

### R12 — pp 侧 profiling：战场转移决策
- 用 `GGML_MUSA_QMMA_SKIP` 消去法测得：**非 qmma 部分占 pp512 墙钟 24.6% / pp8192 32.0%**（随上下文增长），砍一半 ≈ pp +17~24%，与 R1-R11 全部收益同量级 → 决策从"继续磨 qmma"转向"优化算子间部分"。
- **方法论铁律**：msys trace 的 per-kernel 占比全是假归因（dur=采集批次间隔，全局停顿被摊到在飞内核）——`qmma_quantize` trace 显示 12.2%，墙钟消去仅 1~3%。**只有墙钟消去可信**。
- 模型结构确认：Qwen3.5-27B-UD-Q2_K_XL 是**稠密混合 SSM/GDN+attention**（标签 moe 误导，无 MoE），64 层 hidden 5120，每 4 层 1 个全注意力层，其余为 GDN 线性注意力。

### R13 — GDN 定位 + MTP 首通
- 墙钟消去矩阵：**GDN +10%（pp512）/ +8.5%（pp8192）= pp 侧真正巨兽**；rms_norm +0.4%、add +0.5%、silu +1.9%（小目标）。
- MTP 首次跑通：接受率 **72.5%**、平均接受长度 **3.17**——draft 质量极好；但 CPU draft 677ms/token → 1.48 t/s（比无 MTP 慢 3.5×），瓶颈在 draft 放不进显存。
- GDN chunked MMA 在 MUSA 被禁（`select_gdn_mma_path` 走 ar，`AMPERE_MMA_AVAILABLE` 排除 MUSA）。

### R14 — silu 微优化 + MTP Q4_K_M 共存（双喜）
- **silu/swiglu float4 快速路径**：去 div/mod + 4 元素/线程 → pp512 **+2.3%**、pp8192 +1.9%（超出 NOACT 预测的 +1.9%。
- **MTP Q4_K_M GPU draft 共存**：把 draft 量化为 Q4_K_M（2.03GB）后与 GPU 共存 → tg **5.27 → 10.56 t/s（2.0 倍）**，接受率 0.614/2.84。
- 踩坑：`llama-quantize` MUSA 路径段错误 → `MUSA_VISIBLE_DEVICES=""` 强制 CPU + `--allow-requantize`。

### R15 — chunked fp32 GDN：验证通过但默认关闭
- 写 `gdn_chunk_fp32<8,16>` 纯 fp32 FMA 版本，temp=0 逐字一致（正确性铁证）。
- 最优 C8V16 = pp512 92.60，比 ar（93.55）**慢 ~1%**——smem 28KB/块硬约束，fp32 挤不下上游 bf16 布局 → 默认关闭（`GGML_R15_CHUNK=1` 显式启用），基线无损。
- 结论：chunked 在 mp_21 难超 ar，基础设施保留。

### R16 — decode 侧勘探：找到 futex 巨兽（项目转折点）
- **gdb 活体栈（sudo attach）铁证**：每 decode 步主线程一次 `musaStreamSynchronize` → libmusa 内部 `sched_yield` 忙等；驱动事件线程（Thread 7）**97% CPU 全速轮询** GPU 完成信号；双忙等线程在 2 核互抢 → 每次 yield 完整切换 + `clear_bhb_loop`（Spectre BHB 税 8%）。
- **定量模型**：固定开销 **F≈168ms/步**（与 token 数无关）+ 边际 **P≈17.7ms/token**；strace futex 36.1 万次 ×197µs = 71.5s（占 82%），sched_yield 298 万次。
- 这解释了此前所有 decode 现象：MTP 恰好 2×、R13 钩子收益微小、11 轮 pp 大涨而 tg 几乎不动。
- **证伪清单**：KMD 参数 `enable_async_job_submit`（modprobe+重启×2）、MUSA env 矩阵、spin/block sync、`-t/--poll`、SCHED_FIFO（适得其反）、MUSA 图捕获（S80 泄漏显存被禁）——**用户态无解**。

### R17 — MTP × np 叠加：证伪"30+"，应用层到顶
- np=1/2/4 × MTP on/off 矩阵（3 采样）实测：np1 5.16 → np1+MTP 11.07 → np2+MTP **19.6** → np4 无 MTP 16.75 → np4+MTP 18.94。
- **证伪 R16 的 30+ 预测**：MTP 2× 与 np4 3.16× 共享同一条 futex 忙等提交路径，**不可相乘**；MTP 边际随 np 递减（np1 +115% → np4 +13%）。np2 是聚合拐点，天花板 ~19-20 t/s。
- 落地生产脚本 `s80-prod-server.sh [NP] [PORT]`：低延迟用 np=2，并发容量用 np=4。

### R18 — 内核融合最小可证伪实验：binbcast no-go
- 零代码基线：`GGML_CUDA_DISABLE_FUSION=1` 全关 vs 全开 → pp -1.2%、**tg +7%**（5.37 vs 5.00）——推翻"融合只有 1-2%"的保守估计。
- 精细 gate：`NO_FUSE_ADD`/`NO_FUSE_MUL` → tg 纹丝不动（5.37，**零贡献**），根因是 decode 残差 add 孤立、无法形成连续 ADD 链；`NO_FUSE_NORM` → 5.31（~1%）。
- 当时把 7% 差值推给 matmul+GLU（**R19 已证伪**）。

### R19 — matmul+GLU 证伪 + 7% 归属定谳（融合路线闭合）
- 源码识破前提错误：matmul+GLU 两条路径在 S80 **全部物理堵死**——vec 路径 `should_fuse_mul_mat_vec_q` 遇 q4-mma 权重 `return false`；MMQ 路径 `turing_mma_available(cc)`（NVIDIA only），S80=MTHREADS cc → false；matmul+bias 同走 vec_q 门控也堵死。
- 墙钟 gate 坐实：`NO_MMGLU` → 5.37（**零贡献**）；`NO_GDN` → **5.08（-5.4%）**；`NO_ROPE` → 5.37（0%）。**7% 真正来源 = GDN 融合族**（与 R13 NOGDN +10% 一脉相承）。
- GDN 细分：ssmconv -1.1%、gdnpro -0.6%、gdncache 0%——单点天花板 ~1%，且上游已全量启用，无扩大空间。
- **内核融合路线闭合**：binbcast / matmul-GLU / GDN 三条都无实质空间。

---

## 3. 完整证伪链（勿重试清单）

| 方向 | 轮次 | 证伪原因 |
|---|---|---|
| qmma_quantize 优化 | R12 | trace 12.2% 是假归因，墙钟仅 1~3% |
| GDN chunked MMA（官方） | R13 | MUSA 上 `select_gdn_mma_path` 走 ar，AMPERE_MMA_AVAILABLE 排除 |
| CPU draft / Q8_0 draft | R13 | CPU draft 慢 3.5×；Q8_0 5.6GB 超显存 |
| chunked fp32 GDN（自研） | R15 | smem 28KB 硬约束，比 ar 慢 1% |
| decode 侧驱动参数调优 | R16 | KMD/env/sync 模式/SCHED_FIFO/图捕获全试，用户态无解（futex 忙等在 libmusa 内部） |
| N=1 mmvq 全类型推广 | R16 | K 系 mmvq 远慢于 qmma（-10%），仅 iq2_s 类型独有 +14% |
| MTP × np 相乘 | R17 | 共享 futex 提交路径，不可相乘；np2 是拐点 |
| binbcast add/mul 融合 | R18 | 残差 add 孤立，无可融链，零贡献 |
| matmul+GLU/bias 融合 | R19 | q4-mma 布局 + NVIDIA-only 门控，物理堵死 |
| 扩大 GDN 融合覆盖 | R19 | 已全量启用，单点 ~1%，无空间 |

---

## 4. 当前可用配置（生产落地）

### 4.1 源码状态
- `mul-mat-q4-mma.cu` md5 = `4506a4d458c8955c3b1165125b03dd67`（R16 env-gated 补丁版，原件 `f6d996ab...`）
- `fusion.cu` md5 = `e9e288e96b8ae740cdc1b33c88202343`（R18/R19 实验后已还原，gate 数 0）
- `libggml-musa.so` 已重编回原状，无残留进程，GPU 空闲 103MiB
- env-gated 开关（默认关，保留基础设施）：`GGML_R16_N1_MMVQ(_T)`、`GGML_R16_SCHED`、`GGML_R15_CHUNK`

### 4.2 启动命令
```bash
# 生产 server（np=2 低延迟 / np=4 并发容量，PORT 默认 8756）
~/s80-scripts/s80-prod-server.sh 2 8756

# 手动 MTP server（单流 ~11 t/s）
llama-server -m ~/models/Qwen3.5-27B-UD-Q2_K_XL.gguf \
  -md ~/models/Qwen3.5-27B-MTP-ONLY-Q4_K_M.gguf \
  --spec-type draft-mtp -fa on -ngl 99 -ctk f16 -ctv f16

# e2e bench
bash ~/s80-scripts/s80-llama.sh ~/llama.cpp/build-musa/bin/llama-bench \
  -m ~/models/Qwen3.5-27B-UD-Q2_K_XL.gguf -fa 1 -ngl 99 -ctk f16 -ctv f16 -r 1 -p 8192 -n 0
```

### 4.3 复现方法论（贯穿全项目的铁律）
1. **墙钟消去是唯一判据**：msys trace 单内核占比、微基准单次结果都不可信；改一个开关看墙钟变化才是真相。
2. **噪声控制**：pristine/补丁交替 ×3 取中位数，同日同温对比（pp8192 噪声 ±2%）。
3. **正确性验证**：无 CHECK 的场景用 temp=0 逐 token 生成等价性测试。
4. **pkill 写 `"llama-serve[r]"`**：防止 ssh 命令行自匹配；跑 bench 前清残留。

---

## 5. 结论与遗留

**项目结论**：
- **pp 侧**：从 qmma 内核微调（R1-R11）到算子间优化（R12-R14），+30% 已到位，GDN 是 pp 侧最大单一算子但 chunked 路线在 mp_21 无收益。
- **tg 侧**：瓶颈是驱动 futex 忙等（每步 168ms 固定开销），用户态完全不可干预——这是 S80 平台的硬限制，不是 llama.cpp 的问题。
- **应用层**：MTP（2×）+ np 并发已榨到 ~19-20 t/s 聚合天花板，二者不可叠加相乘。
- **内核融合**：三条路线全部证伪或已到顶。

**唯一未探索的方向（非用户态可控）**：
- 摩尔线程修复 runtime 的忙等 → 阻塞等待（据 R16 推算，一次性 +90% 潜力）。需厂商支持。
- LLM 层 MTP 参数微调（draft token 数 / acceptance 阈值）——空间有限。

**交付物**：
- 9 份轮次汇报：`S80-第N轮汇报-*.md`（12~19，R14 含①②）
- 本终稿：`S80-FINAL-终稿-R12至R19.md`
- 全部脚本/日志/补丁：远端 `~/s80-runs/ppqmma-20261220/`，本地镜像 `remote/`
- MEMORY.md 已记录完整脉络