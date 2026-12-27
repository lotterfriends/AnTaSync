"""Setting up the integration, and storing backups."""

import json
import os
import re
from collections.abc import AsyncIterator
from typing import Any
from unittest.mock import patch

import pytest
from conftest import ROOT, SETUP_TOKEN, Server
from homeassistant.components.backup import DOMAIN as BACKUP_DOMAIN
from homeassistant.components.backup import (
    AgentBackup,
    BackupAgent,
    BackupAgentError,
    BackupNotFound,
    async_get_manager,
)
from homeassistant.config_entries import SOURCE_REAUTH, ConfigEntryState
from homeassistant.core import HomeAssistant
from homeassistant.data_entry_flow import FlowResultType
from homeassistant.helpers.aiohttp_client import async_get_clientsession
from homeassistant.setup import async_setup_component
from pytest_homeassistant_custom_component.common import MockConfigEntry
from pytest_homeassistant_custom_component.typing import (
    ClientSessionGenerator,
    WebSocketGenerator,
)

from custom_components.antasync import METADATA_FIELD
from custom_components.antasync import client as antasync_client
from custom_components.antasync.client import Api, StoredFile, Vault
from custom_components.antasync.const import DOMAIN
from custom_components.antasync.crypto import (
    CHUNK_SIZE,
    VaultKeys,
    decode_base64url,
    decode_recovery_key,
)


async def start(hass: HomeAssistant, step: str) -> str:
    """Open the setup and choose a way."""
    flow = await hass.config_entries.flow.async_init(DOMAIN, context={"source": "user"})
    assert flow["type"] is FlowResultType.MENU
    flow = await hass.config_entries.flow.async_configure(flow["flow_id"], {"next_step_id": step})
    assert flow["type"] is FlowResultType.FORM
    assert flow["step_id"] == step
    return flow["flow_id"]


async def connect(hass: HomeAssistant, server: Server) -> MockConfigEntry:
    """Create a vault for backups. Returns the entry."""
    configure = hass.config_entries.flow.async_configure
    flow_id = await start(hass, "create")
    form = await configure(flow_id, {"server": server.url, "setup_token": SETUP_TOKEN})
    assert form["step_id"] == "recovery_key"
    recovery_key = form["description_placeholders"]["recovery_key"]
    assert (await configure(flow_id, {"saved": False}))["errors"] == {"saved": "not_saved"}
    result = await configure(flow_id, {"saved": True})
    assert result["type"] is FlowResultType.CREATE_ENTRY
    await hass.async_block_till_done()
    entry = result["result"]
    assert decode_base64url(entry.data["master_key"]) == decode_recovery_key(recovery_key)
    assert entry.state is ConfigEntryState.LOADED
    return entry


@pytest.fixture
async def entry(hass: HomeAssistant, server: Server) -> MockConfigEntry:
    """Connect Home Assistant with a new vault."""
    assert await async_setup_component(hass, BACKUP_DOMAIN, {})
    return await connect(hass, server)


@pytest.fixture
def agent(hass: HomeAssistant, entry: MockConfigEntry) -> BackupAgent:
    """Return the agent, as the backup manager knows it."""
    return agent_of(hass, entry)


def agent_of(hass: HomeAssistant, entry: MockConfigEntry) -> BackupAgent:
    """Return the current agent of an entry."""
    return async_get_manager(hass).backup_agents[f"{DOMAIN}.{entry.unique_id}"]


def backup_of(content: bytes, backup_id: str = "abc123", name: str = "Test") -> AgentBackup:
    """Describe a backup."""
    return AgentBackup(
        addons=[],
        backup_id=backup_id,
        date="2026-12-27T05:00:00.000000+01:00",
        database_included=True,
        extra_metadata={"instance_id": "x"},
        folders=[],
        homeassistant_included=True,
        homeassistant_version="2026.12.3",
        name=name,
        protected=True,
        size=len(content),
    )


