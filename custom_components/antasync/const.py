"""Constants of the AnTaSync integration."""

from collections.abc import Callable
from typing import Final

from homeassistant.util.hass_dict import HassKey

DOMAIN: Final = "antasync"

CONF_SERVER: Final = "server"
CONF_MASTER_KEY: Final = "master_key"
CONF_DEVICE_ID: Final = "device_id"
CONF_TOKEN: Final = "token"
CONF_FOLDER: Final = "folder"

DEFAULT_FOLDER: Final = "Home Assistant"
DEVICE_NAME: Final = "Home Assistant"

DATA_BACKUP_AGENT_LISTENERS: HassKey[list[Callable[[], None]]] = HassKey(f"{DOMAIN}_backup_agent_listeners")
