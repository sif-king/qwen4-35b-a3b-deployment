# 踩坑与排障（现象 → 根因 → 修复 → 绕过）

按发生频率排序。所有条目 2026-12-04 于 M5 Pro / 48GB、llama.cpp b12977、UD-Q4_K_XL 实测。

## ① thinking 空回复（最易踩）

- **现象**：简单问题（"1+1"、"写个二分查找"）返回 200，但 `content` 是空字符串，推理全在 `reasoning_content`，不报错。
- **根因**：Qwen4 默认开 thinking，推理段吃满 `max_tokens` 预算，正文段 0 token。
- **修复**：调用方传**顶层** `"reasoning_effort": "low"`（或 `off`）+ 适当加大 `max_tokens`。
- **绕过/坑中坑**：⚠️ 把 `reasoning_effort` 塞进 `chat_template_kwargs` 会直接 HTTP 500，必须顶层或全局 `--reasoning off`。
- **验证**：`curl ... -d '{"reasoning_effort":"low","max_tokens":300,...}'` 后 `content` 非空即通过。

## ② 照搬旧脚本的 `-ngl 99` → 服务无限重启

- **现象**：加了 `-ngl 99` 后服务反复 `Restart`，日志 `failed to load draft model`。
- **根因**：`-ngl` 写死层数会**关掉新版自动显存适配**；MTP draft 头那 ~1G 分不出来，加载失败进死循环。
- **修复**：**整个删掉 `-ngl`**，让引擎自动算卸载多少层。
- **教训**：换引擎版本时旧参数要重新验证——同一参数在新版行为可能变。

## ③ MTP 投机深度别拉满

- **现象**：`--spec-draft-n-max 3` / `4` 比 `2` 还慢。
- **根因**：全在显存时 2 是接受率/开销比最优点；3/4 的 draft 生成成本超过接受收益。
- **修复**：默认 `--spec-draft-n-max 2`。专家被挤出到 CPU 时必须降回 `1`。
- **验证**：看日志 `draft acceptance`，健康区间 0.4–0.68（实测 0.57–0.68）。

## ④ 两套采样参数别混

- **现象**：非思考模式用 thinking 的 temp 1.0 会发散/复读；思考模式用 0.7/0.8 会过早收敛。
- **根因**：思考（开放式推理）与非思考（快答防复读）的最优采样不同。
- **修复**：`start-llama.sh 思考` = temp 1.0 / top_p 0.95 / top_k 20；`非思考` = `--reasoning off` + temp 0.7 / top_p 0.8 / presence 1.5。脚本已分好，别手改混用。

## ⑤ 上下文档位：48GB 196K 可稳跑，262K 崩（实测）

- **现象**：`-c 262144` 能加载（权重 mmap 不占满），但预填时 `ggml_metal_device_get_memory` 分配失败 → 服务 abort。
- **根因**：KV 是真占内存的，262K 档 KV 超出 48GB 可分配上限（官方 1M 压缩 KV 的红利 Mac 吃不到那么多）。
- **实测阶梯（单槽位，实际喂入口径）**：32K free 15% / 65K free 16% / 131K free 7%（贴地，98.7s 最快） / **196K 冷 prefill 实际喂入 161758 tok/358.6s ≈451 t/s（约 6 分钟，喂到窗口 200704 的 81%）、不崩、free 10%（可稳跑默认档）** / 262K 崩。
- **修复**：日常 `-c 200704`（196K 默认档）；想贴地稳跑降 `CTX=131072`；**别开 262K/1M**。
- **复现**：`bash bench/ctx_sweep.sh`（预填探针法，喂入量永远比窗口小一截，默认测 32K/65K/131K/196K/262K）。

## ⑥ 引擎必须够新

- **现象**：旧 llama.cpp（0.9.x）加载 Qwen4 权重报架构不识别。
- **根因**：Qwen4 是混合线性注意力（Gated DeltaNet + 稀疏注意力）+ n-gram 嵌入 + MTP 头，需要 1.1.0-dev 之后 master 的解析器。
- **修复**：用 GitHub 最新 Mac arm64 预编译包（截至 2026-12-04 为 b12977，用前实查）；源码路线 `cmake -B build -DGGML_METAL=ON` 重编译。

## ⑦ 与同机其他模型内存争抢

- **现象**：同时跑视频生成模型 / 另一台 Ollama 实例时，Qwen4 大上下文请求变慢或 swap。
- **根因**：48GB 统一内存被多模型分摊（Qwen4 权重 ~24.7G + KV）。
- **修复**：基准测试/大上下文场景**错峰**，别并发压；跑前查 `memory_pressure` free% 与 `sysctl vm.swapusage`。

## ⑧ 速度数字别混口径

