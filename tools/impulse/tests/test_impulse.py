"""Causality, execution chronology, costs, missing-data and download contracts."""
import json
import io
import sys
import tempfile
import unittest
from datetime import datetime, timedelta
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from data import ISS
from model import exit_trade, signal, summarize, volume_at, volume_curve
from run import candidate_days, main, validate

CFG = json.loads((Path(__file__).resolve().parents[1] / "config.json").read_text())


def bar(minute, o=100, h=None, l=None, c=None, volume=100, day="2024-10-10"):
    dt = datetime.fromisoformat(f"{day} 10:00") + timedelta(minutes=minute)
    return {"begin": dt.isoformat(sep=" "),
            "end": (dt + timedelta(seconds=59)).isoformat(sep=" "),
            "open": o, "high": h if h is not None else o,
            "low": l if l is not None else o, "close": c if c is not None else o,
            "volume": volume, "value": o * volume}


def setup_signal():
    cfg = {**CFG, "lookback": 2, "pause_minutes": 2,
           "fee_per_side": 0, "spread_bps": 0, "slippage_bps_per_side": 0}
    history = [[bar(i, day=day) for i in range(10)] for day in ("2024-10-08", "2024-10-09")]
    rows = [bar(0, 100, 101, 100, 101, 1000),
            bar(1, 101, 104.5, 101, 104, 1000),
            bar(2, 104, 104.3, 103.5, 104, 1000),
            bar(3, 104, 104.2, 103.6, 104, 1000),
            bar(4, 104, 105, 103.9, 104.8, 1000),
            bar(5, 104.8, 105, 104.5, 104.9, 1000)]
    return cfg, history, rows


class SignalTests(unittest.TestCase):
    def test_next_open_entry_and_pause_stop(self):
        cfg, history, rows = setup_signal()
        s = signal(rows, history, cfg)
        self.assertEqual(s["entry_time"], rows[5]["begin"])
        self.assertEqual(s["entry"], 104.8)
        self.assertEqual(s["stop"], 103.5)

    def test_future_candles_do_not_change_signal(self):
        cfg, history, rows = setup_signal()
        s = signal(rows, history, cfg)
        self.assertEqual(signal(rows + [bar(6, 10), bar(7, 200)], history, cfg), s)

    def test_entry_candle_high_low_close_do_not_change_signal(self):
        cfg, history, rows = setup_signal()
        s = signal(rows, history, cfg)
        rows[-1] = bar(5, 104.8, 200, 10, 150)
        self.assertEqual(signal(rows, history, cfg), s)

    def test_no_entry_on_breakout_candle(self):
        cfg, history, rows = setup_signal()
        self.assertIsNone(signal(rows[:-1], history, cfg))

    def test_no_entry_after_gap_in_minutes(self):
        cfg, history, rows = setup_signal()
        rows[-1] = bar(7, 104.8)
        self.assertIsNone(signal(rows, history, cfg))

    def test_no_chasing_open_gap(self):
        cfg, history, rows = setup_signal()
        rows[-1] = bar(5, 106)
        self.assertIsNone(signal(rows, history, cfg))

    def test_no_reinterpretation_of_late_trade_as_session_open(self):
        cfg, history, rows = setup_signal()
        self.assertIsNone(signal(rows[1:], history, cfg))

    def test_volume_compared_at_same_time_not_full_day(self):
        cfg, _, _ = setup_signal()
        curve = volume_curve([bar(0, volume=10), bar(2, volume=20), bar(4, volume=99999)], cfg)
        self.assertEqual(volume_at(curve, "09:59"), 0)
        self.assertEqual(volume_at(curve, "10:01"), 10)
        self.assertEqual(volume_at(curve, "10:02"), 30)


