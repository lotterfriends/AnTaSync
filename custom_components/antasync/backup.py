"""Offers AnTaSync as a location for backups."""

import logging
import re
from collections.abc import AsyncGenerator, AsyncIterator, Callable, Coroutine
from contextlib import aclosing
from functools import wraps
from typing import Any, Concatenate, override

from homeassistant.components.backup import (
    AgentBackup,
    BackupAgent,
    BackupAgentError,
    BackupNotFound,
    OnProgressCallback,
    suggested_filename,
)
from homeassistant.core import HomeAssistant, callback

from . import METADATA_FIELD, AnTaSyncConfigEntry
from .client import (
    AnTaSyncError,
    CannotConnect,
    CorruptData,
    NoRoom,
    NotApproved,
    StoredFile,
    Unauthorized,
)
from .const import DATA_BACKUP_AGENT_LISTENERS, DOMAIN

_LOGGER = logging.getLogger(__name__)


async def async_get_backup_agents(hass: HomeAssistant) -> list[BackupAgent]:
    """Return an agent for each vault."""
    return [AnTaSyncBackupAgent(hass, entry) for entry in hass.config_entries.async_loaded_entries(DOMAIN)]


@callback
def async_register_backup_agents_listener(
    hass: HomeAssistant, *, listener: Callable[[], None], **kwargs: Any
) -> Callable[[], None]:
    """Register a listener to be called when agents are added or removed."""
    listeners = hass.data.setdefault(DATA_BACKUP_AGENT_LISTENERS, [])
    listeners.append(listener)

    @callback
    def remove_listener() -> None:
        listeners.remove(listener)

    return remove_listener


def _handle_errors[R, **P](
    func: Callable[Concatenate[AnTaSyncBackupAgent, P], Coroutine[Any, Any, R]],
) -> Callable[Concatenate[AnTaSyncBackupAgent, P], Coroutine[Any, Any, R]]:
    @wraps(func)
    async def wrapper(self: AnTaSyncBackupAgent, *args: P.args, **kwargs: P.kwargs) -> R:
        try:
            return await func(self, *args, **kwargs)
        except AnTaSyncError as err:
            raise self.translate_error(err) from err

    return wrapper


def _filenames(backup: AgentBackup) -> list[str]:
    """Return names that all systems with AnTaSync can store. The second is for when the first is taken."""
    name = re.sub(r'[\x00-\x1f<>:"\\|?*/]', "-", suggested_filename(backup))
    # At most 255 bytes, also with the id. Without a dot at the front, which would hide the file.
    stem = name.removesuffix(".tar").lstrip(".").encode()[:180].decode(errors="ignore")
    return [f"{stem}.tar", f"{stem}_{backup.backup_id}.tar"]


class AnTaSyncBackupAgent(BackupAgent):
    """Keeps backups as files in a vault."""

    domain = DOMAIN

    def __init__(self, hass: HomeAssistant, entry: AnTaSyncConfigEntry) -> None:
        """Initialize."""
        super().__init__()
        self._hass = hass
        self._entry = entry
        self._vault = entry.runtime_data
        self.name = entry.title
        assert entry.unique_id
        self.unique_id = entry.unique_id

    def translate_error(self, err: AnTaSyncError) -> BackupAgentError:
        """Say in words what went wrong."""
        if isinstance(err, CannotConnect):
            key = "cannot_connect"
        elif isinstance(err, Unauthorized):
            self._entry.async_start_reauth(self._hass)
            key = "unauthorized"
        elif isinstance(err, NotApproved):
            key = "not_approved"
        elif isinstance(err, NoRoom):
            key = "no_room"
        elif isinstance(err, CorruptData):
            key = "corrupt_data"
        else:
            key = "request_failed"
        return BackupAgentError(
            translation_domain=DOMAIN,
            translation_key=key,
            translation_placeholders={"error": err.code},
        )

    async def _backups(self) -> dict[str, tuple[AgentBackup, list[StoredFile]]]:
        """Return the backups by id. One can be there several times, if a file was copied."""
        backups: dict[str, tuple[AgentBackup, list[StoredFile]]] = {}
        for file in await self._vault.files():
            try:
                backup = AgentBackup.from_dict(file.meta[METADATA_FIELD])
            except (AttributeError, KeyError, TypeError, ValueError) as err:
                _LOGGER.warning("Skipping %s, its details are unreadable: %r", file.path, err)
                continue
            backups.setdefault(backup.backup_id, (backup, []))[1].append(file)
        return backups

    async def _find(self, backup_id: str) -> tuple[AgentBackup, list[StoredFile]]:
        try:
            return (await self._backups())[backup_id]
        except KeyError as err:
            raise BackupNotFound(f"Backup {backup_id} not found") from err

    @_handle_errors
    @override
    async def async_list_backups(self, **kwargs: Any) -> list[AgentBackup]:
        """List the backups."""
        return [backup for backup, _ in (await self._backups()).values()]

    @_handle_errors
    @override
    async def async_get_backup(self, backup_id: str, **kwargs: Any) -> AgentBackup:
        """Return a backup."""
        return (await self._find(backup_id))[0]

    @_handle_errors
    @override
    async def async_upload_backup(
        self,
        *,
        open_stream: Callable[[], Coroutine[Any, Any, AsyncIterator[bytes]]],
        backup: AgentBackup,
        on_progress: OnProgressCallback,
        **kwargs: Any,
    ) -> None:
        """Upload a backup."""
        _, earlier = (await self._backups()).get(backup.backup_id, (None, []))
        await self._vault.upload(
            _filenames(backup),
            open_stream,
            backup.size,
            backup.as_dict(),
            lambda uploaded: on_progress(bytes_uploaded=uploaded),
            earlier,
        )

    @_handle_errors
    @override
    async def async_delete_backup(self, backup_id: str, **kwargs: Any) -> None:
        """Delete a backup."""
        _, files = await self._find(backup_id)
        for file in files:
            await self._vault.delete(file)

    @_handle_errors
    @override
    async def async_download_backup(self, backup_id: str, **kwargs: Any) -> AsyncIterator[bytes]:
        """Download a backup."""
        _, files = await self._find(backup_id)
        return self._content(files[0])

    async def _content(self, file: StoredFile) -> AsyncGenerator[bytes]:
        try:
            # Closed at once when the reader stops early, and with it the requests that are still running.
            async with aclosing(self._vault.download(file)) as chunks:
                async for chunk in chunks:
                    yield chunk
        except AnTaSyncError as err:
            raise self.translate_error(err) from err