- **现象**：社区 100–174 tok/s，自测 56 t/s，"差 3 倍"。
- **根因**：有的含 prefill 端到端、有的是纯 decode 开加速、量化档位也不同（MLX 4bit vs GGUF Q4_K_XL）。
- **修复**：只同口径对比。本文基线：512 tok 生成 ≈ 56 t/s（含 MTP，196K 单槽位默认档，`reasoning_effort=low`）；预填 32K ≈ 629 t/s、65K ≈ 847 t/s、131K ≈ 772 t/s（均为服务端纯计算口径）；**196K 实际喂入 161758 tok/358.6s ≈ 451 t/s（端到端墙钟口径，含 ~16 万 token 请求体网络传输，别拿它跟前三个纯计算数直接比）**。日常对话不触发满窗，各档 decode 同速（~56 t/s）。
- **验证**：`/metrics` 里 `tokens_predicted_total / tokens_predicted_seconds_total`。

## ⑨ 默认 4 槽位偷走 3/4 的 KV（单用户必踩）

- **现象**：不加 `--parallel` 起服务，free% 瞬间 70%→5%、swap 顶满，像 OOM 但没报错。
- **根因**：llama-server 默认 `n_slots=4`，**每个槽位各占一份完整 KV**（4 × 196K 默认档 KV 直接爆）。
- **修复**：自用单实例加 **`--parallel 1`**（`start-llama.sh` 已内置）；多人并发才需要多槽。
- **验证**：启动日志 `n_slots = 1` 即生效。

## ⑩ 脚本工程小坑（开源物料自测发现）

- **bash 变量后粘全角字符**：`echo "端口 $PORT）"` 在 `set -u` 下把 `PORT）` 整体当变量名 → unbound variable 崩。写 `${PORT}` 用花括号界定。
- **双引号里的 `\n` 不是换行**：`rows="${rows}...\n"` 在 bash 里是字面反斜杠 n，要跨行拼接用数组 `rows+=("...")`。
- **bash 3.2（macOS 自带）空数组 + `set -u`**：`"${arr[@]}"` 空数组直接 unbound，用 `[ "${#arr[@]}" -gt 0 ] && for ...` 守卫。
- **受限沙箱会撕掉脚本内 `&` 子进程**：外层 agent 环境里 `bash x.sh` 且 `x.sh` 内部 `cmd &` 的后台进程会被杀（同 SIGTERM 家族）。普通终端无此问题；受限环境改用"被追踪后台任务跑服务 + 前台逐档探测"的分工。

## ⑪ 国内下载（魔搭直连）

- **现象**：走 HF 代理下载假死（TCP 建连 0 字节）或 502。
- **根因**：HF Xet 分块经代理不稳定；国内直连魔搭最快 ~15-20MB/s。
- **修复**：`deploy/download.sh` 已内置——清代理变量、`-C -` 断点续传、最多 5 次自愈循环、GGUF 魔数校验、磁盘预检（阈值 42G）。
- **验证**：三个 gguf 头 4 字节都是 `GGUF`，大小 24.72G / 11.52G / 0.90G。

## ⑫ 本地探测端点会被 127.0.0.1 透明代理「误答」（写探测脚本必踩）

- **现象**：写个脚本 curl 本地端口判「服务在不在」，结果无服务时不返回 `000`（连接失败），而是 **`502`**，脚本误判成「服务在」。
- **根因**：本机 shell 有 `HTTP_PROXY/HTTPS_PROXY=http://127.0.0.1:<端口>`（透明代理）。`curl --noproxy localhost` **只豁免 hostname 叫 `localhost` 的**；脚本里 URL 用 `127.0.0.1` → 没被豁免 → 请求漏到代理 → 代理对那个空闲端口无上游，回 502。
- **修复**：本地探测一律用 **`curl --noproxy '*'`**（豁免所有主机）。干净对照（2026-12-04 实测）：

  | 端口 | `--noproxy '*'` | `--noproxy localhost`（错） |
  |---|---|---|
  | 8000（有服务） | 200 | 200 |
  | 8999（无服务） | **000** | 502 |

  用 `*` 后判定可靠：有服务=200、无服务=000。`deploy/ensure-qwen4.sh` 已按此修。
- **教训**：任何「探测本地回环端点」的脚本，`--noproxy` 必须写 `*`，别写 `localhost`（URL 用 IP 时不生效）。

## ⑬ 思考档位只有 low / high / xhigh（发 medium / max 会 400）

