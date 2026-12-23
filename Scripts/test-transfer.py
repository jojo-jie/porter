"""Run Swift -> helper -> system SSH -> temporary SFTP server, with no user keys."""
import asyncio
import os
from pathlib import Path
import sys
import asyncssh

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "experiments/rust-transfer"))
from bench import fixture


async def check_fault(helper, fault):
    entered = asyncio.Event()
    release = asyncio.Event()
    replaced = []

    class Service(asyncssh.SFTPServer):
        def close(self, obj):
            writing = obj.writable()
            path = Path(os.fsdecode(obj.name))
            result = super().close(obj)
            if writing and fault == "before":
                info = path.stat()
                path.rename(root / "original")
                path.write_bytes(b"x" * 4096)
                path.chmod(info.st_mode & 0o777)
                os.utime(path, ns=(info.st_atime_ns, info.st_mtime_ns))
                replaced.append(path)
            return result

        def link(self, old, new):
            result = super().link(old, new)
            if fault == "after":
                path = root / "dest" / os.fsdecode(old).lstrip("/")
                info = path.stat()
                path.rename(root / "original")
                path.write_bytes(source.read_bytes())
                path.chmod(0o644)
                os.utime(path, ns=(info.st_atime_ns, info.st_mtime_ns))
                replaced.append(path)
            return result

        async def remove(self, path):
            if fault == "cancel":
                entered.set()
                await release.wait()
            return super().remove(path)

    async with fixture(5, 1, Service) as (root, _):
        source = root / "local"
        source.write_bytes(os.urandom(4096))
        source.chmod(0o600)
        target = root / "dest/result"
        proc = await asyncio.create_subprocess_exec(
            helper, "upload", "8", "-F", root / "config", "-o", "BatchMode=yes", "-s", "--", "fixture", "sftp",
            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
        manifest = f"4096\t{os.fsencode(source).hex()}\t{b'/result'.hex()}\n".encode()
        job = asyncio.create_task(proc.communicate(manifest))
        try:
            if fault == "cancel":
                await asyncio.wait_for(entered.wait(), 6)
                proc.terminate()
            output, _ = await asyncio.wait_for(job, 6)
        finally:
            release.set()
            if proc.returncode is None:
                proc.kill()
                await proc.wait()
        if fault == "before":
            assert output.startswith(b"ERR 0 ") and not target.exists(), output
            assert replaced[0].read_bytes() == b"x" * 4096
        else:
            assert output.startswith(b"ACK 0\n") and target.read_bytes() == source.read_bytes(), output
            if fault == "after":
                assert b"WARN 0 " in output and replaced[0].exists()
            else:
                assert proc.returncode == 130
        print(fault, "passed")


async def check_mixed_cancel(helper):
    # One missing file fails while the other still has several SFTP round trips left.
    async with fixture(80, 2) as (root, _):
        (root / "dest/slow").write_bytes(os.urandom(65536))
        proc = await asyncio.create_subprocess_exec(
            helper, "download", "8", "-F", root / "config", "-o", "BatchMode=yes", "-s", "--", "fixture", "sftp",
            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
        try:
            for name in ("missing", "slow"):
                local = root / "downloads" / name
                proc.stdin.write(f"65536\t{os.fsencode(local).hex()}\t{('/' + name).encode().hex()}\n".encode())
            proc.stdin.close()
            first = await asyncio.wait_for(proc.stdout.readline(), 8)
            assert first.startswith(b"ERR 0 "), first
            proc.terminate()
            rest = await asyncio.wait_for(proc.stdout.read(), 5)
            assert await asyncio.wait_for(proc.wait(), 5) == 130
            assert rest == b"CANCEL 1\n", rest
            assert not list((root / "downloads").iterdir())
        finally:
            if proc.returncode is None:
                proc.kill()
                await proc.wait()
        print("mixed failure and cancellation passed")


async def main():
    helper = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else ROOT / "RustTransfer/target/release/porter-transfer"
    assert helper.is_file()
    linked = []
    reads = []

    class Service(asyncssh.SFTPServer):
        def link(self, old, new):
            result = super().link(old, new)
            linked.append(os.fsdecode(new))
            return result

        def fstat(self, obj):
            reads.append(Path(os.fsdecode(obj.name)).name)
            return super().fstat(obj)

    names = ["a b'中\"$(*?)[~]", "second", "large", "boundary"] + [f"small-{i}" for i in range(18)]
    sizes = [1, 32769, 4 * 1024 * 1024 + 17, 262144] + [4096] * 18
    # Cross the old cutoff and the four-file large-transfer window.
    names += [f"stream-{i}" for i in range(5)]
    sizes += [262145, 524288, 1048577, 1048576, 327681]
    async with fixture(5, len(names), Service, max_sessions=1) as (root, events):
        for name, size in zip(names, sizes):
            (root / name).write_bytes(os.urandom(size))
        (root / "names").write_text("\n".join(names))
        proc = await asyncio.create_subprocess_exec(
            "swift", "test", "--filter", "EngineIntegrationTests", cwd=ROOT,
            env=dict(os.environ, PORTER_ENGINE_FIXTURE=str(root), PORTER_ENGINE_HELPER=str(helper)))
        assert await asyncio.wait_for(proc.wait(), 90) == 0
        assert sorted(linked) == sorted("/" + name for name in names), linked
        assert set(names) <= set(reads), reads
        assert sorted(p.name for p in (root / "dest").iterdir()) == sorted(names + ["compat-0", "compat-fallback"])
        assert sorted(p.name for p in (root / "downloads").iterdir()) == sorted(names)
        print("Rust round trip, conflicts and cleanup passed", events)
    for fault in ("before", "after", "cancel"):
        await check_fault(helper, fault)
    await check_mixed_cancel(helper)


if __name__ == "__main__":
    asyncio.run(main())
