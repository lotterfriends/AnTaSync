"""Runs the example of the API documentation against a real server, and compares it with the client of the integration."""

import asyncio
import json
import os
import sys
from pathlib import Path
from typing import Any

import aiohttp
from conftest import ROOT, SETUP_TOKEN, Server
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.hashes import SHA256
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

from custom_components.antasync.crypto import VaultKeys, encode_base64url, new_device_id

EXAMPLE = ROOT / "server/site/docs/example.py"


async def test_example(server: Server, tmp_path: Path) -> None:
    """Upload, list, download and delete a file with a key that may write, and only read with one that may not."""
    keys = VaultKeys.generate()

    async def post(path: str, token: str, body: dict[str, Any]) -> str:
        device_id = new_device_id()
        body |= {"deviceId": device_id, "encName": keys.seal_device_name(device_id, "Test")}
        headers = {"Authorization": f"Bearer {token}"}
        async with aiohttp.ClientSession() as session, session.post(f"{server.url}/v1{path}", json=body, headers=headers) as response:
            assert response.status == 201
            return (await response.json())["token"]

    device = await post("/vaults", SETUP_TOKEN, {"vaultId": keys.vault_id})
    writer = await post("/keys", device, {"access": "write", "expiresAt": None})
    reader = await post("/keys", device, {"access": "read", "expiresAt": None})

    async def run(key: str, *arguments: str) -> tuple[int | None, str]:
        environment = {
            "PATH": os.environ["PATH"],
            "ANTASYNC_SERVER": server.url,
            "ANTASYNC_KEY": key,
            "ANTASYNC_RECOVERY_KEY": keys.recovery_key(),
        }
        process = await asyncio.create_subprocess_exec(
            sys.executable, str(EXAMPLE), *arguments, env=environment, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT
        )
        output, _ = await process.communicate()
        return process.returncode, output.decode()

    source, target = tmp_path / "source", tmp_path / "target"
    source.write_bytes(os.urandom(5_000_000))
    assert await run(writer, "put", str(source), "Fotos/Grüße.jpg") == (0, "")
    assert await run(reader, "ls", "Fotos") == (0, "     5000000  Fotos/Grüße.jpg\n")
    assert await run(reader, "get", "Fotos/Grüße.jpg", str(target)) == (0, "")
    assert target.read_bytes() == source.read_bytes()

    # What it wrote is what the other clients expect.
    file_id = keys.file_id("Fotos/Grüße.jpg")
    async with (
        aiohttp.ClientSession() as session,
        session.get(f"{server.url}/v1/files/{file_id}", headers={"Authorization": f"Bearer {device}"}) as response,
    ):
        version = await response.json()
    meta = keys.open_meta(file_id, version["rev"], version["meta"])
    assert (meta["size"], len(meta["chunks"]), meta["device"]) == (5_000_000, 2, "API")

    # A download that fails leaves alone what was there.
    next((server.data / "chunks" / keys.vault_id).rglob(meta["chunks"][1])).unlink()
    code, _ = await run(reader, "get", "Fotos/Grüße.jpg", str(target))
    assert code == 1
    assert target.read_bytes() == source.read_bytes()
    assert sorted(path.name for path in tmp_path.iterdir()) == ["server", "source", "target"]

    code, output = await run(reader, "rm", "Fotos/Grüße.jpg")
    assert code == 1
    assert "not-allowed" in output
    assert await run(writer, "rm", "Fotos/Grüße.jpg") == (0, "")
    assert await run(reader, "ls") == (0, "")

    # A file in a shared folder has other keys. In the vault it would only be in the way.
    folder_id = new_device_id()
    folder_key = HKDF(SHA256(), 32, b"antasync/v1", b"folder").derive(keys.master_key)
    nonce, place = os.urandom(12), json.dumps({"me": "Anna", "key": "eA", "path": "Holidays/Rome"}).encode()
    sealed = nonce + AESGCM(folder_key).encrypt(nonce, place, f"antasync/v1/folder\0{folder_id}".encode())
    folder = {"folderId": folder_id, "memberId": new_device_id(), "sealed": encode_base64url(sealed), "encName": "eA"}
    async with (
        aiohttp.ClientSession() as session,
        session.post(f"{server.url}/v1/folders", json=folder, headers={"Authorization": f"Bearer {device}"}) as response,
    ):
        assert response.status == 201
    code, output = await run(writer, "put", str(source), "Holidays/Rome/a.jpg")
    assert code == 1
    assert "shared folder" in output
    assert await run(writer, "put", str(source), "Holidays/Romeo.jpg") == (0, "")
