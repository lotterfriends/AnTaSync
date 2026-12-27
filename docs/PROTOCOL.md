# AnTaSync protocol, version 1

This document describes everything a client needs to take part in a vault. `docs/test-vectors.json` contains
matching test vectors.

## Terms

- **Vault:** the set of synced files. It belongs to exactly one master key.
- **Master key:** 32 random bytes. It is created on the first device and never reaches the server.
- **Device:** has its own access token and can be removed individually. Its id is 16 random bytes that it chooses itself,
  as 32 lowercase hex characters.
- **Chunk:** 4 MiB (4,194,304 bytes) of a file's plaintext. The last chunk is shorter. An empty file has no
  chunks.
- **Revision:** counts up from 1 for each file.

`b64u(x)` is Base64url without `=`. `‖` concatenates bytes. Text is UTF-8.

## Keys

All keys are derived from the master key with HKDF-SHA256, with `salt = "antasync/v1"` and the label as `info`:

| Label         | Length | Use                                                    |
| ------------- | ------ | ------------------------------------------------------ |
| `vault-id`    | 16     | Vault id, as 32 lowercase hex characters. Not a secret |
| `path-id`     | 32     | HMAC-SHA256: path → file id                            |
| `chunk-id`    | 32     | HMAC-SHA256: chunk content → chunk id                  |
| `chunk-key`   | 32     | HMAC-SHA256: chunk id → key of the chunk               |
| `metadata`    | 32     | AES-256-GCM for metadata                               |
| `device-name` | 32     | AES-256-GCM for device names                           |
| `share-info`  | 32     | AES-256-GCM for what the vault notes about its links   |

## Encryption

`seal(key, plaintext, aad) = nonce ‖ AES-256-GCM(key, nonce, plaintext, aad)` with a random nonce of 12 bytes.
The tag (16 bytes) is at the end of the ciphertext.

**File id:** `b64u(HMAC(path-id, path))`, 43 characters.

**Chunk:**

    id    = HMAC(chunk-id, plaintext)              chunk id in URLs and lists: b64u(id)
    key   = HMAC(chunk-key, id)
    body  = seal(key, plaintext, aad = id)         id is the 32 raw bytes here

After decrypting, the client must compute the chunk id from the plaintext again and compare it.

**Metadata of a version:**

    meta = b64u(seal(metadata, json, aad = "antasync/v1/meta" ‖ 0x00 ‖ fileId ‖ 0x00 ‖ revision))

`fileId` is the 43-character form, `revision` a decimal number. The JSON:

```json
{
  "path": "Documents/letter.txt",
  "size": 1234,
  "modified": 1766725200000,
  "chunks": ["<chunk id>", "…"],
  "device": "Laptop",
  "deleted": true
}
```

- `path` is relative, separated by `/`, and compared byte by byte (no Unicode normalisation).
- `modified` is in milliseconds since 1970 (UTC).
- `deleted` is only present for deleted files. Then `size` is 0 and `chunks` is empty.
- `path`, `size`, `modified` and `chunks` are required. Without `device`, clients show the author as unknown.
- Later versions may add fields. A client ignores those it does not know, and copies them from the current version when
  it writes a new one. Only a deletion drops them.

After decrypting, the client must check:

1. The file id of `path` is the one the metadata came under.
2. The revision is not lower than the highest one it already knows for this file.
3. No part of `path` is empty, `.` or `..`, and `path` contains no null byte.
4. The chunk lengths add up to `size`.

If metadata do not decrypt, lack a required field, or fail check 1, the client skips this file, tells the user, and goes
on with the others. It must not upload or delete a file whose current version it cannot read.

**Device name:** `encName = b64u(seal(device-name, name, aad = "antasync/v1/device-name" ‖ 0x00 ‖ deviceId))`, with the
device id in its form of 32 characters. A name that does not decrypt is shown as unknown.

## Pairing

A device in the vault gets an invite with `POST /v1/invites` (valid for 15 minutes, usable once) and shows, as a
QR code or text:

    "antasync1:" + b64u(JSON {"s": server address, "k": b64u(master key), "i": invite})

The new device derives the vault id from `k`, chooses its device id and
registers with `POST /v1/join`. The code contains the master key. Clients must
therefore never accept it from a link or another app unless the user started
that themselves.

**Recovery key:** Base32 (RFC 4648, without `=`) of `master key ‖ first 2 bytes of SHA-256(master key)`, in
groups of 5 characters separated by `-`.

## Links for downloads

A link lets anybody download a file or folder as it was when the link was made:

    <server address>/share/#b64u(secret)

`secret` is 32 random bytes, made for this link alone. Browsers do not send the part behind the `#` to the server. Two keys
are derived from the secret with HKDF-SHA256, again with `salt = "antasync/v1"` and the label as `info`:

| Label           | Length | Use                                                                          |
| --------------- | ------ | ---------------------------------------------------------------------------- |
| `share-access`  | 32     | The access token of the link is `b64u` of this                               |
| `share-content` | 32     | AES-256-GCM for the content                                                  |

    shareId = b64u(SHA-256(token))                                      over the text of the token
    content = b64u(seal(share-content, json, aad = "antasync/v1/share"))
    info    = b64u(seal(share-info, json, aad = "antasync/v1/share-info" ‖ 0x00 ‖ shareId))

