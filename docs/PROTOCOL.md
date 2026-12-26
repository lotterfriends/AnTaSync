# AnTaSync-Protokoll, Version 1

Dieses Dokument beschreibt alles, was ein Client braucht, um an einem Tresor teilzunehmen.
`docs/test-vectors.json` enthält Testvektoren dazu.

## Begriffe

- **Tresor (Vault):** die Menge der synchronisierten Dateien. Er gehört zu genau einem Hauptschlüssel.
- **Hauptschlüssel:** 32 zufällige Bytes. Er entsteht auf dem ersten Gerät und erreicht den Server nie.
- **Gerät:** hat ein eigenes Zugriffstoken und kann einzeln entfernt werden.
- **Block (Chunk):** 4 MiB (4 194 304 Byte) Klartext einer Datei, der letzte Block ist kürzer. Eine leere Datei hat keine Blöcke.
- **Revision:** zählt je Datei ab 1 hoch.

`b64u(x)` ist Base64url ohne `=`. `‖` hängt Bytes aneinander. Texte sind UTF-8.

## Schlüssel

Alle Schlüssel entstehen mit HKDF-SHA256 aus dem Hauptschlüssel, mit `salt = "antasync/v1"`, dem Label als `info`:

| Label         | Länge | Verwendung                                            |
| ------------- | ----- | ----------------------------------------------------- |
| `vault-id`    | 16    | Tresor-ID, als 32 Hex-Zeichen (klein). Kein Geheimnis |
| `path-id`     | 32    | HMAC-SHA256: Pfad → Datei-ID                          |
| `chunk-id`    | 32    | HMAC-SHA256: Blockinhalt → Block-ID                   |
| `chunk-key`   | 32    | HMAC-SHA256: Block-ID → Schlüssel des Blocks          |
| `metadata`    | 32    | AES-256-GCM für Metadaten                             |
| `device-name` | 32    | AES-256-GCM für Gerätenamen                           |

## Verschlüsselung

`seal(key, plaintext, aad) = nonce ‖ AES-256-GCM(key, nonce, plaintext, aad)` mit zufälliger Nonce von
12 Byte. Das Tag (16 Byte) steht am Ende des Chiffretexts.

**Datei-ID:** `b64u(HMAC(path-id, pfad))`, 43 Zeichen.

**Block:**

    id      = HMAC(chunk-id, klartext)              Block-ID in URLs und Listen: b64u(id)
    key     = HMAC(chunk-key, id)
    körper  = seal(key, klartext, aad = id)         id hier als 32 rohe Bytes

Nach dem Entschlüsseln muss der Client die Block-ID aus dem Klartext neu berechnen und vergleichen.

**Metadaten einer Version:**

    meta = b64u(seal(metadata, json, aad = "antasync/v1/meta" ‖ 0x00 ‖ dateiId ‖ 0x00 ‖ revision))

`dateiId` ist die 43-Zeichen-Form, `revision` eine Dezimalzahl. Das JSON:

```json
{
  "path": "Dokumente/brief.txt",
  "size": 1234,
  "modified": 1766725200000,
  "chunks": ["<Block-ID>", "…"],
  "device": "Laptop",
  "deleted": true
}
```

- `path` ist relativ, trennt mit `/`, und wird Byte für Byte verglichen (keine Unicode-Normalisierung).
- `modified` sind Millisekunden seit 1970 (UTC).
- `deleted` steht nur bei gelöschten Dateien. Dann ist `size` 0 und `chunks` leer.

Nach dem Entschlüsseln muss der Client prüfen:

1. Die Datei-ID zu `path` ist die, unter der die Metadaten kamen.
2. Die Revision ist nicht kleiner als die höchste, die er für diese Datei schon kennt.
3. Kein Teil von `path` ist leer, `.` oder `..`, und `path` enthält kein Nullbyte.
4. Die Summe der Blocklängen ist `size`.

**Gerätename:** `encName = b64u(seal(device-name, name, aad = "antasync/v1/device-name"))`

## Kopplung

Ein Gerät im Tresor holt mit `POST /v1/invites` eine Einladung (15 Minuten gültig, einmal verwendbar) und
zeigt als QR-Code oder Text:

    "antasync1:" + b64u(JSON {"s": Serveradresse, "k": b64u(Hauptschlüssel), "i": Einladung})

Das neue Gerät leitet die Tresor-ID aus `k` ab und meldet sich mit `POST /v1/join` an. Der Code enthält den
Hauptschlüssel. Clients dürfen ihn deshalb nie aus einem Link oder einer anderen App übernehmen, ohne
dass der Nutzer das selbst auslöst.

**Wiederherstellungsschlüssel:** Base32 (RFC 4648, ohne `=`) von
`Hauptschlüssel ‖ erste 2 Byte von SHA-256(Hauptschlüssel)`, in Gruppen zu 5 Zeichen mit `-` getrennt.

