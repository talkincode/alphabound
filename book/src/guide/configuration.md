# 配置参考

配置文件为 **TOML**。生产约定路径：

| 文件 | 权限建议 | 内容 |
|---|---|---|
| `/etc/alphabound/alphabound.toml` | `0640` root:alphabound | 非密钥运行参数 |
| `/etc/alphabound/secrets.env` | `0600` root:root | OKX / LLM 密钥（systemd `EnvironmentFile`） |
| `/etc/alphabound/prompts/` | `0640` | 版本化系统 Prompt |

> 密钥**绝不**写入 TOML，也**绝不**进入 Agent Context。

仓库示例：[`config/alphabound.toml`](https://github.com/talkincode/alphabound/blob/main/config/alphabound.toml)。

---

## 完整示例

```toml
[app]
environment = "production"       # development | production
instance_id = "azure-btc-01"     # 写入事件，便于多实例区分

[exchange]
provider = "okx"
instrument = "BTC-USDT"
mode = "shadow"                  # shadow | demo | live
# rest_url = "https://www.okx.com"
poll_interval_ms = 5000

[risk]
max_drawdown = 0.10              # 不可热加载；Agent 不可修改
valuation = "conservative_liquidation"
allow_runtime_override = false
taker_fee_rate = 0.001
slippage_rate = 0.0005
initial_capital = 100.0          # shadow 模拟起始资金 (USDT)

[agent]
provider = "configured-adapter"
model = "configured-model"
decision_timeout_ms = 180000
prompt_dir = "/etc/alphabound/prompts"

[storage]
path = "/var/lib/alphabound/trading.db"
wal = true

[web]
bind = "127.0.0.1:8080"
static_dir = "/opt/alphabound/ui/current"   # 预留；当前 Dashboard 已嵌入二进制

[review]
short_interval_ms = 28800000   # 定期复盘·小周期 8h（小时级；4h = 14400000，最小 600000；0 = 关闭）
long_interval_ms = 604800000   # 定期复盘·大周期 7d（最小 3600000；0 = 关闭）
timeout_ms = 180000            # 复盘 LLM 超时，默认 180000，最小 30000；独立于 [agent] decision_timeout_ms，不被其封顶
```

---

## 分段说明

### `[app]`

| 键 | 类型 | 默认 | 说明 |
|---|---|---|---|
| `environment` | string | — | 环境标签，进日志/事件 |
| `instance_id` | string | — | 实例标识 |

### `[exchange]`

| 键 | 类型 | 默认 | 说明 |
|---|---|---|---|
| `provider` | string | `okx` | 交易所适配器 |
| `instrument` | string | `BTC-USDT` | 交易标的 |
| `mode` | string | `shadow` | 见 [运行模式](modes.md) |
| `rest_url` | string | `https://www.okx.com` | REST 根地址 |
| `poll_interval_ms` | u32 | `2000` | shadow 轮询间隔；**下限 200ms**（防打爆公共 API） |

### `[risk]` — 硬边界区

| 键 | 类型 | 默认 | 说明 |
|---|---|---|---|
| `max_drawdown` | decimal | `0.10` | HWM 相对最大回撤。**启动时加载，禁止热改** |
| `valuation` | string | `conservative_liquidation` | 净值口径 |
| `allow_runtime_override` | bool | `false` | 必须为 false；解析保留字段 |
| `taker_fee_rate` | decimal | `0.001` | 保守估值 taker 费率 |
| `slippage_rate` | decimal | `0.0005` | 退出滑点缓冲 |
| `initial_capital` | decimal | `100` | shadow 模拟账户起始 USDT；须 `> 0` |
| `min_trade_notional` | decimal | `0` | 每笔最低名义金额（USDT）。只**抬高**交易所 `min_notional`，不降低。低于此值的再平衡会 `plan_hold`；`0` = 仅用交易所下限 |
| `guard_min_trade_equity_frac` | decimal | `0.05` | 收紧型护栏：自主决策的最小调仓名义额 = 权益 × 该比例（与 `min_trade_notional` 取大）。清仓与回撤 ≥ `guard_sell_exempt_drawdown` 的卖出只受绝对下限约束。仅首次初始化使用，之后通过参数库/MCP 调整 |
| `guard_daily_trade_cap` | u32 | `6` | 滚动 24h 内 agent 自主成交上限；`0` = 关。仅首次初始化使用，之后通过参数库/MCP 调整 |
| `guard_reverse_cooldown_ms` | int | `14400000` | 与上一笔方向相反的交易至少间隔多久；`0` = 关。仅首次初始化使用，之后通过参数库/MCP 调整 |
| `guard_macro_sell_trend_break` | bool | `false` | 宏观/新闻论点驱动的卖出，须最近已收盘日线低于 50D 均线；日线不足 50 根时拒绝（fail-closed）。回放中以更高回撤换收益，故默认关。仅首次初始化使用，之后通过参数库/MCP 调整 |
| `guard_sell_exempt_drawdown` | decimal | `0.01` | 账户低于 HWM 达到该比例后，卖出不再被冷却/日上限/宏观门拖慢。仅首次初始化使用，之后通过参数库/MCP 调整 |

> `guard_*` 只能**否决**（HOLD），不会放宽 HWM 回撤底线、退出预留或任何 fail-closed 检查；强制退出与 operator 通道豁免。这些键**仅首次初始化使用，之后通过参数库/MCP 调整**（`propose` / `apply` 或 `rollback`）。库里已有 active 版本时，改配置文件不会覆盖；启动时若和 active 不一致会打 WARN，并列出差异字段。缺省即是出厂默认值，**无需写进生产配置**（旧二进制不认识这些键，写入会破坏回滚）。`min_trade_notional` 与 `max_drawdown` 仍直接读配置，不进参数库。回测见 [BACKTEST.md](https://github.com/talkincode/alphabound/blob/main/docs/BACKTEST.md)。

> 改 `max_drawdown` / 费率类参数 = **版本发布 + 人工确认**，不是运行中调参。

### `[agent]`

详见专章 [Agent 配置（OpenAI）](agent.md)。

| 键 | 类型 | 默认 | 说明 |
|---|---|---|---|
| `provider` | string | `openai` | 适配器名（当前仅 openai 兼容） |
| `model` | string | `gpt-4o-mini` | 可被 `LLM_MODEL` 覆盖 |
| `base_url` | string | `https://api.openai.com/v1` | 可被 `LLM_API_URL` 覆盖 |
| `decision_timeout_ms` | u32 | `120000` | 单次 LLM chat 墙钟超时（超时→HOLD，不阻塞 daemon） |
| `decision_interval_ms` | u32 | `600000` | 慢环基础间隔（活跃时段）；0 表示不按间隔调度 |
| `decision_interval_quiet_ms` | u32 | `0` | 静默时段间隔；0 = 同基础间隔 |
| `decision_min_interval_ms` | u32 | `120000` | 任意两次决策的硬性冷却下限（事件触发也受限） |
| `active_hours_utc` | string | `""` | UTC 活跃时段 `"start-end"`（end 不含，可跨 0 点如 `"22-4"`）；空 = 全天基础间隔 |
| `event_price_move` | decimal | `0.005` | 距上次决策价格偏离 ≥ 该比例提前触发；0 关闭。仅首次初始化使用，之后通过参数库/MCP 调整 |
| `event_drawdown_step` | decimal | `0.01` | 回撤较上次决策加深 ≥ 该比例提前触发；0 关闭。仅首次初始化使用，之后通过参数库/MCP 调整 |
| `event_price_drift` | decimal | `0.02` | 相对上次成交价累计偏离 ≥ 该比例提前触发（跨多次 HOLD，不受空转退避影响）；0 关闭。仅首次初始化使用，之后通过参数库/MCP 调整 |
| `volatility_enter` | decimal | `0` | 约 15 分钟 `(最高−最低)/最低` ≥ 该比例进入高波动档，放宽 HOLD 等待；0 关闭 |
| `volatility_exit` | decimal | `0.006` | 振幅 ≤ 该比例且持续 `volatility_exit_hold_ms` 才退出高波动档 |
| `volatility_interval_ms` | u32 | `180000` | 高波动档的复查间隔；仍受 `decision_min_interval_ms` 约束 |
| `volatility_exit_hold_ms` | u32 | `900000` | 退出高波动档所需的连续低振幅时长 |
| `volatility_flat_interval_ms` | u32 | `0` | 空仓（BTC 市值低于最小交易额）时高波动复查的间隔；0 关闭（同 `volatility_interval_ms`），否则 3–60 分钟。价格、回撤、风险模式等事件触发不受影响 |
| `prompt_dir` | path | `prompts` | Prompt 目录 |
| `enabled` | bool | `true` | false 时永不调 LLM |
| `llm_reflection` | bool | `true` | 有效提案后跑 LLM 结构化反思；失败回退确定性 |
| `llm_reflection_on_hold` | bool | `false` | HOLD 提案是否也跑 LLM 反思；false 时 HOLD 只用确定性反思 |

慢环调度是多因素的：活跃/静默时段各有基础节奏，价格突变、回撤加深、
风险模式切换会提前触发一次决策，且所有触发都受 `decision_min_interval_ms`
冷却下限约束。HOLD 以及因低于最小下单额而 `plan_hold` 的 REBALANCE 会按提案的
`review_after` 推迟常规节奏（价格/回撤/风险模式/高波动事件仍可穿透）。
事件触发的复查不会取消已生效的 `review_after`：只有新的可解析 `review_after`、
实际成交，或一次未产出建议的失败（LLM 失败／提案无效）才会改变它。
风险内核不受此影响——它始终在快环独立执行。
每次触发在事件流记录 `AGENT_TRIGGER`（含 reason），便于审计调用频率。

### `[storage]`

| 键 | 类型 | 默认 | 说明 |
|---|---|---|---|
| `path` | path | — | SQLite 文件路径；父目录须可写 |
| `wal` | bool | `true` | 强制 WAL 语义（单 writer） |

**不要**把 DB 放在网络文件系统上。

### `[web]`

| 键 | 类型 | 默认 | 说明 |
|---|---|---|---|
| `bind` | string | `127.0.0.1:8080` | 仅 `127.0.0.1:port` 或容器 `0.0.0.0:port`；宿主机发布仍应绑 loopback |
| `static_dir` | path | — | 预留静态目录；当前 Overview 页面 `@embedFile` 进二进制 |

### `[review]`

定期复盘节奏。每次运行**至多一次 LLM 调用**，只读账本、只写复盘报告与一条低置信度参考记忆，接触不到提案与下单路径。

| 键 | 类型 | 默认 | 说明 |
|---|---|---|---|
| `short_interval_ms` | u32 | `28800000`（8h） | 小周期复盘间隔，按小时级设置（常用 4h = `14400000`）；最小 `600000`；`0` = 关闭 |
| `long_interval_ms` | u32 | `604800000`（7d） | 大周期复盘间隔；最小 `3600000`；`0` = 关闭 |
| `timeout_ms` | u32 | `180000` | 该次 LLM 调用的超时预算；最小 `30000`。**独立于** `[agent] decision_timeout_ms`，不会被其封顶——复盘 prompt（窗口事实 + 记忆摘要 + 长周期时的短复盘摘要）通常比单次决策更大，调紧决策超时不应连带拖垮复盘可用性。实际生效值还会按 prompt 体量小幅上调（至多 +50%），见 `periodicReviewTimeoutMs`（`src/main.zig`）。 |
| `strategy_mode` | string | `auto` | 策略参数复盘：`auto` 在硬边界内自动生效；`propose_only` 只生成提案；`off` 本轮不搜索、不改参数。观察期内的安全回滚不受 `off` 取消 |
| `strategy_interval_ms` | u32 | `86400000`（1d） | 策略参数复盘间隔；最小 `3600000`；`0` = 不定时，仍可经 HTTP/MCP 手动触发。启动后先等满一个间隔 |

`strategy_mode` / `strategy_interval_ms` 与上面的 LLM 复盘无关。示例配置里保持注释：更旧的二进制把未知键当成错误，带注释才能在回滚二进制后继续启动。规则见 [STRATEGY_REVIEW.md](https://github.com/talkincode/alphabound/blob/main/docs/STRATEGY_REVIEW.md)。

下限用于防止误配把复盘变成第二条决策回路。两个周期同时到期时**大周期优先**，小周期顺延到下一 tick（两次运行之间至少间隔 2 分钟）。进程重启后从库中该周期最新报告的时间戳恢复游标：停机数日只补跑**一次**，不会逐槽回放。

---

## 密钥环境变量（`secrets.env`）

密钥**只**经环境变量注入（systemd `EnvironmentFile=`、shell `source`、或 macOS 钥匙串导出）。**禁止**写入 TOML。

```bash
# secrets.env  (chmod 0600) — 见 secrets.env.example
OKX_API_KEY=...
OKX_API_SECRET=...
OKX_API_PASSPHRASE=...
# mode=demo  → OKX_SIMULATED=1
# mode=live  → OKX_REAL_MONEY_OK=1（小额子账号；禁止 SIMULATED）
LLM_API_KEY=
LLM_API_URL=https://api.openai.com/v1
LLM_MODEL=gpt-4o-mini

# Dashboard / MCP（可选；空 = 本机开放 API）
# ALPHABOUND_API_TOKEN=          # openssl rand -hex 32
# ALPHABOUND_TRUST_PROXY=1       # 仅受信任 TLS 反代后
# ALPHABOUND_TRUSTED_PROXY_HOPS=1
# ALPHABOUND_WEBAUTHN_RP_ID=localhost
# ALPHABOUND_WEBAUTHN_ORIGIN=http://127.0.0.1:18180
```

macOS 本地：

```bash
./scripts/load-okx-keychain.sh ./secrets.env   # Keychain → 0600 文件（值已 shell-quote）
set -a && source ./secrets.env && set +a
```

进程只记录 `key_len` / `secret_len` / `pass_len`，从不打印密钥。有密钥时 shadow 会 **只读** 调用 `GET /api/v5/account/balance`；引擎现金仍用 `initial_capital` 模拟，**不下单**。

| 私有探测结果 token | 含义 |
|---|---|
| （成功） | 余额可用；日志打印 usdt/btc 数量 |
| `ip_whitelist` | OKX `50110`：把本机公网 IP 加入 API Key 白名单 |
| `invalid_sign` / `invalid_key` / `invalid_passphrase` | 密钥或签名问题 |
| `http_failed` | 网络/TLS |

| Dashboard 环境变量 | 含义 |
|---|---|
| `ALPHABOUND_API_TOKEN` | 非空则保护 `/api/v1/*` 数据路由 |
| `ALPHABOUND_TRUST_PROXY` | 仅反代后信任 `X-Forwarded-For`（右起 hops） |
| `ALPHABOUND_WEBAUTHN_*` | Passkey rpId/origin；须与浏览器打开的 URL 一致 |

日志与事件经 `observability/redaction.zig` 脱敏；**不要**把 `secrets.env` 贴进 issue 或聊天。鉴权细节见 [鉴权与 MCP](auth-mcp.md)。

---

## 校验与哈希

- `--self-check`：解析 TOML、打开 DB、migration、bind；若有 `OKX_*` 则做私有只读探测。
- 每次启动计算 `config_hash`（SHA-256），写入事件信封。
- `mode=live` 需要 `OKX_*` + `OKX_REAL_MONEY_OK=1`（且禁止 `OKX_SIMULATED`）；`mode=demo` 需要密钥 + `OKX_SIMULATED=1`。

## 热加载边界

| 可热加载（规划） | 不可热加载（必须发版） |
|---|---|
| Prompt 文本（SIGHUP，hash 变更进事件） | `max_drawdown`、费率、滑点、mode→live 切换 |
| 日志级别（若后续支持） | web bind、DB 路径、instrument |

Agent **没有**写配置的代码路径——这是能力缺失，不是 prompt 约定。
