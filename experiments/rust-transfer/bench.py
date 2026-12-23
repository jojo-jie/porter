"""Run only against a disposable loopback SFTP server. CSV goes to stdout."""
import argparse
import asyncio
from contextlib import asynccontextmanager, nullcontext
import os
from pathlib import Path
import re
import subprocess
import tempfile
from unittest.mock import patch

import asyncssh
from asyncssh.sftp import SFTPServerHandler

HERE = Path(__file__).resolve().parent
RUST = HERE / "target/release/porter-transfer-bench"


@asynccontextmanager
async def fixture(delay, count, server_type=asyncssh.SFTPServer, native=False, max_sessions=None):
    original = SFTPServerHandler._get_next_handle

    def binary_handle(handler):
        return b"\xff\0\x80" + original(handler)

    handles = nullcontext() if native else patch.object(
        SFTPServerHandler, "_get_next_handle", binary_handle)
    with tempfile.TemporaryDirectory() as tmp, handles:
        root = Path(tmp).resolve()
        for k in ["host", "client"]:
            subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "",
                            "-f", root / k], check=True)
        (root / "known").write_text("fixture " + (root / "host.pub").read_text())
        async with serve(root, delay, count, server_type, max_sessions) as events:
            yield root, events


@asynccontextmanager
async def serve(root, delay, count, server_type, max_sessions):
    remote = root / "dest"
    downloads = root / "downloads"
    remote.mkdir()
    downloads.mkdir()
    key = asyncssh.read_public_key(root / "client.pub")
    events = []

    class Server(asyncssh.SSHServer):
        def public_key_auth_supported(self):
            return True

        def validate_public_key(self, user, presented):
            return presented == key

        def auth_completed(self):
            events.append("auth")

    def files(channel):
        events.append("sftp")
        return server_type(channel, chroot=str(remote))

    async with asyncssh.listen("127.0.0.1", 0, server_factory=Server, max_sessions=max_sessions,
                               server_host_keys=[root / "host"], sftp_factory=files) as server:
        async def proxy(reader, writer):
            upstream, target = await asyncio.open_connection("127.0.0.1", server.get_port())

            async def pump(src, dst):
                loop = asyncio.get_running_loop()
                try:
                    while data := await src.read(65536):
                        loop.call_later(delay / 2000, dst.write, data)
                finally:
                    loop.call_later(delay / 2000, dst.close)

            await asyncio.gather(pump(reader, target), pump(upstream, writer))

        async with await asyncio.start_server(proxy, "127.0.0.1", 0) as listener:
            port = listener.sockets[0].getsockname()[1]
            (root / "port").write_text(str(port))
            (root / "count").write_text(str(count))
            (root / "config").write_text(f"""Host fixture
  HostName 127.0.0.1
  HostKeyAlias fixture
  User fixture
  Port {port}
  IdentityFile "{root}/client"
  IdentitiesOnly yes
  IdentityAgent none
  UserKnownHostsFile "{root}/known"
  StrictHostKeyChecking yes
""")
            yield events


async def run(swift, delay, count, repeats, native, widths):
    if delay < 0 or not 1 <= count <= 4096 or repeats < 1:
        raise ValueError("expected RTT>=0, 1..4096 files, repeats>=1")
    async with fixture(delay, count, native=native) as (root, events):
        remote, downloads = root / "dest", root / "downloads"
        inputs = {f"item-{i}": os.urandom(4096) for i in range(count)}
        for name, data in inputs.items():
            (root / name).write_bytes(data)
        variants = (["swift"] if swift else []) + [f"rust{w}" for w in widths]
        for rep in range(repeats):
            for variant in variants:
                events.clear()
                cmd = (["swift", "test", "-c", "release", "--skip-build", "--filter", "measure"]
                       if variant == "swift" else
                       [RUST, variant[4:]])
                proc = await asyncio.create_subprocess_exec(
                    *cmd, cwd=swift if variant == "swift" else root,
                    env=dict(os.environ, PORTER_BENCH_ROOT=str(root)),
                    stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT)
                output = (await proc.communicate())[0].decode()
                times = re.findall(r"TIME(?:UP|DOWN) ([0-9.e+-]+)", output)
                if variant != "swift" and events != ["auth", "sftp", "sftp", "auth", "sftp"]:
                    raise RuntimeError((variant, events, output[-1500:]))
                if proc.returncode or len(times) != 2 or events.count("auth") != 2:
                    raise RuntimeError((events, output[-1500:]))
                for folder in (remote, downloads):
                    for name, data in inputs.items():
                        path = folder / name
                        if path.read_bytes() != data:
                            raise ValueError(path)
                        path.unlink()
                    if any(folder.iterdir()):
                        raise ValueError("unexpected leftovers")
                print(delay, count, rep+1, variant, *times, events.count("auth"),
                      events.count("sftp"), sep=",", flush=True)
            variants = variants[1:] + variants[:1]


async def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("swift", help="release test package directory or '-' for Rust only")
    parser.add_argument("cases", nargs="*", metavar="RTT_ms:files:rounds")
    parser.add_argument("--native", action="store_true", help="use unmodified AsyncSSH handles")
    parser.add_argument("--widths", nargs="+", type=int, choices=(4, 8, 16, 32),
                        default=[4, 8, 16, 32])
    args = parser.parse_args()
    swift = None if args.swift == "-" else Path(args.swift).resolve()
    print("rtt_ms,files,round,client,upload_s,download_s,auth,sftp", flush=True)
    for spec in args.cases or ["100:64:3", "0:256:3"]:
        await run(swift, *map(int, spec.split(":")), native=args.native, widths=args.widths)


if __name__ == "__main__":
    asyncio.run(main())
