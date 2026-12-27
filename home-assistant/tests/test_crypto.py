"""The same test vectors as for the other clients."""

import json

import pytest
from conftest import ROOT

from custom_components.antasync.crypto import (
    DecryptionError,
    VaultKeys,
    check_server_url,
    decode_base64url,
    decode_invitation,
    decode_pairing_code,
    decode_recovery_key,
    is_plain_http,
)

VECTORS = json.loads((ROOT / "docs/test-vectors.json").read_text())
KEYS = VaultKeys(decode_base64url(VECTORS["masterKey"]))


def test_vectors() -> None:
    """Derive and open what docs/test-vectors.json contains."""
    assert KEYS.vault_id == VECTORS["vaultId"]
    assert KEYS.recovery_key() == VECTORS["recoveryKey"]
    assert decode_recovery_key(VECTORS["recoveryKey"].lower()) == KEYS.master_key

    file_id = KEYS.file_id(VECTORS["path"])
    assert file_id == VECTORS["fileId"]

    chunk = VECTORS["chunk"]
    plaintext = decode_base64url(chunk["plaintext"])
    assert KEYS.chunk_id(plaintext) == chunk["id"]
    assert KEYS.open_chunk(chunk["id"], decode_base64url(chunk["sealed"])) == plaintext

    meta = VECTORS["meta"]
    opened = KEYS.open_meta(file_id, meta["rev"], meta["sealed"])
    assert opened == json.loads(meta["json"])

    pairing = decode_pairing_code(VECTORS["pairing"]["code"])
    assert pairing.server == VECTORS["pairing"]["server"]
    assert pairing.master_key == KEYS.master_key
    assert pairing.invite == VECTORS["pairing"]["invite"]


def test_rejects_what_was_swapped() -> None:
    """Metadata of another revision or file, and altered chunks, do not open."""
    meta = VECTORS["meta"]
    with pytest.raises(DecryptionError):
        KEYS.open_meta(VECTORS["fileId"], meta["rev"] + 1, meta["sealed"])
    with pytest.raises(DecryptionError):
        KEYS.open_meta(KEYS.file_id("other"), meta["rev"], meta["sealed"])
    sealed = bytearray(KEYS.seal_chunk(VECTORS["chunk"]["id"], b"something else"))
    with pytest.raises(DecryptionError):
        KEYS.open_chunk(VECTORS["chunk"]["id"], bytes(sealed))


@pytest.mark.parametrize(
    "text",
    ["", "antasync1:", "antasync1:e30", "antasync1:W10", "antasync2:e30", "antasync1:ü"],
)
def test_bad_pairing_codes(text: str) -> None:
    """Whatever is pasted, it is a ValueError."""
    with pytest.raises(ValueError):
        decode_pairing_code(text)


def test_bad_recovery_key() -> None:
    """A typo is noticed."""
    with pytest.raises(ValueError):
        decode_recovery_key("B" + VECTORS["recoveryKey"][1:])
    with pytest.raises(ValueError):
        decode_recovery_key("ä")


def test_addresses() -> None:
    """Server addresses and invitation links."""
    assert check_server_url(" https://a.example/sync/ ") == "https://a.example/sync"
    for bad in ("a.example", "ftp://a.example", "https://a.example/?x", "https://u@a.example", "https://a:b"):
        with pytest.raises(ValueError):
            check_server_url(bad)
    assert decode_invitation("https://a.example/join/#abcde-FGHIJ") == (
        "https://a.example",
        "ABCDE-FGHIJ",
    )
    assert decode_invitation("https://a.example") is None
    assert is_plain_http("http://a.example")
    assert is_plain_http("http://192.168.1.2:8484")
    assert not is_plain_http("http://127.0.0.1:8484")
    assert not is_plain_http("https://a.example")