The JSON of `content`, for whoever has the link:

```json
{
  "name": "Holiday",
  "folder": true,
  "expires": 1767330000000,
  "files": [{ "path": "Beach/1.jpg", "size": 1234, "modified": 1766725200000, "chunks": [["<chunk id>", "<b64u(key of the chunk)>"]] }]
}
```

- `folder` is only present for a folder. Otherwise there is exactly one file, and its `path` is the `name`.
- `path` is relative to the shared folder. What is above it stays private.
- `expires` is in milliseconds since 1970, or null. It is only there to be shown: the server decides when the link ends.
- Each chunk comes with its own key, HMAC(chunk-key, id), which opens this chunk and no other.

After decrypting, the recipient checks `path` like that of a file, and that the chunk lengths add up to `size`. It cannot compute chunk ids. A
chunk that decrypts with its key and id is genuine, because only devices of the vault and recipients of the same chunk know that key.

The JSON of `info`, for the devices of the vault, so that they can list links and show them again: `{"secret": "<b64u>",
"path": "Holiday", "folder": true}`, with `path` as in the vault.

Clients should only make a link if their files match the current versions on the server.

## Server API

All paths start with `/v1`. Except for `health`, `join` and `shared`, requests carry the header
`Authorization: Bearer <token>`. Bodies are JSON, except for chunks. Clients only use HTTPS (exceptions: the
local machine, or explicit consent of the user) and do not follow redirects.

| Request                               | Body                                   | Response                                                           |
| ------------------------------------- | -------------------------------------- | ------------------------------------------------------------------ |
| `GET /health`                         |                                        | `{name: "antasync", protocol: 1}`                                  |
| `POST /vaults`                        | `{vaultId, deviceId, encName}`         | 201 `{deviceId, token}`. The bearer token is the setup token, or the code of an invitation. Such a code works once |
| `POST /join`                          | `{invite, vaultId, deviceId, encName}` | 201 `{deviceId, token}`                                            |
| `POST /invites`                       |                                        | 201 `{invite, expiresAt}`                                          |
| `GET /devices`                        |                                        | `{devices: [{deviceId, encName, createdAt, lastSeen}]}`            |
| `DELETE /devices/:deviceId`           |                                        | 204. Also withdraws all open invites of the vault                  |
| `DELETE /vault`                       | `{vaultId}`                            | 204. Erases the whole vault, see below                             |
| `GET /changes?since=N&epoch=E&wait=S` |                                        | `{changes: [{fileId, rev, seq, meta}], cursor, epoch, more, head}` |
| `GET /files/:fileId`                  |                                        | `{fileId, rev, seq, meta}`: the current version                    |
| `PUT /files/:fileId`                  | `{baseRev, meta, chunks}`              | `{rev, seq}`                                                       |
| `GET /files/:fileId/history`          |                                        | `{versions: [{rev, meta, createdAt}], versioned}`, newest first    |
| `PUT /files/:fileId/versioned`        | `{versioned}`                          | 204. Keeps older versions of the file or not, see below            |
| `DELETE /history`                     |                                        | 204. Deletes all versions but the current ones, see below          |
| `GET /usage`                          |                                        | `{used, old, limit}` in bytes, see below                           |
| `GET /shares`                         |                                        | `{shares: [{shareId, info, createdAt, expiresAt}]}`, newest first  |
| `POST /shares`                        | `{shareId, info, content, chunks, expiresAt}` | 201. `expiresAt` is null for a link without an end          |
| `DELETE /shares/:shareId`             |                                        | 204. The link stops working at once                                |
| `GET /shared`                         |                                        | `{content}`. The bearer token is that of the link                  |
| `GET /shared/chunks/:id`              |                                        | encrypted chunk, if it belongs to the link of the token            |
| `POST /chunks/missing`                | `{ids}`, at most 10,000                | `{missing: [id], free}`                                            |
| `PUT /chunks/:id`                     | encrypted chunk                        | 204                                                                |
| `GET /chunks/:id`                     |                                        | encrypted chunk                                                    |

Errors have the form `{error: "<code>"}`:

| Status | Code             | Meaning                                                          |
| ------ | ---------------- | ---------------------------------------------------------------- |
| 400    | `bad-request`    | Malformed request, `detail` names the field                      |
| 401    | `unauthorized`   | Unknown token, or the device or the whole vault was removed      |
| 403    | `invalid-invite` | The invite is unknown, used, expired or belongs to another vault |
| 403    | `not-approved`   | The operator has not let the vault in, or has locked it. `vaultId` names it. Only `DELETE /vault` and removing the own device work. Try again later |
| 404    | `not-found`      |                                                                  |
| 404    | `unknown-file`   | `PUT /files/:fileId/versioned`: the vault has never had the file |
| 409    | `conflict`       | `baseRev` is not current, `rev` names the current revision       |
| 409    | `vault-exists`   |                                                                  |
| 409    | `device-exists`  | The device id is taken. The invite stays valid                   |
| 409    | `share-exists`   | There is already a link with this id                             |
| 409    | `rolled-back`    | The cursor comes from a history that the server no longer has    |
| 413    | `too-large`      |                                                                  |
| 422    | `missing-chunks` | `missing` names chunks that still have to be uploaded            |
| 507    | `quota-exceeded` | The vault or the whole server has reached its storage limit      |
| 507    | `user-limit`     | The server takes no more vaults. A code of an invitation stays valid |
| 507    | `storage-full`   | The disk of the server is full                                   |

