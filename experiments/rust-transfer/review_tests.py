"""Fault injection for 32 simultaneous uploads. Run after cargo build --release."""
import asyncio
from contextlib import asynccontextmanager
import os
from pathlib import PurePosixPath
import signal
import time

import asyncssh

from bench import RUST, fixture

COUNT = 64


@asynccontextmanager
async def client(root, retry=False):
    proc = await asyncio.create_subprocess_exec(
        RUST, "32", "upload", *(["--retry"] if retry else []), cwd=root,
        stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT)
    try:
        yield proc
    finally:
        if proc.returncode is None:
            proc.kill()
            await proc.communicate()


async def finish(proc, success, timeout=10):
    output = (await asyncio.wait_for(proc.communicate(), timeout))[0]
    assert proc.returncode >= 0 and (proc.returncode == 0) == success, (
        proc.returncode, output[-400:])


def verify_files(root, missing):
    dest = root / "dest"
    entries = {f"item-{i}" for i in range(COUNT) if i not in missing}
    assert {p.name for p in dest.glob("item-*")} == entries
    for name in entries:
        assert (dest / name).read_bytes() == (root / name).read_bytes()
    if not missing:
        assert not (root / "pending-upload").exists(), "published items queued for retry"


def verify_report(root):
    report = root / "cleanup-upload"
    paths = {PurePosixPath(line) for line in report.read_text().splitlines()}
    assert paths and PurePosixPath("/") not in paths
    for file in (root / "dest").rglob("*"):
        if file.is_dir() or file.name.startswith("item-"):
            continue
        path = PurePosixPath("/") / file.relative_to(root / "dest")
        assert path in paths or paths.intersection(path.parents), path


async def check(case):
    started = asyncio.Event()
    resume = asyncio.Event()
    swapped = []
    published = set()

    class Service(asyncssh.SFTPServer):
        def link(self, old, new):
            result = super().link(old, new)
            published.add(os.path.basename(old))
            if case == "marker" and not swapped:
                directory = root / "dest" / os.fsdecode(old).lstrip("/")
                marker = next(directory.parent.glob(".owner-*"))
                marker.rmdir()
                marker.write_bytes(b"foreign marker")
                swapped.append(marker)
            if case == "swap" and new == b"/item-1":
                temp = root / "dest" / os.fsdecode(old).lstrip("/")
                temp.rename(root / "saved")
                temp.write_bytes(b"x" * 4096)
                swapped.append(temp)
            return result

        def read(self, obj, off, size):
            if case == "bad_read" and os.fsencode(os.path.basename(obj.name)) in published:
                raise asyncssh.SFTPFailure("verification read failed")
            return super().read(obj, off, size)

        def close(self, obj):
            verifying = obj.readable() and not obj.writable()
            result = super().close(obj)
            if case == "bad_close" and verifying and os.fsencode(os.path.basename(obj.name)) in published:
                raise asyncssh.SFTPFailure("verification close failed")
            return result

        async def remove(self, path):
            if case in ("bad_read", "bad_close"):
                swapped.append(path)
            if case == "slow_cleanup" and not resume.is_set():
                started.set()
                await resume.wait()
            if case == "denied":
                raise asyncssh.SFTPFailure("injected cleanup failure")
            return super().remove(path)

        async def write(self, obj, off, data):
            if case in ("slow", "overlap") and not resume.is_set():
                started.set()
                await resume.wait()
            return super().write(obj, off, data)

    limit = 1 if case == "single" else None
    async with fixture(0, COUNT, Service, max_sessions=limit) as (root, events):
        for i in range(COUNT):
            (root / f"item-{i}").write_bytes(os.urandom(4096))
        async with client(root) as first:
            try:
                if case in ("slow", "slow_cleanup", "overlap"):
                    await asyncio.wait_for(started.wait(), 5)
                if case == "overlap":
                    async with client(root) as second:
                        await finish(second, False, 3)
                    assert events.count("auth") == 1, "second batch reached the server"
                    assert not (root / "pending-upload").exists()
                elif case in ("slow", "slow_cleanup"):
                    start = time.monotonic()
                    first.send_signal(signal.SIGINT)
                    await finish(first, False, 4)
                    print(f"SIGINT latency {time.monotonic()-start:.3f}s")
            finally:
                resume.set()
            if case not in ("slow", "slow_cleanup"):
                await finish(first, case in ("overlap", "single"))
        if case == "slow_cleanup":
            verify_report(root)
            ledger = root / "pending-upload"
            remaining = set(map(int, ledger.read_text().splitlines())) if ledger.exists() else set()
            assert len(remaining) < COUNT
            verify_files(root, remaining)
            if remaining:
                async with client(root, retry=True) as retry:
                    await finish(retry, True)
        if case == "slow":
            pending = (root / "pending-upload").read_text().splitlines()
            assert sorted(map(int, pending)) == list(range(COUNT))
            verify_files(root, set(range(COUNT)))
            if any((root / "dest").iterdir()):
                verify_report(root)
            async with client(root, retry=True) as retry:
                await finish(retry, True)
        if case == "marker":
            # Later waves must stop publishing once the marker is lost.
            remaining = set(map(int, (root / "pending-upload").read_text().splitlines()))
            assert 0 < len(remaining) < COUNT
            verify_files(root, remaining)
            async with client(root, retry=True) as retry:
                await finish(retry, True)
        verify_files(root, set())
        if case == "swap":
            assert len(swapped) == 1 and swapped[0].read_bytes() == b"x" * 4096
        if case in ("bad_read", "bad_close"):
            assert not swapped, "unverified temporary file removed"
        if case == "marker":
            assert swapped[0].read_bytes() == b"foreign marker"
            assert len(list(swapped[0].parent.iterdir())) == COUNT + 1
        if case in ("denied", "swap", "bad_read", "bad_close", "marker"):
            verify_report(root)
        if case == "single":
            assert events == ["auth", "sftp"]
        if case in ("single", "overlap"):
            assert not list((root / "dest").glob(".porter-*"))


async def main():
    failures = []
    for case in ("bad_close", "marker", "bad_read", "single", "swap", "denied", "slow", "slow_cleanup", "overlap"):
        try:
            await check(case)
            print(case, "passed")
        except Exception as exc:
            failures.append(exc)
            print(case, "failed", repr(exc))
    if failures:
        raise ExceptionGroup("upload regressions", failures)


if __name__ == "__main__":
    asyncio.run(main())
