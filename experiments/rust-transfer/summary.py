"""Print median upload/download times and speedups over Swift."""
import csv
from pathlib import Path
from statistics import median

with Path(__file__).with_name("results.csv").open() as file:
    rows = list(csv.DictReader(file))
for rtt, count in sorted({(r["rtt_ms"], r["files"]) for r in rows}, reverse=True):
    print(f"RTT +{rtt} ms, {count} files")
    block = [r for r in rows if (r["rtt_ms"], r["files"]) == (rtt, count)]
    for client in ("swift", "rust4", "rust8", "rust16", "rust32"):
        sample = [r for r in block if r["client"] == client]
        if not sample:
            continue
        times = [median(float(r[k]) for r in sample) for k in ("upload_s", "download_s")]
        if client == "swift":
            baseline = times
        print(client, len(sample), *(f"{t:.6f}s ({base/t:.2f}x)" for t, base in zip(times, baseline)))