async def upload(agent: BackupAgent, content: bytes, backup: AgentBackup | None = None) -> list[int]:
    """Upload a backup. Returns the progress that was reported."""
    progress: list[int] = []

    async def stream() -> AsyncIterator[bytes]:
        for start in range(0, len(content), 1_000_000):
            yield content[start : start + 1_000_000]

    async def open_stream() -> AsyncIterator[bytes]:
        return stream()

    def on_progress(*, bytes_uploaded: int, **kwargs: Any) -> None:
        progress.append(bytes_uploaded)

    await agent.async_upload_backup(
        open_stream=open_stream,
        backup=backup or backup_of(content),
        on_progress=on_progress,
    )
    return progress


async def download(agent: BackupAgent, backup_id: str = "abc123") -> bytes:
    """Download a backup."""
    return b"".join([part async for part in await agent.async_download_backup(backup_id)])


@pytest.mark.parametrize("size", [0, 1, CHUNK_SIZE, 4 * CHUNK_SIZE + 5], ids=["empty", "small", "one", "many"])
async def test_round_trip(agent: BackupAgent, server: Server, size: int) -> None:
    """What was uploaded comes back, and the server cannot read it."""
    content = os.urandom(size)
    progress = await upload(agent, content)
    assert progress[-1:] == ([size] if size else [])
    assert await agent.async_list_backups() == [backup_of(content)]
    assert await agent.async_get_backup("abc123") == backup_of(content)
    assert await download(agent) == content
    stored = b"".join(p.read_bytes() for p in server.data.rglob("*") if p.is_file())
    assert b"abc123" not in stored
    if size > 16:
        assert content[:16] not in stored


async def test_delete_frees_the_room(agent: BackupAgent, entry: MockConfigEntry) -> None:
    """A deleted backup does not wait for the retention time of old versions."""
    vault: Vault = entry.runtime_data
    before = await vault.free()
    await upload(agent, os.urandom(1_000_000))
    assert before - await vault.free() > 1_000_000
    await agent.async_delete_backup("abc123")
    assert before - await vault.free() < 2_000
    assert await agent.async_list_backups() == []
    for method in (
        agent.async_get_backup,
        agent.async_download_backup,
        agent.async_delete_backup,
    ):
        with pytest.raises(BackupNotFound):
            await method("abc123")
    # The same name again, on top of the deletion.
    await upload(agent, b"again")
    assert await download(agent) == b"again"


async def test_same_name_twice(agent: BackupAgent) -> None:
    """Two backups with the same name and time do not overwrite each other."""
    for backup_id in ("one", "two"):
        await upload(agent, backup_id.encode(), backup_of(b"xxx", backup_id, "a/b:c" * 60))
    assert await download(agent, "one") == b"one"
    assert await download(agent, "two") == b"two"


async def test_same_backup_twice(agent: BackupAgent, entry: MockConfigEntry) -> None:
    """Uploading a backup again replaces it, wherever it is."""
    vault: Vault = entry.runtime_data
    before = await vault.free()
    await upload(agent, b"other", backup_of(b"other", "other"))
    for content in (b"first", b"second", b"third"):
        await upload(agent, content, backup_of(content))
        assert await download(agent) == content
        assert len(await vault.files()) == 2
    await agent.async_delete_backup("other")
    await upload(agent, b"fourth", backup_of(b"fourth"))
    assert [file.path for file in await vault.files()] == ["Home Assistant/Test_2026-12-27_05.00_00000000.tar"]
    await agent.async_delete_backup("abc123")
    assert await agent.async_list_backups() == []
    assert before - await vault.free() < 5_000


async def test_repeated_content(agent: BackupAgent) -> None:
    """Equal chunks are stored once, and still come back in their places."""
    content = bytes(CHUNK_SIZE) * 2 + b"end"
    await upload(agent, content)
    assert await download(agent) == content


