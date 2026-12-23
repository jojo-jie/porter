"""Compare the release app engines on a disposable, latency-controlled SSH server."""
import asyncio
import os
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "experiments/rust-transfer"))
from bench import fixture


async def measure(delay):
    helper = ROOT / "RustTransfer/target/release/porter-transfer"
    async with fixture(delay, 32) as (root, events):
        for count, size in [(32, 4096), (1, 16 * 1024 * 1024)]:
            for i in range(count):
                (root / f"item-{size}-{i}").write_bytes(os.urandom(size))
        proc = await asyncio.create_subprocess_exec(
            "swift", "test", "-c", "release", "--skip-build", "--filter", "TransferBenchmarkTests",
            cwd=ROOT, env=dict(os.environ, PORTER_BENCH_FIXTURE=str(root), PORTER_BENCH_HELPER=str(helper)),
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT)
        output = (await proc.communicate())[0].decode()
        rows = [line.split()[1:] for line in output.splitlines() if line.startswith("BENCH ")]
        if proc.returncode or len(rows) != 12 or events.count("auth") != 1:
            raise RuntimeError((events, output[-2500:]))
        for folder in ["dest", "downloads"]:
            if any((root / folder).iterdir()):
                raise RuntimeError("unexpected leftover files")
        for row in rows:
            print(delay, *row, sep=",", flush=True)


async def main():
    print("rtt_ms,files,bytes_per_file,round,engine,upload_s,download_s", flush=True)
    for delay in [0, 40]:
        await measure(delay)


if __name__ == "__main__":
    asyncio.run(main())
