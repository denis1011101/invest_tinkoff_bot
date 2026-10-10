"""Usage: python3 tools/impulse/run.py --help"""
import argparse
import hashlib
import json
import re
from datetime import date, datetime, timedelta, timezone
from pathlib import Path
from statistics import mean

from data import ISS
from model import exit_trade, signal, summarize

HERE = Path(__file__).resolve().parent


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()


def validate(cfg):
    start, split, end = (date.fromisoformat(cfg[k]) for k in ("start", "split", "end"))
    if not start < split <= end < date.today():
        raise ValueError("Require start < split <= end < today (completed days only)")
    for key in ("session_start", "entry_cutoff", "flatten_at"):
        if not re.fullmatch(r"(?:[01]\d|2[0-3]):[0-5]\d", cfg[key]):
            raise ValueError(f"Invalid clock: {key}")
    if not cfg["session_start"] < cfg["entry_cutoff"] < cfg["flatten_at"]:
        raise ValueError("Invalid session clocks")
    for key in ("lookback", "pause_minutes", "max_hold_minutes"):
        if not isinstance(cfg[key], int) or cfg[key] < 1:
            raise ValueError(f"Invalid positive integer: {key}")
    for key in ("min_daily_turnover", "relative_volume", "impulse_pct", "target_pct",
                "min_stop_pct", "max_stop_pct", "max_pause_range", "max_pullback"):
        if not isinstance(cfg[key], (float, int)) or not 0 < cfg[key] < float("inf"):
            raise ValueError(f"Invalid positive number: {key}")
    for key in ("fee_per_side", "spread_bps", "slippage_bps_per_side", "max_entry_gap"):
        if not isinstance(cfg[key], (float, int)) or not 0 <= cfg[key] < float("inf"):
            raise ValueError(f"Invalid nonnegative number: {key}")
    if (cfg["fee_per_side"] >= 1 or cfg["min_stop_pct"] > cfg["max_stop_pct"]
            or cfg["max_stop_pct"] >= 1
            or cfg["spread_bps"] / 2 + cfg["slippage_bps_per_side"] >= 10000):
        raise ValueError("Invalid costs / stop bounds")


def candidate_days(daily, cfg, start, end):
    """Broad data-download filter, not a signal; uses no future daily liquidity.

    high/low >= 1+impulse is NECESSARY for an intraday rise from any session
    opening price. It is deliberately broader than the actual signal. Daily
    range is used only to save downloads, never as an entry feature.

    Entry candidates and both turnover/RVOL baselines use weekdays only.
    Preserve indices into the original daily series: an existing position may
    still exit during weekend trading after a Friday halt.
    """
    n = cfg["lookback"]
    weekdays = [(i, b) for i, b in enumerate(daily)
                if date.fromisoformat(b["begin"][:10]).weekday() < 5]
    for position in range(n, len(weekdays)):
        i, b = weekdays[position]
        if not start <= b["begin"][:10] <= end:
            continue
        past = [previous for _, previous in weekdays[position - n:position]]
        if mean(p["value"] for p in past) < cfg["min_daily_turnover"]:
            continue
        if b["high"] / b["low"] - 1 < cfg["impulse_pct"]:
            continue
        yield i, past