async def test_server_removes_chunks(agent: BackupAgent) -> None:
    """Chunks that the server removed during a long upload are sent again."""
    real, put = Api.request, []

    async def forgetful(self: Api, method: str, path: str, **kwargs: Any) -> bytes:
        if path.startswith("/chunks/") and method == "PUT":
            put.append(path)
            if len(put) == 1:
                return b""
        return await real(self, method, path, **kwargs)

    content = os.urandom(2 * CHUNK_SIZE)
    with patch.object(Api, "request", forgetful):
        await upload(agent, content)
    assert len(put) == 3
    assert await download(agent) == content


@pytest.mark.parametrize("server_environment", [{"ANTASYNC_QUOTA_GB": "0.015"}])
async def test_second_attempt_fits(agent: BackupAgent) -> None:
    """What an interrupted upload left on the server does not stand in the way of the next one."""
    content = os.urandom(3 * CHUNK_SIZE)
    commit = patch.object(Vault, "_commit", side_effect=antasync_client.CannotConnect("x"))
    with commit, pytest.raises(BackupAgentError):
        await upload(agent, content)
    await upload(agent, content)
    assert await download(agent) == content


@pytest.mark.parametrize("server_environment", [{"ANTASYNC_QUOTA_GB": "0.01"}])
async def test_no_room(agent: BackupAgent, entry: MockConfigEntry) -> None:
    """A backup that does not fit is refused before anything is uploaded."""
    free = await entry.runtime_data.free()
    with pytest.raises(BackupAgentError) as error:
        await upload(agent, os.urandom(11_000_000))
    assert error.value.translation_key == "no_room"
    assert await entry.runtime_data.free() == free


async def test_connection_is_lost(agent: BackupAgent) -> None:
    """Short outages do not matter, longer ones are reported."""
    real = Api.request
    calls: dict[str, int] = {}

    async def flaky(self: Api, method: str, path: str, **kwargs: Any) -> bytes:
        # Each request fails once, after it has arrived: only the answer is lost.
        answer = await real(self, method, path, **kwargs)
        key = f"{method} {path}"
        calls[key] = calls.get(key, 0) + 1
        if calls[key] == 1 and not path.startswith("/changes"):
            raise antasync_client.CannotConnect("test")
        return answer

    content = os.urandom(CHUNK_SIZE + 1)
    with (
        patch.object(antasync_client, "RETRY_DELAYS", (0,)),
        patch.object(Api, "request", flaky),
    ):
        await upload(agent, content)
        assert await download(agent) == content
        await agent.async_delete_backup("abc123")
        assert await agent.async_list_backups() == []

    with (
        patch.object(antasync_client, "RETRY_DELAYS", (0,)),
        patch.object(Api, "request", side_effect=antasync_client.CannotConnect("x")),
        pytest.raises(BackupAgentError) as error,
    ):
        await upload(agent, content)
    assert error.value.translation_key == "cannot_connect"


async def test_other_files_are_left_alone(
    hass: HomeAssistant, agent: BackupAgent, entry: MockConfigEntry, server: Server
) -> None:
    """Only files that are backups and in the folder count, also when another device changes them."""
    await upload(agent, b"backup")
    vault: Vault = entry.runtime_data
    file = (await vault.files())[0]
    keys = VaultKeys(decode_base64url(entry.data["master_key"]))
    api = Api(async_get_clientsession(hass), server.url, entry.data["token"])

    async def put(path: str, rev: int, meta: dict[str, Any]) -> None:
        file_id = keys.file_id(path)
        body = {
            "baseRev": rev,
            "meta": keys.seal_meta(file_id, rev + 1, {**meta, "path": path}),
            "chunks": meta["chunks"],
        }
        await api.json("PUT", f"/files/{file_id}", json=body)

    plain = {k: v for k, v in file.meta.items() if k != METADATA_FIELD}
    await put("Home Assistant/letter.txt", 0, plain)
    await put("Home Assistant/broken.tar", 0, {**plain, METADATA_FIELD: {"name": 1}})
    await put("Elsewhere/copy.tar", 0, file.meta)
    assert len(await agent.async_list_backups()) == 1

    # Moved by a client that takes the metadata along. The apps do not.
    await put("Home Assistant/renamed.tar", 0, file.meta)
    await put(file.path, file.rev, {**plain, "deleted": True, "chunks": [], "size": 0})
    assert await agent.async_list_backups() == [backup_of(b"backup")]
    assert await download(agent) == b"backup"
    await agent.async_delete_backup("abc123")
    assert await agent.async_list_backups() == []


