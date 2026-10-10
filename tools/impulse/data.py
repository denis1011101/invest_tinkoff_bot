"""Public MOEX ISS only; resumable, atomic caches, no broker credentials."""
import gzip
import hashlib
import json
import time
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import urlencode
from urllib.request import urlopen

BASE = "https://iss.moex.com/iss/"
SESSION_POLICY = "sber_hourly_evening_v1"


def classify_sessions(hourly):
    """Retrospective session proxy: SBER trades in a bar starting at/after 19:00.

    Missing dates remain unknown, not non-regular. Exchange-local timestamps.
    This is not a schedule known before the day's entries.
    """
    sessions = {}
    for bar in hourly:
        if bar["volume"] <= 0:
            continue
        day = bar["begin"][:10]
        sessions[day] = sessions.get(day, False) or bar["begin"][11:16] >= "19:00"
    return sessions


class ISS:
    def __init__(self, cache):
        self.cache = Path(cache)
        self.requests = 0
        self.inputs = {}

    def get(self, path, **params):
        url = BASE + path + "?" + urlencode({"iss.meta": "off", **params})
        for attempt in range(4):
            try:
                self.requests += 1
                with urlopen(url, timeout=25) as response:
                    return json.load(response)
            except (OSError, ValueError):
                if attempt == 3:
                    raise
                time.sleep(attempt + 1)

    def pages(self, path, table, **params):
        rows, offset, previous = [], 0, None
        while True:
            block = self.get(path, start=offset, **params)[table]
            page = [dict(zip(block["columns"], row)) for row in block["data"]]
            if not page:
                return rows
            if page == previous:
                raise ValueError(f"ISS pagination did not advance: {path}")
            rows.extend(page)
            offset += len(page)
            previous = page

    def cached(self, name, fetch):
        path = self.cache / name
        if path.exists():
            self.inputs[name] = hashlib.sha256(path.read_bytes()).hexdigest()
            with gzip.open(path, "rt") as stream:
                return json.load(stream)["rows"]
        rows = fetch()
        path.parent.mkdir(parents=True, exist_ok=True)
        temp = path.with_suffix(".tmp")
        with gzip.open(temp, "wt") as stream:
            json.dump({"fetched_at": datetime.now(timezone.utc).isoformat(),
                       "source": BASE, "rows": rows}, stream)
        temp.replace(path)
        self.inputs[name] = hashlib.sha256(path.read_bytes()).hexdigest()
        return rows

    def universe(self):
        # Catalog includes inactive common/preferred shares. Intersect with historical
        # TQBR listing, not today's tradable securities. No funds or receipts.
        def fetch():
            shares = {}
            for kind in ("common_share", "preferred_share"):
                rows = self.pages("securities.json", "securities", engine="stock",
                                  market="shares", group_by="type", group_by_filter=kind,
                                  **{"iss.only": "securities"})
                shares.update({r["secid"]: r for r in rows
                               if r.get("type") == kind})
            listed = self.pages("history/engines/stock/markets/shares/boards/TQBR/listing.json",
                                "securities")
            return sorted({r["SECID"] for r in listed if r["SECID"] in shares})
        return self.cached("universe.json.gz", fetch)

    def session_calendar(self, start, end):
        # Read source even with a derived-cache hit so both checksums are audited.
        hourly = self.candles("SBER", start, end, 60)
        if not hourly:
            raise ValueError("SBER hourly session calendar is empty")
        source_hash = hashlib.sha256(json.dumps(hourly, sort_keys=True).encode()).hexdigest()
        name = f"sessions/{SESSION_POLICY}_{start}_{end}_{source_hash}.json.gz"
        rows = self.cached(name, lambda: [
            {"date": day, "regular": regular}
            for day, regular in sorted(classify_sessions(hourly).items())])
        if not rows:
            raise ValueError("SBER hourly session calendar has no traded bars")
        return {row["date"]: row["regular"] for row in rows}

    def candles(self, ticker, start, end, interval):
        name = f"{ticker}/{interval}_{start}_{end}.json.gz"
        def fetch():
            rows = self.pages(
                f"engines/stock/markets/shares/boards/TQBR/securities/{ticker}/candles.json",
                "candles", **{"from": start, "till": end, "interval": interval,
                              "iss.only": "candles"})
            seen = set()
            for row in rows:
                if row["begin"] in seen:
                    raise ValueError(f"Duplicate candle: {ticker} {row['begin']}")
                seen.add(row["begin"])
                if not start <= row["begin"][:10] <= end:
                    raise ValueError(f"Candle outside requested dates: {row}")
                o, h, l, c = (row[k] for k in ("open", "high", "low", "close"))
                if not (0 < l <= min(o, c) <= max(o, c) <= h):
                    raise ValueError(f"Invalid OHLC: {ticker} {row}")
                if row["volume"] < 0 or row["value"] < 0:
                    raise ValueError(f"Negative volume: {ticker} {row}")
            return sorted(rows, key=lambda r: r["begin"])
        return self.cached(name, fetch)
