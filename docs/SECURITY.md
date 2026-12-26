# Sicherheit

## Wovor AnTaSync schützt

Der Server, sein Betreiber und jeder, der seine Festplatte oder Backups bekommt, sollen Dateien weder lesen
noch unbemerkt verändern können.

- Der Hauptschlüssel (256 Bit, zufällig) entsteht auf dem ersten Gerät. Er geht nur per Kopplungscode an
  weitere Geräte, nie an den Server. Es gibt kein Passwort, das man erraten könnte.
- Inhalte, Dateinamen, Ordner, Zeiten und Gerätenamen sind mit AES-256-GCM verschlüsselt.
- Verschlüsselte Metadaten sind an Datei und Revision gebunden, Blöcke an ihren Inhalt. Vertauschte, veränderte
  oder alte Versionen weist der Client ab.
- Dateipfade vom Server können nicht aus dem synchronisierten Ordner hinausführen, auch nicht über
  symbolische Links.
- Zugriffstoken speichert der Server nur als SHA-256-Hash.

## Was der Server trotzdem sieht

- Anzahl der Dateien, ungefähre Größen, Zeitpunkte von Änderungen und IP-Adressen.
- Ob zwei Dateien desselben Tresors gleiche Blöcke enthalten. Zwischen verschiedenen Tresoren geht das nicht.

## Was er tun kann

- Daten löschen oder nicht ausliefern. Deshalb: Synchronisation ist kein Backup.
- Einem **neu** gekoppelten Gerät einen alten Stand zeigen. Geräte, die einen neueren Stand kennen, bemerken es.

## Was außerhalb des Schutzes liegt

- **Die Geräte selbst.** Dort liegen die Dateien unverschlüsselt, und daneben der Schlüssel: unter Linux in
  `~/.config/antasync/config.json` (nur für den Benutzer lesbar), auf Android im privaten Speicher der App,
  ausgenommen von Backups. Festplatte und Handy sollten verschlüsselt sein.
- **Ausgesperrte Geräte** verlieren den Zugang zum Server, kennen aber den Schlüssel. Wer ein Gerät mitsamt
  Schlüssel an jemanden verloren hat, der auch an die Serverdaten kommt, sollte einen neuen Tresor anlegen.
- **Kopplungscode und Wiederherstellungsschlüssel.** Wer den Wiederherstellungsschlüssel und die Serverdaten
  hat, kann alles lesen.
- **Verbindungen ohne TLS.** Die Dateien bleiben verschlüsselt, aber das Zugriffstoken ist mitlesbar. Die
  Clients warnen davor.

## Eine Lücke melden

Bitte nicht als öffentliches Issue, sondern über „Report a vulnerability“ im Reiter „Security“ des Repositorys.
