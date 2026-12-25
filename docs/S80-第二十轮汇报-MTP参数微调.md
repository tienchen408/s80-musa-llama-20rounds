# S80 第二十轮汇报 — MTP 参数微调

**时间**：2026-12-21 19:23 ~ 19:37　**赛道**：LLM 服务层（零代码改动、不改源码、风险为零）　**机器**：`<USER>@<TAILSCALE_IP>`

---

## 一、背景与目标

承接 R17（应用层到顶：MTP×np 不可相乘，聚合天花板 ~19~20 t/s）与 R19（内核融合三路闭合）。R16 已定谳 tg 瓶颈为驱动 futex 忙等（每步固定开销 F≈168ms），用户态不可干预。本轮换赛道到 LLM 服务层，**扫 4 个从未动过的 MTP 默认旋钮**，找 tg 单流最优组合。

已核准旋钮（llama-server --help）：`--spec-draft-n-max`（默认3）、`--spec-draft-p-split`（默认0.10）、`--spec-draft-p-min`（默认0.00）、`--spec-draft-sampling`（greedy/probabilistic）。

---

## 二、方法与铁律

- **只信墙钟**：curl 墙钟聚合（总 token / 总墙钟）+ server 自报 `timings.predicted_per_second` 双记录；不信 msys trace Time%。
- **隔离并发**：Phase A~D 固定 np=1、单客户端；Phase E 才开 np=2 验聚合。
- **每组 3 次采样取中位数**，接受率/平均接受长度从 server 日志 `draft acceptance = X (A/G), mean len = Y` 抓取。
- **逐阶段继承最优**：A 选出的 n-max 传给 B/C/D，B 选出的 p-split 传给 C/D，D 选出的 sampling 传给 E。
- 脚本：`~/s80-scripts/r20_mtp_tune.sh`（本地镜像 `remote/r20_mtp_tune.sh`）；数据 `~/s80-runs/ppqmma-20261220/r20_mtp_tune_summary.csv`。

**环境一致性交叉验证**：np2_ref（nmax3 默认组合）聚合 **19.59 t/s** 与 R17 实测 **19.6 t/s** 完全吻合；nmax3 单流 11.29 t/s 与 R17 的 11.07 同量级 → 测试环境可信。

---

## 三、Phase A — n-max 扫描（np=1，p-split=0.10，p-min=0，greedy）

| n-max | tps_med | 墙钟聚合 | 接受率 | 平均接受长度 |
|------:|--------:|---------:|-------:|-------------:|
| 2 | 10.40 | 10.03 | 0.8125 | 2.62 |
| 3（默认） | 11.29 | 10.85 | 0.6992 | 3.10 |
| 4 | 12.37 | 11.82 | 0.6122 | 3.43 |
| **5** | **12.70** | **12.11** | 0.5767 | 3.85 |
| 6 | 12.08 | 11.57 | 0.4821 | 3.85 |

**结论**：单流 n-max=5 最优，11.29→12.70 t/s（**+12.5%**）。机理：n-max 越大每步 draft 越长、同步次数越少 → 单流更快；但接受率单调下降（0.8125→0.4821）。nmax6 接受率跌破 0.5、均长不再增长（3.85 封顶），draft 计算变纯开销，反而变慢。

---

## 四、Phase B/C/D — p-split / p-min / sampling 全部证伪（无效）

| 阶段 | 扫描值 | tps_med | 接受率 | 均长 |
|---|---|---:|---:|---:|
| B p-split | 0.00 / 0.05 / 0.10 / 0.20 / 0.30 | 全 12.74 | 全 0.5767 | 全 3.85 |
| C p-min | 0.00 / 0.05 / 0.10 / 0.20 | 全 12.71~12.74 | 全 0.5767 | 全 3.85 |
| D sampling | greedy / probabilistic | 全 12.74 | 全 0.5767 | 全 3.85 |

**结论**：三个旋钮对 draft-mtp 路径**完全无影响**——墙钟、接受率、均长纹丝不动（3 次采样各自有 ±0.02 抖动，但中位数一致）。合理解释（推断，非定论）：这些参数作用于 draft 采样的概率阈值，而 MTP draft 是确定性 token 预测、greedy 接受判断不走概率采样，故被绕过。**勿再重试这三个旋钮。**

---

## 五、Phase E — 并发反转（决定性发现）

| 组合 | n-max | p-split | p-min | 单流 tps_med | **np=2 聚合** | 接受率 | 均长 |
|---|---:|---:|---:|---:|---:|---:|---:|
| best（单流最优） | 5 | 0.00 | 0.10 | 6.56 | **12.78** | 0.5767 | 3.85 |
| ref（R17 默认） | 3 | 0.10 | 0.00 | 10.44 | **19.59** | 0.6992 | 3.10 |

**结论**：**单流收益在并发下反转**——nmax5 在 np=2 聚合仅 12.78 t/s，比 nmax3 的 19.59 暴跌 **35%**。每路 tps 从 10.44 掉到 6.56。

机理（推断）：并发时 GPU 已被两个流占满，nmax5 每步 draft 5 token 的额外计算由"单流摊薄同步"变成"并发纯开销"，且加剧 R16 已定谳的 futex 忙等提交竞争。与 R17 的"MTP 边际随 np 递减"一脉相承——**draft 越激进，并发惩罚越重**。

---

## 六、最终结论与生产建议

1. **单流低延迟场景（np=1）**：可用 `--spec-draft-n-max 5`，12.70 t/s（+12.5%）。
2. **并发吞吐场景（np=2/4）**：**必须保持默认 n-max=3**，聚合 19.59 t/s。单流最优组合在并发下反而是毒药。
3. **p-split / p-min / sampling**：对 draft-mtp 无效，证伪，勿重试。
4. **生产脚本 `s80-prod-server.sh` 不改**：它默认 np=4、未显式设 n-max（即默认3），正落在并发最优区间。本轮"更优组合"仅单流成立、并发不成立，故不更新生产脚本。

**项目定格**：R20 证明服务层参数微调只有 n-max 一处有单流收益（+12.5%），且不可用于并发；结合 R16~R19 结论，S80 用户态优化（内核 + 应用层 + 服务层）三条路全部走到尽头。剩余唯一杠杆仍是等摩尔线程改 runtime 忙等→阻塞（R16 估计 +90% 潜力），非用户态可控。

---

## 七、复现与归档

- 脚本：`~/s80-scripts/r20_mtp_tune.sh` / 本地 `remote/r20_mtp_tune.sh`（md5 a82cec8c…）
- 数据：`~/s80-runs/ppqmma-20261220/r20_mtp_tune_summary.csv`、`r20_run.log`、各 case `r20_*.log`
- 单流最优复现命令：
  ```bash
  bash ~/s80-scripts/s80-llama.sh ~/llama.cpp/build-musa/bin/llama-server \
    -m ~/models/Qwen3.5-27B-UD-Q2_K_XL.gguf \
    -md ~/models/Qwen3.5-27B-MTP-ONLY-Q4_K_M.gguf --spec-type draft-mtp \
    --spec-draft-n-max 5 -fa on -ngl 99 -ngld 99 -c 1024 -np 1 \
    --host 127.0.0.1 --port 8757
  ```
- 系统状态：矩阵结束无残留进程，源码 md5 未动（fusion=e9e288e9… / mul-mat=4506a4d4…），GPU 已释放。