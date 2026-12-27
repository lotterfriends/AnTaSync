"""Stores files in a vault of AnTaSync. Speaks the protocol of docs/PROTOCOL.md."""

import asyncio
import logging
import time
from collections import deque
from collections.abc import AsyncGenerator, AsyncIterator, Awaitable, Callable, Iterable
from dataclasses import dataclass, field
from json import loads
from typing import Any

import aiohttp

from .crypto import CHUNK_SIZE, SEAL_OVERHEAD, DecryptionError, VaultKeys

_LOGGER = logging.getLogger(__name__)

# How many chunks are on their way at once. Each takes 4 MiB of memory, or 8 while it is encrypted.
PARALLEL = 3
# Seconds before trying again. A backup should survive a restart of the server or of the router.
RETRY_DELAYS = (1, 5, 15, 30, 60)
TIMEOUT = aiohttp.ClientTimeout(total=600, sock_connect=15)
# What the server counts for each chunk, besides its content and its id in the metadata.
CHUNK_COST = SEAL_OVERHEAD + 150 + 62


class AnTaSyncError(Exception):
    """The server refused something, or answered with something unexpected."""

    def __init__(self, code: str) -> None:
        """Remember the code of the error."""
        super().__init__(code)
        self.code = code


class CannotConnect(AnTaSyncError):
    """The server cannot be reached right now."""


class Unauthorized(AnTaSyncError):
    """The server does not know this device, or not any more."""


class NotApproved(AnTaSyncError):
    """The operator has not let the vault in yet, or has locked it."""


class NoRoom(AnTaSyncError):
    """The storage limit or the disk of the server does not allow it."""


class CorruptData(AnTaSyncError):
    """What the server delivered is not what was stored."""


@dataclass(frozen=True)
class StoredFile:
    """The current version of a file."""

    file_id: str
    rev: int
    meta: dict[str, Any]

    @property
    def path(self) -> str:
        """Return the path in the vault."""
        return self.meta["path"]

    @property
    def deleted(self) -> bool:
        """Return whether the file is deleted."""
        return self.meta.get("deleted") is True


class Api:
    """The requests, without encryption."""

    def __init__(self, session: aiohttp.ClientSession, server: str, token: str | None = None) -> None:
        """Initialize."""
        self._session = session
        self._server = server
        self._token = token

    async def request(
        self,
        method: str,
        path: str,
        *,
        json: Any = None,
        data: bytes | None = None,
        token: str | None = None,
    ) -> bytes:
        """Send a request once."""
        headers = {}
        if auth := token or self._token:
            headers["Authorization"] = f"Bearer {auth}"
        if data is not None:
            headers["Content-Type"] = "application/octet-stream"
        try:
            async with self._session.request(
                method,
                f"{self._server}/v1{path}",
                json=json,
                data=data,
                headers=headers,
                timeout=TIMEOUT,
                # A redirect must not carry the token to another host.
                allow_redirects=False,
            ) as response:
                body = await response.read()
                if 200 <= response.status < 300:
                    return body
                raise await self._error(response)
        except TimeoutError as err:
            raise CannotConnect("timeout") from err
        except aiohttp.ClientError as err:
            raise CannotConnect(type(err).__name__) from err

    @staticmethod
    async def _error(response: aiohttp.ClientResponse) -> AnTaSyncError:
        try:
            code = str((await response.json(content_type=None))["error"])
        except (ValueError, KeyError, TypeError):
            code = f"http-{response.status}"
        if response.status == 401:
            return Unauthorized(code)
        if code == "not-approved":
            return NotApproved(code)
        if response.status == 507:
            return NoRoom(code)
        # Also what a proxy in front of the server says while it restarts.
        if response.status >= 500 or response.status == 429:
            return CannotConnect(code)
        return AnTaSyncError(code)

    async def json(self, method: str, path: str, **kwargs: Any) -> dict[str, Any]:
        """Send a request that is answered with an object."""
        body = await self.request(method, path, **kwargs)
        try:
            answer = loads(body)
        except ValueError as err:
            raise AnTaSyncError("not-antasync") from err
        if not isinstance(answer, dict):
            raise AnTaSyncError("not-antasync")
        return answer

    async def check_health(self) -> None:
        """Check that this is a server that speaks the same protocol."""
        health = await self.json("GET", "/health")
        if health.get("name") != "antasync" or health.get("protocol") != 1:
            raise AnTaSyncError("not-antasync")

    async def create_vault(self, code: str, keys: VaultKeys, device_id: str, name: str) -> str:
        """Create a vault with a setup token or an invitation. Returns the access token."""
        return await self._register("/vaults", {}, keys, device_id, name, token=code)

    async def join(self, invite: str, keys: VaultKeys, device_id: str, name: str) -> str:
        """Add this device to a vault. Returns the access token."""
        return await self._register("/join", {"invite": invite}, keys, device_id, name)

    async def _register(
        self,
        path: str,
        body: dict[str, str],
        keys: VaultKeys,
        device_id: str,
        name: str,
        token: str | None = None,
    ) -> str:
        body |= {
            "vaultId": keys.vault_id,
            "deviceId": device_id,
            "encName": keys.seal_device_name(device_id, name),
        }
        answer = await self.json("POST", path, json=body, token=token)
        if not isinstance(access := answer.get("token"), str):
            raise AnTaSyncError("not-antasync")
        return access

    async def remove_device(self, device_id: str) -> None:
        """Give up the access of this device."""
        await self.request("DELETE", f"/devices/{device_id}")


