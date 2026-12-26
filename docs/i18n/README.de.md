<p align="center">
  <img src="../images/icon.png" width="96" height="96" alt="">
</p>
<h1 align="center">MochiMount</h1>
<p align="center"><strong>Deine Dateien bei 123Pan direkt im Finder.</strong></p>
<p align="center">
  <a href="https://github.com/Wiiokk/MochiMount/releases/tag/v1.0">v1.0 laden</a> ·
  <a href="../v1.0.md">Versionshinweise</a> ·
  <a href="../../CHANGELOG.md">Versionsverlauf</a> ·
  <a href="../../LICENSE">MIT</a>
</p>

[English](../../README.md) · [简体中文](README.zh-Hans.md) · [繁體中文](README.zh-Hant.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · **Deutsch** · [Français](README.fr.md) · [Español](README.es.md) · [Português (Brasil)](README.pt-BR.md)

Öffne eine Datei aus der Cloud in deiner gewohnten Mac-App. Nimm ein ganzes Projekt mit auf die Zugfahrt. Nach dem Hochladen kannst du die Datei erneut von 123Pan laden und ihren Inhalt mit dem Original vergleichen.

MochiMount bindet **123Pan (123云盘)** über WebDAV und Apples File Provider als einen Ort im Finder ein. Dateien werden bei Bedarf geladen. Den Fortschritt siehst du in der Menüleiste. Die App läuft nativ auf **Macs mit Apple Chip und macOS 14 oder neuer**. Du brauchst weder Rosetta noch einen Kerneltreiber oder einen zusätzlichen Systemdienst.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../images/v1/de-dark.png">
  <img src="../images/v1/de-light.png" width="960" alt="Beispiel für MochiMount mit einem laufenden Video-Upload, zwei abgeschlossenen Downloads und dem lokalen Speicherverbrauch">
</picture>

## Mit einem kleinen Ordner anfangen

1. Lade `MochiMount-v1.0-arm64.zip` und `SHA256SUMS.txt` von der [Seite für v1.0](https://github.com/Wiiokk/MochiMount/releases/tag/v1.0) in denselben Ordner. Wechsle im Terminal in diesen Ordner und führe den folgenden Befehl aus. Prüfe, ob `OK` erscheint.

   ```sh
   shasum -a 256 -c SHA256SUMS.txt
   ```

2. Entpacke die App, verschiebe sie nach `/Applications` oder `~/Applications` und öffne sie. **Dieser Build ist lokal signiert und hat keine Apple-Notarisierung.** macOS kann den Start blockieren. Falls die Herkunft unklar ist, behalte deine Sicherheitseinstellungen bei und prüfe den Quellcode, bevor du die App selbst erstellst.
3. Wähle unter **Verbindungen** die Option **App-Passwort abrufen**. Gib dem Testordner auf der [WebDAV-Seite von 123Pan](https://www.123pan.com/thirdPartyMount/?source_page=tool) nur die erforderlichen Rechte. Übernimm die dort angezeigten Kontodaten und das **App-Passwort**. Die Standardadresse lautet `https://webdav.123pan.cn/webdav`. Das App-Passwort wird im Anmeldeschlüsselbund gespeichert.
4. Wähle **Testen und sichern** und dann **Mein Laufwerk** → **Finder-Ort aktivieren**. Aktiviere bei Aufforderung die Finder-Erweiterung. Öffne **123云盘** in der Seitenleiste und kopiere eine kleine Datei hinein. Zum Hochladen brauchst du Schreibzugriff.

Warte vor einem Update, bis alle Übertragungen in der App und im Finder beendet sind. Beende die alte App und ersetze sie am bisherigen Speicherort. Behalte den Finder-Ort und den Schlüsselbund bei. Wähle bei einer erneuten Anmeldung **Derselbe Ordner** nur, wenn Konto und freigegebener Ordner übereinstimmen. Brich im Zweifelsfall ab.

## Im Finder arbeiten

| Ziel | So geht’s |
| --- | --- |
| Offline arbeiten | Klicke mit gedrückter Ctrl-Taste auf eine Datei und wähle **Geladen behalten** oder **Bis Datum behalten …**. Warte den Download ab. **Nicht mehr lokal behalten** übergibt die Datei wieder der normalen Cache-Verwaltung. |
| Platz schaffen | Nutze **Lokale Finder-Kopien entfernen** oder „Download entfernen“ im Finder. **Lokaler Speicher** zeigt die letzten Uploads. Nach 24 Stunden ohne Zugriff fordert die App standardmäßig die Freigabe temporärer Downloads an. macOS bestimmt den Zeitpunkt. |
| Ein Projekt prüfen | Öffne **Übertragungen** → **Upload-Stapel**. Sichere beim Hochladen die Dateiliste mit **Lokalen SHA-256 sichern** und führe anschließend die Prüfung über **Stapelprüfung** aus. |
| Versehentliche Änderungen verhindern | Beginne mit **Nur lesen**. Für beschreibbare Ordner gibt es **Löschschutz aktivieren (7 Tage)**. Geschützte Einträge unter **Zuletzt gelöscht** belegen Speicher in der Cloud. |
| Im Hintergrund starten | Aktiviere unter **Einstellungen** die Optionen **MochiMount bei Anmeldung öffnen** und **Hauptfenster bei Anmeldung ausblenden**. **Finder-Ort beim Start von MochiMount aktivieren** lässt sich getrennt einstellen. |

**Beim Löschen kann eine Datei auch aus der Cloud und von anderen Geräten verschwinden.** Entferne nur den Download, wenn du Platz brauchst. Beim Ziehen auf ein anderes Volume kann eine Kopie entstehen, während das Original weiter synchronisiert wird. Sichere wichtige Dateien zusätzlich an einem unabhängigen Ort.

## Ist der Upload angekommen?

- **Eine leere Warteschlange** bedeutet, dass bei der letzten Prüfung keine offenen Aufgaben bekannt waren. Der Finder verwaltet Änderungen in beide Richtungen.
- **Größe beim Upload gleich** bestätigt die vom Server gemeldete Bytezahl zum Zeitpunkt des Uploads. **Cloud erneut prüfen** aktualisiert die Metadaten.
- **Cloud-Kopie prüfen** lädt die gesamte Datei erneut. Stimmt der SHA-256-Wert mit dem des Originals überein, erscheint **Inhalt verifiziert**. Ohne gespeicherten Ausgangswert kannst du die Prüfsumme selbst mit dem Original vergleichen. Bei einer 1-GB-Datei fallen rund 1 GB zusätzliche Downloads an.

Behalte bei einem Verbindungsabbruch das Original. Downloads in der App können fortgesetzt werden, wenn der Server Version und Bytebereich bestätigt. Beim erneuten Hochladen wird die ganze Datei gesendet. Der Finder plant seine Übertragungen selbst. Prüfe vor einem neuen Versuch den Zielordner.

## Neu in 1.0

Zeigt „Über MochiMount“ noch Build 41 an, installiere die aktuelle ZIP-Datei. Wenn die Gegenstelle die sichere Verbindung nachweislich ohne Vorwarnung beendet, prüft die App die Verbindung nach einer Pause erneut. Dabei liest sie nur Verzeichnisinformationen. Zertifikatsprobleme und unklare TLS-Fehler erfordern weiterhin eine Prüfung.

**Build 42** zeigt unter **Sync-Probleme** die aktuellen Finder-Aufgaben, offene Prüffälle und frühere Ereignisse getrennt an. Unvollständige Prüfungen bleiben als ungeklärt markiert und werden wiederholt. Alte Ordnerzuordnungen werden nur bei übereinstimmenden Kennungen repariert. Prüfe Quelle und Ziel, bevor du mit **Ausblenden** einen Eintrag und seine passenden früheren Wiederholungen archivierst. Ein abgelehnter Schreibvorgang bleibt als solcher erkennbar.

App, Menüleiste, Finder-Aktionen und Hinweise folgen den bevorzugten Sprachen von macOS. Die neun Optionen oben enthalten beide chinesischen Schriftvarianten. Ohne passende Sprache verwendet die App Englisch. Der Ort im Finder heißt in allen Sprachen **123云盘**.

## Aus dem Quellcode erstellen

Du brauchst einen Mac mit Apple Chip, einer aktuellen Swift-Toolchain, dem macOS SDK und Python 3.

```sh
git clone https://github.com/Wiiokk/MochiMount.git
cd MochiMount
git switch --detach v1.0
bash Scripts/test.sh
bash Scripts/test-localizations.sh
bash Scripts/build-app.sh
```

Die fertige App liegt unter `dist/v1.0/MochiMount.app`. Starte dieses Paket, um die Finder-Integration zu testen. Dem einzelnen Swift-Programm fehlen die eingebettete Erweiterung und die Sprachressourcen.

MochiMount ist ein unabhängiges Projekt. Du benötigst WebDAV-Zugang bei 123Pan. Der Anbieter bestimmt die verfügbaren Dienste und Zugriffsrechte. Die MIT-Lizenz erlaubt Änderungen und kommerzielle Nutzung unter Beibehaltung der Urheberrechts- und Lizenzhinweise.

[Mitentwickeln](../../CONTRIBUTING.md) · [Sicherheit](../../SECURITY.md) · [MIT-Lizenz](../../LICENSE)
