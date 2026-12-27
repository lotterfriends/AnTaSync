"""Keys and encryption of AnTaSync, as described in docs/PROTOCOL.md. Knows nothing about Home Assistant."""

import base64
import binascii
import hashlib
import hmac
import ipaddress
import json
import os
import re
from dataclasses import dataclass
from typing import Any
from urllib.parse import urlsplit

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.hashes import SHA256
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

# Plaintext bytes per chunk. Part of the protocol: chunk ids depend on it.
CHUNK_SIZE = 4 * 1024 * 1024
NONCE_LENGTH = 12
# How much longer something gets by encrypting it.
SEAL_OVERHEAD = NONCE_LENGTH + 16


class DecryptionError(Exception):
    """Data were altered, or belong to another key, file or revision."""


def encode_base64url(data: bytes) -> str:
    """Encode without padding."""
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def decode_base64url(text: str) -> bytes:
    """Decode without padding. Raises ValueError."""
    if not re.fullmatch(r"[A-Za-z0-9_-]*", text):
        raise ValueError("Not Base64url")
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


def new_device_id() -> str:
    """Choose an id for this device."""
    return os.urandom(16).hex()


def _seal(key: bytes, plaintext: bytes, context: bytes) -> bytes:
    nonce = os.urandom(NONCE_LENGTH)
    return nonce + AESGCM(key).encrypt(nonce, plaintext, context)


def _open(key: bytes, sealed: bytes, context: bytes) -> bytes:
    if len(sealed) < SEAL_OVERHEAD:
        raise DecryptionError
    try:
        return AESGCM(key).decrypt(sealed[:NONCE_LENGTH], sealed[NONCE_LENGTH:], context)
    except InvalidTag as err:
        raise DecryptionError from err


class VaultKeys:
    """All keys of a vault, derived from its master key."""

    def __init__(self, master_key: bytes) -> None:
        """Derive the keys that backups need."""
        if len(master_key) != 32:
            raise ValueError("The master key must have 32 bytes")

        def sub(label: str, length: int = 32) -> bytes:
            return HKDF(SHA256(), length, b"antasync/v1", label.encode()).derive(master_key)

        self.master_key = master_key
        self.vault_id = sub("vault-id", 16).hex()
        self._path_key = sub("path-id")
        self._chunk_id_key = sub("chunk-id")
        self._chunk_key_key = sub("chunk-key")
        self._meta_key = sub("metadata")
        self._name_key = sub("device-name")

    @classmethod
    def generate(cls) -> VaultKeys:
        """Create the keys of a new vault."""
        return cls(os.urandom(32))

    def file_id(self, path: str) -> str:
        """Return the name the server knows a file by."""
        return encode_base64url(hmac.digest(self._path_key, path.encode(), "sha256"))

    def chunk_id(self, plaintext: bytes) -> str:
        """Return the keyed hash of the content."""
        return encode_base64url(hmac.digest(self._chunk_id_key, plaintext, "sha256"))

    def seal_chunk(self, chunk_id: str, plaintext: bytes) -> bytes:
        """Encrypt a chunk."""
        raw = decode_base64url(chunk_id)
        return _seal(hmac.digest(self._chunk_key_key, raw, "sha256"), plaintext, raw)

    def open_chunk(self, chunk_id: str, sealed: bytes) -> bytes:
        """Decrypt a chunk, and check that it is the right one."""
        raw = decode_base64url(chunk_id)
        plaintext = _open(hmac.digest(self._chunk_key_key, raw, "sha256"), sealed, raw)
        if self.chunk_id(plaintext) != chunk_id:
            raise DecryptionError
        return plaintext

    def seal_meta(self, file_id: str, rev: int, meta: dict[str, Any]) -> str:
        """Encrypt the metadata of a version."""
        text = json.dumps(meta, ensure_ascii=False, separators=(",", ":"))
        context = f"antasync/v1/meta\0{file_id}\0{rev}".encode()
        return encode_base64url(_seal(self._meta_key, text.encode(), context))

    def open_meta(self, file_id: str, rev: int, sealed: str) -> dict[str, Any]:
        """Decrypt and check the metadata of a version."""
        context = f"antasync/v1/meta\0{file_id}\0{rev}".encode()
        try:
            meta = json.loads(_open(self._meta_key, decode_base64url(sealed), context))
        except ValueError as err:
            raise DecryptionError from err
        if (
            not isinstance(meta, dict)
            or not isinstance(path := meta.get("path"), str)
            or not isinstance(meta.get("size"), int)
            or not isinstance(meta.get("modified"), int)
            or not isinstance(chunks := meta.get("chunks"), list)
            or not all(isinstance(chunk, str) and len(chunk) == 43 for chunk in chunks)
            or self.file_id(path) != file_id
        ):
            raise DecryptionError
        return meta

    def seal_device_name(self, device_id: str, name: str) -> str:
        """Encrypt the name that other devices show for this one."""
        context = f"antasync/v1/device-name\0{device_id}".encode()
        return encode_base64url(_seal(self._name_key, name.encode(), context))

    def recovery_key(self) -> str:
        """Return the master key in a form to write down."""
        check = hashlib.sha256(self.master_key).digest()[:2]
        text = base64.b32encode(self.master_key + check).decode().rstrip("=")
        return "-".join(text[i : i + 5] for i in range(0, len(text), 5))


