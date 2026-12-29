#!/usr/bin/env python3
"""A small client for the AnTaSync API: lists, downloads, uploads and deletes files.

    pip install cryptography
    export ANTASYNC_SERVER=https://sync.example.org
    export ANTASYNC_KEY=antasync_...          # from the page for users, under "API keys"
    export ANTASYNC_RECOVERY_KEY=AAAQE-...    # from the app, under "Sync"

    python3 example.py ls [FOLDER]
    python3 example.py get PATH FILE
    python3 example.py put FILE PATH
    python3 example.py rm PATH

It handles the files of your vault, not those in shared folders, and refuses to upload into one. MIT license.
"""

import base64
import hashlib
import hmac
import http.client
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.hashes import SHA256
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

CHUNK = 4 * 1024 * 1024


class ApiError(Exception):
    """The server refused something. `answer["error"]` has the code."""

    def __init__(self, status, answer):
        super().__init__(f"{status} {answer.get('error', '')}".strip())
        self.status = status
        self.answer = answer


def b64u(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def unb64u(text):
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


def mac(key, data):
    return hmac.digest(key, data, "sha256")


def seal(key, data, context):
    nonce = os.urandom(12)
    return nonce + AESGCM(key).encrypt(nonce, data, context)


def unseal(key, data, context):
    try:
        return AESGCM(key).decrypt(data[:12], data[12:], context)
    except InvalidTag:
        raise ValueError("Something is damaged, or was altered on the server") from None


def read_recovery_key(text):
    text = "".join(c for c in text.upper() if c.isalnum())
    data = base64.b32decode(text + "=" * (-len(text) % 8))
    if len(data) != 34 or hashlib.sha256(data[:32]).digest()[:2] != data[32:]:
        raise ValueError("There is a typing mistake in the recovery key")
    return data[:32]


class NoRedirects(urllib.request.HTTPRedirectHandler):
    """A redirect must not carry the key to another server."""

    def redirect_request(self, *_):
        return None


class AnTaSync:
    def __init__(self, server, key, recovery_key):
        address = urllib.parse.urlsplit(server)
        if address.scheme != "https" and address.hostname not in ("localhost", "127.0.0.1"):
            raise ValueError("Use HTTPS")
        self.server = server.rstrip("/")
        self.key = key
        self.opener = urllib.request.build_opener(NoRedirects)
        master = read_recovery_key(recovery_key)

        def derive(label, length=32):
            return HKDF(SHA256(), length, b"antasync/v1", label.encode()).derive(master)

        self.path_id = derive("path-id")
        self.chunk_id = derive("chunk-id")
        self.chunk_key = derive("chunk-key")
        self.metadata = derive("metadata")
        self.folder = derive("folder")
        if self.json("GET", "/key")["vaultId"] != derive("vault-id", 16).hex():
            raise ValueError("The recovery key belongs to another vault than the API key")

    # --- Requests ---

    def request(self, method, path, body=None):
        headers = {"Authorization": f"Bearer {self.key}", "User-Agent": "antasync-example"}
        data = json.dumps(body).encode() if isinstance(body, dict) else body
        # Chunks can be sent again without harm. For a commit, the first try may have worked.
        delays = [1, 5, 15] if path.startswith("/chunks/") else []
        while True:
            request = urllib.request.Request(f"{self.server}/v1{path}", data, headers, method=method)
            try:
                with self.opener.open(request, timeout=120) as response:
                    return response.read()
            except urllib.error.HTTPError as error:
                if error.code == 429:
                    time.sleep(int(error.headers.get("Retry-After", 60)))
                    continue
                try:
                    answer = json.loads(error.read())
                except ValueError:
                    answer = {}
                raise ApiError(error.code, answer) from None
            except (urllib.error.URLError, http.client.HTTPException, ConnectionError, TimeoutError):
                if not delays:
                    raise
                time.sleep(delays.pop(0))

    def json(self, method, path, body=None):
        return json.loads(self.request(method, path, body))

    # --- Metadata ---

    def file_id(self, path):
        return b64u(mac(self.path_id, path.encode()))

    @staticmethod
    def context(file_id, rev):
        return f"antasync/v1/meta\0{file_id}\0{rev}".encode()

    def open_version(self, version):
        """Decrypts a version, and checks that it belongs to this file."""
        file_id, rev = version["fileId"], version["rev"]
        meta = json.loads(unseal(self.metadata, unb64u(version["meta"]), self.context(file_id, rev)))
        parts = meta["path"].split("/")
        if self.file_id(meta["path"]) != file_id or "\0" in meta["path"] or {"", ".", ".."} & set(parts):
            raise ValueError("The server mixed up two files")
        return meta

    def current(self, path):
        """The revision and the metadata of a file, or 0 and nothing."""
        try:
            version = self.json("GET", f"/files/{self.file_id(path)}")
        except ApiError as error:
            if error.status == 404:
                return 0, {}
            raise
        if version["fileId"] != self.file_id(path):
            raise ValueError("The server answered with another file")
        return version["rev"], self.open_version(version)

    def commit(self, path, rev, meta):
        file_id = self.file_id(path)
        sealed = seal(self.metadata, json.dumps(meta).encode(), self.context(file_id, rev + 1))
        # Answers 409 if somebody else changed the file since `rev`. Then nothing is overwritten.
        self.json("PUT", f"/files/{file_id}", {"baseRev": rev, "meta": b64u(sealed), "chunks": meta["chunks"]})

    # --- What the commands do ---

    def list(self, folder=""):
        prefix = folder.rstrip("/") + "/" if folder else ""
        # A file that changes meanwhile comes again on a later page.
        found = {}
        since, epoch, more = 0, "", True
        while more:
            page = self.json("GET", f"/changes?since={since}&epoch={epoch}")
            for change in page["changes"]:
                found[change["fileId"]] = change
            since, epoch, more = page["cursor"], page["epoch"], page["more"]
        for change in found.values():
            try:
                meta = self.open_version(change)
            except (ValueError, KeyError) as problem:
                print(f"Skipped the file {change['fileId']}: {problem}", file=sys.stderr)
                continue
            if not meta.get("deleted") and meta["path"].startswith(prefix):
                yield meta

    def check_not_shared(self, path):
        """Files in a shared folder have other keys and addresses. In the vault, one would push the folder aside."""
        for folder in self.json("GET", "/folders")["folders"]:
            context = f"antasync/v1/folder\0{folder['folderId']}".encode()
            place = json.loads(unseal(self.folder, unb64u(folder["sealed"]), context)).get("path")
            # An invitation that still waits has no path.
            if place and f"{path}/".startswith(f"{place}/"):
                raise ValueError(f"{place} is a shared folder, which this example cannot change")

    def download(self, path, target):
        _, meta = self.current(path)
        if not meta or meta.get("deleted"):
            raise FileNotFoundError(path)
        # The target is only replaced once everything is there and was checked.
        partial = f"{target}.{os.getpid()}.part"
        try:
            size = 0
            with open(partial, "wb") as file:
                for name in meta["chunks"]:
                    raw_id = unb64u(name)
                    chunk = unseal(mac(self.chunk_key, raw_id), self.request("GET", f"/chunks/{name}"), raw_id)
                    if mac(self.chunk_id, chunk) != raw_id:
                        raise ValueError("A part of the file is damaged")
                    size += file.write(chunk)
            if size != meta["size"]:
                raise ValueError("The file is incomplete")
            os.replace(partial, target)
        finally:
            if os.path.exists(partial):
                os.remove(partial)

    def upload(self, source, path):
        if {"", ".", ".."} & set(path.split("/")):
            raise ValueError("The path must be relative, like Documents/letter.txt")
        self.check_not_shared(path)
        rev, before = self.current(path)
        chunks, size = [], 0
        with open(source, "rb") as file:
            while chunk := file.read(CHUNK):
                raw_id = mac(self.chunk_id, chunk)
                name = b64u(raw_id)
                if self.json("POST", "/chunks/missing", {"ids": [name]})["missing"]:
                    self.request("PUT", f"/chunks/{name}", seal(mac(self.chunk_key, raw_id), chunk, raw_id))
                chunks.append(name)
                size += len(chunk)
        # Keeps fields of newer clients that this one does not know.
        meta = {k: v for k, v in before.items() if k != "deleted"}
        modified = int(os.path.getmtime(source) * 1000)
        meta.update(path=path, size=size, modified=modified, chunks=chunks, device="API")
        self.commit(path, rev, meta)

    def delete(self, path):
        rev, before = self.current(path)
        if not before or before.get("deleted"):
            raise FileNotFoundError(path)
        now = int(time.time() * 1000)
        self.commit(path, rev, {"path": path, "size": 0, "modified": now, "chunks": [], "device": "API", "deleted": True})


def main():
    names = ("ANTASYNC_SERVER", "ANTASYNC_KEY", "ANTASYNC_RECOVERY_KEY")
    if not all(name in os.environ for name in names):
        sys.exit(__doc__)
    vault = lambda: AnTaSync(*(os.environ[name] for name in names))
    match sys.argv[1:]:
        case ["ls", *folder] if len(folder) < 2:
            for meta in sorted(vault().list(*folder), key=lambda meta: meta["path"]):
                print(f"{meta['size']:>12}  {meta['path']}")
        case ["get", path, file]:
            vault().download(path, file)
        case ["put", file, path]:
            vault().upload(file, path)
        case ["rm", path]:
            vault().delete(path)
        case _:
            sys.exit(__doc__)


if __name__ == "__main__":
    try:
        main()
    except (ApiError, OSError, ValueError) as problem:
        sys.exit(f"{type(problem).__name__}: {problem}")
