# AnTaSync

Hält Dateien auf Linux-PCs und Android-Geräten in sync, Ende-zu-Ende-verschlüsselt über einen eigenen Server.
Der Server kann weder Inhalte noch Dateinamen lesen.

> **Früher Stand (0.1).** Die Verschlüsselung nutzt bewährte Verfahren, aber niemand Unabhängiges hat sie
> geprüft. Synchronisation ersetzt kein Backup.

| Teil                      | Ordner                                               | Technik                |
| ------------------------- | ---------------------------------------------------- | ---------------------- |
| Server                    | [`server`](server)                                   | Node.js 26, SQLite, keine Abhängigkeiten |
| App für Linux und Android | [`app`](app)                                         | Flutter                |
| Sync-Kern und Kommandozeile | [`packages/antasync_core`](packages/antasync_core) | Dart                   |

## Was es kann

- Änderungen gehen in Sekunden auf die anderen Geräte, solange AnTaSync dort läuft. Auf Android gleicht es
  im Hintergrund etwa alle 15 Minuten ab.
- Wurde eine Datei auf zwei Geräten geändert, bleiben beide Versionen erhalten.
- Ältere und gelöschte Versionen lassen sich 30 Tage lang zurückholen.
- Große Dateien gehen in Blöcken zu 4 MiB. Nur geänderte Blöcke werden übertragen, und abgebrochene
  Übertragungen gehen weiter, wo sie aufgehört haben.
- Fehlen plötzlich viele Dateien, etwa weil ein Laufwerk nicht eingehängt ist, fragt AnTaSync, bevor es sie
  anderswo löscht.

## Server aufsetzen

Der Server braucht einen Namen im Internet oder im eigenen Netz und ein TLS-Zertifikat.

**Mit Docker** (Caddy holt das Zertifikat automatisch):

    cd deploy
    DOMAIN=sync.example.org docker compose up -d
    docker compose exec antasync antasync-server setup-token

**Ohne Docker**, hinter einem eigenen Reverse Proxy oder mit eigenem Zertifikat:

    ANTASYNC_DATA=/var/lib/antasync node antasync-server.cjs

`antasync-server.cjs` ist eine einzige ausführbare Datei mit allem, was der Server braucht, außer Node.js 26
selbst. Sie liegt jedem Release bei. Selbst bauen: `cd server && npm ci && npm run build`, das Ergebnis ist
`server/dist/antasync-server.cjs`.

Das Einrichtungstoken aus der Datei `setup-token` im Datenordner braucht nur das erste Gerät.

| Variable                                   | Bedeutung                                        | Vorgabe     |
| ------------------------------------------ | ------------------------------------------------ | ----------- |
| `ANTASYNC_DATA`                            | Datenordner                                      | `./data`    |
| `ANTASYNC_HOST`, `ANTASYNC_PORT`           | Adresse und Port                                 | `127.0.0.1`, `8484` |
| `ANTASYNC_TLS_CERT`, `ANTASYNC_TLS_KEY`    | Zertifikat und Schlüssel, wenn kein Proxy davorsteht |         |
| `ANTASYNC_RETENTION_DAYS`                  | So lange bleiben alte Versionen                  | `30`        |
| `ANTASYNC_SETUP_TOKEN`                     | Eigenes Einrichtungstoken, mindestens 24 Zeichen | wird erzeugt |

Für ein Backup den Server anhalten und den Datenordner kopieren.

## Geräte verbinden

1. **Erstes Gerät:** App öffnen, „Neu“ wählen, Adresse und Einrichtungstoken eingeben. Den angezeigten
   Wiederherstellungsschlüssel sicher aufbewahren.
2. **Jedes weitere Gerät:** auf einem verbundenen Gerät „Gerät koppeln“ öffnen und den QR-Code mit dem Handy
   scannen. Auf dem PC den Code als Text einfügen.
3. **Alle Geräte verloren:** auf dem Server `node antasync-server.cjs invite` ausführen und in der App „Retten“
   wählen. Dafür braucht es den Wiederherstellungsschlüssel.

### Linux

`antasync-linux-x86_64.tar.gz` entpacken und `./install.sh` ausführen. Das richtet die App und das Kommando
`antasync` für den eigenen Benutzer ein, ohne Root-Rechte. Das Fenster zu schließen beendet die
Synchronisation nicht, das macht „Beenden“.

Ohne grafische Oberfläche:

    antasync create --server https://sync.example.org --folder ~/AnTaSync
    systemctl --user enable --now antasync
    antasync pair

### Android

Ab Android 11. Die App braucht „Zugriff auf alle Dateien“, weil sie einen beliebigen Ordner des gemeinsamen
Speichers synchronisiert.

## Bauen und testen

Voraussetzungen: Node.js 26, Flutter 3.50, für Linux `clang cmake ninja-build libgtk-3-dev`, für Android das
Android SDK.

    cd server && npm ci && npm test && npm run typecheck && npm run build
    cd packages/antasync_core && dart test        # startet den echten Server
    cd app && flutter test
    packaging/linux/build.sh                      # dist/antasync-linux-x86_64.tar.gz
    cd app && flutter build apk --release
    app/tool/test_android.sh                      # auf einem laufenden Emulator

Ein Git-Tag wie `v0.1.0` baut auf GitHub ein Release mit Server, Linux-Paket und APK. Damit sich Android-Updates
installieren lassen, müssen alle mit demselben Schlüssel signiert sein. Dafür im Repository die Secrets
`ANDROID_KEYSTORE_BASE64`, `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS` und `ANDROID_KEY_PASSWORD` anlegen.

## Grenzen

- Leere Ordner, symbolische Links und Dateirechte werden nicht übertragen.
- Ein Gerät synchronisiert einen Ordner.
- Ein einmal gekoppeltes Gerät kennt den Schlüssel. Aussperren verhindert neuen Zugriff, macht den Schlüssel
  aber nicht ungeschehen. Mehr dazu in [docs/SECURITY.md](docs/SECURITY.md).

Das Protokoll steht in [docs/PROTOCOL.md](docs/PROTOCOL.md).