- **现象**：客户端（WorkBuddy / hermes 等）把思考档位选到「中」或「极高 / 最高」，请求发本地模型直接 HTTP 400：`reasoning_effort "medium" is not supported by the chat template, supported levels: low, high, xhigh`（`max` 同报 400）。
- **根因**：该 GGUF chat template 原生只认 **3 个思考深度档 + 关思考**：`low` / `high` / `xhigh`，外加 `off`（等价 `none`，关思考）。服务端**不做 clamp**——遇到不支持的值是硬拒 400，不是静默降级到最近档。
- **修复（调用方）**：只发 `low` / `high` / `xhigh`；要关思考发**顶层** `"reasoning_effort":"off"`（⚠️ 同①：塞 `chat_template_kwargs` 会 500）。
- **客户端标签 → API 值映射**（2026-12-04 实测，8000 端口）：

  | UI 档位 | 发的值 | 本地模型 |
  |---|---|---|
  | 低 | `low` | ✅ |
  | 中 | `medium` | ❌ 400 |
  | 高 | `high` | ✅ |
  | 超高 | `xhigh` | ✅ |
  | 极高 / 最高 | `max` | ❌ 400 |

  即 UI 上「两个更高档」里**只有「超高 xhigh」能用，「极高 max」会 400**；「中 medium」同样 400。思考深度随档位定性递增（low < high < xhigh），未逐档测 token 差异，不写死数字。
- **配置层（WorkBuddy）**：`~/.workbuddy/models.json` 里该模型条目的 `reasoning.supportedEfforts` 写成 `["low","high","xhigh"]`——去掉会 400 的 `medium`、勾上 `xhigh`；改完**重启 WorkBuddy** 让档位列表刷新（该文件启动时读取）。
- **UI 勾选层兜底**：若重启后界面上「超高」仍未被勾上，说明该勾选状态不在 `models.json`（它只声明支持哪些值），而在 UI 数据层（`~/.workbuddy/local_storage` 或 `workbuddy.db`）——需在那一层补 `xhigh`（**此层未实测，按重启后现象判断**）。
- **验证**：`curl --noproxy '*' http://127.0.0.1:8000/v1/chat/completions -d '{"model":"qwen4","max_tokens":3000,"reasoning_effort":"xhigh","messages":[{"role":"user","content":"hi"}]}'` → 200；把值换成 `medium` 或 `max` → 400。

## ⑭ launchd 拉起的进程读不到 ~/Documents（TCC 隐私保护，exit 126）

- **现象**：router 壳挂 launchd（`RunAtLoad` + `KeepAlive`）后，`launchctl print gui/$(id -u)/com.user.qwen4-router` 显示 `state = active`、但 `last exit code = 126` 每 5s 重试死循环；err 日志刷满：
  `/bin/bash: /…/deploy/launchd-serve.sh: Operation not permitted` + `shell-init: getcwd: cannot access parent directories`。8000 无人接管、调模型直接失败。
- **根因**：仓放在 `~/Documents/` 下 —— **`~/Documents`、`~/Desktop`、`~/Downloads` 是 macOS TCC 隐私保护区**。launchd（系统级权限上下文）拉起的 `/bin/bash` 去读这些目录里的文件，没有「完全磁盘访问」授权 → 内核直接 EPERM。与 WorkBuddy/终端不同：终端或 App 起的进程继承 **App 自己的 TCC 授权**（你在系统设置里给过 Terminal/该 App 权限），launchd 拉的是裸 `/bin/bash`，谁的授权都不继承。
- **判定**：`Operation not permitted`（EPERM）不是 `No such file` —— 文件在、就是不给读；`exit 126` = "找到命令但无法执行"（bash 自身或它要读的东西被 EPERM）。
- **修复（推荐）**：**把仓挪出 TCC 保护区**（如 `~/qwen4-35b-a3b`，home 顶层不受保护），preset 里的绝对路径同步改，重新 `install-launchd.sh`。同卷 `mv` 秒级完成、不拷 35G 权重，且**引擎 build 号升级不废授权**（比给 `llama-server` 加「完全磁盘访问」强——那条路带 build 号路径，一升级就失效）。
- **修复（备选）**：原地不动，则去 系统设置 → 隐私与安全性 → **完全磁盘访问**，把真正要读权重的二进制（`llama-b*/llama-server`）加进去，plist 的 `ProgramArguments` 改成直接 exec 该二进制（而非 `/bin/bash 脚本`，TCC 认的是被授权的 app 身份，宽泛的 `/bin/bash` 授权基本没意义）。缺点：路径含 build 号，引擎升级后要重加。
- **验证**：重挂后 `launchctl print gui/$(id -u)/com.user.qwen4-router` 无 126、`pid` 非空；`tail deploy/logs/llama-router.err.log` 不再刷 `Operation not permitted`；`/health` 200 且 `/v1/models` 能 on-demand 加载 35B。
- **教训**：任何「系统级常驻进程要读用户目录」的部署（launchd / cron / 系统服务），**先确认目标目录在不在 TCC 保护区**（`~/Documents`、`~/Desktop`、`~/Downloads`、iCloud 目录都在内）；测试时别拿终端 App 的身份当参照——launchd 的权限上下文和终端是两个世界。
