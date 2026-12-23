"""Verify publication recovery and cleanup with one and two SFTP channels."""
import asyncio
import hashlib
import os
from pathlib import Path
import re
import signal
import time
import unittest

import asyncssh

from bench import fixture
from review_tests import client, finish

COUNT = 96
UNKNOWN = r"\?\d+:[a-f0-9]{64}:[0-7]{3}:\d+"


async def check(case, channels):
    linked = asyncio.Event()
    released = asyncio.Event()
    replaced = []
    writes = []

    class Service(asyncssh.SFTPServer):
        async def link(self, old, new):
            result = super().link(old, new)
            if case.startswith("late") and not linked.is_set():
                linked.set()
                try:
                    await asyncio.sleep(2.6)
                finally:
                    released.set()
            return result

        def write(self, obj, offset, data):
            if case == "no_tag":
                temp = Path(os.fsdecode(obj.name))
                if not replaced:
                    replaced.append((temp, temp.stat().st_ino))
                if temp == replaced[0][0]:
                    raise asyncssh.SFTPFailure("failed payload and tag")
            writes.append(data)
            return super().write(obj, offset, data)

        def fsetstat(self, obj, attrs):
            if case == "empty" and not replaced:
                temp = Path(os.fsdecode(obj.name))
                temp.rename(root / "original")
                temp.touch()
                replaced.append((temp, temp.stat().st_ino))
                raise asyncssh.SFTPFailure("injected metadata failure after replacement")
            return super().fsetstat(obj, attrs)

    async with fixture(10, COUNT, Service, max_sessions=channels) as (root, events):
        dest = root / "dest"
        pending = root / "pending-upload"
        sources = {f"item-{i}": os.urandom(4096) for i in range(COUNT)}
        for name, data in sources.items():
            (root / name).write_bytes(data)
        conflict = dest / "item-1"
        if case == "identical":
            conflict.write_bytes(sources[conflict.name])
            inode = conflict.stat().st_ino

        async with client(root) as first:
            if case.startswith("late"):
                await asyncio.wait_for(linked.wait(), 5)
                start = time.monotonic()
                first.send_signal(signal.SIGINT)
                await finish(first, False, 4)
                assert time.monotonic() - start < 2.6, "waited for the delayed reply"
                await asyncio.wait_for(released.wait(), 4)
                # Let already queued requests settle before comparing the ledger.
                await asyncio.sleep(0.5)
            else:
                await finish(first, False)

        assert events.count("sftp") == channels
        if case in ("empty", "no_tag"):
            (temp, inode), = replaced
            assert temp.exists() and temp.stat().st_ino == inode and temp.read_bytes() == b""
            assert temp.parent.name in (root / "cleanup-upload").read_text()
            assert len(pending.read_text().splitlines()) == 1
        if case == "identical":
            assert pending.read_text().splitlines() == ["1"]
            async with client(root, retry=True) as retry:
                await finish(retry, False)
            assert conflict.stat().st_ino == inode
            assert conflict.read_bytes() == sources[conflict.name]
            assert pending.read_text().splitlines() == ["1"]
            conflict.unlink()

        done = {p.name: p.stat().st_ino for p in dest.glob("item-*")}
        assert 0 < len(done) < COUNT
        if case.startswith("late"):
            rows = pending.read_text().splitlines()
            assert all(re.fullmatch(rf"(?:\d+|{UNKNOWN})", r) for r in rows)
            unknown = {f"item-{int(r[1:].split(':')[0])}" for r in rows if r.startswith("?")}
            unstarted = {f"item-{int(r)}" for r in rows if not r.startswith("?")}
            assert len(rows) == len(unknown | unstarted)
            assert done.keys() <= unknown
            assert done.keys().isdisjoint(unstarted)
            assert unknown | unstarted == sources.keys()
        if case == "late_changed":
            first_name, second_name, changed = sorted(done)[:3]
            original = (root / changed).stat()
            (root / changed).write_bytes(b"z" * 4096)
            foreign, alias = dest / first_name, dest / second_name
            foreign.unlink()
            foreign.write_bytes(b"x" * 4096)
            alias.unlink()
            # The symlink's referent deliberately matches the original contents.
            (dest / "other").write_bytes(sources[second_name])
            alias.symlink_to("other")
            async with client(root, retry=True) as retry:
                await finish(retry, False)
            assert foreign.read_bytes() == b"x" * 4096
            assert os.readlink(alias) == "other"
            assert (dest / "other").read_bytes() == sources[second_name]
            remaining = {f"item-{int(r.removeprefix('?').split(':')[0])}"
                         for r in pending.read_text().splitlines()}
            assert remaining == {first_name, second_name, changed}
            assert (dest / changed).read_bytes() == sources[changed]
            (root / changed).write_bytes(sources[changed])
            os.utime(root / changed, ns=(original.st_atime_ns, original.st_mtime_ns))
            foreign.unlink()
            alias.unlink()
            del done[first_name], done[second_name]
        writes.clear()
        async with client(root, retry=True) as retry:
            await finish(retry, True)
        assert not pending.exists()
        assert all(data not in writes for name, data in sources.items() if name in done)
        assert all((dest / name).stat().st_ino == inode for name, inode in done.items())
        assert all((dest / name).read_bytes() == data for name, data in sources.items())
        if case in ("empty", "no_tag"):
            assert temp.stat().st_ino == replaced[0][1] and temp.read_bytes() == b""


