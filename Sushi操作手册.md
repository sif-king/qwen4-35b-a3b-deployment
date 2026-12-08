# Sushi 操作手册（Qwen4-35B-A3B · shell 壳模式 · 端口 12345）

> ⚠️ **重建版**：原件在 2026-12-06 一次误删中丢失（本地独有、未 push），此文档依据 `~/qwen4-sushi/*.sh` 现存脚本（start-sushi / switch-mode / ensure-shell / install-launchd / bench-assistant）重建，命令与参数均照抄脚本，非推测。
> 环境：M5 Pro / 48GB 统一内存 / macOS 27.2.1 / sushi 1.9.2 / STQ-4bpw。
> 路径说明：文中 `~/qwen4-sushi/` 为作者本机目录，读者按自己放置位置替换。
> 核心理念：**壳模式**——server 常驻 0 权重（~3s 就绪），35B 收到请求才 on-demand 加载（冷载 3.7s），空闲 `SUSHI_IDLE_EVICT` 秒自动卸回壳 → 平时不占 21GB 内存。

---

## 一、三档模式（关键心智模型）

| 模式 | 有效层 | 用途 | 速度 | 开关 |
|---|---|---|---|---|
| **stock** | 40 | 日常助理（不 loop） | 最快（热态 ~80 t/s） | `--no-loop` |
| **loop2** | 56 | 难题涨分（代码/Agent 类） | 慢 ~6×（7-8 t/s） | `--loop --loop-depth 2` |
| **loop3** | 72 | 最慢最强（深度推理） | 最慢 | `--loop --loop-depth 3 --loopcd-omega 0.15 --loopcd-ref first` |

- depth 是**启动参数**，不是请求级开关：同一时刻服务只有一个档位，切档要重载。
- 官方甜点：**T=2 日常、T=3 难推理**（官方推荐数据，详见《Sushi路线调研与量化质量对比》§2.3/§2.4；本机未单独实测温度档）。
- **别「闭眼加 loop」**：loop 是「把模型加深」不是「让模型多懂」——纯知识短板 loop 也救不了，只在 stock 会翻车的深推理难题上开，代价 decode 慢 6×、token 爆 6×。

---

## 二、启动 / 切档命令

### 2.1 一次性安装（首次，需你自己的终端 + 一次 sudo）

```bash
bash ~/qwen4-sushi/install-launchd.sh
```

它做 5 件事：① 检查权重目录 `qwen4-sushi`（目录名即模型名，不再需要软链别名）；② `iogpu.disable_wired_collector=1`（MLX 权重防解绑到 swap，装成 root LaunchDaemon）；③ 停掉占用 12345 的进程；④ 注册/重载 sushi 壳 launchd（KeepAlive 崩溃自愈 + 开机自启）；⑤ 验收（壳 ~3s 就绪 + on-demand 载 35B 出字验证）。

> 为什么必须你终端跑：agent shell 不是 loginwindow 子进程，`launchctl bootstrap` 会报 I/O error、sudo 被拦。

### 2.2 手动起服务（不走 launchd）

```bash
bash ~/qwen4-sushi/start-sushi.sh            # 默认 stock，ctx 384K（393216）
bash ~/qwen4-sushi/start-sushi.sh loop2        # 切 loop2
bash ~/qwen4-sushi/start-sushi.sh stock 1048576 # 自定义上下文（要 1M 传 1048576）
```

关键参数（`start-sushi.sh` 内）：`--ctx-size` 必须是 8192 倍数（脚本自动向下取整）；`--memory-budget-gb` 单位是 **GiB 不是 MB**（48GB 机官方建议 ~42）；`--qwen-gdn 16`（48GB 换更多上下文）；`--kv-quant 8`；`--prefix-cache-disk 3GB`（磁盘紧时必须限，否则会吃 free disk-4GB）；`--vision`（多模态客户端必带 image 字段，缺它 400 拒答）。

> ⚠️ **48GB 不能同时装两份 35B**：起 sushi（12345）前若 llama.cpp（8000）在跑，会贴地 OOM。先停 8000，或只短测。脚本有自检会提醒。

### 2.3 切档（launchd 壳模式下）

```bash
bash ~/qwen4-sushi/switch-mode.sh            # 只重载，档位不变
bash ~/qwen4-sushi/switch-mode.sh loop2       # 切 loop2（难题涨分）
bash ~/qwen4-sushi/switch-mode.sh stock 600   # 切 stock + idle-evict 600s
```

