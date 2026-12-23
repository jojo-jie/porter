"""Compare two Rust release binaries with identical input and a cold SSH session."""
import argparse
import asyncio
import os
from pathlib import Path
import re

from bench import RUST, fixture


async def compare(before, delay, count, rounds, widths):
    async with fixture(delay, count) as (root, events):
        remote = root / "dest"
        inputs = {f"item-{i}": os.urandom(4096) for i in range(count)}
        for name, data in inputs.items():
            (root / name).write_bytes(data)
        for rep in range(rounds):
            for width in widths:
                variants = [("before", before, 1), ("after", RUST, 2)]
                if rep % 2:
                    variants.reverse()
                for version, binary, channels in variants:
                    events.clear()
                    proc = await asyncio.create_subprocess_exec(
                        binary, str(width), "upload", cwd=root, stdout=asyncio.subprocess.PIPE)
                    output = (await proc.communicate())[0].decode()
                    elapsed = re.search(r"TIMEUP ([0-9.e+-]+)", output)
                    if proc.returncode or not elapsed or events != ["auth"] + ["sftp"] * channels:
                        raise RuntimeError((version, events, output))
                    if set(p.name for p in remote.iterdir()) != inputs.keys():
                        raise ValueError("missing files or staging leftovers")
                    for name, data in inputs.items():
                        path = remote / name
                        if path.is_symlink() or path.read_bytes() != data:
                            raise ValueError(path)
                        path.unlink()
                    print(delay, count, rep+1, width, version, elapsed[1], channels, sep=",", flush=True)


async def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before", type=Path)
    parser.add_argument("cases", nargs="+", help="RTT_ms:files:rounds:width[,width...]")
    args = parser.parse_args()
    print("rtt_ms,files,round,width,version,upload_s,sftp", flush=True)
    for case in args.cases:
        delay, count, rounds, widths = case.split(":")
        await compare(args.before.resolve(), int(delay), int(count), int(rounds),
                      list(map(int, widths.split(","))))


if __name__ == "__main__":
    asyncio.run(main())
