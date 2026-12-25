# S80 · MUSA llama.cpp 20 轮优化与迁移复现包

摩尔线程 **MTT S80**（mp_21 / MUSA SDK 4.3.0）上 llama.cpp 的 20 轮性能优化记录与可迁移复现资产。

> 基线：上游 llama.cpp commit `17cc8466`（2026-12-15）· 模型 Qwen3.5-27B-UD-Q2_K_XL

## 成绩（R19 落定）

| 指标 | 基线 | 最终 | 提升 |
|---|---|---|---|
| pp512 | 71.92 t/s | **93.49 t/s** | **+30%** |
| pp8192 | 65.63 t/s | **82.68 t/s** | **+26%** |
| tg128 | 5.11 t/s | **5.36 t/s** | +5% |
| server + MTP 单流 | — | **~11 t/s** | 2× |
| server + MTP + np 聚合 | — | **19.6 t/s**（np2）/ 18.9（np4） | 4× 容量 |

核心结论：**pp 侧优化已到位**（+30%）；**tg 侧瓶颈是 MUSA 驱动 futex 忙等**（每步 ~168ms 固定开销，用户态不可干预）；**内核融合三条路线全部证伪或到顶**（binbcast 0% / matmul+GLU 被 MUSA 门控堵死 / GDN 融合上游已全量启用）。唯一剩余杠杆是等厂商修复 runtime 忙等。

## 仓库内容

| 路径 | 内容 |
|---|---|
| `S80-迁移复现指南.md` | **拆卡迁移全流程**：有效部分清单、环境基线、两套复现方案、验收命令与期望值、8 条坑 |
| `docs/S80-FINAL-终稿-R12至R19.md` | 项目终稿：成绩演进总表、逐轮精要、10 项勿重试证伪链、生产配置 |
| `docs/S80-第二十轮汇报-MTP参数微调.md` | R20：单流 n-max=5 最优但并发 np=2 反跌 35% 的反转结论 |
| `docs/S80-9B服务-API_KEY与CORS配置记录.md` | 9B 服务鉴权 / CORS 配置与验证（密钥不落盘方案） |
| `MANIFEST.txt` | 上游 commit、环境版本、关键源码 md5 校验值 |
| `scripts/s80-*.sh` | 生产启动、MTP 并发、9B 服务、驱动监视等日常脚本 |
| `scripts/s80-desktop-guard.*` | 桌面守卫：9B 占 ~11GB 显存时 gnome-shell 会在 `mtgpu_dri.so` 里 SEGV（登录弹回 GDM）。守卫定时检查，无人登录桌面时自动停 9B 让出显存；`s80-9b-server.sh` 也拒绝在桌面登录前启动 |
| `scripts/r14~r20*.sh` | 关键实验脚本（MTP 验证、np 并发扫描、参数调优） |

> ⚠️ **大文件不在本仓库**：完整源码改动（22 改 + 4 新增内核，381 KB 补丁）与完整脚本包在迁移 tar 包内，见下节。本仓库是文本版文档、校验清单与核心脚本。

## 大文件位置

迁移包（含完整 patch + 4 个新增内核文件 + 完整脚本集（含桌面守卫）+ 本文档，118 个条目）：

```
算力机:~/s80-runs/s80-migration-kit.tar.gz        （源码 diff 补丁版，约 224 KB）
算力机:~/s80-runs/s80-migration-kit/src/
    ├── 0001-s80-20rounds-full.patch            （22 改 + 4 新增，381 KB，可一键 git apply）
    └── mul-mat-q4-mma.cu / mmv-kq-musa.cu|cuh / musa-fuse.cuh
```

## 快速复现（详见 `S80-迁移复现指南.md`）

```bash
# 1) 校验环境：MUSA Toolkit 4.3.0.CC2.1 / Driver 3.0.0 / gcc 11 / Ubuntu 22.04 / MTT S80
# 2) 拉取上游同版本并应用补丁
git clone https://github.com/ggml-org/llama.cpp.git && cd llama.cpp
git checkout 17cc84664dc95481dbd1dd3bf207a67a81261269
git apply /path/to/0001-s80-20rounds-full.patch
# 3) 编译（见 scripts/build_musa_q.sh 的 env）
cmake -B build-musa -DGGML_MUSA=ON && cmake --build build-musa --target ggml-musa llama-server llama-bench -j4
# 4) 验收：pp512 93.49 / pp8192 82.68 / tg128 5.36
```

## 勿重试清单（已证伪）

驱动/KMD 参数 · MUSA env 矩阵 · SCHED_FIFO · CUDA 图捕获 · binbcast 融合 · matmul+GLU 融合 · MTP×np 相乘 · n-max>3 的并发调优 · p-split/p-min/sampling 扫描 · chunked GDN

## 安全说明

- 所有脚本与文档**不含 API 密钥**；密钥通过 `LLAMA_API_KEY` 环境变量运行时注入，不落盘
- 文档中不再包含内网地址（已脱敏为 `<TAILSCALE_IP>`）
- 仓库内容已脱敏，可供公开

## 许可

MIT，见 [`LICENSE`](LICENSE)。本项目为针对 ggml-org/llama.cpp（MIT）在摩尔线程 MTT S80 上的优化实践记录与配套脚本，不包含上游源码本体；MUSA 工具链及驱动归其权利方所有。