切档只影响**下次 on-demand 加载**的 35B，壳本身（0 权重常驻）不受影响。`SUSHI_IDLE_EVICT 0` = 纯常驻不卸载（占 21G）；`>0` = 空闲 N 秒卸回壳。

### 2.4 壳掉线了恢复

```bash
bash ~/qwen4-sushi/ensure-shell.sh
```

幂等：已在跑就跳过；被 bootout 了重新 bootstrap；残留没监听先 bootout 再 bootstrap。报 I/O error 就确认在 Terminal.app 里跑（agent 沙箱的 GUI 域写不进 `gui/$(id -u)`）。

---

## 三、验收

```bash
# 壳健康（0 权重，~3s 就绪）
curl -s --noproxy '*' http://127.0.0.1:12345/health   # 期望 {"status":"ok"}

# on-demand 载 35B 出字验证（用 WorkBuddy 配的别名 id）
# 卡住/不监听：tail -20 ~/qwen4-sushi/logs/sushi.err.log
```

---

## 四、WorkBuddy 集成（costgate provider）

- 模型名即权重目录名 `qwen4-sushi`（2026-12-08 改名，旧名 `qwen4-35b-a3b-local` 作废）。WorkBuddy `models.json` 里那条的 id 配 `qwen4-sushi`，on-demand 请求就能对上。
- costgate provider 片段（作者本机文件 `~/qwen4-sushi/costgate-provider-sushi.json`，不随仓分发；内容如下，粘进 costgate 的 provider 列表、按需改 id/name；前提：sushi 壳已在 12345 起服务）：

```json
{
  "id": "prov_local_sushi",
  "name": "Local sushi (Qwen4-35B-A3B)",
  "provider_id": "local",
  "api_key": "local",
  "base_url": "http://127.0.0.1:12345/v1",
  "enabled": true,
  "models": [
    {
      "id": "qwen4-sushi",
      "name": "Qwen4 35B A3B (本地 sushi·STQ 4bpw)",
      "type": "local",
      "baseUrl": "http://127.0.0.1:12345/v1",
      "pricing": { "input": 0, "output": 0, "cacheHit": 0 },
      "rateLimit": null
    },
    {
      "id": "qwen4-35b-a3b",
      "name": "Qwen4 35B（别名，实测可用）",
      "type": "local",
      "baseUrl": "http://127.0.0.1:12345/v1",
      "pricing": { "input": 0, "output": 0, "cacheHit": 0 },
      "rateLimit": null
    }
  ]
}
```

---

## 五、下载权重（Sushi 套，非本仓 llama 套）

```bash
# 权重落 ~/qwen4-sushi/models/qwen4-sushi/（56.82 GiB）
# ngram 11 分片（38.15 GiB）缺一个就起不来，必须下全
bash ~/qwen4-sushi/dl-final.sh   # HF 官方+本地代理（端口按你环境）~13.6 MB/s，最快
bash ~/qwen4-sushi/dl-hf.sh      # 备选
bash ~/qwen4-sushi/dl-ngram.sh    # 只补 ngram
```

> ⚠️ **不走脚本、自己挑文件下载时必读**（2026-12-08 修脚本时核过上游清单）：完整 pack = **62 文件** = 40 `layer-*.safetensors` + 3 个大权重 `model-trunk.safetensors` / `trunk-stq.safetensors` / `mtp-0.safetensors` + 11 `ngram-*.safetensors` + 8 个小文件（`model.safetensors.index.json` / `config.json` / `chat_template.jinja` / `tokenizer.json` / `tokenizer_config.json` / `README.md` / `loop/loop_adapter_mlx.json` / `loop/loop_adapter_mlx.safetensors`）。**只拉 40 个 layer 分片起壳必失败**——`model-trunk` / `trunk-stq` / `mtp-0` / `model.safetensors.index.json` 缺任一个都加载不起来（`index.json` 是权重发现入口，它引用的 54 个物理权重文件一个都不能少）。loop 两个 adapter 只在开 `--loop` 时需要。验收：`du -sh` 应 ~56.82 GiB，`/v1/models` 报 `qwen4-sushi`。

下载通路实测：HF 官方+代理 ~13.6 MB/s（推荐）；hf-mirror 直连 ~7.3 MB/s（可用）；hf-mirror 16 路并发 0 MB/s（限流，别用）。

