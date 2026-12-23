"""Replace a staged file before or after LINK during 32 simultaneous uploads."""
import asyncio
import os
import signal
from pathlib import Path
import unittest

import asyncssh

from bench import fixture
from review_tests import client, finish, verify_report

COUNT = 32
STAMP = 1_700_000_000


async def check(phase, change, channels):
    replaced = []
    publications = []
    data = os.urandom(4096)
    foreign = bytes([data[0] ^ 1]) + data[1:] if change == "content" else data
    mode = 0o644 if change == "mode" else 0o600
    stamp = STAMP + 1 if change == "mtime" else STAMP

    def replace(path):
        path.rename(root / "original")
        path.write_bytes(foreign)
        path.chmod(mode)
        os.utime(path, (stamp, stamp))
        replaced.append((path, path.stat().st_ino))

    class Service(asyncssh.SFTPServer):
        def close(self, obj):
            candidate = obj.writable() and phase == "before" and not replaced
            if candidate:
                path = Path(os.fsdecode(obj.name))
            result = super().close(obj)
            if candidate and path.read_bytes() == data:
                replace(path)
            return result

        def link(self, old, new):
            publications.append(new)
            result = super().link(old, new)
            if phase == "after" and new == b"/item-0":
                replace(root / "dest" / os.fsdecode(old).lstrip("/"))
            return result

    async with fixture(5, COUNT, Service, max_sessions=channels) as (root, events):
        dest = root / "dest"
        target = dest / "item-0"
        pending = root / "pending-upload"
        for i in range(COUNT):
            source = root / f"item-{i}"
            source.write_bytes(data if i == 0 else os.urandom(4096))
            source.chmod(0o600)
            os.utime(source, (STAMP, STAMP))

        async with client(root) as first:
            await finish(first, False)
        assert events.count("sftp") == channels
        (path, inode), = replaced

        def verify_preserved():
            assert (root / "original").read_bytes() == data
            info = path.lstat()
            assert info.st_ino == inode and path.read_bytes() == foreign
            assert info.st_mode & 0o777 == mode and info.st_mtime == stamp
            verify_report(root)
            assert any(p.is_dir() for p in path.parent.glob(".owner-*"))

        verify_preserved()
        for i in range(1, COUNT):
            assert (dest / f"item-{i}").read_bytes() == (root / f"item-{i}").read_bytes()
        if phase == "before":
            assert not os.path.lexists(target) and b"/item-0" not in publications
            assert pending.read_text() == "0\n"
            async with client(root, retry=True) as retry:
                await finish(retry, True)
            verify_preserved()
        else:
            assert target.samefile(root / "original")
        assert not pending.exists()
        assert target.read_bytes() == data
        assert sorted(publications) == sorted(f"/item-{i}".encode() for i in range(COUNT))


async def check_interruption(case, channels):
    started = asyncio.Event()
    release = asyncio.Event()
    links = []

    class Service(asyncssh.SFTPServer):
        async def read(self, obj, offset, size):
            if case in ("read", "cancel") and not started.is_set():
                started.set()
                if case == "read":
                    raise asyncssh.SFTPFailure("prepublication read failed")
                await asyncio.wait_for(release.wait(), 5)
            return super().read(obj, offset, size)

        def close(self, obj):
            verifying = obj.readable() and not obj.writable()
            result = super().close(obj)
            if case == "close" and verifying and not started.is_set():
                started.set()
                raise asyncssh.SFTPFailure("prepublication close failed")
            return result

        def link(self, old, new):
            links.append(new)
            return super().link(old, new)

    async with fixture(10, 1, Service, max_sessions=channels) as (root, events):
        data = os.urandom(4096)
        (root / "item-0").write_bytes(data)
        target = root / "dest/item-0"
        pending = root / "pending-upload"
        async with client(root) as first:
            await asyncio.wait_for(started.wait(), 5)
            if case == "cancel":
                first.send_signal(signal.SIGINT)
                await asyncio.sleep(0.1)
                release.set()
            await finish(first, False)
        assert events.count("sftp") == channels
        assert not links and not target.exists() and pending.read_text() == "0\n"
        if case == "cancel":
            assert not list((root / "dest").iterdir())
        else:
            verify_report(root)
        async with client(root, retry=True) as retry:
            await finish(retry, True)
        assert links == [b"/item-0"] and target.read_bytes() == data and not pending.exists()


class StageTests(unittest.IsolatedAsyncioTestCase):
    async def test_interruption(self):
        for case in ("read", "close", "cancel"):
            for channels in (1, 2):
                with self.subTest(case=case, channels=channels):
                    await check_interruption(case, channels)

    async def test_replacement(self):
        for phase in ("before", "after"):
            for change in ("content", "mode", "mtime"):
                for channels in (1, 2):
                    with self.subTest(phase=phase, change=change, channels=channels):
                        await check(phase, change, channels)


if __name__ == "__main__":
    unittest.main()
