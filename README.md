# Invest Tinkoff Bot

A small automated trading helper for MOEX using Tinkoff gRPC API. It implements simple momentum and intraday dip strategies and helpers for caching instruments and Telegram-based confirmations.

## Strategies (brief)

### Entry signals
- **Intraday dip buy (UP trend)** — when the market index trend is up and a ticker's current price <= today's high * (1 - dip_pct), the bot may place a BUY. The UP universe is a separate, wider whitelist (`UP_TICKERS`, falls back to `TICKERS`): the narrow list starved the bot in exactly the trend where it should be investing. If support/resistance levels are enabled, UP-trend BUY additionally requires the price to be **above its short moving average** (`UP_ENTRY_MA_DAYS`) and **not near resistance**; if levels cannot be computed, the strategy falls back to the original dip logic. Set `UP_REQUIRE_SUPPORT=1` to restore the previous "near support" gate. See [`TradingLogic::Runner`](lib/trading_logic.rb).
- **Momentum buy with dip filter (SIDE/DOWN trend)** — from intersection of market universe and IMOEX index constituents, buy one instrument showing 3 consecutive daily closes up **and** an intraday dip on the current day. If support/resistance levels are enabled, candidates closer to support are prioritized, but this does not block buying. See [`TradingLogic::StrategyHelpers`](lib/strategy_helpers.rb).

Exits are intentionally asymmetric by trend. In an **UP** trend the bot holds positions (letting winners run) and the only sell is the full-position force exit at +10%; the per-lot profit exit and resistance exit are applied only once the trend is no longer UP. In **SIDE/DOWN** the bot trims one lot at a time on the trend threshold, and still exits the whole position at +10%.

- **Force exit** — sell the entire position when profit reaches +10% (`>= 1.10`), in any trend, including UP. Runs before the per-trend logic below.
- **Trend-dependent profit exit (SIDE/DOWN only)** — sell **one lot** per ticker per day when the position reaches the trend threshold:
  - SIDE: +4% (`SELL_THRESHOLD_SIDE`, default `1.04`)
  - DOWN: +2% (`SELL_THRESHOLD_DOWN`, default `1.02`)
  - `SELL_THRESHOLD_UP` (default `1.10`) exists for completeness but is not exercised in UP, since the UP branch runs no per-trend sells and its value coincides with the +10% force exit.
- **Resistance-based exit (SIDE/DOWN only)** — if support/resistance levels are enabled, the bot may also sell one lot near the nearest resistance level when the position already has at least minimal profit (`LEVEL_SELL_MIN_PROFIT`). Like the profit exit above, this is not evaluated in an UP trend.

### Risk management
- **Dynamic position size** — the order size in lots follows the market regime instead of a fixed `LOTS_PER_ORDER`: `LOTS_MIN` (default `1`) in SIDE/DOWN, `LOTS_UP` (default `2`) in an UP trend, and `LOTS_MAX` (default `3`) when the index has grown by at least `LOTS_UP_STRONG_PCT` (default `2%`) over the last `LOTS_INDEX_LOOKBACK` closed daily closes. The growth needs the **full** window: a shorter index history yields no growth figure at all and UP falls back to the middle size, so a three-day move is never read as a five-day one. The signal can only raise the size; three hard ceilings cut it back — the lot count (`LOTS_MAX`), the rouble cost of a single order (`MAX_LOT_RUB`) and the actually available cash. An instrument that does not fit even with one lot is skipped (`stage=sizing` in the BUY funnel). In the UP path a shortage of cash shrinks the order instead of cancelling it, and the shrink runs **before** the order-value gates (position share, daily budget, equity exposure) — otherwise a three-lot order fails those limits while the one lot the account can actually afford would have fit them. Shadow mode still evaluates the pre-cash size: it answers which signals the bot would take if cash were available. `DYNAMIC_LOTS=0` restores the fixed `LOTS_PER_ORDER` behaviour, cash buffer included. See [`TradingLogic::PositionSizing`](lib/position_sizing.rb).
- **Position size limit** — the bot will not buy a ticker if the existing position already exceeds a fraction of the total share portfolio value. Controlled by `MAX_POSITION_SHARE` (default `0.33` = 1/3 of portfolio).
- **Daily buy budget** — total rubles filled plus amounts still reserved by active BUY orders, capped by `MAX_DAILY_BUY_RUB` (disabled when unset/`0`). Executed amounts live in `tmp/strategy_state.json` under `daily_buys`; each pending order stores its own `filled_value` and `reserved_value`. Both components are enforced on both buy paths.
- **Equity exposure guard** — caps the share of the account held in shares (`MAX_SHARES_SHARE`, disabled when unset/`0`). It complements `MAX_POSITION_SHARE`, which limits only one ticker, but it is not a cash-reserve guarantee: the denominator is `total_amount_portfolio` and can include bonds and other assets. The guard is **fail-closed** if the portfolio cannot be read. Callers reusing one portfolio snapshot must include BUYs already committed during that run; the UP branch does this via `run_committed`.
- **Cash preflight** — every BUY must be covered by available RUB from `GetPositions.money`, less `GetPositions.blocked`, plus a configurable commission cushion (`BUY_CASH_BUFFER_RATE`, default `0.01`). Foreign currencies are not counted. The UP path also subtracts BUYs committed during the current run. This blocks requests the broker would certainly reject; it does not enforce a target cash allocation.
- **Preflight availability** — if either `GetPortfolio` or `GetPositions` is unavailable, all BUYs are blocked for that run (fail-closed) and one `BUY HALTED` error is logged. Protective SELL logic remains active.
- **Pending order lifecycle** — an active BUY blocks duplicate orders for its ticker. If `BUY_ORDER_TTL_MIN` is positive, an older active order is sent for cancellation, retried with exponential backoff (`BUY_CANCEL_RETRY_MIN`, doubling up to 60 minutes). The reservation is released **only** on an explicit terminal status from `GetOrderState` — `CANCELLED`, `REJECTED` or a full `FILL`. Neither `PARTIALLYFILL` nor absence from a single `GetOrders` page counts as terminal, since the order may still be live. After `BUY_CANCEL_MAX_ATTEMPTS` unsuccessful cancel attempts or unresolved terminal-status checks, one `BUY CANCEL STUCK`/`BUY PENDING STUCK` error is logged and the reservation is kept for manual review. This alert also works with `BUY_ORDER_TTL_MIN=0`. A partial fill moves only the executed amount into `daily_buys` and releases only the confirmed cancelled remainder.
- **Fill accounting** — the executed share of an order is derived **only** from `lots_executed / lots_requested` applied to the planned value. `total_order_amount` is the total cost of the *order* including commissions (positive even when nothing is executed) and must never be read as an executed amount; `executed_order_price` is also unusable because it means the average price of a single instrument in `PostOrderResponse` but the price times lots in `OrderState`. `filled + reserved == planned` holds by construction.
- **BUY funnel diagnostics** — every strategy run gets a UUID `scan_id`. Each completed ticker evaluation emits one terminal `buy_funnel {json}` DEBUG record showing the path (`up` or `intersection`), the gate where evaluation stopped, and its outcome. Early scan exits without a ticker emit `buy_funnel_scan {json}` (`stale_cache` or `empty_intersection`). Tickers that reach the broker use `stage=order` with the broker result category; eligible intersection candidates skipped after an earlier committed order use `stage=selection`. `momentum_shadow` carries the same `scan_id`, while later cancellation/terminal events use `buy_order_lifecycle {json}` with the same ID and broker order IDs. The full path can therefore be joined without counting repeated human-readable log lines.
- **Shadow mode** — `SHADOW_BUYS=1` evaluates and logs UP-trend signals (`SHADOW BUY ...` with the full gate breakdown) without sending orders or requiring available RUB. Strategy, daily-budget, position-size and equity-exposure gates still apply, so it answers which risk-eligible signals the bot would take if cash were available.