### Deleting a vault

`DELETE /vault` erases the devices, invites, files, versions and chunks of the vault at once and for good. Any device
of the vault may do this. `vaultId` has to be its own vault, as a safeguard against stray requests. From then on every
token of the vault answers with 401. Clients should ask the user for an explicit confirmation, and keep local files.

### Storage limit

The operator can limit what a vault takes up. All its encrypted chunks and the metadata of all versions count, also older
versions and chunks that no version uses yet, and in addition 200 bytes for each version and 150 for each chunk it lists. `GET /usage` returns `used`, `limit` (null if there is none) and `old`, the
part of `used` that `DELETE /history` removes. `free` in the answer to `POST /chunks/missing` is what still fits, or
null. The operator can also limit all vaults together. `free` takes that into account, `limit` does not.

When there is no room, uploads of chunks get `quota-exceeded`. Commits still get through, so that files can be deleted and
renamed, until the versions alone take up a tenth of the limit (at least 16 MB). A client should compare the size of the missing chunks with
`free` before it uploads any: the chunks of an unfinished upload count until the server removes them. It should go on with
other files and with downloads, and tell the user.

A deletion alone makes no room, because the older versions stay for the retention time. `DELETE /history` deletes them at
once and for good, for all files, together with chunks of unfinished uploads that are older than an hour. Clients should ask the user first.

### Files without versioning

Older versions of a file that changes very often can take up a lot of room. `PUT /files/:fileId/versioned` with
`{versioned: false}` deletes them at once and for good, with the chunks that only they needed. From then on every commit does
the same with the version before. Only when a commit without chunks deletes or empties the file, its last content stays for
the retention time. `{versioned: true}` ends this. Clients should ask the user before they turn versioning off.

The setting belongs to the file id: it applies to all devices, and stays when the file is deleted and created again, but not
when it is renamed. It makes no new revision, and clients that do not know about it need not care. `GET
/files/:fileId/history` returns it. If `versioned` is missing there, the server is too old for it.

The chunks of an outdated version can disappear during its download. On a 404 the client looks for a newer version.

### Chunks of links

The chunks of a link stay on the server and count towards the storage limit until it ends, also when the files are changed or
deleted, and `DELETE /history` does not remove them. The entry of a link counts like a version. If there is no room for it, the server answers
`quota-exceeded`. `missing-chunks` means that the files have changed meanwhile.

`GET /shared` answers with `not-found` whether a link is unknown, expired or withdrawn, or the vault is locked. Links go
on working when the device that made them is removed. If the server answers `GET /shares` or `POST /shares` with 404, it is too old for links.

### Following changes

Every new version gets a number `seq` that counts up within the vault. `GET /changes` returns only the current
version of each file, ordered by `seq`. The client remembers `cursor` and continues from there, immediately if
`more` is `true`. With `wait` (seconds, at most 50) the server holds back an empty response until something
changes.

The client also remembers `epoch`, always the one that came with the cursor, and sends both back. The server starts a new
epoch, a random string, each time it runs, and knows for each `seq` in which epoch it was committed. `epoch` may be empty,
and is sent back like that. If a backup of the server was restored, the epochs after the backup are gone, and the server
answers `rolled-back`, even if `seq` has caught up in the meantime. Without the parameter `epoch` it cannot tell.

The server has an older state than before if it answers `rolled-back`, if `head` is lower than the remembered `cursor`, or
if a known revision of a file comes with other content. The client must then stop and ask. To go on, it forgets the cursor,
the epoch and the revisions it knows, and compares everything anew.

Listing a folder means fetching all changes since 0 and filtering by `path`.

### Writing a file

1. Split the file into chunks and compute the chunk ids.
2. Call `POST /chunks/missing`, then upload the missing chunks with `PUT /chunks/:id`. The server deletes unused
   chunks after 24 hours at the earliest.
3. Call `PUT /files/:fileId` with `baseRev` = the revision the change builds on (0 for a new file). `meta` is
   encrypted for revision `baseRev + 1`. `chunks` lists the chunk ids unencrypted, so that the server knows what
   to keep.
4. On 409, fetch the current version and compare. If its content is already your own (the response to the first
   attempt got lost), there is nothing to do. Otherwise it is a conflict.

A deleted file keeps its revisions. If it is created again, `baseRev` continues from the deletion.

### Conflicts

No client may overwrite a change it did not know about. When both sides changed, the AnTaSync clients keep the
server's version under the old name and put their own next to it as `name (conflict <device> <time>).ext`. A
change beats a deletion.
