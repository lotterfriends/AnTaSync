"""Runs the integration in Home Assistant against a real server, so that both sides have to agree."""

import asyncio
import json
import os
import socket
from collections.abc import AsyncGenerator
from dataclasses import dataclass
from pathlib import Path

import aiohttp
import pytest
import pytest_socket

ROOT = Path(__file__).parents[2]
SETUP_TOKEN = "a-setup-token-only-for-tests"


@dataclass
class Server:
    """A running server."""

    url: str
    data: Path
    environment: dict[str, str]

    async def command(self, *arguments: str) -> str:
        """Run a command of the operator."""
        process = await asyncio.create_subprocess_exec(
            *NODE, *arguments, env=self.environment, stdout=asyncio.subprocess.PIPE
        )
        output, _ = await process.communicate()
        assert process.returncode == 0
        return output.decode()

    async def invite(self) -> str:
        """Create an invite for the only vault."""
        return (await self.command("invite")).split()[-1]

    async def pairing_code(self, master_key: bytes) -> str:
        """Create what the app would show."""
        from custom_components.antasync.crypto import encode_base64url

        code = {"s": self.url, "k": encode_base64url(master_key), "i": await self.invite()}
        return "antasync1:" + encode_base64url(json.dumps(code).encode())


NODE = [os.environ.get("NODE", "node"), str(ROOT / "server/src/main.ts")]


@pytest.fixture(autouse=True)
def _allow_custom_integrations(enable_custom_integrations: None) -> None:
    """Let Home Assistant find custom_components."""


@pytest.fixture
def server_environment() -> dict[str, str]:
    """Settings of the server. Tests can replace them."""
    return {}


@pytest.fixture
async def server(tmp_path: Path, server_environment: dict[str, str], socket_enabled: None) -> AsyncGenerator[Server]:
    """Start a server with an empty data folder."""
    pytest_socket.socket_allow_hosts(["127.0.0.1"])
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
    environment = {
        "PATH": os.environ["PATH"],
        "ANTASYNC_DATA": str(tmp_path / "server"),
        "ANTASYNC_SETUP_TOKEN": SETUP_TOKEN,
        "ANTASYNC_PORT": str(port),
        "ANTASYNC_HOST": "127.0.0.1",
        **server_environment,
    }
    url = f"http://127.0.0.1:{port}"
    process = await asyncio.create_subprocess_exec(*NODE, env=environment)
    try:
        async with aiohttp.ClientSession() as session:
            for _ in range(100):
                try:
                    async with session.get(f"{url}/v1/health"):
                        break
                except aiohttp.ClientError:
                    await asyncio.sleep(0.1)
            else:
                pytest.fail("The server does not start")
        yield Server(url, tmp_path / "server", environment)
    finally:
        process.terminate()
        await process.wait()
