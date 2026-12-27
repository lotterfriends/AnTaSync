"""Connects Home Assistant with a vault of AnTaSync."""

import re
from collections.abc import Mapping
from typing import Any, override
from urllib.parse import urlsplit

import probatio
from homeassistant.config_entries import ConfigFlow, ConfigFlowResult
from homeassistant.helpers.aiohttp_client import async_get_clientsession
from homeassistant.helpers.selector import (
    BooleanSelector,
    TextSelector,
    TextSelectorConfig,
    TextSelectorType,
)

from .client import AnTaSyncError, Api, CannotConnect, NoRoom, Unauthorized
from .const import (
    CONF_DEVICE_ID,
    CONF_FOLDER,
    CONF_MASTER_KEY,
    CONF_SERVER,
    CONF_TOKEN,
    DEFAULT_FOLDER,
    DEVICE_NAME,
    DOMAIN,
)
from .crypto import (
    VaultKeys,
    check_server_url,
    decode_base64url,
    decode_invitation,
    decode_pairing_code,
    decode_recovery_key,
    encode_base64url,
    is_plain_http,
    new_device_id,
)

CONF_SETUP_TOKEN = "setup_token"
CONF_CODE = "code"
CONF_RECOVERY_KEY = "recovery_key"
CONF_INVITE = "invite"
CONF_ALLOW_HTTP = "allow_http"
CONF_SAVED = "saved"

PASSWORD = TextSelector(TextSelectorConfig(type=TextSelectorType.PASSWORD))

# Names that some system with AnTaSync cannot store, or that the apps do not sync.
BAD_NAME = re.compile(
    r'[\x00-\x1f<>:"\\|?*]|[. ]$|^\.{1,2}$|^\.antasync|^(con|prn|aux|nul|(com|lpt)[0-9])(\.|$)',
    re.IGNORECASE,
)


class InvalidInput(Exception):
    """Something was entered that cannot be right. Names the field and the error."""

    def __init__(self, field: str, error: str) -> None:
        """Remember what to show."""
        super().__init__(error)
        self.errors = {field: error}


def _clean_folder(text: str) -> str:
    folder = text.strip().strip("/")
    if not folder or any(not part or BAD_NAME.search(part) for part in folder.split("/")):
        raise InvalidInput(CONF_FOLDER, "invalid_folder")
    return folder


def _clean_server(text: str) -> str:
    try:
        return check_server_url(text)
    except ValueError as err:
        raise InvalidInput(CONF_SERVER, "invalid_server") from err


def _describe(err: AnTaSyncError) -> str:
    """Return the key of the message for an error of the server."""
    if isinstance(err, CannotConnect):
        return "cannot_connect"
    if isinstance(err, Unauthorized):
        return "invalid_token"
    if isinstance(err, NoRoom):
        return "server_full"
    return {
        "invalid-invite": "invalid_invite",
        # The keys are new, so this can only be an earlier attempt whose answer was lost.
        "vault-exists": "vault_exists",
        "not-antasync": "not_antasync",
        # Without a server of AnTaSync behind the address, there is no such page.
        "not-found": "not_antasync",
        "http-404": "not_antasync",
    }.get(err.code, "unknown")


