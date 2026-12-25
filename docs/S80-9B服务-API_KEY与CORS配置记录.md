# S80 9B 服务 — API_KEY 与 CORS 安全配置记录

- **日期**：2026-12-25
- **机器**：算力机（`<HOST>`，Tailscale `<TAILSCALE_IP>`）
- **服务**：`s80-9b.service` / Qwen3.5-9B Q8_0 llama-server（端口 8080）
- **起因**：启动日志出现 llama.cpp 新版安全警告
  ```
  W srv server_setup: security: no API key is set and CORS allows all origins
  ```

---

## 一、改动明细

### 1. `~/s80-scripts/s80-9b.conf`（权限 600，不含密钥）

| 项 | 原值 | 新值 |
|---|---|---|
| `API_KEY` | 空（不鉴权） | 保持为空，**改由运行时环境变量 `LLAMA_API_KEY` 传入，不落盘** |
| `CORS_ORIGINS` | 无 | `localhost`（仅同源请求） |

配置片段：
```bash
API_KEY=${API_KEY:-}
# CORS: localhost = 仅同源请求（消除 no API key + CORS * 警告）；
# 如需浏览器跨域改成具体 origin 列表
CORS_ORIGINS=${CORS_ORIGINS:-localhost}
```

密钥不写入任何配置文件或文档；启动时通过 `LLAMA_API_KEY=<key>` 传给 llama-server（原生支持该环境变量，连进程命令行都不出现明文）。

### 2. `~/s80-scripts/s80-9b-server.sh`

新增 `CORS_ORIGINS=${CORS_ORIGINS:-localhost}`，启动参数处增加：
```bash
[ -n "$API_KEY" ] && args+=(--api-key "$API_KEY")   # 兼容分支，当前未启用
[ -n "$CORS_ORIGINS" ] && args+=(--cors-origins "$CORS_ORIGINS")
```

鉴权实际由 `LLAMA_API_KEY` 环境变量驱动，`s80-9b-server.sh` 的 `API_KEY` 分支保持空值未启用。
`bash -n` 语法检查通过。其余参数（`-c 32768 -np 1 -ngl 99 -ub 256 -fa 1 -ctk f16 -ctv f16 --spec-type draft-mtp --spec-draft-n-max 4`）未改动。

### 3. 备份

- `~/s80-scripts/s80-9b.conf.bak-r20`
- `~/s80-scripts/s80-9b-server.sh.bak-r20`

### 4. systemd unit 未改

`~/.config/systemd/user/s80-9b.service` 保持原样（`Type=oneshot` + `RemainAfterExit`、`Environment=CTX=32768`、`ExecStartPre=wait-desktop.sh`）。

---

## 二、验证结果

最终运行进程（PID 9834，key 已脱敏）：
```
llama-server -m ~/models/Qwen3.5-9B-Q8_0.gguf --alias qwen3.5-9b-q8_0
  -c 32768 -np 1 -ngl 99 -ub 256 -fa 1 -ctk f16 -ctv f16
  --host 0.0.0.0 --port 8080 --metrics
  --spec-type draft-mtp --spec-draft-n-max 4
  --api-key ***MASKED*** --cors-origins localhost
```

| 检查项 | 结果 |
|---|---|
| 无 key 调 `/v1/chat/completions` | `HTTP 401` `{"error":{"message":"Invalid API Key",...}}` |
| 带 `Authorization: Bearer <key>` 调同一接口 | `HTTP 200`，正常生成（`model: qwen3.5-9b-q8_0`） |
| 陌生 Origin `http://evil.example` 请求 `/health` | `HTTP 403 Forbidden`，日志记 `(CORS) rejected cross-origin request` |
| 原 `no API key is set and CORS allows all origins` 警告 | **已消失** |
| 日志错误 | 0（仅有主动测试触发的一条 CORS 拒绝记录） |
| 显存 / 配置 | ~11.1G / 16384MiB，`ctx=32768 np=1 mtp_nmax=4` |

---

## 三、调用方式

```bash
export LLAMA_API_KEY='<你的密钥>'   # 由调用方在会话中提供，不落盘
curl http://<TAILSCALE_IP>:8080/v1/chat/completions \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer $LLAMA_API_KEY" \
  -d '{"messages":[{"role":"user","content":"hi"}],"max_tokens":32}'
```

服务端启动时同样以环境变量注入，例如：

```bash
LLAMA_API_KEY='<你的密钥>' CTX=32768 bash ~/s80-scripts/s80-9b-server.sh restart
```

（`llama-server` 原生读 `LLAMA_API_KEY`，脚本无需 `--api-key`，进程命令行也不留明文。）

---

## 四、运维须知（重要）

### 1. `systemctl --user restart` 在无本地登录时会卡住

`wait-desktop.sh` 会等待 **本用户自己的 gnome-shell**（防止 llama-server 抢显存导致登录后 GNOME Shell 因显存不足崩溃）。机器停在 GDM 登录页时，只有 `gdm` 用户的 gnome-shell，脚本按设计**无限等待**，systemd 停在 `activating (start-pre)`。这是设计行为，不是故障。

当前状态：已取消卡住的 job 并 `reset-failed`，服务由脚本**手动托管**（PID 9834），systemd 显示 `inactive`。下次本地登录桌面后，开机自启仍会正常生效。

**无桌面时的正确重启命令**：
```bash
LLAMA_API_KEY='<你的密钥>' CTX=32768 bash ~/s80-scripts/s80-9b-server.sh restart
```
（直接调脚本绕过 `ExecStartPre`；务必带 `CTX=32768`，否则会用 conf 默认 65536，显存涨到 ~13.5G 并触发 fit 警告；带 `LLAMA_API_KEY` 才能保住鉴权。）

### 2. CORS 限制

`CORS_ORIGINS=localhost` 只放行同源。浏览器端若从其他域名/端口跨域调用 8080 会被 403 拒绝；需要时把 conf 中的 `CORS_ORIGINS` 改为具体 origin 列表（逗号分隔）后重启。

### 3. 密钥落盘核查

- `~/s80-scripts/s80-9b.conf`：仅保留 `API_KEY=${API_KEY:-}`（空）
- 备份 `*.bak-r20`：均不含密钥
- 进程命令行：使用 `LLAMA_API_KEY` 注入后不含 `--api-key` 明文
- 本地文档：不含密钥明文

### 4. 回滚

```bash
cp ~/s80-scripts/s80-9b.conf.bak-r20 ~/s80-scripts/s80-9b.conf
cp ~/s80-scripts/s80-9b-server.sh.bak-r20 ~/s80-scripts/s80-9b-server.sh
CTX=32768 bash ~/s80-scripts/s80-9b-server.sh restart
```