async def _retry[T](send: Callable[[], Awaitable[T]]) -> T:
    """Repeat a request that does no harm when it arrives twice, until the server can be reached."""
    for delay in RETRY_DELAYS:
        try:
            return await send()
        except CannotConnect as err:
            _LOGGER.debug("Trying again in %s s: %s", delay, err)
            await asyncio.sleep(delay)
    return await send()


async def _split(stream: AsyncIterator[bytes]) -> AsyncIterator[bytes]:
    """Cut a stream into chunks."""
    buffer = bytearray()
    async for part in stream:
        buffer += part
        while len(buffer) >= CHUNK_SIZE:
            yield bytes(memoryview(buffer)[:CHUNK_SIZE])
            del buffer[:CHUNK_SIZE]
    if buffer:
        yield bytes(buffer)


async def _batches(stream: AsyncIterator[bytes]) -> AsyncIterator[list[bytes]]:
    """Cut a stream into chunks, as many at a time as go on their way at once."""
    batch: list[bytes] = []
    async for chunk in _split(stream):
        batch.append(chunk)
        if len(batch) == PARALLEL:
            yield batch
            batch = []
    if batch:
        yield batch


@dataclass
class _Index:
    """What is known of the files in the vault. Starts again when the server has an older state than before."""

    cursor: int = 0
    epoch: str = ""
    files: dict[str, StoredFile] = field(default_factory=dict)


