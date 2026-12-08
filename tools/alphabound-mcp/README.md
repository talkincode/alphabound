# alphabound-mcp

MCP server that proxies AlphaBound Dashboard HTTP APIs for external agents.

Observation tools are read-only. Signed intel writes (`submit_intel` for
pre-signed external collector envelopes; `submit_operator_hint` for
reference-only human operator hints signed in-process with
`ALPHABOUND_OPERATOR_HINT_HMAC`) only feed model context. MCP never holds
`ALPHABOUND_INTEL_HMAC` and never places orders or changes risk boundaries.

Protocol: `docs/INTEL.md`.

## npx (auto-install)

IDE / Copilot clients spawn this package with `npx -y`. The first run downloads
`alphabound-mcp`; later runs use the npx cache.

```json
{
  "mcpServers": {
    "alphabound": {
      "command": "npx",
      "args": ["-y", "alphabound-mcp"],
      "env": {
        "ALPHABOUND_API_BASE": "http://127.0.0.1:18180",
        "ALPHABOUND_API_TOKEN": "YOUR_TOKEN"
      }
    }
  }
}
```

Write that snippet into a local client:

```bash
# detect Claude / Cursor / VS Code / Copilot CLI / Windsurf
npx -y alphabound-mcp install

# GitHub Copilot CLI (~/.copilot/mcp-config.json)
npx -y alphabound-mcp install --client copilot

# print only
npx -y alphabound-mcp install --print --source npm
```

Until the package is on npm, use GitHub (subdirectory) or a clone:

```bash
npx -y alphabound-mcp install --source github --client copilot
# args: ["-y", "github:talkincode/alphabound#path:tools/alphabound-mcp"]

cd tools/alphabound-mcp && npm install
node src/index.js install --source local --client copilot
```

VS Code Copilot Chat uses `"servers"` instead of `"mcpServers"`; `install --client vscode` writes that shape. Copilot CLI also gets `"type": "local"`.

See `mcp.json.example`.

## Auth

Set the same token as the daemon:

```bash
export ALPHABOUND_API_BASE=http://127.0.0.1:18180
export ALPHABOUND_API_TOKEN=YOUR_TOKEN
```

The MCP process sends an `Authorization` Bearer header (or `X-API-Token`).

Token is read from the environment at request time; do not put real tokens in git.

## CLI (all MCP tools)

Same catalog as the MCP server. Empty argv still starts stdio for IDE clients.

```bash
export ALPHABOUND_API_BASE=http://127.0.0.1:18180
export ALPHABOUND_API_TOKEN=YOUR_TOKEN

npx -y alphabound-mcp tools              # list tools (JSON)
npx -y alphabound-mcp get_system         # any GET tool name
npx -y alphabound-mcp call get_state
npx -y alphabound-mcp submit_intel --file envelope.json
```

`--token` / `--base` override env. Prefer env: flags show up in `ps`. JSON goes to stdout; errors (including HTTP 401) go to stderr and exit 1. No order placement, flatten, resume, or secret readout.

## Run (stdio — default for IDE agents)

```bash
npx -y alphabound-mcp
# or from a clone:
cd tools/alphabound-mcp
npm install
npm start
```

## Run (remote HTTP / SSE)

```bash
npx -y alphabound-mcp --http
# or:
ALPHABOUND_MCP_BIND=127.0.0.1 ALPHABOUND_MCP_PORT=8723 npm run http
```

Clients must still present `ALPHABOUND_API_TOKEN` to the **daemon**; the MCP process uses the env token when calling the API. Optionally require a separate inbound header on the MCP HTTP port via `ALPHABOUND_MCP_REQUIRE_TOKEN=1` (reuses the same token).

## Tools

| Tool | API | Notes |
|------|-----|-------|
| `get_system` | `GET /api/v1/system` | |
| `get_state` | `GET /api/v1/state` | |
| `get_shadow` | `GET /api/v1/shadow` | |
| `list_decisions` | `GET /api/v1/decisions` | |
| `list_orders` | `GET /api/v1/orders` | |
| `list_events` | `GET /api/v1/events` | optional `type`, `exclude_type`, `severity` |
| `list_memories` | `GET /api/v1/memories` | |
| `list_agent_runs` | `GET /api/v1/agent-runs` | optional `status`, `error_class`, `before`, `limit`: paged non-ok history with error classes (`--query "status=error&limit=20"`) |
| `query_equity` | `GET /api/v1/equity` | No params: newest ~240 one-minute samples. `since` / `until` / `step`: about the last 48h, oldest first, at most 480 points (`step` is minutes). `window=long` (+ `from`, `to`, `limit`): bucketed curve, 4h for 14d then daily to ~300d. Do not mix the two query styles |
| `get_statistics` | `GET /api/v1/statistics` | `portfolio.last_24h` / `last_7d` / `last_30d`: equity change, max drawdown, buy-and-hold. Missing marks stay null |
| `get_candles` | `GET /api/v1/candles` | |
| `get_sentiment` | `GET /api/v1/sentiment` | Fear & Greed daily curve |
| `get_auth_status` | `GET /api/v1/auth/status` | |
| `get_params` | `GET /api/v1/params` | active filter-layer parameter version (read-only) |
| `list_param_versions` | `GET /api/v1/params/versions` | version history, newest first (read-only) |
| `propose_params` | `POST /api/v1/params/propose` | pending version + validate. Not an order. 20% / 24h / one-way gates. `max_drawdown` rejected |
| `apply_params` | `POST /api/v1/params/apply` | activate a pending version. Optimistic concurrency. `backtest_summary` must name a stored passing report for these exact parameters, still on the active baseline, at most 24h old. `params_allow_unbacked_apply` (default off) skips that lookup |
| `run_backtest` | `POST /api/v1/params/backtest` | score candidate filter params on recorded decisions. Returns the report id and pass/fail. Not an order. Replay runs off the trading loop |
| `get_backtest` | `GET /api/v1/params/backtest?id=` | read one stored `alphabound.backtest_ref.v1` report |
| `list_reviews` | `GET /api/v1/review/strategy` | recent strategy-review reports. Not an order and not a parameter write |
| `get_review` | `GET /api/v1/review/strategy?id=` | one `alphabound.strategy_review.v1` report |
| `run_strategy_review` | `POST /api/v1/review/strategy` | queue one background round. The daemon applies only under its own gates (`source=review`). Not an order |
| `rollback_params` | `POST /api/v1/params/rollback` | restore a historical version inside absolute bounds. Not an order |
| `list_intel` | `GET /api/v1/intel` | history; no signature/nonce |
| `submit_intel` | `POST /api/v1/intel` | pre-signed collector envelope only |
| `submit_operator_hint` | `POST /api/v1/intel` | reference-only `operator_hint` signed in-process with `ALPHABOUND_OPERATOR_HINT_HMAC` (default TTL 24h, max 72h). Influences model reasoning only; not a trading/control write |

No order placement, flatten, resume, or secret readout. propose_params / apply_params / rollback_params change filter parameters only, require the same admin token, and record source=mcp. `run_backtest` does not change the active version and does not place orders. It replays decisions that were already recorded; it does not call the LLM and cannot say what the model would have proposed. Copy the report's `backtest_summary` into `apply_params`. See `docs/BACKTEST.md`. `run_strategy_review` only queues a round; the daemon decides whether to propose, apply (`source=review`), or leave parameters alone. See `docs/STRATEGY_REVIEW.md`.