## Server-API

Alle Pfade beginnen mit `/v1`. Außer bei `health` und `join` steht im Kopf `Authorization: Bearer <Token>`.
Körper sind JSON, außer bei Blöcken. Clients sprechen nur HTTPS (Ausnahme: der eigene Rechner, oder
eine ausdrückliche Zustimmung des Nutzers) und folgen keinen Weiterleitungen.

| Anfrage                         | Körper                          | Antwort                                                   |
| ------------------------------- | ------------------------------- | --------------------------------------------------------- |
| `GET /health`                   |                                 | `{name: "antasync", protocol: 1}`                         |
| `POST /vaults`                  | `{vaultId, encName}`            | 201 `{deviceId, token}`. Token im Kopf: Einrichtungstoken |
| `POST /join`                    | `{invite, vaultId, encName}`    | 201 `{deviceId, token}`                                   |
| `POST /invites`                 |                                 | 201 `{invite, expiresAt}`                                 |
| `GET /devices`                  |                                 | `{devices: [{deviceId, encName, createdAt, lastSeen}]}`   |
| `DELETE /devices/:deviceId`     |                                 | 204                                                       |
| `GET /changes?since=N&wait=S`   |                                 | `{changes: [{fileId, rev, seq, meta}], cursor, more, head}` |
| `GET /files/:fileId`            |                                 | `{fileId, rev, seq, meta}`: aktuelle Version              |
| `PUT /files/:fileId`            | `{baseRev, meta, chunks}`       | `{rev, seq}`                                              |
| `GET /files/:fileId/history`    |                                 | `{versions: [{rev, meta, createdAt}]}`, neueste zuerst    |
| `POST /chunks/missing`          | `{ids}`, höchstens 10 000       | `{missing: [id]}`                                         |
| `PUT /chunks/:id`               | verschlüsselter Block           | 204                                                       |
| `GET /chunks/:id`               |                                 | verschlüsselter Block                                     |

Fehler haben die Form `{error: "<code>"}`:

| Status | Code              | Bedeutung                                                         |
| ------ | ----------------- | ----------------------------------------------------------------- |
| 400    | `bad-request`     | Anfrage fehlerhaft, `detail` nennt das Feld                       |
| 401    | `unauthorized`    | Token unbekannt oder Gerät entfernt                               |
| 403    | `invalid-invite`  | Einladung unbekannt, benutzt, abgelaufen oder für anderen Tresor  |
| 404    | `not-found`       |                                                                   |
| 409    | `conflict`        | `baseRev` ist nicht aktuell, `rev` nennt die aktuelle Revision    |
| 409    | `vault-exists`    |                                                                   |
| 413    | `too-large`       |                                                                   |
| 422    | `missing-chunks`  | `missing` nennt Blöcke, die noch hochgeladen werden müssen        |
| 507    | `storage-full`    |                                                                   |

### Änderungen verfolgen

Jede neue Version bekommt eine im Tresor fortlaufende Nummer `seq`. `GET /changes` liefert je Datei nur die
aktuelle Version, geordnet nach `seq`. Der Client merkt sich `cursor` und fragt damit weiter, bei
`more: true` sofort. Mit `wait` (Sekunden, höchstens 50) hält der Server eine leere Antwort zurück, bis sich
etwas ändert. Ist `head` kleiner als der gemerkte `cursor`, hat der Server einen älteren Stand als früher.
Der Client muss dann anhalten und nachfragen.

Einen Ordner auflisten heißt: alle Änderungen ab 0 holen und nach `path` filtern.

### Eine Datei schreiben

1. Datei in Blöcke teilen und die Block-IDs berechnen.
2. `POST /chunks/missing`, dann die fehlenden Blöcke mit `PUT /chunks/:id` hochladen. Nicht verwendete Blöcke
   löscht der Server frühestens nach 24 Stunden.
3. `PUT /files/:fileId` mit `baseRev` = der Revision, auf der die Änderung aufbaut (0 für eine neue Datei).
   `meta` wird für die Revision `baseRev + 1` verschlüsselt. `chunks` nennt die Block-IDs unverschlüsselt,
   damit der Server weiß, was er behalten muss.
4. Bei 409 die aktuelle Version holen und abgleichen. War der Inhalt schon der eigene (die Antwort auf den
   ersten Versuch ging verloren), ist nichts zu tun. Sonst ist es ein Konflikt.

Eine gelöschte Datei behält ihre Revisionen. Wird sie neu angelegt, zählt `baseRev` von der Löschung weiter.

### Konflikte

Kein Client darf eine Änderung überschreiben, die er nicht kannte. Die AnTaSync-Clients behalten bei
Änderungen auf beiden Seiten die Version des Servers unter dem alten Namen und legen die eigene als
`name (Konflikt <Gerät> <Zeit>).ext` daneben. Eine Änderung schlägt eine Löschung.