class ExecutionTests(unittest.TestCase):
    def setUp(self):
        self.cfg = {**CFG, "fee_per_side": 0, "spread_bps": 0, "slippage_bps_per_side": 0}
        self.entry = {"entry_time": bar(5)["begin"], "entry": 100, "stop": 99,
                      "planned_stop_pct": .01}

    def test_ambiguous_bar_stop_first(self):
        t = exit_trade(self.entry, [bar(5, 100, 103, 98, 101)], self.cfg)
        self.assertEqual(t["reason"], "stop")
        self.assertTrue(t["ambiguous"])
        self.assertAlmostEqual(t["net_return"], -.01)

    def test_gap_stop_uses_open_not_stop_price(self):
        t = exit_trade(self.entry, [bar(5, 100), bar(6, 90, 100, 89, 95)], self.cfg)
        self.assertEqual(t["exit"], 90)
        self.assertAlmostEqual(t["stop_overrun_pct"], .09)

    def test_known_open_target_precedes_later_low(self):
        t = exit_trade(self.entry, [bar(5, 100), bar(6, 104, 105, 90, 95)], self.cfg)
        self.assertEqual(t["reason"], "target")
        self.assertEqual(t["exit"], 102)

    def test_time_exit_uses_clock_not_number_of_bars(self):
        t = exit_trade(self.entry, [bar(5), bar(40, 100, 103, 98, 100)], self.cfg)
        self.assertEqual(t["reason"], "time")
        self.assertEqual(t["exit"], 100)

    def test_halt_does_not_create_fictional_end_of_day_exit(self):
        t = exit_trade(self.entry, [bar(5), bar(6)], self.cfg)
        self.assertEqual(t["reason"], "unresolved")
        t = exit_trade(self.entry, [bar(0, 90, day="2024-10-11")], self.cfg)
        self.assertTrue(t["carried_overnight"])
        self.assertEqual(t["exit"], 90)

    def test_costs_on_both_sides(self):
        cfg = {**self.cfg, "fee_per_side": .003, "spread_bps": 20,
               "slippage_bps_per_side": 10}
        entry = {**self.entry, "entry": 100 * 1.002}
        t = exit_trade(entry, [bar(40)], cfg)
        self.assertAlmostEqual(t["net_return"], (100 * .998 * .997) / (100 * 1.002 * 1.003) - 1)

    def test_empty_report_has_no_invented_win_rate(self):
        self.assertIsNone(summarize([])["win_rate"])


class DataTests(unittest.TestCase):
    def test_pagination_until_empty_not_assumed_page_size(self):
        iss = ISS("unused")
        payloads = [{"x": {"columns": ["a"], "data": data}} for data in ([[1]], [[2]], [])]
        with patch.object(iss, "get", side_effect=payloads) as get:
            self.assertEqual(iss.pages("p", "x"), [{"a": 1}, {"a": 2}])
            self.assertEqual([c.kwargs["start"] for c in get.call_args_list], [0, 1, 2])

    def test_repeating_page_fails_loudly(self):
        iss = ISS("unused")
        with patch.object(iss, "get", return_value={"x": {"columns": ["a"], "data": [[1]]}}):
            with self.assertRaises(ValueError):
                iss.pages("p", "x")

    def test_failed_fetch_is_not_cached_as_empty(self):
        with tempfile.TemporaryDirectory() as tmp:
            iss = ISS(tmp)
            with self.assertRaises(OSError):
                iss.cached("x.json.gz", lambda: (_ for _ in ()).throw(OSError("failure")))
            self.assertFalse((Path(tmp) / "x.json.gz").exists())

    def test_daily_liquidity_does_not_use_signal_day_turnover(self):
        cfg = {**CFG, "lookback": 2, "min_daily_turnover": 100000}
        rows = [bar(0, day=f"2024-10-{d:02d}") for d in (8, 9, 10)]
        rows[-1].update(high=110, value=1e12)
        self.assertEqual(list(candidate_days(rows, cfg, "2024-10-10", "2024-10-10")), [])
        rows[0]["value"] = rows[1]["value"] = 100000
        self.assertEqual(len(list(candidate_days(rows, cfg, "2024-10-10", "2024-10-10"))), 1)

    def test_config_rejects_negative_costs(self):
        with self.assertRaises(ValueError):
            validate({**CFG, "spread_bps": -1})