class Vault:
    """The files below one folder that carry a certain field in their metadata."""

    def __init__(self, api: Api, keys: VaultKeys, folder: str, marker: str, device_name: str) -> None:
        """Initialize."""
        self._api = api
        self._keys = keys
        self._folder = folder
        self._marker = marker
        self._device_name = device_name
        self._index = _Index()
        self._lock = asyncio.Lock()

    async def free(self) -> int | None:
        """Return how many bytes still fit, or None without a limit."""
        answer = await self._api.json("POST", "/chunks/missing", json={"ids": []})
        free = answer.get("free")
        return free if isinstance(free, int) else None

    async def files(self) -> list[StoredFile]:
        """List the files. Only asks for what has changed since the last time."""
        async with self._lock:
            try:
                await self._follow(self._index)
            except AnTaSyncError as err:
                if err.code != "rolled-back":
                    raise
                # A client that syncs has to ask the user now. Here nothing is compared with files on this side, so
                # showing what the server has is all there is to do.
                _LOGGER.warning("The server has an older state than before")
                self._index = _Index()
                await self._follow(self._index)
            return list(self._index.files.values())

    async def _follow(self, index: _Index) -> None:
        more = True
        while more:
            page = await self._api.json("GET", f"/changes?since={index.cursor}&epoch={index.epoch}")
            if page["head"] < index.cursor:
                raise AnTaSyncError("rolled-back")
            # A vault can have many files, and most of them are none of ours.
            opened = await asyncio.to_thread(self._open_changes, page["changes"])
            for file_id, file in opened.items():
                known = index.files.pop(file_id, None)
                if file is None:
                    continue
                if known and file.rev < known.rev:
                    raise CorruptData("outdated")
                index.files[file_id] = file
            index.cursor, index.epoch = page["cursor"], page["epoch"]
            more = page["more"]

    def _open_changes(self, changes: list[dict[str, Any]]) -> dict[str, StoredFile | None]:
        """Decrypt changes. None stands for a file that does not belong here (any more)."""
        opened: dict[str, StoredFile | None] = {}
        for change in changes:
            file_id = change["fileId"]
            opened[file_id] = None
            try:
                file = self._open_version(file_id, change)
            except CorruptData:
                _LOGGER.warning("Skipping a file with unreadable metadata: %s", file_id)
                continue
            if not file.deleted and self._marker in file.meta and file.path.startswith(f"{self._folder}/"):
                opened[file_id] = file
        return opened

    def _open_version(self, file_id: str, version: dict[str, Any]) -> StoredFile:
        try:
            meta = self._keys.open_meta(file_id, version["rev"], version["meta"])
        except DecryptionError as err:
            raise CorruptData("metadata") from err
        return StoredFile(file_id, version["rev"], meta)

    async def _current(self, file_id: str) -> StoredFile | None:
        try:
            version = await _retry(lambda: self._api.json("GET", f"/files/{file_id}"))
        except AnTaSyncError as err:
            if err.code == "not-found":
                return None
            raise
        return self._open_version(file_id, version)

    async def upload(
        self,
        names: list[str],
        open_stream: Callable[[], Awaitable[AsyncIterator[bytes]]],
        size: int,
        extra: Any,
        on_progress: Callable[[int], None],
        replaces: list[StoredFile],
    ) -> None:
        """Store a file under the first of the names that is not taken by another one than those it replaces."""
        await self._check_room(open_stream, size)
        try:
            await self._upload_once(names, await open_stream(), extra, on_progress, replaces)
        except AnTaSyncError as err:
            if err.code != "missing-chunks":
                raise
            # During a long upload, the server may remove chunks that no file uses yet. Only those are sent again.
            await self._upload_once(names, await open_stream(), extra, on_progress, replaces)

    async def _check_room(self, open_stream: Callable[[], Awaitable[AsyncIterator[bytes]]], size: int) -> None:
        """Find out before the upload if there is no room: unfinished ones take up room for a day."""
        free = await _retry(self.free)
        if free is None or size + (size // CHUNK_SIZE + 1) * CHUNK_COST <= free:
            return
        # An earlier attempt may have left chunks on the server, which are part of what is used.
        needed = 0
        async for batch in _batches(await open_stream()):
            by_id = await self._identify(batch)
            needed += sum(len(by_id[chunk_id]) + CHUNK_COST for chunk_id in await self._missing(by_id))
            if needed > free:
                raise NoRoom("quota-exceeded")

    async def _upload_once(
        self,
        names: list[str],
        stream: AsyncIterator[bytes],
        extra: Any,
        on_progress: Callable[[int], None],
        replaces: list[StoredFile],
    ) -> None:
        chunk_ids: list[str] = []
        uploaded = 0
        async for batch in _batches(stream):
            chunk_ids += await self._upload_chunks(batch)
            uploaded += sum(map(len, batch))
            on_progress(uploaded)

        meta = {
            "size": uploaded,
            "modified": int(time.time() * 1000),
            "chunks": chunk_ids,
            "device": self._device_name,
            self._marker: extra,
        }
        earlier = {file.file_id: file for file in replaces}
        for name in names:
            path = f"{self._folder}/{name}"
            file_id = self._keys.file_id(path)
            current = await self._current(file_id)
            if current is None or current.deleted or file_id in earlier:
                await self._commit(file_id, current.rev if current else 0, {"path": path, **meta})
                if earlier.pop(file_id, None):
                    await self._forget_history(file_id, path)
                for file in earlier.values():
                    await self.delete(file)
                return
        raise AnTaSyncError("name-taken")

    async def _identify(self, chunks: list[bytes]) -> dict[str, bytes]:
        ids = await asyncio.gather(*(asyncio.to_thread(self._keys.chunk_id, chunk) for chunk in chunks))
        return dict(zip(ids, chunks, strict=True))

    async def _missing(self, chunk_ids: Iterable[str]) -> list[str]:
        """Return which of the chunks the server does not have. It keeps the others for now."""
        body = {"ids": list(chunk_ids)}
        answer = await _retry(lambda: self._api.json("POST", "/chunks/missing", json=body))
        return [chunk_id for chunk_id in answer["missing"] if chunk_id in body["ids"]]

    async def _upload_chunks(self, chunks: list[bytes]) -> list[str]:
        """Upload what the server does not have yet. Returns the ids of all chunks."""
        by_id = await self._identify(chunks)

        async def upload(chunk_id: str) -> None:
            sealed = await asyncio.to_thread(self._keys.seal_chunk, chunk_id, by_id[chunk_id])
            await _retry(lambda: self._api.request("PUT", f"/chunks/{chunk_id}", data=sealed))

        tasks = [asyncio.create_task(upload(chunk_id)) for chunk_id in await self._missing(by_id)]
        try:
            await asyncio.gather(*tasks)
        finally:
            for task in tasks:
                task.cancel()
        # Equal chunks have the same id, but the file needs each of them.
        ids = {chunk: chunk_id for chunk_id, chunk in by_id.items()}
        return [ids[chunk] for chunk in chunks]

    async def _commit(self, file_id: str, base_rev: int, meta: dict[str, Any]) -> None:
        """Make a version the current one."""
        body = {
            "baseRev": base_rev,
            "meta": self._keys.seal_meta(file_id, base_rev + 1, meta),
            "chunks": meta["chunks"],
        }
        try:
            await _retry(lambda: self._api.json("PUT", f"/files/{file_id}", json=body))
        except AnTaSyncError as err:
            if err.code != "conflict":
                raise
            # The answer to an earlier attempt may have been lost.
            current = await self._current(file_id)
            if current is None or current.rev != base_rev + 1 or current.meta != meta:
                raise

    async def delete(self, file: StoredFile) -> None:
        """Delete a file for good, so that the room it took up is free again."""
        deletion = {
            "path": file.path,
            "size": 0,
            "modified": int(time.time() * 1000),
            "chunks": [],
            "device": self._device_name,
            "deleted": True,
        }
        await self._commit(file.file_id, file.rev, deletion)
        await self._forget_history(file.file_id, file.path)

    async def _forget_history(self, file_id: str, path: str) -> None:
        try:
            await _retry(lambda: self._api.request("DELETE", f"/files/{file_id}/history"))
        except AnTaSyncError as err:
            _LOGGER.warning("Old versions of %s take up room until the server removes them: %s", path, err)

    async def download(self, file: StoredFile) -> AsyncGenerator[bytes]:
        """Yield the content of a file."""

        async def fetch(chunk_id: str) -> bytes:
            sealed = await _retry(lambda: self._api.request("GET", f"/chunks/{chunk_id}"))
            try:
                return await asyncio.to_thread(self._keys.open_chunk, chunk_id, sealed)
            except DecryptionError as err:
                raise CorruptData("chunk") from err

        size = 0
        waiting = iter(file.meta["chunks"])
        tasks: deque[asyncio.Task[bytes]] = deque()
        try:
            while True:
                while len(tasks) < PARALLEL and (chunk_id := next(waiting, None)):
                    tasks.append(asyncio.create_task(fetch(chunk_id)))
                if not tasks:
                    break
                chunk = await tasks[0]
                tasks.popleft()
                size += len(chunk)
                yield chunk
        finally:
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
        if size != file.meta["size"]:
            raise CorruptData("size")
