"""Run real SIGINT, conflict and transient-error checks on the Rust release binary."""
import asyncio
import os
import signal

import asyncssh

from bench import RUST, fixture


async def run_client(root, direction, *, width, retry=False, cancel_when=None):
    args = [RUST, str(width), direction]
    if retry:
        args.append("--retry")
    proc = await asyncio.create_subprocess_exec(
        *args, cwd=root, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT)
    try:
        async with asyncio.timeout(20):
            if cancel_when:
                while not cancel_when() and proc.returncode is None:
                    await asyncio.sleep(0.002)
                proc.send_signal(signal.SIGINT)
            output = (await proc.communicate())[0].decode()
    finally:
        if proc.returncode is None:
            proc.kill()
            await proc.wait()
    if (proc.returncode == 0) != retry or proc.returncode < 0:
        raise RuntimeError((direction, retry, proc.returncode, output))


async def check(direction, case, width=4):
    count = max(24, width * 3)
    attempts = 0
    upload = direction == "upload"

    class InjectError(asyncssh.SFTPServer):
        def link(self, oldpath, newpath):
            if case == "unsupported":
                raise asyncssh.SFTPOpUnsupported("hard links unavailable")
            if case == "late" and newpath == b"/item-1":
                conflict.write_bytes(b"untouched")
            return super().link(oldpath, newpath)

        def write(self, file_obj, offset, data):
            nonlocal attempts
            attempts += 1
            if case == "error" and upload and attempts == 2:
                raise asyncssh.SFTPFailure("one-time upload failure")
            return super().write(file_obj, offset, data)

        def read(self, file_obj, offset, size):
            nonlocal attempts
            attempts += 1
            if case == "late" and not upload and os.path.basename(os.fsdecode(file_obj.name)) == "item-1":
                conflict.write_bytes(b"untouched")
            if case == "error" and not upload and attempts == 2:
                raise asyncssh.SFTPFailure("one-time download failure")
            return super().read(file_obj, offset, size)

    async with fixture(25 if case == "cancel" else 0, count, InjectError) as (root, _):
        src = root if upload else root / "dest"
        dst = root / "dest" if upload else root / "downloads"
        inputs = {i: os.urandom(4096) for i in range(count)}
        for i, data in inputs.items():
            (src / f"item-{i}").write_bytes(data)
        conflict = dst / "item-1"
        if case == "conflict":
            conflict.write_bytes(b"untouched")
        if case == "link":
            conflict.symlink_to("missing-target")

        def second_wave():
            return attempts > width and len(list(dst.glob("item-*"))) >= width

        await run_client(root, direction, width=width, cancel_when=second_wave if case == "cancel" else None)
        pending = root / f"pending-{direction}"
        indices = [int(n) for n in pending.read_text().splitlines()]
        if case in ("conflict", "late"):
            assert conflict.read_bytes() == b"untouched"
            assert indices == [1]
            conflict.unlink()
        if case == "link":
            assert indices == [1]
            assert os.readlink(conflict) == "missing-target"
            conflict.unlink()
        if case == "unsupported":
            assert indices == list(range(count))
        if case == "error":
            assert len(indices) == 1
        if case == "cancel":
            assert 0 < len(indices) < count
        completed = inputs.keys() - set(indices)
        assert sorted(indices) == sorted(inputs.keys() - completed)
        assert {p.name for p in dst.iterdir()} == {f"item-{i}" for i in completed}
        for i in completed:
            assert (dst / f"item-{i}").read_bytes() == inputs[i]
            # Any retry of a completed item should fail, even if it skipped publication.
            (src / f"item-{i}").unlink()

        case_name, case = case, "retry"
        await run_client(root, direction, width=width, retry=True)
        assert not pending.exists()
        assert {p.name for p in dst.iterdir()} == {f"item-{i}" for i in inputs}
        for i, data in inputs.items():
            assert (dst / f"item-{i}").read_bytes() == data
        print(direction, case_name, "passed; retried", len(indices), "of", count)


async def main():
    for direction in ["upload", "download"]:
        for case in ["conflict", "late", "link", "error", "cancel"]:
            await check(direction, case)
        await check(direction, "cancel", width=32)
    await check("upload", "unsupported")


if __name__ == "__main__":
    asyncio.run(main())