def write_json(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    temp = path.with_suffix(".tmp")
    temp.write_text(json.dumps(value, indent=2, ensure_ascii=False, allow_nan=False) + "\n")
    temp.replace(path)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", type=Path, default=HERE / "config.json")
    parser.add_argument("--cache", type=Path, default=HERE / "cache")
    parser.add_argument("--out", type=Path, default=HERE / "results")
    parser.add_argument("--tickers", help="Comma-separated subset; omitted = historical TQBR share catalog")
    parser.add_argument("--phase", choices=("train", "holdout"), default="train")
    parser.add_argument("--freeze", action="store_true", help="Freeze config/universe after a complete train run")
    args = parser.parse_args()
    cfg = json.loads(args.config.read_text())
    validate(cfg)
    if args.phase == "holdout" and args.freeze:
        parser.error("--freeze applies only to train")
    frozen_path = args.out / "frozen.json"
    frozen = None
    if args.phase == "holdout":
        if not frozen_path.exists():
            parser.error("Run train --freeze first; holdout never chooses parameters")
        frozen = json.loads(frozen_path.read_text())
        if digest(cfg) != frozen["config_sha256"]:
            parser.error("Configuration differs from frozen training configuration")
    iss = ISS(args.cache)
    tickers = sorted(set(args.tickers.split(","))) if args.tickers else (
        frozen["tickers"] if frozen else iss.universe())
    if not tickers or any(not re.fullmatch(r"[A-Za-z0-9_-]+", t) for t in tickers):
        parser.error("Invalid or empty ticker list")
    if frozen and tickers != frozen["tickers"]:
        parser.error("Holdout universe differs from frozen training universe")
    start = cfg["start"] if args.phase == "train" else cfg["split"]
    end = ((date.fromisoformat(cfg["split"]) - timedelta(days=1)).isoformat()
           if args.phase == "train" else cfg["end"])
    warmup = (date.fromisoformat(start) - timedelta(days=max(120, cfg["lookback"] * 4))).isoformat()
    args.out.mkdir(parents=True, exist_ok=True)
    if args.phase == "holdout":
        # A persistent audit marker: never silently present repeated inspection as untouched.
        with (args.out / "holdout_access.jsonl").open("a") as stream:
            stream.write(json.dumps({"config_sha256": digest(cfg), "start": start, "end": end,
                                     "accessed_at": datetime.now(timezone.utc).isoformat()}) + "\n")
    trades, coverage, errors = [], [], []
    scenarios = {"base": [], "double_execution_cost": []}
    # Sensitivity is re-simulated, including entry and stop-distance gates.
    configs = {"base": cfg, "double_execution_cost": {
        **cfg, "spread_bps": cfg["spread_bps"] * 2,
        "slippage_bps_per_side": cfg["slippage_bps_per_side"] * 2}}
    for number, ticker in enumerate(tickers, 1):
        print(f"[{number}/{len(tickers)}] {ticker}", flush=True)
        info = {"ticker": ticker, "candidate_days": 0, "empty_minute_days": [],
                "missing_open_days": [], "first_daily": None, "last_daily": None,
                "signal_funnel": {name: {} for name in configs}}
        try:
            daily = iss.candles(ticker, warmup, end, 24)
            if daily:
                info.update(first_daily=daily[0]["begin"], last_daily=daily[-1]["begin"])
            days = {}
            blocked_until = {name: "" for name in configs}
            def minute_day(day):
                if day not in days:
                    days[day] = iss.candles(ticker, day, day, 1)
                    if not days[day]:
                        info["empty_minute_days"].append(day)
                    elif not any(b["begin"][11:16] == cfg["session_start"] for b in days[day]):
                        info["missing_open_days"].append(day)
                return days[day]
            for i, past in candidate_days(daily, cfg, start, end):
                info["candidate_days"] += 1
                day = daily[i]["begin"][:10]
                rows = minute_day(day)
                history = [minute_day(p["begin"][:10]) for p in past]
                for name, conf in configs.items():
                    entry = signal(rows, history, conf, info["signal_funnel"][name])
                    if entry is None:
                        continue
                    if entry["entry_time"] <= blocked_until[name]:
                        continue  # an earlier halted trade still owns this ticker
                    result = exit_trade(entry, rows, conf)
                    # If trading stopped, keep trying future sessions. Never invent a
                    # fill at the last available close. Do not read past phase boundary.
                    j = i + 1
                    while result["reason"] == "unresolved" and j < len(daily):
                        result = exit_trade(entry, minute_day(daily[j]["begin"][:10]), conf)
                        j += 1
                    scenarios[name].append({"ticker": ticker, **result})
                    blocked_until[name] = result.get("exit_time", "9999-12-31 23:59:59")
        except (OSError, ValueError, KeyError) as error:
            errors.append({"ticker": ticker, "error": str(error)})
        coverage.append(info)
        print(f"  candidates={info['candidate_days']} base_signals={len(scenarios['base'])} requests={iss.requests}", flush=True)
    trades = scenarios["base"]
    incomplete = bool(errors or any(c["empty_minute_days"] for c in coverage)
                      or any(t["reason"] == "unresolved" for ts in scenarios.values() for t in ts))
    report = {
        "status": "incomplete" if incomplete else "signal_study_only",
        "phase": args.phase, "start": start, "end": end, "config": cfg,
        "config_sha256": digest(cfg), "tickers": tickers,
        "source": "MOEX ISS, TQBR only, timestamps used as exchange local time",
        "session_policy": "weekday entries and lookbacks; exits may use weekend candles",
        "cache_sha256": iss.inputs,
        "limitations": [
            "Not a capital/lot constrained portfolio; overlapping signals consume independent notional.",
            "Drawdown is CLOSED signal P&L, not portfolio mark-to-market drawdown.",
            "Spread/slippage are assumptions; minute OHLC does not establish executable prices.",
            "One first eligible signal per ticker/day; no averaging down.",
            "Historical TQBR catalog reduces but does not eliminate survivorship/board-migration bias.",
            "Missing minute trades cannot be distinguished from missing data; no live spread/depth filter.",
            "No historical lot sizes, commissions by tariff, auction states, tick sizes or broker availability.",
            "Volume is unadjusted for share splits; corporate actions can distort relative volume.",
            "No profitability verdict or permission to trade follows from this report."
        ],
        "scenarios": {name: summarize(ts) for name, ts in scenarios.items()},
        "coverage": coverage, "errors": errors}
    write_json(args.out / f"{args.phase}_report.json", report)
    write_json(args.out / f"{args.phase}_trades.json", scenarios)
    if args.freeze:
        if incomplete:
            raise SystemExit("Incomplete data/exits: refusing to freeze")
        if frozen_path.exists():
            raise SystemExit("Frozen configuration already exists; use a new output directory for a new experiment")
        write_json(frozen_path, {"config_sha256": digest(cfg), "config": cfg, "tickers": tickers})
    print(json.dumps({"status": report["status"], "base": summarize(trades)}, indent=2))
    if incomplete:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