### Filters
- **Non-share position filter** — the sell flow skips non-share positions (bonds, currencies, ETFs) using `instrument_type`.
- **FIGI cache** — `market_instruments_cache.json` is used for fast figi-to-ticker resolution, reducing gRPC API calls.
- **Pending order cleanup** — on startup, pending orders are reconciled with active broker orders; filled/cancelled orders are removed from state.
- **Volume-aware filters and ranking** — optional relative volume filter for entries (`MIN_RELATIVE_VOLUME`) and cross-sectional ranking (`VOLUME_COMPARE_MODE=relative|turnover`). The current day's candle is normalized by the elapsed share of the MOEX session. Because the time-linear approximation overstates early rvol on front-loaded volume, the BUY stays blocked until 15% of the expected daily session by default (`MIN_RVOL_SESSION_FRACTION`, configurable). This is only a reliability delay, not a complete correction: on the 28.07 sample the filter remained non-selective until roughly 41% of the session. A typical intraday volume curve requires several days of observations. Closed days are used as-is.
- **Support/resistance levels** — optional pivot-based levels are built from closed daily candles, cached once per `figi` for the whole run, and used as a BUY filter in UP trend (resistance side) plus a soft priority signal in SIDE/DOWN momentum buys.

## How it works (high level)
- Market data and instruments are fetched via Invest Tinkoff gRPC client.
- Instrument list and prices are cached by [`TradingLogic::MarketCache`](lib/market_cache.rb) to speed scans.
- Strategy logic and trading actions are implemented in [`bin/current_strategy.rb`](bin/current_strategy.rb) and [`lib/trading_logic.rb`](lib/trading_logic.rb).
- Orders require confirmation which can be automated or sent to Telegram via [`TradingLogic::TelegramConfirm`](lib/telegram_confirm.rb).
- State (daily last_buy/last_sell/pending_orders) is persisted to `tmp/strategy_state.json`.

## Run / Tasks
```bash
bundle exec ruby bin/example.rb
```

## Price monitor

`bin/price_monitor.rb` maps the standard Investing.com URLs in `tmp/price_monitor.json` to public data sources:

- USD/RUB from [Bank of Russia XML](https://cbr.ru/development/sxml/), with the official rate's effective date.
- IMOEX2, Brent futures and nickel futures from [MOEX ISS](https://www.moex.com/a2920), with exchange timestamps in Yekaterinburg time.
  The monitor uses the nearest contract until its final trading date begins in Moscow. It tracks prices per contract.
  Set `MOEX_CA_BUNDLE` for ISS if needed. The monitor can reuse the bundle created by `scripts/setup_ru_ca.sh` at its default path.
- Gold, platinum, and palladium spot prices in USD per troy ounce from [Gold API](https://gold-api.com/docs), with the provider's timestamp.
- S&P 500 and Dow Jones use the latest available daily closes from FRED, dated to the US session, with the change from the prior trading close.

For stock prices, exact TQBR ticker matches can reuse FIGIs from the fresh market instruments cache.
Uncached tickers still go through broker instrument lookup, and the monitor requests current prices as a batch.
An unavailable quote keeps its last successful price for the next comparison. Futures retain the contract ID with that price.
The upper block compares the CBR rate with the rate effective the previous day, and MOEX quotes with their daily
reference. Spot metals compare with the last successful observation. The first spot observation shows a dash until
the monitor has a price to compare against.

Other Investing.com URLs in `static_instruments` can use one browser session per run.
Download [chrome-headless-shell from Chrome for Testing](https://googlechromelabs.github.io/chrome-for-testing/),
keep its extracted directory together, and set `BROWSER_PATH=/path/to/chrome-headless-shell`
in the monitor's environment or put the binary on the job's `PATH`. Update the standalone binary with browser security releases.
The monitor uses curl when no browser path is configured or found. The browser sandbox is enabled by default.
Run browser-enabled jobs as an unprivileged user. `BROWSER_NO_SANDBOX=1` is available for an already isolated runtime.

### Financial Data probe

Set `FINANCIAL_DATA_API_KEY` in the local `.env` and run `bundle exec ruby bin/financial_data_probe.rb` to check daily commodity closes.
The client allows up to 300 attempts in a rolling 24-hour window, including failed requests. It saves each slot before connecting and
blocks requests if the quota state is unavailable. Keep the ignored `.financial_data_quota.json` and `.financial_data_quota.json.lock`
files across runs. Use a single checkout to make requests with the key so every caller shares that state.

## Rake tasks:
```bash
# generate both caches (default)
bundle exec rake

# refresh market instruments cache
bundle exec rake market_cache:refresh

# refresh market instruments cache with force
FORCE=true bundle exec rake market_cache:refresh

# refresh MOEX index cache (default IMOEX)
bundle exec rake moex:refresh

# refresh MOEX index cache for a specific index
INDEX=IMOEX bundle exec rake moex:refresh

# validate and push MOEX cache from local machine to server
INDEX=IMOEX bundle exec rake moex_cache:sync

# dry-run local generation/validation without ssh upload
INDEX=IMOEX DRY_RUN=1 bundle exec rake moex_cache:sync

# install an uploaded MOEX artifact on the server
INDEX=IMOEX SHA256=<sha256> FILE=tmp/incoming/moex_index_cache.json bundle exec rake moex_cache:install

# cache freshness watchdog with Telegram alerts/recovery
bundle exec rake cache:health

# strategy liveness watchdog with Telegram alerts/recovery
bundle exec rake strategy:heartbeat

# restore strategy state from broker (today UTC)
bundle exec rake state:restore

# restore strategy state for a specific day
DAY=2026-02-14 bundle exec rake state:restore

# after SELL PENDING STUCK: check pending SELLs against the broker, show what would change
bundle exec rake state:resolve_sell
# apply the broker-confirmed outcome for one order (takes the strategy cron lock)
ORDER_ID=<broker order id> APPLY=1 bundle exec rake state:resolve_sell
```

## Important files
- `lib/moex_cache_artifact.rb` — MOEX cache artifact validation and atomic install helpers
- `lib/moex_cache_syncer.rb` — local push-based MOEX cache sync via ssh/scp
- `lib/cache_health_monitor.rb` — cache freshness watchdog and Telegram alert suppression/recovery state
- `lib/strategy_heartbeat_monitor.rb` — strategy liveness watchdog: log silence, hung run detection, alert suppression/recovery state
- `lib/trading_logic.rb` — main Runner and strategy methods (should_buy?, should_sell?, trend, etc.)
- `lib/strategy_helpers.rb` — helpers, momentum routine, position limit check, and state helpers
- `lib/sell_order_recovery.rb` — manual resolution of pending SELL orders (`rake state:resolve_sell`)
- `lib/market_cache.rb` — instruments + price caching
- `lib/telegram_confirm.rb` — Telegram confirm/send helpers
- `lib/broker_tls.rb` — attaches the extra broker CA bundle to the T-Invest REST client alone (see Broker TLS below)
- `bin/current_strategy.rb` — main strategy runner
- `bin/rocket_strategy.rb` — one-shot virtual-only «Ракета» simulation runner (cron every minute; never sends broker orders)
- `lib/rocket/` — isolated modules for «Ракета» virtual simulation (money math, clock, config, atomic state store, universe, read-only market data, signal/execution model, ledger, report, optional notifier)
- `bin/example.rb` — basic gRPC examples and helpers
- `bin/sync_moex_cache` — command-line wrapper around the MOEX push sync flow
- `tools/backtest/` — Python portfolio backtest of the strategy on a fixed MOEX ISS snapshot (see its README for the model and its limits)
- `systemd/` — sample systemd services, timers, and environment file templates for local/server automation

## Broker TLS

Since 2026-08-03 `invest-public-api.tinkoff.ru` serves a chain rooted in **Russian Trusted Root CA**, which is absent from the system trust store and from the `roots.pem` shipped in the `grpc` gem. `scripts/setup_ru_ca.sh` builds `/etc/ssl/invest_bot/roots_with_ru.pem` (upstream roots + that one root, pinned by SHA-256) and `scripts/cert_watch.sh` alerts on any change of the served chain.

The extra root is never installed system-wide: a national CA in the system store would be trusted for **every** TLS peer this host talks to. It reaches exactly two places, both scoped to the broker:

- **gRPC** — `GRPC_DEFAULT_SSL_ROOTS_FILE_PATH`, read by grpc-core only. OpenSSL ignores it.
- **REST** — `lib/broker_tls.rb` sets HTTParty's `ssl_ca_file` on `InvestTinkoff::V2::Client`. The bins load it right after `invest_tinkoff`, so requiring the file is enough.

Telegram, MOEX ISS and investing.com go through bare `Net::HTTP` and keep the system store. The scoping is verifiable: with the bundle applied, the broker host still fails TLS over plain `Net::HTTP`.

Do **not** use `SSL_CERT_FILE` or `update-ca-certificates` for this — both widen the trust to the whole process.

BUY and SELL (including the +10% full-position exit) use the same `TradingSchedules` data and disk cache.

- Confirmed `session_closed` or `non_trading_day` skips SELL without marking a sale and logs at DEBUG.
- Unknown session status allows SELL to proceed through the remaining order checks and logs a WARN. This includes missing exchange data and unavailable schedules.
- Both SELL paths require a resolved instrument and a positive lot size. `instrument_unresolved` or `invalid_lot` skips the sale with a WARN; no fallback lot is assumed.

Without a readable bundle the REST call to `TradingSchedules` fails. The BUY session gate is fail-closed, so **BUY is blocked**; a schedule failure alone does not block SELL (on 2026-08-04/05 this affected BUY: 400 blocked signals, zero orders). `broker_tls` prints a warning in that case rather than raising.

## Environment variables
- `TINKOFF_TOKEN` — required API token for Tinkoff Invest.
- `BROKER_CA_BUNDLE` — CA bundle for the broker REST client (see Broker TLS). Falls back to `GRPC_DEFAULT_SSL_ROOTS_FILE_PATH`, so a host already configured for gRPC needs no second variable. Unset means the system store.
- `TELEGRAM_BOT_TOKEN` — Telegram bot token for confirmations/notifications.
- `TELEGRAM_CHAT_ID` — target Telegram chat id for confirmations.
- `AUTO_CONFIRM` — if `1`/`true`, skips Telegram/manual confirmation and sends orders immediately.
- `TICKERS` — comma-separated ticker list for main universe (example: `SBER,ROSN,VTBR`).
- `UP_TICKERS` — comma-separated whitelist used **only when the index trend is UP** (falls back to `TICKERS` when empty). SIDE/DOWN already get a wide pool from the IMOEX∩market intersection.
- `UP_REQUIRE_SUPPORT` — `1` restores the legacy UP entry gate (price must be near support). Default `0` = trend gate (above MA, not near resistance).
- `UP_ENTRY_MA_DAYS` — moving-average window (closed daily closes) for the UP entry gate (default `5`).
- `SHADOW_BUYS` — `1` logs UP-trend buy decisions without placing orders.
- `MAX_LOT_RUB` — per-order rouble ceiling (`price_per_lot * lots`) used in `Runner` and momentum buy helper. With dynamic sizing it is the main budget knob: it caps a 3-lot order as strictly as a 1-lot one, so set it to the share of the account one position may cost.
- `MAX_LOT_COUNT` — max instrument lot size allowed when building universe (`lot <= MAX_LOT_COUNT`). `0`/unset disables the check — `MAX_LOT_RUB` already bounds the order size, and a value of `1` silently drops most liquid MOEX names (GAZP, SNGSP, IRAO, RUAL, NLMK, RTKM…).
- `DYNAMIC_LOTS` — `1` (default) sizes each order by market regime; `0` falls back to the fixed `LOTS_PER_ORDER`.
- `LOTS_MIN` — order size in SIDE/DOWN and the floor everywhere (default `1`). Also the size the universe filter assumes: an instrument that does not fit `MAX_LOT_RUB` with `LOTS_MAX` lots is still allowed at `LOTS_MIN`.
- `LOTS_UP` — order size in an UP trend (default `2`).
- `LOTS_MAX` — order size on confident index growth and the hard ceiling for any order (default `3`).
- `LOTS_UP_STRONG_PCT` — index growth over the lookback window that unlocks `LOTS_MAX` (default `0.02` = +2%).
- `LOTS_INDEX_LOOKBACK` — number of closed daily index closes used to measure that growth (default `5`).
- `LOTS_PER_ORDER` — fixed order quantity in lots; used only when `DYNAMIC_LOTS=0` (`quantity = LOTS_PER_ORDER`, shares = `lot_size * LOTS_PER_ORDER`).
- `DIP_PCT` — intraday dip threshold for BUY (`cur <= today_high * (1 - DIP_PCT)`). Used in UP trend and as momentum dip filter in SIDE/DOWN.
- `USE_LEVELS` — enables support/resistance levels logic (`1` by default, `0` disables all level lookups and related filters).
- `LEVELS_LOOKBACK_DAYS` — number of closed daily candles to inspect when building support/resistance levels (default `120`).
- `LEVEL_PROXIMITY_PCT` — max relative distance from support/resistance to consider price "near level" (default `0.02` = 2%).
- `LEVEL_SELL_MIN_PROFIT` — minimal profit multiple required before resistance-based sell is allowed (default `1.005` = +0.5%).
- `LEVEL_PIVOT_WINDOW` — pivot window size for local extrema detection on daily candles (default `5`).
- `LEVEL_CLUSTER_PCT` — max relative distance for clustering nearby support/resistance pivots into one level (default `0.015` = 1.5%).
- `SELL_THRESHOLD_UP` — nominal profit multiplier for the UP trend (default `1.10` = +10%). Not exercised in practice: the UP branch runs no per-trend sells, and this value coincides with the +10% force exit. See Exit signals above.
- `SELL_THRESHOLD_SIDE` — profit multiplier to trigger SELL in SIDE trend (default `1.04` = +4%).
- `SELL_THRESHOLD_DOWN` — profit multiplier to trigger SELL in DOWN trend (default `1.02` = +2%).
- `MAX_POSITION_SHARE` — max fraction of the share portfolio that one ticker can occupy before BUY is blocked (default `0.33`).
- `MAX_DAILY_BUY_RUB` — max total rubles spent on BUYs per calendar day (disabled when unset/`0`).
- `MAX_SHARES_SHARE` — max fraction of `total_amount_portfolio` allowed to sit in shares after a BUY (disabled when unset/`0`); the denominator can include bonds, funds, currencies and other assets.
- `BUY_CASH_BUFFER_RATE` — fractional cushion added by the mandatory cash preflight (default `0.01`, i.e. 1%).
- `MIN_RELATIVE_VOLUME` — minimum relative volume for BUY (disabled if unset). Compared against the session-normalized ratio, so `1.0` means "on pace for an average day", not "an average full day's volume already traded".
- `MIN_RVOL_SESSION_FRACTION` — positive fraction of the expected daily session required before normalized rvol may pass a BUY (default `0.15`, valid range `(0, 1]`).
- `VOLUME_LOOKBACK_DAYS` — lookback `N` for average daily volume (default `20`).
- `VOLUME_COMPARE_MODE` — volume ranking mode for universe: `none`, `relative`, `turnover`.
- `SCAN_MAX_LOT_RUB` — cache-time filter in `MarketCache`; excludes instruments with `price_per_lot` above this threshold.
- `INSTRUMENT_CACHE_HOURS` — market instruments cache TTL in hours.
- `MARKET_CACHE_SLEEP` — optional sleep between `last_prices` batches during cache refresh (seconds).
- `BUY_ORDER_TTL_MIN` — age in minutes after which an active BUY is requested for cancellation; `0`/unset disables automatic cancellation. The reservation is released only after terminal reconciliation.
- `BUY_CANCEL_RETRY_MIN` — base backoff in minutes between cancel retries for the same order (default `5`, doubles per attempt, capped at 60).
- `BUY_CANCEL_MAX_ATTEMPTS` — unsuccessful cancel attempts or unresolved terminal-status checks before one stuck-order error alert (default `5`). The reservation is never released automatically.
- `RESTORE_STATE_FROM_BROKER` — if not `0`, auto-restores empty `tmp/strategy_state.json` from current-day broker operations and active buy orders.
- `FORCE` — rake task flag for forced market cache refresh (`FORCE=true bundle exec rake market_cache:refresh`).
- `INDEX` — MOEX index code for cache refresh task (`INDEX=IMOEX bundle exec rake moex:refresh`).
- `MOEX_SYNC_HOST` — remote host used by `moex_cache:sync`.
- `MOEX_SYNC_USER` — optional ssh user used by `moex_cache:sync`.
- `MOEX_SYNC_REMOTE_DIR` — repository path on the remote server where the artifact is uploaded and installed.
- `MOEX_SYNC_SSH_KEY` — optional path to a dedicated ssh private key for MOEX sync.
- `MOEX_CACHE_MIN_INSTRUMENTS` — minimum acceptable number of MOEX index constituents in an artifact (default `20`).
- `MOEX_CACHE_MAX_AGE_HOURS` — maximum artifact age accepted by validator/install before rejecting it (default `6`).
- `MOEX_CACHE_MIN_COUNT_RATIO` — minimum acceptable current-to-previous constituent count ratio before rejecting a sudden drop (default `0.5`).
- `CACHE_WARN_AGE_HOURS` — watchdog warning threshold for cache age (default `36`).
- `CACHE_CRITICAL_AGE_HOURS` — watchdog critical threshold for cache age (default `60`).
- `CACHE_ALERT_REPEAT_HOURS` — minimum delay before repeating the same cache alert level (default `12`).
- `STRATEGY_HEARTBEAT_LOG` — log file whose mtime is the strategy heartbeat (default `logs/current_strategy.log`).
- `STRATEGY_HEARTBEAT_WARN_MINUTES` — silence threshold for a warning (default `20`; cron writes the log every 5 minutes around the clock).
- `STRATEGY_HEARTBEAT_CRITICAL_MINUTES` — silence threshold for critical (default `60`). A missing log file is critical too, never `ok`.
- `STRATEGY_HEARTBEAT_REPEAT_HOURS` — minimum delay before repeating the same heartbeat alert level (default `6`).
- `STRATEGY_HUNG_RUN_MINUTES` — a strategy run alive longer than this is reported as hung, with its pid (default `15`; a healthy scan takes under a minute).
- `INVEST_TINKOFF_GRPC_TIMEOUT` — per-RPC deadline for the broker client, in seconds (gem default `30`; `0` disables it). Without a deadline a broken channel can hang a run forever — see Strategy liveness watchdog.

Note: `SCAN_MAX_LOT_RUB` and `MAX_LOT_RUB` are related but different. `SCAN_MAX_LOT_RUB` works at cache stage, `MAX_LOT_RUB` works at strategy stage. Keep `SCAN_MAX_LOT_RUB >= MAX_LOT_RUB` to avoid dropping valid candidates before strategy logic.

## Push-based MOEX sync
- Run `bundle exec rake market_cache:refresh FORCE=true` on the server; this cache only needs Tinkoff API.
- Run `bundle exec rake moex_cache:sync INDEX=IMOEX` on the local machine; this generates a fresh MOEX artifact, validates it locally, uploads it to `tmp/incoming`, and installs it atomically on the server.
- Avoid `bundle exec rake` / `generate:all` on a server that cannot reach MOEX ISS.
- Schedule `bundle exec rake cache:health` hourly on the server and `bundle exec rake moex_cache:sync INDEX=IMOEX` daily on the local machine, including weekends.

## Strategy liveness watchdog
The strategy runs from cron every 5 minutes under `flock -n` and writes at least a `scan_id` line on every run, around the clock. Any silence longer than a few runs is a fault, so `rake strategy:heartbeat` alerts on the mtime of `logs/current_strategy.log` and clears the alert on recovery, with the same suppression logic as `cache:health`.

Why it exists: on 2026-08-18 a run hung on a broker gRPC call (an ESTABLISHED socket that would never receive an answer), held `/tmp/current_strategy.lock` for 2h45m and cron silently skipped every later run. Nothing was written to any log — no error, no line — so from the outside it looked exactly like "the bot just isn't buying anything".

Two independent layers cover that failure:
- the gem now sends every RPC with a deadline (`INVEST_TINKOFF_GRPC_TIMEOUT`, default 30s), so a dead channel raises `InvestTinkoff::GRPC::DeadlineExceeded` instead of hanging;
- this watchdog catches the symptom — silence — whatever its cause, and additionally names the pid of a run that has been alive longer than `STRATEGY_HUNG_RUN_MINUTES`. Kill that ruby pid, not the `flock`/`bash` wrappers: the ruby process inherits the lock fd, so killing the wrappers alone leaves the lock held.

## systemd templates
- All units read secrets from `/etc/invest_tinkoff_bot.env` (never from a file inside the repository), run with `UMask=0077`, and start ruby through `bin/systemd_exec`, which builds the RVM environment for the ruby pinned in `.ruby-version` (systemd's default `PATH` has no RVM/Bundler, and neither does non-interactive SSH).
- Host roles and identities:
  - `cache-health.timer` + `market-cache-refresh.timer` — server; run as root from `/root/apps/invest_tinkoff_bot`, matching the existing root cron deployment (non-root migration deferred). Installed and enabled on 2026-07-23.
  - `strategy-heartbeat.timer` — server; same root deployment, runs every 10 minutes. Watches the strategy cron loop (see Strategy liveness watchdog).
  - `moex-cache-sync.timer` — template for a local machine with systemd that can reach MOEX ISS (runs as `User=denis`). The current local machine is WSL without systemd, so the MOEX sync is run **manually** instead: `bundle exec rake moex_cache:sync INDEX=IMOEX` (MOEX_SYNC_* values live in the local `.env`); the cache-health watchdog reminds about it in Telegram when the cache ages out.
- Services intentionally have no `[Install]` section: they are pulled in by their timers. Enable **only** the `.timer` units, never the oneshot `.service` units.
- The sample units use `flock` to block parallel runs and `Persistent=true` on timers to catch up after missed starts.
- The timers manage caches and watch the strategy loop; the jobs themselves — strategy (`bin/current_strategy.rb`), wishlist scan, price monitor — stay in the server cron untouched.

Installation steps (per host):

```bash
# 1. Secrets: create the env file outside the repo, root-owned, mode 0600.
#    Use the local example on the local machine (no TINKOFF_TOKEN needed there)
#    and the server example on the server (no MOEX_SYNC_* needed there).
sudo install -m 0600 -o root -g root systemd/invest_tinkoff_bot.local.env.example /etc/invest_tinkoff_bot.env   # local machine
sudo install -m 0600 -o root -g root systemd/invest_tinkoff_bot.server.env.example /etc/invest_tinkoff_bot.env  # server
sudoedit /etc/invest_tinkoff_bot.env  # fill in the values

# 2. Make sure working dirs exist and belong to the unit's user
#    (denis on the local machine, root on the server).
mkdir -p tmp/incoming tmp/cache_backups && chmod 700 tmp tmp/incoming tmp/cache_backups

# 3. Install the units for this host and reload systemd.
sudo cp systemd/moex-cache-sync.{service,timer} /etc/systemd/system/                            # local machine
sudo cp systemd/{cache-health,market-cache-refresh,strategy-heartbeat}.{service,timer} /etc/systemd/system/  # server
sudo systemctl daemon-reload

# 4. Enable and start ONLY the timers.
sudo systemctl enable --now moex-cache-sync.timer                          # local machine
sudo systemctl enable --now cache-health.timer market-cache-refresh.timer strategy-heartbeat.timer  # server

# 5. Verify.
systemctl list-timers --all | grep -E 'moex|cache|heartbeat'
systemctl status cache-health.timer market-cache-refresh.timer strategy-heartbeat.timer
journalctl -u cache-health.service -u market-cache-refresh.service -u strategy-heartbeat.service --since today
```

Before enabling `moex-cache-sync.timer` on the local machine, as user `denis` accept the server host key and confirm key-based access (`ssh -i "$MOEX_SYNC_SSH_KEY" -o BatchMode=yes "$MOEX_SYNC_USER@$MOEX_SYNC_HOST" true`), then run one manual `INDEX=IMOEX DRY_RUN=1 bundle exec rake moex_cache:sync` and only after a clean dry-run do one manual real sync. The remote install step executes `<MOEX_SYNC_REMOTE_DIR>/bin/systemd_exec` on the server, so the server checkout must be pulled to a revision that contains this wrapper first.

### Automatic releases

`auto-release.timer` checks `origin/master` every five minutes. It updates a clean deployment checkout only when the exact commit
has passed the `CI` workflow for a push to `master`, can advance the current revision, and its locked Ruby dependencies are available
on the machine. The service defers while a job holds one of the locks in `ExecStart`. The update checks out the verified commit in
detached HEAD mode and protects ignored runtime files. Release output is in `journalctl -u auto-release.service`.

After deployment the timer sends Telegram a message with the old and new commits and a link to compare them. It uses
`TELEGRAM_BOT_TOKEN` and `TELEGRAM_CHAT_ID` from `/etc/invest_tinkoff_bot.env`, with optional `RELEASE_TELEGRAM_*` overrides.
Failed notifications are kept for the next timer run. `--check` leaves the notification queue alone.

Install the updater outside the deployment checkout so it stays available across releases. Set the checkout, branch, and job locks
in the service to match the machine. The `--check` flag fetches and validates the candidate without changing the checked-out revision.

```bash
sudo install -D -m 0755 bin/auto_release /usr/local/libexec/invest-tinkoff-bot-auto-release
sudo /usr/local/libexec/invest-tinkoff-bot-auto-release --check /root/apps/invest_tinkoff_bot master
sudo install -m 0644 systemd/auto-release.{service,timer} /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now auto-release.timer
systemctl list-timers auto-release.timer
```

Before rolling back, disable `auto-release.timer` and wait for any running `auto-release.service` to finish. Keep the timer disabled
while running the older revision. Re-enable it when the checkout should follow `origin/master` again.

## Daily trade report
A once-a-day plain-text Telegram report of **actually executed** trades, independent of the trading strategy. Files: [`bin/daily_trade_report.rb`](bin/daily_trade_report.rb), [`lib/daily_trade_report.rb`](lib/daily_trade_report.rb), [`lib/daily_report_delivery.rb`](lib/daily_report_delivery.rb).

- **Source of trades** — only `GetOperationsByCursor` (full pagination; it raises rather than silently truncating if the broker reports `has_next` without a usable cursor). Trades are never derived from strategy logs or `tmp/strategy_state.json`.
- **SELL diagnostics** — scans `logs/current_strategy.log` and retained numbered rotations (`.1`, `.1.gz`, `.2.gz`, etc.) line by line for the same report window. Shows the number of `proceeding with unknown session` warnings (ordinary SELL and force-exit combined), plus `instrument_unresolved` and `invalid_lot` skips, counted separately by reason and FIGI. These are warning counts, not executed orders. Rotations with filesystem mtime strictly before the window start are skipped without opening or decompressing them. An unreadable/missing current log or an unreadable/corrupt rotation that may overlap the window is shown as unavailable. Deleted rotations cannot be recovered. The `strategy_log` counters are also saved in the JSONL archive.
- **Window** — a rolling 24h ending at the cutoff (default `21:00` `+05:00` = 21:00 YEKT), so trades in the evening session are never dropped; they roll into the next day's report.
- **Index** — IMOEX change vs the previous close, using the current (possibly still-forming) daily candle as the current value. For a *live* run this is the value near the cutoff. A historical `REPORT_DAY` re-run shows the finalized daily close, not the original cutoff snapshot. The **sent Telegram message is the source of truth** for the cutoff snapshot; the machine archive is a best-effort copy and may be absent if archiving failed after a successful send.
- **Portfolio** — whole-portfolio `daily_yield` for the broker's *current* trading day, explicitly labeled and including old positions. Omitted for a historical `REPORT_DAY` (the broker only exposes today's yield). Note the message mixes three periods on purpose: trades (rolling 24h), index (vs previous close), portfolio (current trading day).
- **Realized P/L** — shown as `н/д` when sells exist (no reliable per-trade cost basis yet); to be wired to the operation `yield` field once a real SELL is available to validate it.

### Manual run
```bash
# print to stdout, do not send, do not touch state/archive
REPORT_DAY=2026-07-23 DRY_RUN=1 bundle exec ruby bin/daily_trade_report.rb

# resend a day that was already sent
REPORT_DAY=2026-07-23 FORCE_SEND=1 bundle exec ruby bin/daily_trade_report.rb
```
- `REPORT_DAY` — optional date (defaults to today in the configured offset).
- `DRY_RUN=1` — print only; never sends, never writes state or archive.
- `FORCE_SEND=1` — emergency override: bypasses **both** guards — resends a day already marked as sent, and permits a real send for a not-yet-closed current day or a future date (which are otherwise skipped).

### Persistence
- **Dedup state** — `tmp/daily_trade_report_state.json` (`last_sent_day`); a day is marked sent only after all Telegram parts succeed.
- **Machine archive** — `logs/daily_reports/YYYY-MM.txt` (human-readable) and `YYYY-MM.jsonl` (structured, for monthly analysis), appended after a successful send. The JSONL line carries `window_from`/`window_to`, daily aggregates, the index snapshot, portfolio (when shown) and a `trades` array (time, side, ticker, qty, price, amount) so history can be analyzed per instrument programmatically. Archive failures are logged but never break delivery or roll back state.

### Schedule (cron, server on UTC)
```cron
5 16 * * * /usr/bin/flock -n /tmp/daily_trade_report.lock /bin/bash -lc 'cd /root/apps/invest_tinkoff_bot && bundle exec ruby bin/daily_trade_report.rb >> /root/apps/invest_tinkoff_bot/logs/daily_trade_report.log 2>&1'
```
`16:05 UTC = 21:05 YEKT`, five minutes after the cutoff so the last operations settle at the broker.

### Config (`DAILY_REPORT_*`)
- `DAILY_REPORT_UTC_OFFSET` — local offset for the window/labels (default `+05:00`).
- `DAILY_REPORT_TIME_LABEL` — label shown in the message (default `YEKT`).
- `DAILY_REPORT_CUTOFF` — window end time in the offset (default `21:00`).
- `DAILY_REPORT_INDEX` — index ticker for the snapshot (default `IMOEX`).
- `DAILY_REPORT_OPERATION_LOOKBACK_DAYS` — overlap used to find orders submitted before their fills (default `7`).
- Telegram uses `TELEGRAM_BOT_TOKEN`/`TELEGRAM_CHAT_ID`, overridable via `DAILY_REPORT_TELEGRAM_BOT_TOKEN`/`DAILY_REPORT_TELEGRAM_CHAT_ID`.

## «Ракета» (виртуальная симуляция)

Полностью изолированный от боевого бота эксперимент на реальных рыночных данных. **Никогда не отправляет реальные поручения брокеру** (независимо от `AUTO_CONFIRM` и других настроек `bin/current_strategy.rb`), не обращается к `grpc_orders`/`grpc_users`/`grpc_operations` и не изменяет `tmp/strategy_state.json`.

Точка входа: [`bin/rocket_strategy.rb`](bin/rocket_strategy.rb) (одноразовый запуск без демона), модули в [`lib/rocket/`](lib/rocket/).

### Три независимых виртуальных варианта

Варианты представляют собой альтернативные симуляции и **не складываются**. У каждого свой дневной лимит, свой потолок себестоимости, свои открытые/закрытые позиции и своя статистика:

| Вариант | Рост за 3 мин | Объём к обычному | Цель лимитной продажи (до комиссий) |
| --- | --- | --- | --- |
| `main` (основной) | `>= 1%` | `>= ×4` | `+1%` |
| `sensitive` (чувствительный) | `>= 0.75%` | `>= ×3` | `+0.8%` |
| `strict` (строгий) | `>= 1.5%` | `>= ×5` | `+1.5%` |

### Правила, лимиты и изоляция

- **Универсум** — только рублёвые акции `TQBR` из актуального состава `IMOEX` по пересечению существующих кэшей `tmp/market_instruments_cache.json` и `tmp/moex_index_cache.json`. Жёстко заданных списков нет. Перед сканированием входов проверяется внутренняя свежесть обоих кэшей (`updated_at <= ROCKET_CACHE_MAX_AGE_HOURS`, по умолчанию 72 ч), индекс `IMOEX`, положительные цена и лот, флаги `api_trade_available_flag`/`buy_available_flag`/`sell_available_flag`, а для кандидатов — живой `share_by_ticker` (`NORMAL_TRADING`, `min_price_increment`) и открытая сессия (`TradingSchedules`).
- **Экономия запросов** — сначала пакетный `last_prices` по всему пересечению и открытым позициям, затем отсев бумаг, у которых 1 лот с комиссией не влезает в `ROCKET_ATTEMPT_BUDGET_RUB`, и предотбор по изменению цены к сохранённому снимку (`ROCKET_PREFILTER_FACTOR=0.5`, не более `ROCKET_MAX_CANDLE_CALLS=15` запросов свечей за запуск). Подробные проверки (`candles`, `order_book`, `share_by_ticker`) делаются только для кандидатов и позиций в сопровождении.
- **Рабочие дни и дневной лимит** — симуляция работает только в будни (пн–пт по Москве; в субботу и воскресенье запуск сразу пропускается без обращений к брокеру). Максимум **1 виртуальная попытка покупки за календарный рабочий день** (по Москве `+03:00`). Попытка расходуется и сохраняется на диск **в момент отправки виртуальной заявки**, даже если при проверке исполнения она не исполнится или процесс оборвётся. Наблюдение и отклонения до отправки (широкий спред, неполные данные, не влезает в бюджет/потолок) попытку не расходуют. После продажи в тот же день новых попыток нет; при отсутствии сигнала день просто пропускается.
- **Бюджет и потолок** — до `500 ₽` за попытку **включая комиссию покупки**, только целые лоты (`>= 1`). Общий потолок себестоимости открытых позиций с учётом активных резервов — `2 000 ₽` на вариант. Усреднение по уже открытому/зарезервированному инструменту и плечо запрещены. На следующий рабочий день можно открыть новую позицию по другому тикеру даже при наличии зависших.
- **Лимитная продажа и комиссии** — сразу после виртуального исполнения покупки выставляется виртуальная лимитная продажа от цены исполнения (`fill_price * (1 + target)` с округлением вверх до шага цены `min_price_increment`). Вся денежная арифметика выполняется на `Rational`, комиссия (`ROCKET_FEE_RATE`, по умолчанию `0.003` = 0,3% за сторону) округляется вверх до копеек. До отправки покупки проверяется строго положительный чистый результат после обеих комиссий (`> 0`), иначе вход отклоняется без расхода попытки; после исполнения при пограничном округлении цена продажи поднимается по шагу цены до строго положительного итога. В минус не продаёт; старые позиции продолжают сопровождаться в следующих рабочих сессиях, после расходования попытки, смены дня и даже при устаревших кэшах универсума.

### Методика расчёта сигнала, стакана и допущения модели

1. **Обычный объём и рост (без взгляда в будущее)**:
   - Используются **только завершённые** (`is_complete == true` и `time + 60s <= now`) 1-минутные свечи строго до момента запуска; формирующаяся текущая свеча и будущие свечи игнорируются.
   - Последняя завершённая свеча должна быть свежей (`age <= ROCKET_MAX_CANDLE_AGE_SEC`, по умолчанию 150 с), а всё сигнальное окно (`W = 3` мин) должно целиком лежать внутри одной торговой сессии MOEX.
   - Опорная цена `ref_close` — закрытие последней завершённой свечи строго до начала окна, в той же сессии и не старше `ROCKET_MAX_REF_GAP_MIN` (10 мин). Рост: `(signal_close - ref_close) / ref_close`.
   - База обычного объёма — до `ROCKET_BASELINE_MINUTES` (60) минутных слотов строго перед окном в той же сессии. Требуется минимум `ROCKET_BASELINE_MIN_SLOTS` (20) слотов и минимум `ROCKET_BASELINE_MIN_ACTIVE` (5) минут с ненулевым объёмом. Пустые минуты считаются с объёмом 0: `expected_window_volume = baseline_volume * W / baseline_slots`, кратность = `window_volume / expected_window_volume`.
2. **Проверка спреда, стакана и исполнимости входа**:
   - На первом снимке стакана (`depth=ROCKET_BOOK_DEPTH`, 10) обязательна метка времени `orderbook_ts` (при отсутствии — fail-closed пропуск), проверяются свежесть (`<= ROCKET_BOOK_MAX_AGE_SEC`, 30 с), непустые bid/ask, отсутствие планки (`best_ask < limit_up`), спред `(ask - bid) / mid <= ROCKET_MAX_SPREAD_PCT` (0,2%), уход вверх `(best_ask - signal_close) / signal_close <= ROCKET_MAX_CHASE_PCT` (0,5%), откат вниз `(signal_close - best_ask) / signal_close <= ROCKET_MAX_PULLBACK_PCT` (0,5%, защита от входа в «падающую ракету») и наличие ликвидности на ask по цене лимита.
   - После фиксации попытки и резерва на диске выдерживается пауза `ROCKET_FILL_DELAY_SEC` (2 с) и запрашивается **повторный** снимок стакана. Повторный стакан обязан иметь `orderbook_ts >= submitted_at` (не старше момента отправки виртуальной заявки) и быть свежим. Заявка исполняется по уровням ask `<= limit_buy_price` (VWAP, возможно частичное исполнение или полное неисполнение при уходе цены / устаревшем или недоступном стакане — в этом случае резерв освобождается, а дневная попытка остаётся израсходованной).
3. **Исполнение выхода между запусками (допущения помечаются в сделке)**:
   - Проверяются только завершённые 1-м свечи строго **после** минуты входа (`candle.time >= floor_minute(opened_at) + 60s`), чтобы максимумы до входа и сама сигнальная минута никогда не засчитывались как выход. Длинные интервалы разбиваются на чанки `<= 23 ч`. Метка `last_exit_checked_at` продвигается **только** до границы последнего успешно прочитанного интервала (при временном сбое API интервал остаётся непроверенным и будет перепроверен после восстановления связи).
   - По умолчанию действует консервативный режим `ROCKET_EXIT_FILL_MODE=through` (требуется пробой `high > sell_limit_price`; в режиме `touch` достаточно `high >= sell_limit_price`). Дополнительно при близости текущей цены проверяется живой свежий стакан (`orderbook_ts > opened_at`, сумма bid по цене `>= sell_limit_price` покрывает объём позиции).
   - Допущения (`limit_fill_at_order_price`, `between_runs_1m_high_through` / `between_runs_1m_high_touch` / `live_bid_liquidity_checked`) сохраняются в каждой закрытой сделке и выводятся в отчёте.

### Состояние, журнал сигналов, защита и отчёты

- `tmp/rocket_state.json` — постоянное состояние симуляции, записывается атомарно (временный файл + `fsync` + `rename`). При повреждении JSON или нарушении схемы скрипт завершается с кодом `2` (`CorruptedStateError`) и **не обнуляет ограничения**.
- `tmp/rocket_strategy.lock` — неблокирующая блокировка `flock` от параллельных запусков; дополнительно повторный запуск в ту же минуту (МСК) пропускается идемпотентно.
- `logs/rocket_signals.jsonl` — отдельный журнал всех подходящих сигналов для анализа (с полями `eligible_for_attempt` и `skip_reason`), независимый от счётчика виртуальных попыток.
- Все отчёты и опциональные сообщения Telegram помечены заголовком `[ВИРТУАЛЬНО / СИМУЛЯЦИЯ «РАКЕТА» — РЕАЛЬНЫЕ ЗАЯВКИ НЕ ОТПРАВЛЯЮТСЯ]` и показывают зависшую сумму, текущий нереализованный результат (после комиссий) и реализованный результат по каждому варианту отдельно.

### Ручной просмотр состояния и пример cron (раз в минуту)

В тихие минуты (без сигналов и виртуальных событий) `bin/rocket_strategy.rb` пишет одну компактную строку состояния в лог. Полный многострочный отчёт выводится при наличии событий, при флаге `--verbose` (`ROCKET_VERBOSE_REPORT=1`) или при ручном просмотре `--report-only`:

```bash
# Печать полного отчёта виртуальной симуляции без запросов к брокеру
bundle exec ruby bin/rocket_strategy.rb --report-only

# Один прогон симуляции (с подробным отчётом даже без событий — добавьте --verbose)
bundle exec ruby bin/rocket_strategy.rb --verbose
```

Пример расписания cron (на сервере в UTC, с серверным CA-бандлом для gRPC/REST брокера; не включает реальную торговлю):

```cron
* * * * * /usr/bin/flock -n /tmp/rocket_strategy_cron.lock /bin/bash -lc 'cd /root/apps/invest_tinkoff_bot && GRPC_DEFAULT_SSL_ROOTS_FILE_PATH=/etc/ssl/invest_bot/roots_with_ru.pem bundle exec ruby bin/rocket_strategy.rb >> /root/apps/invest_tinkoff_bot/logs/rocket_strategy.log 2>&1'
```

### Настройки (`ROCKET_*`)

- `ROCKET_FEE_RATE` — комиссия за сторону в долях (по умолчанию `0.003` = 0,3%).
- `ROCKET_ATTEMPT_BUDGET_RUB` — бюджет одной попытки с комиссией покупки (по умолчанию `500`).
- `ROCKET_COST_CEILING_RUB` — потолок себестоимости открытых позиций + резервов на вариант (по умолчанию `2000`).
- `ROCKET_CACHE_MAX_AGE_HOURS` — максимальный возраст кэшей `market_instruments_cache.json` и `moex_index_cache.json` (по умолчанию `72`).
- `ROCKET_WINDOW_MINUTES` / `ROCKET_BASELINE_MINUTES` / `ROCKET_BASELINE_MIN_SLOTS` / `ROCKET_BASELINE_MIN_ACTIVE` — параметры окна роста и базы обычного объёма (`3` / `60` / `20` / `5`).
- `ROCKET_MAX_SPREAD_PCT` / `ROCKET_MAX_CHASE_PCT` / `ROCKET_MAX_PULLBACK_PCT` / `ROCKET_BOOK_DEPTH` / `ROCKET_BOOK_MAX_AGE_SEC` / `ROCKET_FILL_DELAY_SEC` — параметры проверки стакана, отката и задержки исполнения (`0.2` / `0.5` / `0.5` / `10` / `30` / `2`).
- `ROCKET_EXIT_FILL_MODE` — правило исполнения лимитной продажи по 1-м свечам между запусками: `through` (по умолчанию, пробой `high > limit`) или `touch` (`high >= limit`).
- `ROCKET_VERBOSE_REPORT` — `1` включает печать полного многострочного отчёта даже в тихие минуты (по умолчанию `0` — одна компактная строка).
- `ROCKET_TELEGRAM` — по умолчанию выключено (`0`); явное `1` включает отправку виртуальных событий в Telegram (`ROCKET_TELEGRAM_BOT_TOKEN`/`ROCKET_TELEGRAM_CHAT_ID` с fallback на `TELEGRAM_*`).
- `ROCKET_STATE_PATH` / `ROCKET_LOCK_PATH` / `ROCKET_SIGNAL_LOG_PATH` — пути к файлам состояния, блокировки и журнала сигналов.

## Боевая «Ракета» (`rocket_live`)

Для боевой «Ракеты» cron запускает `bin/rocket_strategy.rb --signals-only` раз в минуту
с теми же настройками TLS и блокировкой, что в примере выше. Этот режим только ищет сигналы
`sensitive` по будням (пн–пт по Москве), хранит снимки в `tmp/rocket_scanner.json` и пишет в
`logs/rocket_live_signals.jsonl`. В субботу и воскресенье сканер и `bin/rocket_live.rb` не работают.
`bin/rocket_live.rb` принимает только свежие записи сканера с успешными проверками рынка.
Обычный запуск симулятора и его журнал `logs/rocket_signals.jsonl` изолированы от боевого режима.

* Не более одной попытки BUY за рабочий день (пн–пт по Москве) на единственном открытом
  брокерском счёте с полным доступом; по выходным (сб/вс МСК) служба не торгует и не
  обращается к брокеру (`OnCalendar=Mon..Fri *-*-* *:*:15` плюс проверка по Москве в коде).
  При `ROCKET_LIVE_DAILY=1` завершённая (`closed`/`unfilled`) сделка на следующий рабочий день
  архивируется в поле `history` файла `/var/lib/invest_tinkoff_bot/rocket-once.json`, после чего
  стратегия автоматически возвращается в `armed` для нового рабочего дня. Без `ROCKET_LIVE_DAILY=1`
  сохраняется строго разовый режим.
* Максимум 500 ₽ с учётом оценки комиссии брокера и модели 0,3%. Используются
  только собственные рубли. Учитываются лимиты основной стратегии и общий
  `/tmp/current_strategy.lock`. Покупка лимитная FOK, неисполнение расходует дневную попытку.
* После покупки дневная лимитная продажа на 0,8% выше фактической средней цены
  с округлением вверх. Стопа и предела времени удержания нет. После подтверждённой
  отмены на следующие рабочие сутки повторно выставляется только остаток. При неизвестном статусе
  повторной отправки нет. При ошибке сверить состояние с брокером и журналом службы.
  Основная стратегия пропускает инструмент, пока его контролирует «Ракета».
* Ежедневный торговый отчёт (`bin/daily_trade_report.rb`) включает отдельный блок
  `🚀 Ракета (боевая, sensitive до 500 ₽/день, пн–пт)`: число сигналов и сделок за 24ч,
  текущий статус/позицию с оценкой нереализованного результата и накопительный итог по
  закрытым сделкам (сохраняется в JSONL-архиве под ключом `rocket_live`).
* Код сам по себе выключен. Для включения отдельно устанавливаются
  `systemd/rocket-live.{service,timer}` и однократно выполняется
  `bin/systemd_exec ruby bin/rocket_live.rb --arm-sensitive-once-500` с настроенным
  CA брокера. Таймер проверяет состояние каждую минуту на 15-й секунде. Не удалять
  и не подменять журнал состояния `/var/lib/invest_tinkoff_bot/rocket-once.json`
  даже после завершения. Смена недели и перезапуск не дают новую попытку.
* Проверка без заявок доступна через `bin/systemd_exec ruby bin/rocket_live.rb --check`.
  Состояние показывает `bin/systemd_exec ruby bin/rocket_live.rb --status`.
  Логи доступны в `journalctl -u rocket-live.service`. Фазы `buying` и `selling`
  включают ожидание подтверждения. В фазе `holding` продажа ещё не выставлена.
  Остановить будущие запуски можно через `systemctl disable --now rocket-live.timer`.
  Это остановит также сопровождение. Уже отправленные заявки остаются у брокера,
  а начавшийся запуск службы может завершиться.