def decode_recovery_key(text: str) -> bytes:
    """Read a recovery key. Raises ValueError if it was mistyped."""
    letters = re.sub(r"[\s-]", "", text).upper()
    try:
        data = base64.b32decode(letters + "=" * (-len(letters) % 8))
    except binascii.Error as err:
        raise ValueError("Not a recovery key") from err
    if len(data) != 34 or hashlib.sha256(data[:32]).digest()[:2] != data[32:]:
        raise ValueError("Wrong checksum")
    return data[:32]


def check_server_url(text: str) -> str:
    """Return a server address without a slash at the end. Raises ValueError."""
    url = urlsplit(text.strip())
    if (
        url.scheme not in ("http", "https")
        or not url.hostname
        or url.query
        or url.fragment
        or url.username is not None
        # Raises ValueError if it is not a number.
        or url.port == 0
    ):
        raise ValueError("Not a server address")
    return f"{url.scheme}://{url.netloc}{url.path.rstrip('/')}"


def is_plain_http(server: str) -> bool:
    """Return whether the access token would cross a network without TLS."""
    url = urlsplit(server)
    if url.scheme == "https" or url.hostname == "localhost":
        return False
    try:
        return not ipaddress.ip_address(url.hostname or "").is_loopback
    except ValueError:
        return True


@dataclass(frozen=True)
class PairingCode:
    """What a connected device shows to let another one in."""

    server: str
    master_key: bytes
    invite: str


def decode_pairing_code(text: str) -> PairingCode:
    """Read a pairing code. Raises ValueError."""
    prefix, _, payload = "".join(text.split()).partition(":")
    if prefix != "antasync1":
        raise ValueError("Not a pairing code")
    try:
        data = json.loads(decode_base64url(payload))
        code = PairingCode(check_server_url(data["s"]), decode_base64url(data["k"]), data["i"])
    except (AttributeError, KeyError, TypeError) as err:
        raise ValueError("Incomplete pairing code") from err
    if len(code.master_key) != 32 or not isinstance(code.invite, str):
        raise ValueError("Incomplete pairing code")
    return code


def decode_invitation(text: str) -> tuple[str, str] | None:
    """Return server and code of a link like `https://example.org/join/#ABCDE-…`, or None if it is something else."""
    match = re.fullmatch(r"(?:antasync:)?(https?://[^\s#?]+)/join/?#([A-Za-z2-7-]+)", text.strip())
    if match is None:
        return None
    return check_server_url(match[1]), match[2].upper()
