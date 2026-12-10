"""Run the Swift suite against an independent, temporary loopback SFTP server."""

import asyncio
import os
from pathlib import Path
import sys
from tempfile import TemporaryDirectory

import asyncssh


async def run():
    with TemporaryDirectory(prefix="dimhop-sftp-") as directory:
        fixture = Path(directory)
        share = fixture / "files"
        share.mkdir()
        host = asyncssh.generate_private_key("ssh-ed25519")
        client = asyncssh.generate_private_key("ssh-ed25519")
        key = fixture / "client"
        key.write_bytes(client.export_private_key("openssh"))
        key.chmod(0o600)
        authorized = fixture / "authorized_keys"
        authorized.write_bytes(client.export_public_key())

        async with asyncssh.listen("127.0.0.1", 0, config=None, server_host_keys=[host],
                                   authorized_client_keys=str(authorized),
                                   sftp_factory=lambda chan: asyncssh.SFTPServer(chan, chroot=os.fsencode(share))) as server:
            port = server.get_port()
            hosts = fixture / "known_hosts"
            hosts.write_bytes(f"[127.0.0.1]:{port} ".encode() + host.export_public_key())
            env = dict(os.environ, DIMHOP_TEST_SFTP_ROOT=str(share), DIMHOP_TEST_SFTP_PORT=str(port),
                       DIMHOP_TEST_SFTP_USER="fixture", DIMHOP_TEST_SFTP_AUTH="key",
                       DIMHOP_TEST_SFTP_KEY=str(key), DIMHOP_TEST_SFTP_HOSTS=str(hosts))
            tests = await asyncio.create_subprocess_exec("./Scripts/test.sh", "--no-parallel", *sys.argv[1:], env=env)
            try:
                return await tests.wait()
            finally:
                if tests.returncode is None:
                    tests.terminate()
                    await tests.wait()


if __name__ == "__main__":
    sys.exit(asyncio.run(run()))
