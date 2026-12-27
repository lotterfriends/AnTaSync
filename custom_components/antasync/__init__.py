"""Stores backups of Home Assistant in AnTaSync, end-to-end encrypted."""

import logging

from homeassistant.config_entries import ConfigEntry
from homeassistant.core import HomeAssistant, callback
from homeassistant.exceptions import ConfigEntryAuthFailed, ConfigEntryNotReady
from homeassistant.helpers.aiohttp_client import async_get_clientsession

from .client import AnTaSyncError, Api, NotApproved, Unauthorized, Vault
from .const import (
    CONF_DEVICE_ID,
    CONF_FOLDER,
    CONF_MASTER_KEY,
    CONF_SERVER,
    CONF_TOKEN,
    DATA_BACKUP_AGENT_LISTENERS,
    DEVICE_NAME,
    DOMAIN,
)
from .crypto import VaultKeys, decode_base64url

_LOGGER = logging.getLogger(__name__)

# The field in the metadata of a file that says what is in the backup, see docs/PROTOCOL.md.
METADATA_FIELD = "homeAssistantBackup"

type AnTaSyncConfigEntry = ConfigEntry[Vault]


def _api(hass: HomeAssistant, entry: AnTaSyncConfigEntry) -> Api:
    return Api(async_get_clientsession(hass), entry.data[CONF_SERVER], entry.data[CONF_TOKEN])


async def async_setup_entry(hass: HomeAssistant, entry: AnTaSyncConfigEntry) -> bool:
    """Connect to the vault."""
    vault = Vault(
        _api(hass, entry),
        VaultKeys(decode_base64url(entry.data[CONF_MASTER_KEY])),
        entry.data[CONF_FOLDER],
        METADATA_FIELD,
        DEVICE_NAME,
    )
    try:
        await vault.free()
    except Unauthorized as err:
        raise ConfigEntryAuthFailed(translation_domain=DOMAIN, translation_key="unauthorized") from err
    except NotApproved as err:
        raise ConfigEntryNotReady(translation_domain=DOMAIN, translation_key="not_approved") from err
    except AnTaSyncError as err:
        raise ConfigEntryNotReady(
            translation_domain=DOMAIN,
            translation_key="request_failed",
            translation_placeholders={"error": err.code},
        ) from err
    entry.runtime_data = vault

    @callback
    def notify_backup_listeners() -> None:
        for listener in hass.data.get(DATA_BACKUP_AGENT_LISTENERS, []):
            listener()

    entry.async_on_unload(entry.async_on_state_change(notify_backup_listeners))
    return True


async def async_unload_entry(hass: HomeAssistant, entry: AnTaSyncConfigEntry) -> bool:
    """Unload. There is nothing to close."""
    return True


async def async_remove_entry(hass: HomeAssistant, entry: AnTaSyncConfigEntry) -> None:
    """Give up the access to the vault. The backups stay there."""
    try:
        await _api(hass, entry).remove_device(entry.data[CONF_DEVICE_ID])
    except Unauthorized:
        pass
    except AnTaSyncError as err:
        _LOGGER.warning(
            "Home Assistant could not be removed from the devices in AnTaSync, please do it there: %s",
            err,
        )
