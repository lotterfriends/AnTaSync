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
| `folder`      | 32     | AES-256-GCM for the entries of shared folders          |
| `login`       | 32     | Login key for the page for users, see below            |

The login key shows the server that a user knows the master key. Only the page that the server delivers at `/account` uses it. How it
talks to the server is not part of this protocol.

A [shared folder](#shared-folders) has a master key of its own, with the same labels, and `folder-member` (32 bytes,
AES-256-GCM) for the names of its members.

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
- `homeAssistantBackup` is such a field. The integration for Home Assistant describes a backup in it, and lists the files below
  its folder that have it.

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

### Pairing with a short code

Instead of the long code, the device in the vault can show nine digits such as `482-913-057`. The first three
only tell the server which devices belong together. Both use the other six for CPace, a key exchange in which a wrong guess ends the attempt. The long code goes over
the server afterwards, encrypted with the key that comes out of it. The user confirms on the device in the vault.

The suite is `CPACE-P256_XMD:SHA-256_SSWU_NU_-SHA256` of
[draft-irtf-cfrg-cpace](https://datatracker.ietf.org/doc/draft-irtf-cfrg-cpace/), with the device in the vault as the initiator (A)
and the new one as the responder (B):

- `PRS` is the last six digits as text, `CI` is `"antasync/v1/pair"`, `ADa` and `ADb` are empty.
- `sid` is 16 random bytes that A chooses for each code. As 32 lowercase hex characters they are the `pairingId`.
- `Ya` and `Yb` are uncompressed points of 65 bytes, `share` in the requests is their `b64u`. A share that is not on the curve ends
  the pairing.

The result is the key `ISK`, from which two keys follow with the HKDF above:

    request = b64u(seal(HKDF(ISK, "pair-request"), json, aad = "antasync/v1/pair-request" ‖ 0x00 ‖ pairingId))
    answer  = b64u(seal(HKDF(ISK, "pair-answer"),  json, aad = "antasync/v1/pair-answer"  ‖ 0x00 ‖ pairingId))

1. A picks the last six digits at random, and starts with `POST /pairings`. The server answers with the `slot`, the first three
   digits, and A shows all nine. The server must never see the last six.
2. B asks for the slot with `GET /pair/:slot`, computes the key, and sends `PUT /pair/:pairingId/reply` with its share and, as `box`, the
   request `{"name": name of the device}`.
3. A waits for it with `GET /pairings/:pairingId/reply`. If the box does not decrypt, the code was wrong: A ends the pairing with
   `DELETE`. **It must not look at a second reply to the same code**, because each one is a guess.
4. A shows the name and asks the user. Only then it creates an invite and sends `PUT /pairings/:pairingId/answer` with the answer
   `{"k": b64u(master key), "i": invite}`. If the user refuses, it is `DELETE`.
5. B waits for the answer with `GET /pair/:pairingId/answer`, and continues with `POST /join` as with the long code. If the answer does not
   decrypt, B stops. If the user cancels, B withdraws with `DELETE /pair/:pairingId`.

Once B has sent its reply, the code is used up, whatever the server answers. B must not send another one for the same code.

A pairing ends after 10 minutes, or 5 minutes after the reply or the answer if that is later. The server takes one reply for each, and
gives the slot free with it. The same reply or answer can be sent again if the response got lost. A new code replaces one of the vault that
nobody has replied to. When the device
that shows the code is removed, the code ends. After a restart of the server, all are gone. A server that is too old answers `POST /pairings` with 404 and `GET /pair/:slot` with 401.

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

All paths start with `/v1`. Except for `health`, `join`, `shared` and `pair`, requests carry the header
`Authorization: Bearer <token>`. Bodies are JSON, except for chunks. Clients only use HTTPS (exceptions: the
local machine, or explicit consent of the user) and do not follow redirects.

The requests for shared folders are described [below](#shared-folders).

| Request                               | Body                                   | Response                                                           |
| ------------------------------------- | -------------------------------------- | ------------------------------------------------------------------ |
| `GET /health`                         |                                        | `{name: "antasync", protocol: 1}`                                  |
| `POST /vaults`                        | `{vaultId, deviceId, encName}`         | 201 `{deviceId, token}`. The bearer token is the setup token, or the code of an invitation. Such a code works once |
| `POST /join`                          | `{invite, vaultId, deviceId, encName}` | 201 `{deviceId, token}`                                            |
| `POST /invites`                       |                                        | 201 `{invite, expiresAt}`                                          |
| `POST /pairings`                      | `{pairingId, share}`                   | 201 `{slot, expiresAt}`. For a [short code](#pairing-with-a-short-code). Replaces one of the vault that nobody has replied to |
| `GET /pairings/:pairingId/reply?wait=S` |                                      | `{reply: {share, box}}`, or null as long as there is none          |
| `PUT /pairings/:pairingId/answer`     | `{box}`                                | 204                                                                |
| `DELETE /pairings/:pairingId`         |                                        | 204. Ends the pairing                                              |
| `GET /pair/:slot`                     |                                        | `{pairingId, share}`                                               |
| `PUT /pair/:pairingId/reply`          | `{share, box}`                         | 204. Once for each pairing, 409 `conflict` afterwards              |
| `DELETE /pair/:pairingId`             | `{share}`                              | 204. The new device withdraws, with the share of its reply         |
| `GET /pair/:pairingId/answer?wait=S`  |                                        | `{box}`, or null as long as there is none                          |
| `POST /keys`                          | `{deviceId, encName, access, expiresAt}` | 201 `{deviceId, token}`. Creates a key for a program, see below  |
| `GET /key`                            |                                        | `{vaultId, deviceId, access, expiresAt}`: what the own token is good for |
| `GET /devices`                        |                                        | `{devices: [{deviceId, encName, createdAt, lastSeen, browser, access, expiresAt}]}` |
| `DELETE /devices/:deviceId`           |                                        | 204. Also withdraws all open invites of the vault, unless it is a key |
| `DELETE /vault`                       | `{vaultId}`                            | 204. Erases the whole vault, see below                             |
| `GET /changes?since=N&epoch=E&wait=S` |                                        | `{changes: [{fileId, rev, seq, meta}], cursor, epoch, more, head}` |
| `GET /files/:fileId`                  |                                        | `{fileId, rev, seq, meta}`: the current version                    |
| `PUT /files/:fileId`                  | `{baseRev, meta, chunks}`              | `{rev, seq}`                                                       |
| `GET /files/:fileId/history?before=N` |                                        | `{versions: [{rev, meta, createdAt}], versioned}`, newest first, at most 100. With `before`, those before revision `N` |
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
| 403    | `not-allowed`    | The token is a key that is not good for this                     |
| 404    | `not-found`      |                                                                  |
| 404    | `unknown-file`   | `PUT /files/:fileId/versioned`: the vault has never had the file |
| 409    | `conflict`       | `baseRev` is not current, `rev` names the current revision. For a short code: there is already another reply, or none yet |
| 409    | `vault-exists`   |                                                                  |
| 409    | `device-exists`  | The device id is taken. The invite stays valid                   |
| 409    | `share-exists`   | There is already a link with this id                             |
| 409    | `rolled-back`    | The cursor comes from a history that the server no longer has    |
| 409    | `too-many`       | The vault has 50 keys already, or 1,000 short codes are in use   |
| 413    | `too-large`      |                                                                  |
| 422    | `missing-chunks` | `missing` names chunks that still have to be uploaded            |
| 429    | `too-many-requests` | Only for keys. `Retry-After` has the seconds to wait          |
| 507    | `quota-exceeded` | The vault or the whole server has reached its storage limit      |
| 507    | `user-limit`     | The server takes no more vaults. A code of an invitation stays valid |
| 507    | `storage-full`   | The disk of the server is full                                   |

### Keys for programs

A key is a token that can do less than that of a device. `access` is `read` or `write`, `expiresAt` a time in milliseconds or null.
Only devices and the page for users can create keys. `deviceId` and `encName` are chosen as for a device, and the key is listed and
removed like one. When a device is removed, the keys it created go with it. For devices and browsers, `access` and `expiresAt` are null.

- `read` allows `GET` of `/key`, `/usage`, `/folders`, `/changes`, `/files/:fileId`, `/files/:fileId/history` and `/chunks/:id`.
- `write` also allows `POST /chunks/missing`, `PUT /chunks/:id` and `PUT /files/:fileId`.
- Both work for the files of shared folders as well, and can remove themselves with `DELETE /devices/:deviceId`.

Everything else is answered with `not-allowed`. A key can send 3,000 requests per minute. The server describes all requests in
`/docs/openapi.json`, and at `/docs/` how to start.

### Deleting a vault

`GET /devices` also lists the browsers in which the user is signed in, with `browser: true`. They are removed like devices. `encName` is
empty as long as such a browser has no name.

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

## Shared folders

Several vaults can take part in the same folder, and all of them can change it. A shared folder is like a vault of its own:
it has a random master key, all keys above are derived from it, and its id is its `vault-id`. The paths of its files start at
the folder. It has no devices. Instead, the devices of every vault that takes part, its members, use it with their own token.

The vault that created a folder owns it. What the folder takes up counts towards the storage limit of the owner. When the
owner is deleted, so is the folder.

The files of a folder are read and written with the same requests as those of a vault, below `/v1/folders/:folderId`: `GET
/changes`, and everything below `/files` and `/chunks`. In addition, `DELETE /files/:fileId/history` deletes the older versions
of one file, also the last content of a deleted one. It exists for vaults, too.

| Request                                        | Body                                   | Response                                      |
| ---------------------------------------------- | -------------------------------------- | --------------------------------------------- |
| `GET /folders`                                 |                                        | `{folders: [{folderId, memberId, owner, active, sealed, grant, waiting}], tag}`. `waiting` counts those who want to get in |
| `POST /folders`                                | `{folderId, memberId, sealed, encName}` | 201. Creates a folder that belongs to the vault |
| `PUT /folders/:folderId`                       | `{before, sealed, encName}`            | 204. Replaces the own entry if it is still `before` |
| `DELETE /folders/:folderId`                    |                                        | 204. Leaves the folder. If it is the owner, deletes it for everyone |
| `GET /folders/:folderId/members`               |                                        | `{members: [{memberId, encName, owner, active, email, publicKey}], invites: [{id, email, createdAt, expiresAt}]}` |
| `POST /folders/:folderId/invites`              | `{token, box, days}`                   | 201. Creates a link for 1 to 365 days         |
| `POST /folders/:folderId/invites`              | `{email, server}`                      | 201. Sends an email with a link to the address `server`, for 14 days and one use |
| `DELETE /folders/:folderId/invites/:id`        |                                        | 204                                           |
| `PUT /folders/:folderId/members/:memberId`     | `{publicKey, grant}`                   | 204. Lets someone in who accepted an email    |
| `DELETE /folders/:folderId/members/:memberId`  |                                        | 204. Also withdraws all links to the folder   |
| `POST /folder-invites`                         | `{token}`                              | `{folderId, box}`. Looks at an invitation     |
| `PUT /folder-invites`                          | `{token, memberId, sealed, encName}`   | 201 `{folderId}`. Accepts a link              |
| `PUT /folder-invites`                          | `{token, memberId, sealed, publicKey}` | 201 `{folderId}`. Accepts an email. The member is not `active` until the owner lets them in |

Only the owner may invite, let in and remove. Nobody else gets to see `email`, `publicKey`, the invitations, and who is not
active yet.

| Status | Code                | Meaning                                               |
| ------ | ------------------- | ----------------------------------------------------- |
| 403    | `no-access`         | The vault does not take part in the folder (any more) |
| 403    | `not-owner`         |                                                       |
| 404    | `invalid-invite`    | The invitation is unknown, expired, withdrawn or used |
| 409    | `already-member`    | The vault already takes part, or waits                |
| 409    | `folder-exists`     |                                                       |
| 409    | `too-many`          | Too many folders, members or invitations              |
| 429    | `too-many-requests` | Too many emails within an hour                        |
| 502    | `mail-failed`       |                                                       |
| 503    | `mail-off`          | The server cannot send email                          |
| 503    | `unknown-address`   | The server was not reached under the name in `server`, so it does not put it into an email |

A client that knows shared folders adds `folders=<tag>` to `GET /changes` of the vault, with the `tag` of its last `GET
/folders`. The response then contains the current `folders` tag, and comes at once if it is another one.

**The own entry** in a folder is for the devices of the vault only. It is encrypted with the key `folder` of the vault:

    sealed = b64u(seal(folder, json, aad = "antasync/v1/folder" ‖ 0x00 ‖ folderId))

- `{"me": name, "key": b64u(master key of the folder), "path": "Holidays/Rome"}` says where the folder is among the files of the
  vault. The client must check that `key` leads to the id of the folder, and that `path` is safe, as for a file.
- `"converted": true` in it means that the folder was there before it was shared, see below.
- `{"me": name, "privateKey": b64u(PKCS #8), "publicKey": b64u(point)}` means that the vault waits for the owner.

**The name of a member** is encrypted with a key of the folder. The client chooses the `memberId`, 32 lowercase hex characters:

    encName = b64u(seal(folder-member, name, aad = "antasync/v1/folder-member" ‖ 0x00 ‖ memberId))

**A link** is `<server>/folder/#<b64u(secret)>` with 32 random bytes. `HKDF` is the one above, with `secret` as the key:

    token = b64u(HKDF(secret, "folder-access"))
    json  = {"key": b64u(master key of the folder), "name": "Rome"}
    box   = b64u(seal(HKDF(secret, "folder-key"), json, aad = "antasync/v1/folder-link" ‖ 0x00 ‖ folderId))

The server only gets `token` and `box`. The client checks that `key` leads to `folderId`, and that a folder can have this name.

**An email** contains the link `<server>/folder/#m.<token>`. The server knows this token, so it does not open anything. Whoever
accepts creates a P-256 key pair and sends the public key, an uncompressed point of 65 bytes. The owner creates another key pair
and answers:

    info  = "folder-grant" ‖ 0x00 ‖ folderId ‖ 0x00 ‖ b64u(owner's public key) ‖ 0x00 ‖ b64u(member's public key)
    box   = b64u(seal(HKDF(ECDH, info), json as in a link, aad = "antasync/v1/folder-grant" ‖ 0x00 ‖ folderId))
    grant = b64u({"publicKey": b64u(owner's public key), "box": box})

The server could pass on a public key of its own instead. So both sides show a number, and the owner compares them first: the
first 8 bytes of `SHA-256("antasync/v1/folder-code" ‖ 0x00 ‖ folderId ‖ 0x00 ‖ member's public key)`, as a decimal number of 20
digits. The member computes it from the key pair in the own entry, not from what the server says. The grant then comes with
`GET /folders`, and the client replaces its entry with one that has the key.

**Where a folder is** is up to each vault. A device that notices that the folder was moved changes `path`, and the others
follow. The folder is only put where the vault has no other files. If the place is taken, the client finds another name.
Otherwise private files would be shared by accident. A device that has never synced a `converted` folder,
but has something else in its place, gives that another name. The AnTaSync clients recognize the folder by a file `.antasync-folder` in it, which
is not synced.

**A folder with files in it** is shared as `converted`. The devices of the vault upload what they have below `path` to the shared folder.
Once a file of the vault is there, too, they delete it from the vault as usual, and then its history, so that it does not count twice. A file
that only the vault has is copied to the shared folder first. A client that does not know shared folders sees these files being
deleted. When `path` changes, `converted` is dropped.

**The end:** when a folder is gone from `GET /folders`, or not `active`, the client keeps its files where they are. They are
normal files of the vault from then on. The other way round, a client must not delete the files of a shared folder on the
server because the whole folder is missing on the device.