async def check_link_timing(case, channels):
    started = asyncio.Event()
    release = asyncio.Event()
    completed = asyncio.Event()
    inodes = []

    def create_conflict():
        target.write_bytes(source.read_bytes())
        target.chmod(0o600 if case == "same" else 0o644)
        stamp = source.stat().st_mtime_ns
        os.utime(target, ns=(stamp, stamp))
        inodes.append(target.stat().st_ino)

    class Service(asyncssh.SFTPServer):
        async def link(self, old, new):
            if started.is_set():
                return super().link(old, new)
            started.set()
            if case == "lost_conflict":
                create_conflict()
                try:
                    return super().link(old, new)
                finally:
                    await asyncio.wait_for(release.wait(), 6)
            if case == "race":
                await asyncio.wait_for(release.wait(), 8)
                result = super().link(old, new)
                inodes.append(target.stat().st_ino)
                completed.set()
                return result
            return super().link(old, new)

        async def lstat(self, path):
            if case == "race" and started.is_set() and path == b"/item-0" and not release.is_set():
                # The retry observes ENOENT, then the original LINK wins.
                try:
                    return super().lstat(path)
                finally:
                    release.set()
                    await asyncio.wait_for(completed.wait(), 3)
            return super().lstat(path)

    async with fixture(10, 1, Service, max_sessions=channels) as (root, events):
        source = root / "item-0"
        target = root / "dest/item-0"
        pending = root / "pending-upload"
        source.write_bytes(os.urandom(4096))
        source.chmod(0o600)
        existing = case in ("same", "different_mode")
        if existing:
            create_conflict()
        async with client(root) as first:
            if not existing:
                await asyncio.wait_for(started.wait(), 5)
                first.send_signal(signal.SIGINT)
            await finish(first, False, 4)
        assert events.count("sftp") == channels
        if existing:
            assert not started.is_set()
            assert pending.read_text() == "0\n"
        else:
            assert re.fullmatch(UNKNOWN, pending.read_text().strip())
        if case == "lost_conflict":
            release.set()
        async with client(root, retry=True) as retry:
            await finish(retry, case == "race")
        assert inodes == [target.stat().st_ino]
        assert target.read_bytes() == source.read_bytes()
        assert target.stat().st_mode & 0o777 == (0o600 if case in ("race", "same") else 0o644)
        if case != "race":
            assert pending.exists()
            target.unlink()
            async with client(root, retry=True) as retry:
                await finish(retry, True)
            assert target.read_bytes() == source.read_bytes()
            assert target.stat().st_mode & 0o777 == 0o600
        assert not pending.exists()


class PublicationTests(unittest.IsolatedAsyncioTestCase):
    async def test_retry_metadata(self):
        for channels in (1, 2):
            for case in ("mtime", "legacy"):
                with self.subTest(case=case, channels=channels):
                    async with fixture(0, 1, max_sessions=channels) as (root, events):
                        source = root / "item-0"
                        target = root / "dest/item-0"
                        pending = root / "pending-upload"
                        data = os.urandom(4096)
                        for path in (source, target):
                            path.write_bytes(data)
                            path.chmod(0o600)
                        stamp = int(source.stat().st_mtime)
                        os.utime(target, (stamp, stamp - int(case == "mtime")))
                        inode = target.stat().st_ino
                        suffix = "" if case == "legacy" else f":600:{stamp}"
                        row = f"?0:{hashlib.sha256(data).hexdigest()}{suffix}\n"
                        pending.write_text(row)
                        async with client(root, retry=True) as retry:
                            await finish(retry, False)
                        assert events.count("sftp") == channels
                        assert pending.read_text() == row
                        assert target.stat().st_ino == inode and target.read_bytes() == data
                        target.unlink()
                        async with client(root, retry=True) as retry:
                            await finish(retry, True)
                        assert target.read_bytes() == data and not pending.exists()

    async def test_link_timing(self):
        for case in ("same", "different_mode", "lost_conflict", "race"):
            for channels in (1, 2):
                with self.subTest(case=case, channels=channels):
                    await check_link_timing(case, channels)

    async def test_recovery(self):
        for case in ("empty", "no_tag", "late", "identical", "late_changed"):
            for channels in (1, 2):
                with self.subTest(case=case, channels=channels):
                    await check(case, channels)


if __name__ == "__main__":
    unittest.main()