class WeekdayTests(unittest.TestCase):
    def daily_rows(self):
        return [bar(0, h=110, volume=10000, day=d) for d in
                ("2025-02-27", "2025-02-28", "2025-03-01", "2025-03-02", "2025-03-03")]

    def test_weekends_never_become_candidates_and_original_index_is_kept(self):
        cfg = {**CFG, "lookback": 2, "min_daily_turnover": 1}
        daily = self.daily_rows()
        candidates = list(candidate_days(daily, cfg, "2025-03-01", "2025-03-03"))
        self.assertEqual([i for i, _ in candidates], [4])
        self.assertEqual(daily[candidates[0][0]]["begin"][:10], "2025-03-03")

    def test_lookback_contains_twenty_weekdays_not_twenty_mixed_sessions(self):
        first = datetime(2025, 2, 3)
        daily = [bar(0, h=110, volume=10000,
                     day=(first + timedelta(days=i)).date().isoformat()) for i in range(29)]
        cfg = {**CFG, "min_daily_turnover": 1}
        [(index, past)] = candidate_days(daily, cfg, "2025-03-03", "2025-03-03")
        self.assertEqual(index, 28)
        self.assertEqual(len(past), 20)
        self.assertEqual(past[0]["begin"][:10], "2025-02-03")
        self.assertEqual(past[-1]["begin"][:10], "2025-02-28")
        self.assertTrue(all(datetime.fromisoformat(b["begin"]).weekday() < 5 for b in past))

    def test_low_weekend_turnover_does_not_reject_liquid_weekday(self):
        cfg = {**CFG, "lookback": 2, "min_daily_turnover": 150}
        daily = self.daily_rows()
        for b, value in zip(daily, (200, 200, 1, 1, 1000000)):
            b["value"] = value
        self.assertEqual([i for i, _ in candidate_days(daily, cfg, "2025-03-03", "2025-03-03")], [4])

    def test_low_weekend_volume_does_not_create_false_rvol_signal(self):
        cfg, _, rows = setup_signal()
        cfg["min_daily_turnover"] = 1
        daily = self.daily_rows()
        minutes = {b["begin"][:10]: [bar(i, volume=10 if j in (2, 3) else 1000,
                                       day=b["begin"][:10]) for i in range(10)]
                   for j, b in enumerate(daily)}
        for b in rows:
            for key in ("begin", "end"):
                b[key] = "2025-03-03" + b[key][10:]
        # Demonstrate that using the weekend baseline would create a false entry.
        self.assertIsNotNone(signal(rows, [minutes["2025-03-01"], minutes["2025-03-02"]], cfg))
        [(_, past)] = candidate_days(daily, cfg, "2025-03-03", "2025-03-03")
        self.assertIsNone(signal(rows, [minutes[b["begin"][:10]] for b in past], cfg))

    def test_unresolved_friday_trade_can_exit_on_saturday(self):
        cfg = {**CFG, "start": "2025-03-07", "split": "2025-03-10", "end": "2025-03-11",
               "lookback": 2, "min_daily_turnover": 1}
        daily = [bar(0, h=110 if d == "2025-03-07" else 100, day=d)
                 for d in ("2025-03-05", "2025-03-06", "2025-03-07", "2025-03-08")]
        entry = {"entry_time": "2025-03-07 10:05:00", "entry": 100, "stop": 99,
                 "planned_stop_pct": .01}

        def candles(ticker, start, end, interval):
            if interval == 24:
                return daily
            if start == "2025-03-07":
                return [bar(5, day=start)]  # no available exit before trading stops
            return [bar(0, o=90 if start == "2025-03-08" else 100, day=start)]

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "config.json").write_text(json.dumps(cfg))
            argv = ["run.py", "--config", str(root / "config.json"),
                    "--out", str(root), "--tickers", "X"]
            with patch("sys.argv", argv), patch("sys.stdout", new_callable=io.StringIO), \
                    patch.object(ISS, "candles", side_effect=candles), \
                    patch("run.signal", return_value=entry):
                main()
            trades = json.loads((root / "train_trades.json").read_text())
            for scenario in trades.values():
                self.assertEqual(len(scenario), 1)
                self.assertEqual(scenario[0]["exit_time"], "2025-03-08 10:00:00")
                self.assertEqual(scenario[0]["reason"], "stop_gap")
                self.assertTrue(scenario[0]["carried_overnight"])


class PhaseTests(unittest.TestCase):
    def run_phase(self, root, phase="train", extra=(), failure=False):
        cfg_path = root / "config.json"
        if not cfg_path.exists():
            cfg_path.write_text(json.dumps(CFG))
        argv = ["run.py", "--config", str(cfg_path), "--out", str(root / "out"),
                "--cache", str(root / "cache"), "--tickers", "X", "--phase", phase, *extra]
        with patch("sys.argv", argv), patch("sys.stdout", new_callable=io.StringIO), \
                patch.object(ISS, "candles", return_value=[]) as candles:
            if failure:
                candles.side_effect = OSError("download interrupted")
            main()
            return candles.call_args_list

    def test_training_does_not_request_holdout_dates_and_freezes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            calls = self.run_phase(root, extra=("--freeze",))
            self.assertTrue((root / "out/frozen.json").exists())
            self.assertEqual(calls[0].args[2], "2025-10-09")

    def test_holdout_rejects_unfrozen_or_changed_configuration(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            with patch("sys.stderr", new_callable=io.StringIO), self.assertRaises(SystemExit):
                self.run_phase(root, phase="holdout")
            self.run_phase(root, extra=("--freeze",))
            (root / "config.json").write_text(json.dumps({**CFG, "relative_volume": 2}))
            with patch("sys.stderr", new_callable=io.StringIO), self.assertRaises(SystemExit):
                self.run_phase(root, phase="holdout")

    def test_failed_download_reports_incomplete_and_cannot_freeze(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            with self.assertRaises(SystemExit):
                self.run_phase(root, extra=("--freeze",), failure=True)
            self.assertFalse((root / "out/frozen.json").exists())
            report = json.loads((root / "out/train_report.json").read_text())
            self.assertEqual(report["status"], "incomplete")
            self.assertEqual(report["errors"][0]["ticker"], "X")


if __name__ == "__main__":
    unittest.main()
