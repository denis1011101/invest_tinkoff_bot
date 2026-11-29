"""Long-only intraday signals use completed minute candles.

The separate retrospective session-selection policy lives in run.py.

Returns are per equal-notional signal, NOT returns on a funded portfolio.
"""
from bisect import bisect_right
from datetime import datetime, timedelta
from itertools import groupby
from statistics import mean


def stamp(bar):
    return datetime.fromisoformat(bar["begin"])


def clock(bar):
    return bar["begin"][11:16]


def regular(rows, cfg):
    return [b for b in rows if cfg["session_start"] <= clock(b) < cfg["flatten_at"]]


def volume_curve(rows, cfg):
    minutes, values, total = [], [], 0
    for bar in regular(rows, cfg):
        total += bar["volume"]
        minutes.append(clock(bar))
        values.append(total)
    return minutes, values


def volume_at(curve, minute):
    times, volumes = curve
    i = bisect_right(times, minute) - 1
    return volumes[i] if i >= 0 else 0


def signal(rows, history, cfg, diagnostics=None):
    """First confirmed breakout per ticker/day; prior sessions only for RVOL.

    Impulse must already exist before the pause. Every pause candle and breakout
    must be consecutive in time. The entry is the next minute open, never the
    breakout candle high or its close.
    """
    def passed(stage):
        if diagnostics is not None:
            diagnostics[stage] = diagnostics.get(stage, 0) + 1

    passed("days_checked")
    bars = regular(rows, cfg)
    if len(history) != cfg["lookback"] or not bars:
        return None
    # Require opening minute: do not reinterpret a later trade as session open.
    if clock(bars[0]) != cfg["session_start"]:
        return None
    passed("days_with_open")
    curves = [volume_curve(day, cfg) for day in history]
    if any(not times for times, _ in curves):
        return None
    passed("days_with_history")
    cumulative, peak = [], []
    for b in bars:
        cumulative.append((cumulative[-1] if cumulative else 0) + b["volume"])
        peak.append(max(peak[-1] if peak else 0, b["high"]))
    count = cfg["pause_minutes"]
    for i in range(count + 1, len(bars) - 1):
        b, next_bar = bars[i:i + 2]
        if clock(next_bar) > cfg["entry_cutoff"]:
            break
        anchor = i - count - 1
        window = bars[anchor:i + 2]
        if any(stamp(right) - stamp(left) != timedelta(minutes=1)
               for left, right in zip(window, window[1:])):
            continue
        passed("contiguous_windows")
        impulse = bars[anchor]
        if impulse["close"] / bars[0]["open"] - 1 < cfg["impulse_pct"]:
            continue
        passed("impulse_windows")
        baseline = mean(volume_at(c, clock(impulse)) for c in curves)
        if baseline <= 0 or cumulative[anchor] / baseline < cfg["relative_volume"]:
            continue
        passed("relative_volume_windows")
        pause = bars[anchor + 1:i]
        high, low = max(p["high"] for p in pause), min(p["low"] for p in pause)
        if high > peak[anchor] or high / low - 1 > cfg["max_pause_range"]:
            continue
        if low / peak[anchor] - 1 < -cfg["max_pullback"] or b["close"] <= high:
            continue
        passed("pause_breakout_windows")
        friction = (cfg["spread_bps"] / 2 + cfg["slippage_bps_per_side"]) / 10000
        entry = next_bar["open"] * (1 + friction)
        if next_bar["open"] > b["close"] * (1 + cfg["max_entry_gap"]):
            continue
        risk = 1 - low / entry
        if not cfg["min_stop_pct"] <= risk <= cfg["max_stop_pct"]:
            continue
        passed("entries")
        return {"signal_time": b["end"], "entry_time": next_bar["begin"],
                "entry": entry, "stop": low, "planned_stop_pct": risk,
                "rvol": cumulative[anchor] / baseline}
    return None


def exit_trade(entry, rows, cfg):
    """Executable-price proxy, not an execution guarantee. No fictitious last-close exit."""
    opened = datetime.fromisoformat(entry["entry_time"])
    deadline = min(opened + timedelta(minutes=cfg["max_hold_minutes"]),
                   datetime.fromisoformat(f"{opened.date()} {cfg['flatten_at']}"))
    target, stop = entry["entry"] * (1 + cfg["target_pct"]), entry["stop"]
    friction = (cfg["spread_bps"] / 2 + cfg["slippage_bps_per_side"]) / 10000
    fee = cfg["fee_per_side"]
    for b in rows:
        if stamp(b) < opened:
            continue
        ambiguous = False
        # At the open, chronology is known. Gap below stop cannot fill at stop.
        if b["open"] <= stop:
            price, reason = b["open"], "stop_gap"
        elif b["open"] >= target:
            price, reason = target, "target"  # no favorable gap improvement
        elif stamp(b) >= deadline:
            price, reason = b["open"], "time"
        elif b["low"] <= stop:
            price, reason = stop, "stop"
            ambiguous = b["high"] >= target
        elif b["high"] >= target:
            price, reason = target, "target"
        else:
            continue
        sell = price * (1 - friction)
        net = sell * (1 - fee) / (entry["entry"] * (1 + fee)) - 1
        gross_loss = max(0, 1 - sell / entry["entry"])
        # Intrabar execution time cannot be resolved more precisely than a minute.
        return {**entry, "exit_time": b["begin"], "exit": sell, "reason": reason,
                "net_return": net, "ambiguous": ambiguous,
                "stop_overrun_pct": max(0, gross_loss - entry["planned_stop_pct"]),
                "carried_overnight": stamp(b).date() != opened.date()}
    return {**entry, "reason": "unresolved", "net_return": None}


def summarize(trades):
    closed = sorted((t for t in trades if t["net_return"] is not None),
                    key=lambda t: (t["exit_time"], t["ticker"]))
    returns = [t["net_return"] for t in closed]
    wins = [r for r in returns if r > 0]
    losses = [r for r in returns if r < 0]
    equity = peak = drawdown = 0.0
    # Equal-notional aggregate P&L, including overlapping signals. No compounding
    # and no pretence of a capital-constrained portfolio or intraday MTM drawdown.
    for _, simultaneous in groupby(closed, key=lambda t: t["exit_time"]):
        equity += sum(t["net_return"] for t in simultaneous)
        peak = max(peak, equity)
        drawdown = max(drawdown, peak - equity)
    return {"signals": len(trades), "closed": len(closed),
            "unresolved": len(trades) - len(closed),
            "net_pnl_per_1000_rub_each_signal": sum(returns) * 1000,
            "mean_net_return": mean(returns) if returns else None,
            "win_rate": len(wins) / len(returns) if returns else None,
            "mean_win": mean(wins) if wins else None,
            "mean_loss": mean(losses) if losses else None,
            "profit_factor": sum(wins) / -sum(losses) if losses else None,
            "closed_signal_drawdown_per_1000_rub": drawdown * 1000,
            "worst_return": min(returns) if returns else None,
            "max_model_stop_overrun_pct": max((t["stop_overrun_pct"] for t in closed), default=None),
            "ambiguous_exits": sum(t["ambiguous"] for t in closed),
            "overnight_exits": sum(t["carried_overnight"] for t in closed),
            "worst_trades": sorted(closed, key=lambda t: t["net_return"])[:10]}