async def test_damaged_chunk(agent: BackupAgent, server: Server) -> None:
    """Damage is noticed."""
    await upload(agent, b"backup")
    chunks = [p for p in (server.data / "chunks").rglob("*") if p.is_file()]
    assert len(chunks) == 1
    chunks[0].write_bytes(bytes(chunks[0].stat().st_size))
    with pytest.raises(BackupAgentError) as error:
        await download(agent)
    assert error.value.translation_key == "corrupt_data"


async def test_server_was_restored(agent: BackupAgent, entry: MockConfigEntry) -> None:
    """After the server went back in time, the list starts again."""
    await upload(agent, b"backup")
    vault: Vault = entry.runtime_data
    await vault.files()
    vault._index.cursor = 1000
    vault._index.files["x"] = StoredFile("x", 1, {})
    assert await agent.async_list_backups() == [backup_of(b"backup")]


async def test_home_assistant_api(
    hass: HomeAssistant,
    entry: MockConfigEntry,
    hass_client: ClientSessionGenerator,
    hass_ws_client: WebSocketGenerator,
) -> None:
    """The way of the frontend: locations, upload and download."""
    ws = await hass_ws_client(hass)
    await ws.send_json_auto_id({"type": "backup/agents/info"})
    agents = (await ws.receive_json())["result"]["agents"]
    agent_id = f"{DOMAIN}.{entry.unique_id}"
    assert {"agent_id": agent_id, "name": "127.0.0.1"} in agents

    await hass.config_entries.async_unload(entry.entry_id)
    await hass.async_block_till_done()
    await ws.send_json_auto_id({"type": "backup/agents/info"})
    assert len((await ws.receive_json())["result"]["agents"]) == len(agents) - 1


async def test_removed_device(hass: HomeAssistant, agent: BackupAgent, entry: MockConfigEntry, server: Server) -> None:
    """After the device was removed, a new invite is enough to go on."""
    await upload(agent, b"backup")
    api = Api(async_get_clientsession(hass), server.url, entry.data["token"])
    await api.remove_device(entry.data["device_id"])
    with pytest.raises(BackupAgentError) as error:
        await agent.async_list_backups()
    assert error.value.translation_key == "unauthorized"
    await hass.async_block_till_done()

    [flow] = hass.config_entries.flow.async_progress()
    assert flow["context"]["source"] == SOURCE_REAUTH
    configure = hass.config_entries.flow.async_configure
    other = await server.pairing_code(bytes(32))
    for code, error_key in (
        ("nonsense", "invalid_invite"),
        ("antasync1:x", "invalid_code"),
        (other, "other_vault"),
    ):
        form = await configure(flow["flow_id"], {"code": code})
        assert error_key in form["errors"].values()
    result = await configure(flow["flow_id"], {"code": await server.invite()})
    assert result["reason"] == "reauth_successful"
    await hass.async_block_till_done()
    assert await download(agent_of(hass, entry)) == b"backup"