---

## 六、与 llama.cpp 套的关系

- llama.cpp 套（本仓 `~/qwen4-35b-a3b`，端口 8000）：日常默认、稳快、国内直连。
- sushi 套（`~/qwen4-sushi`，端口 12345）：进阶，要 1M 上下文 / 要 loop / 要更快热态 decode 才切。
- 两套错峰用，不同时常驻。

> 命令与参数照抄 `~/qwen4-sushi/` 现存脚本；脚本会随 sushi 版本迭代，引用前实查。

---

## 七、参数配置建议（`--max-concurrent` 与 `--ctx-size`）

> 依据 `sushi memory-bill`（离线干跑，**不醒 GPU、不动 12345 壳**）实测。截至 2026-12-06 观测值：sushi 1.9.2 / STQ-4bpw / M5 Pro 48GB / `--kv-quant 8 --qwen-gdn 16 --mtp --vision --memory-budget-gb 42`。数字随 sushi 版本迭代，**用前实查**（跑一次 `sushi memory-bill <pack> ...` 即可复现）。

### 7.1 `--max-concurrent`：建议值 = 1（设 >1 买不到真并发）

- 官方 help 原话：「a model that owns its decode state **always serves one at a time**」「a value you set is held to the model's own batch width」。
- **铁证**（memory-bill 干跑，2026-12-06）：传 `--max-concurrent` 1/2/4/8，引擎 `options` 行**全部钳回 `max-concurrent=1`**，KV 行恒为 `1 slot × 4.25 GiB`（@ctx=196K）——引擎按「一次前向只带 1 个请求」算账，设 4/8 也降回 1。
- **结论**：35B STQ 包的 decode 是 MTP head + GDN 按请求独占，一次前向只装 1 行，**N>1 拿不到真并发**；「睡前多会话短任务不堵长任务」在这套 pack 上**没有参数解**——要么维持串行排队（现状：12345 活日志已出现 `[queue] waiting for max_concurrent 1`，短任务等 30–140s），要么上 vllm-metal 真合批（代价丢 1M 上下文 + MTP，两线回退，不建议）。
- 它唯一残存作用＝前缀缓存多留 N 个会话在 RAM（预热小赢，**不是** decode 并发）。
- **建议：`--max-concurrent` 不必显式设（默认 1 即正确），设了 >1 也是白设。**

### 7.2 `--ctx-size`：单会话天花板 1M，日常建议 384K（2026-12-06 定档）

（因 7.1 坐实并发买不到、引擎按单槽算 KV，**ctx 天花板 = 单会话天花板，并发不会额外吃 KV**。以下各档均 `--max-concurrent 1` 的 memory-bill 干跑值。）

| `--ctx-size` | KV 占用 | verdict | headroom | 用途 |
|---|---|---|---|---|
| 32K | 1.44 GiB | FITS | 15.4 GiB | 快问快答 |
| 64K | 2.30 GiB | FITS | 14.6 GiB | 宽裕日常 |
| 128K | 3.28 GiB | FITS | 13.6 GiB | 保守 |
| 256K | 5.23 GiB | FITS | 11.6 GiB | 单会话深挖 |
| **384K（当前壳，2026-12-06 起）** | 7.18 GiB | FITS | **9.7 GiB** | ✅ **推荐默认**（一个会话基本能干完活，少开新会话） |
| 512K | 9.13 GiB | FITS | 7.7 GiB | 更深 |
| **1M（1048576）** | 16.93 GiB | FITS | **仅 234.9 MiB（贴地）** | 整库塞上下文，独占 |

- **结论**：`--ctx-size` 最高可开到 1M（1048576），但 1M 档 headroom 只剩 234.9 MiB、贴地（2026-12-06 已实测 825K 跑通不崩，满窗冷 prefill 估算 15min+）。
- **建议**：日常 `--ctx-size 393216`（384K，headroom 9.7G 稳；上下文够长，一个会话基本把活儿干完，**不用频繁开新会话**）；要整库/更深才临时上 512K–1M。
- 注意：`start-sushi.sh` / launchd 脚本的 CTX 默认已改为 393216（384K）；launchd `com.user.sushi-12345` 的 `CTX=393216`，2026-12-06 已重启生效（实跑 `--ctx-size 393216`）。
