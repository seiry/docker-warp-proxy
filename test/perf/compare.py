"""Compares the pairs test/perf/run.sh wrote and prints a Markdown report.

Each round is one pair, both images measured on the same host, so a pair's change is free of the
differences between hosts; the report gates on the median of the per-pair changes.

Usage: python3 test/perf/compare.py <out-dir> [title]. Exits 1 when a gated metric regressed.
"""

import json
import statistics
import sys
from dataclasses import dataclass
from pathlib import Path

MIB = 1024 * 1024


def idle_rate(r):
    return r["idle_cpu_usec"] / r["idle_s"]


def net_cpu_usec(r, phase):
    return max(r[f"{phase}_cpu_usec"] - idle_rate(r) * r[f"{phase}_s"], 0)


@dataclass(frozen=True)
class Metric:
    label: str
    unit: str
    value: callable
    # A regression needs both limits crossed, so noise on small numbers does not fail a release.
    max_increase_pct: float | None = None
    max_increase_abs: float | None = None

    @property
    def gated(self):
        return self.max_increase_pct is not None


METRICS = [
    Metric("Idle memory (anon)", "MiB", lambda r: r["idle_anon_bytes"] / MIB, 15, 8),
    Metric("Idle memory (cgroup total)", "MiB", lambda r: r["idle_current_bytes"] / MIB),
    Metric("Peak memory", "MiB", lambda r: r["peak_bytes"] / MIB, 20, 16),
    Metric("Memory after load (anon)", "MiB", lambda r: r["after_anon_bytes"] / MIB, 20, 16),
    Metric("Idle CPU", "% of one core", lambda r: idle_rate(r) / 1e4, 50, 0.5),
    Metric("Startup CPU", "CPU s", lambda r: r["startup_cpu_usec"] / 1e6, 50, 1),
    Metric("Download CPU, above idle", "CPU s per 100 MB", lambda r: net_cpu_usec(r, "bulk") / 1e6 / (r["bulk_bytes"] / 1e8), 25, 0.2),
    Metric("Request CPU, above idle", "CPU ms per request", lambda r: net_cpu_usec(r, "conc") / 1e3 / r["requests"], 25, 0.5),
    Metric("Failed requests", "count", lambda r: r["conc_failures"], 0, 0),
    Metric("Startup time", "s", lambda r: r["startup_s"]),
    Metric("Download throughput", "MB/s", lambda r: r["bulk_bytes"] / 1e6 / r["bulk_s"]),
    Metric("Root filesystem", "MiB", lambda r: r["rootfs_kib"] / 1024, 10, 20),
]


def load_pairs(out_dir):
    rounds = {}
    for path in sorted(Path(out_dir).glob("*.json")):
        record = json.loads(path.read_text())
        rounds.setdefault(record["round"], {})[record["label"]] = record
    pairs = [(r["baseline"], r["candidate"]) for _, r in sorted(rounds.items()) if len(r) == 2]
    if not pairs:
        sys.exit(f"no complete baseline/candidate pair in {out_dir}")
    return pairs, len(rounds) - len(pairs)


def pct_increase(base, cand):
    if base:
        return (cand - base) / base * 100
    return float("inf") if cand > base else 0.0


@dataclass(frozen=True)
class Result:
    base: float
    cand: float
    increase: float
    pct: float

    def regressed(self, metric):
        return metric.gated and self.increase > metric.max_increase_abs and self.pct > metric.max_increase_pct

    def change(self):
        if self.increase == 0 and self.pct == 0:
            return "±0"
        if self.pct in (float("inf"), float("-inf")):
            return f"{self.increase:+g}"
        return f"{self.pct:+.1f}%"


def compare(metric, pairs):
    values = [(metric.value(b), metric.value(c)) for b, c in pairs]
    return Result(
        base=statistics.median(b for b, _ in values),
        cand=statistics.median(c for _, c in values),
        increase=statistics.median(c - b for b, c in values),
        pct=statistics.median(pct_increase(b, c) for b, c in values),
    )


def main():
    out_dir = sys.argv[1]
    title = sys.argv[2] if len(sys.argv) > 2 else "Performance"
    pairs, incomplete = load_pairs(out_dir)
    base0, cand0 = pairs[0]

    lines = [
        f"### {title}",
        "",
        f"Baseline `{base0['image']}` (warp {base0['warp_version']}) vs candidate "
        f"`{cand0['image']}` (warp {cand0['warp_version']}), {len(pairs)} pair{"s" if len(pairs) > 1 else ""}, both images of a pair "
        "measured on the same host.",
        "",
        "| Metric | Unit | Baseline | Candidate | Change | |",
        "|---|---|---:|---:|---:|---|",
    ]
    failures = []
    for metric in METRICS:
        result = compare(metric, pairs)
        bad = result.regressed(metric)
        if bad:
            failures.append(metric.label)
        mark = "❌ regression" if bad else ("" if metric.gated else "info")
        lines.append(
            f"| {metric.label} | {metric.unit} | {result.base:.2f} | {result.cand:.2f} | {result.change()} | {mark} |"
        )

    lines += [
        "",
        "Baseline and candidate are medians over the pairs; change is the median of the per-pair changes. "
        "Gated rows fail only when both limits in `test/perf/compare.py` are crossed (relative and absolute); "
        "`info` rows depend on the network and are not gated.",
    ]
    if incomplete:
        lines += ["", f"**Incomplete pairs left out:** {incomplete}"]
    if failures:
        lines += ["", f"**Regressed:** {', '.join(failures)}"]
    print("\n".join(lines))
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