class AnTaSyncConfigFlow(ConfigFlow, domain=DOMAIN):
    """Handle the setup."""

    VERSION = 1

    def __init__(self) -> None:
        """Initialize."""
        self._server = ""
        self._setup_token = ""
        self._keys: VaultKeys | None = None

    def _api(self, server: str) -> Api:
        return Api(async_get_clientsession(self.hass), server)

    def _show(
        self,
        step_id: str,
        fields: dict[Any, Any],
        user_input: dict[str, Any] | None,
        errors: dict[str, str],
        placeholders: dict[str, str] | None = None,
    ) -> ConfigFlowResult:
        """Show a form, again with what was entered."""
        if "plain_http" in errors.values() or CONF_ALLOW_HTTP in (user_input or {}):
            fields = {
                **fields,
                probatio.Required(CONF_ALLOW_HTTP, default=False): BooleanSelector(),
            }
        return self.async_show_form(
            step_id=step_id,
            data_schema=self.add_suggested_values_to_schema(probatio.Schema(fields), user_input),
            errors=errors,
            description_placeholders=placeholders,
        )

    async def _check_server(self, server: str, user_input: dict[str, Any]) -> None:
        if is_plain_http(server) and not user_input.get(CONF_ALLOW_HTTP):
            raise InvalidInput("base", "plain_http")
        await self._api(server).check_health()

    async def _join(self, server: str, keys: VaultKeys, invite: str) -> dict[str, str]:
        """Register as a device of the vault. Returns what changes with that."""
        device_id = new_device_id()
        token = await self._api(server).join(invite, keys, device_id, DEVICE_NAME)
        return {CONF_SERVER: server, CONF_DEVICE_ID: device_id, CONF_TOKEN: token}

    def _finish(self, access: dict[str, str], keys: VaultKeys, folder: str) -> ConfigFlowResult:
        return self.async_create_entry(
            title=urlsplit(access[CONF_SERVER]).hostname or "AnTaSync",
            data={
                **access,
                CONF_MASTER_KEY: encode_base64url(keys.master_key),
                CONF_FOLDER: folder,
            },
        )

    async def _join_new(
        self, server: str, keys: VaultKeys, invite: str, user_input: dict[str, Any]
    ) -> ConfigFlowResult:
        folder = _clean_folder(user_input[CONF_FOLDER])
        await self.async_set_unique_id(keys.vault_id)
        # Before the invite is used up.
        self._abort_if_unique_id_configured()
        await self._check_server(server, user_input)
        return self._finish(await self._join(server, keys, invite), keys, folder)

    @override
    async def async_step_user(self, user_input: dict[str, Any] | None = None) -> ConfigFlowResult:
        """Let the user choose where the backups go."""
        return self.async_show_menu(step_id="user", menu_options=["create", "pair", "recover"])

    async def async_step_create(
        self,
        user_input: dict[str, Any] | None = None,
        errors: dict[str, str] | None = None,
    ) -> ConfigFlowResult:
        """Ask for what is needed to create a vault that is only for backups."""
        if user_input is not None and errors is None:
            errors = {}
            try:
                if invitation := decode_invitation(user_input[CONF_SERVER]):
                    self._server, self._setup_token = invitation
                else:
                    self._server = _clean_server(user_input[CONF_SERVER])
                    self._setup_token = user_input.get(CONF_SETUP_TOKEN, "").strip()
                    if not re.fullmatch(r"[\x21-\x7e]+", self._setup_token):
                        raise InvalidInput(CONF_SETUP_TOKEN, "invalid_token")
                await self._check_server(self._server, user_input)
            except InvalidInput as err:
                errors = err.errors
            except ValueError:
                errors = {CONF_SERVER: "invalid_server"}
            except AnTaSyncError as err:
                errors = {"base": _describe(err)}
            else:
                self._keys = await self.hass.async_add_executor_job(VaultKeys.generate)
                return await self.async_step_recovery_key()
        return self._show(
            "create",
            {
                probatio.Required(CONF_SERVER): TextSelector(),
                probatio.Optional(CONF_SETUP_TOKEN): PASSWORD,
            },
            user_input,
            errors or {},
        )

    async def async_step_recovery_key(self, user_input: dict[str, Any] | None = None) -> ConfigFlowResult:
        """Show the recovery key, and only then create the vault: without the key, a backup would be of no use."""
        keys = self._keys
        assert keys
        errors = {}
        if user_input is not None:
            if not user_input[CONF_SAVED]:
                errors = {CONF_SAVED: "not_saved"}
            else:
                device_id = new_device_id()
                try:
                    token = await self._api(self._server).create_vault(self._setup_token, keys, device_id, DEVICE_NAME)
                except Unauthorized:
                    return await self.async_step_create({CONF_SERVER: self._server}, {"base": "invalid_token"})
                except AnTaSyncError as err:
                    errors = {"base": _describe(err)}
                else:
                    await self.async_set_unique_id(keys.vault_id)
                    access = {
                        CONF_SERVER: self._server,
                        CONF_DEVICE_ID: device_id,
                        CONF_TOKEN: token,
                    }
                    return self._finish(access, keys, DEFAULT_FOLDER)
        return self._show(
            "recovery_key",
            {probatio.Required(CONF_SAVED, default=False): BooleanSelector()},
            None,
            errors,
            {"recovery_key": keys.recovery_key(), "vault_id": keys.vault_id},
        )

    async def async_step_pair(self, user_input: dict[str, Any] | None = None) -> ConfigFlowResult:
        """Join an existing vault with a code from a connected device."""
        errors: dict[str, str] = {}
        if user_input is not None:
            try:
                code = decode_pairing_code(user_input[CONF_CODE])
                return await self._join_new(code.server, VaultKeys(code.master_key), code.invite, user_input)
            except InvalidInput as err:
                errors = err.errors
            except ValueError:
                errors = {CONF_CODE: "invalid_code"}
            except AnTaSyncError as err:
                errors = {"base": _describe(err)}
        return self._show(
            "pair",
            {
                probatio.Required(CONF_CODE): PASSWORD,
                probatio.Required(CONF_FOLDER, default=DEFAULT_FOLDER): TextSelector(),
            },
            user_input,
            errors,
        )

    async def async_step_recover(self, user_input: dict[str, Any] | None = None) -> ConfigFlowResult:
        """Join an existing vault that has no connected device any more."""
        errors: dict[str, str] = {}
        if user_input is not None:
            try:
                return await self._join_new(
                    _clean_server(user_input[CONF_SERVER]),
                    VaultKeys(decode_recovery_key(user_input[CONF_RECOVERY_KEY])),
                    user_input[CONF_INVITE].strip(),
                    user_input,
                )
            except InvalidInput as err:
                errors = err.errors
            except ValueError:
                errors = {CONF_RECOVERY_KEY: "invalid_recovery_key"}
            except AnTaSyncError as err:
                errors = {"base": _describe(err)}
        return self._show(
            "recover",
            {
                probatio.Required(CONF_SERVER): TextSelector(),
                probatio.Required(CONF_RECOVERY_KEY): PASSWORD,
                probatio.Required(CONF_INVITE): TextSelector(),
                probatio.Required(CONF_FOLDER, default=DEFAULT_FOLDER): TextSelector(),
            },
            user_input,
            errors,
        )

    async def async_step_reauth(self, entry_data: Mapping[str, Any]) -> ConfigFlowResult:
        """Connect again after the device was removed."""
        return await self.async_step_reauth_confirm()

    async def async_step_reauth_confirm(self, user_input: dict[str, Any] | None = None) -> ConfigFlowResult:
        """Ask for a new invite. The key is still known."""
        entry = self._get_reauth_entry()
        keys = VaultKeys(decode_base64url(entry.data[CONF_MASTER_KEY]))
        errors: dict[str, str] = {}
        if user_input is not None:
            server, invite = entry.data[CONF_SERVER], user_input[CONF_CODE].strip()
            try:
                if invite.startswith("antasync1:"):
                    code = decode_pairing_code(invite)
                    if code.master_key != keys.master_key:
                        raise InvalidInput(CONF_CODE, "other_vault")
                    if code.server != server:
                        await self._check_server(code.server, user_input)
                    server, invite = code.server, code.invite
                access = await self._join(server, keys, invite)
            except InvalidInput as err:
                errors = err.errors
            except ValueError:
                errors = {CONF_CODE: "invalid_code"}
            except AnTaSyncError as err:
                errors = {"base": _describe(err)}
            else:
                return self.async_update_reload_and_abort(entry, data_updates=access)
        return self._show(
            "reauth_confirm",
            {probatio.Required(CONF_CODE): PASSWORD},
            user_input,
            errors,
            {"vault_id": keys.vault_id},
        )