@pytest.mark.parametrize("way", ["recover", "pair"])
async def test_new_installation(
    hass: HomeAssistant,
    agent: BackupAgent,
    entry: MockConfigEntry,
    server: Server,
    way: str,
) -> None:
    """The backups are there again after Home Assistant was lost."""
    await upload(agent, b"backup")
    keys = VaultKeys(decode_base64url(entry.data["master_key"]))
    configure = hass.config_entries.flow.async_configure

    def answers(invite: str, code: str) -> dict[str, str]:
        if way == "pair":
            return {"code": code, "folder": "Home Assistant"}
        return {
            "server": server.url,
            "recovery_key": keys.recovery_key(),
            "invite": invite,
            "folder": "Home Assistant",
        }

    # Still connected.
    flow_id = await start(hass, way)
    result = await configure(flow_id, answers("x", await server.pairing_code(keys.master_key)))
    assert result["reason"] == "already_configured"

    # Without the entry, but the device is gone from the vault, too: only its own access was given up.
    await hass.config_entries.async_remove(entry.entry_id)
    await hass.async_block_till_done()
    flow_id = await start(hass, way)
    bad = answers("x", await server.pairing_code(keys.master_key)) | {"folder": "a/../b"}
    assert (await configure(flow_id, bad))["errors"] == {"folder": "invalid_folder"}
    good = answers(await server.invite(), await server.pairing_code(keys.master_key))
    result = await configure(flow_id, good)
    assert result["type"] is FlowResultType.CREATE_ENTRY
    await hass.async_block_till_done()
    assert await download(agent_of(hass, result["result"])) == b"backup"


async def test_setup_errors(hass: HomeAssistant, server: Server) -> None:
    """Everything that is entered wrongly can be corrected."""
    configure = hass.config_entries.flow.async_configure
    flow_id = await start(hass, "create")
    for server_url, token, errors in (
        ("nonsense", "x", {"server": "invalid_server"}),
        (server.url, "", {"setup_token": "invalid_token"}),
        ("http://127.0.0.1:1", "x", {"base": "cannot_connect"}),
        (f"{server.url}/x", "x", {"base": "not_antasync"}),
        ("http://sync.example", "x", {"base": "plain_http"}),
    ):
        form = await configure(flow_id, {"server": server_url, "setup_token": token})
        assert form["errors"] == errors
    assert "allow_http" in form["data_schema"].schema

    # Whether the token is right only shows when the vault is created.
    await configure(flow_id, {"server": server.url, "setup_token": "wrong", "allow_http": False})
    form = await configure(flow_id, {"saved": True})
    assert form["step_id"] == "create"
    assert form["errors"] == {"base": "invalid_token"}


async def test_answer_is_lost(hass: HomeAssistant, server: Server) -> None:
    """When the vault was created without Home Assistant noticing, the user learns how to go on."""
    configure = hass.config_entries.flow.async_configure
    flow_id = await start(hass, "create")
    await configure(flow_id, {"server": server.url, "setup_token": SETUP_TOKEN})
    real = Api.create_vault

    async def lossy(self: Api, *arguments: Any) -> str:
        await real(self, *arguments)
        raise antasync_client.CannotConnect("test")

    with patch.object(Api, "create_vault", lossy):
        form = await configure(flow_id, {"saved": True})
    assert form["errors"] == {"base": "cannot_connect"}
    form = await configure(flow_id, {"saved": True})
    assert form["errors"] == {"base": "vault_exists"}


@pytest.mark.parametrize("server_environment", [{"ANTASYNC_ADMIN_PASSWORD": "x" * 20}])
async def test_not_approved(hass: HomeAssistant, server: Server) -> None:
    """With an admin page, the operator has to let a vault in that was created with the setup token."""
    assert await async_setup_component(hass, BACKUP_DOMAIN, {})
    configure = hass.config_entries.flow.async_configure
    flow_id = await start(hass, "create")
    await configure(flow_id, {"server": server.url, "setup_token": SETUP_TOKEN})
    result = await configure(flow_id, {"saved": True})
    await hass.async_block_till_done()
    entry = result["result"]
    assert entry.state is ConfigEntryState.SETUP_RETRY
    assert entry.error_reason_translation_key == "not_approved"


def test_translations() -> None:
    """Both languages have the same texts and placeholders."""

    def flat(node: Any, path: str = "") -> dict[str, list[str]]:
        if isinstance(node, str):
            return {path: sorted(re.findall(r"{\w+}", node))}
        return {k: v for name, sub in node.items() for k, v in flat(sub, f"{path}/{name}").items()}

    folder = ROOT / "custom_components/antasync/translations"
    english, german = (flat(json.loads((folder / f"{language}.json").read_text())) for language in ("en", "de"))
    assert english == german
