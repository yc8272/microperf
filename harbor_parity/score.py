#!/usr/bin/env python3
"""Score one parity trial from the three scripts/benchmark.sh result files.

Paper (arXiv:2610.29695), same formula and gates as the Harbor verifier
(src/microperf/src/microperf/task-template/tests/score.py in harbor-index/adapters):

  S = clamp(100 * (L_D - L_O) / (L_D - L_R), 0, 100)

  L_D / L_R / L_O: mean of the 3 benchmark.sh iterations for the degraded
  instance, the strong-base reference and the agent's version.
  Score 0 if the agent's version fails any iteration, or if its error rate is
  more than 1 percentage point above the degraded one.

benchmark.sh records error counts but not request totals, so the error rate is
errors / (rps * 60 s), the load duration benchmark.sh uses for hotel and martian.

Usage: score.py <trial_dir>   (reads measure-{degraded,reference,agent}/results.tsv)
Writes <trial_dir>/score.json and prints the score.
"""

from __future__ import annotations

import csv
import json
import sys
from pathlib import Path
from statistics import mean

ERROR_RATE_MARGIN_PP = 1.0
LOAD_SECONDS = 60.0


def _num(value: str | None) -> float | None:
    try:
        return float(value)
    except (TypeError, ValueError):
        return None


def summarize(path: Path) -> dict:
    rows = list(csv.DictReader(path.open(), delimiter="\t")) if path.exists() else []
    ok = [r for r in rows if r["status"] == "OK" and _num(r["avg_latency_ms"]) is not None]
    lat = [_num(r["avg_latency_ms"]) for r in ok]
    rates = []
    for r in ok:
        err, rps = _num(r["errors"]), _num(r["rps"])
        if err is not None and rps:
            rates.append(100.0 * err / (rps * LOAD_SECONDS))
    return {
        "runs": len(rows),
        "ok_runs": len(ok),
        "latencies_ms": lat,
        "mean_latency_ms": mean(lat) if lat else None,
        "error_rate_pct": mean(rates) if rates else None,
        "statuses": [r["status"] for r in rows],
    }


def score(d: dict, r: dict, o: dict) -> tuple[float | None, str]:
    if d["mean_latency_ms"] is None or r["mean_latency_ms"] is None:
        return None, "baseline measurement failed (infrastructure error, rerun the trial)"
    if o["ok_runs"] == 0 or o["mean_latency_ms"] is None:
        return 0.0, f"agent version failed to build/run: {o['statuses']}"
    if o["ok_runs"] < o["runs"]:
        return 0.0, f"agent version failed in some runs: {o['statuses']}"
    if d["error_rate_pct"] is not None and o["error_rate_pct"] is not None:
        if o["error_rate_pct"] > d["error_rate_pct"] + ERROR_RATE_MARGIN_PP:
            return 0.0, (
                f"error-rate gate: agent {o['error_rate_pct']:.2f}% > degraded "
                f"{d['error_rate_pct']:.2f}% + {ERROR_RATE_MARGIN_PP}pp"
            )
    gap = d["mean_latency_ms"] - r["mean_latency_ms"]
    if gap <= 0:
        return None, f"degenerate baseline: L_D={d['mean_latency_ms']} <= L_R={r['mean_latency_ms']}"
    s = 100.0 * (d["mean_latency_ms"] - o["mean_latency_ms"]) / gap
    return max(0.0, min(100.0, s)), "ok"


def main() -> int:
    trial = Path(sys.argv[1])
    d, r, o = (summarize(trial / f"measure-{v}" / "results.tsv") for v in ("degraded", "reference", "agent"))
    s, reason = score(d, r, o)
    reward = None if s is None else round(s / 100.0, 6)
    (trial / "score.json").write_text(
        json.dumps({"reward": reward, "score_0_100": s, "reason": reason, "degraded": d, "reference": r, "agent": o}, indent=2)
        + "\n"
    )
    print(f"reward={reward} ({reason})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
