# npm-dyndns-updater

Kleiner Docker-Container, der eine Access-List in Nginx Proxy Manager (NPM) automatisch
auf die aktuelle IPv4-Adresse eines DynDNS-Hosts setzt. Die Aktualisierung erfolgt über
die offizielle NPM-REST-API; NPM regeneriert dadurch seine nginx-Konfigurationen und
lädt nginx neu.

Der Container:
- löst regelmäßig einen DynDNS-Hostnamen per `getent ahosts` auf (erster IPv4-Treffer),
- liest beim Start die aktuelle `allow`-Adresse der Access-List einmalig per API und
  cached sie lokal,
- erzwingt beim ersten Sync pro Prozessstart einen `PUT` samt Verifikation, damit NPM
  die nginx-Configs auch bei bereits passender IP neu erzeugt (`FORCE_SYNC_ONCE`, Default `1`),
- ruft die API danach nur bei einer IP-Änderung oder optional periodischer
  Reconciliation (`RECONCILE_INTERVAL_SECONDS`) auf,
- setzt bei einer Änderung alle `allow`-Einträge auf die neue IP (oder ergänzt einen,
  falls keiner existiert), behält andere Direktiven bei und dedupliziert die Clients,
- schreibt die vollständige Client-Liste per `PUT` zurück und verifiziert das Ergebnis
  anschließend per `GET`.

## Voraussetzungen

- Nginx Proxy Manager mit erreichbarer REST-API (z.B. `http://npm.example.com:81/api`).
- NPM-API-Zugangsdaten (`NPM_IDENTITY` / `NPM_SECRET`, i.d.R. Login-E-Mail und Passwort).
- Netzwerkzugriff des Containers auf die NPM-API.
- Docker Compose ist installiert.

Es werden **kein** Docker-Socket, **kein** NPM-`data`-Volume und **kein** `sqlite3` benötigt.
Der Container schreibt nicht direkt in NPMs Datenbank und führt kein `nginx -s reload` aus.

## Konfiguration

1. Repository klonen:

   ```bash
   git clone https://github.com/begauns/npm-dyndns-updater.git
   cd npm-dyndns-updater
   ```

2. `.env` aus Template erstellen:

   ```bash
   cp .env.example .env
   ```

3. `.env` bearbeiten und eigene Werte eintragen, z.B.:

   ```env
   DDNS_HOST=your-dyndns-hostname-here
   ACCESS_LIST_NAME=Your-Access-List-Name
   NPM_API_URL=http://npm.example.com:81/api
   NPM_IDENTITY=your-npm-email@example.com
   NPM_SECRET=your-npm-password
   CHECK_INTERVAL_SECONDS=300
   FORCE_SYNC_ONCE=1
   RECONCILE_INTERVAL_SECONDS=3600
   ```

   - `DDNS_HOST`: DynDNS-Hostname (Pflicht)
   - `ACCESS_LIST_NAME`: Exakter Name der Access-List in NPM (Pflicht; muss eindeutig sein)
   - `NPM_API_URL`: NPM-API-Basis-URL inklusive `/api` (Pflicht); nur über LAN, VPN oder HTTPS nutzen, da das NPM-Admin-Passwort übertragen wird
   - `NPM_IDENTITY`: NPM-API-Identität, i.d.R. die Login-E-Mail (Pflicht)
   - `NPM_SECRET`: NPM-API-Secret, i.d.R. das Passwort (Pflicht)
   - `CHECK_INTERVAL_SECONDS`: Prüfintervall in Sekunden (optional, Standard: `300`)
   - `FORCE_SYNC_ONCE`: beim ersten Sync pro Prozessstart `PUT` + Verifikation erzwingen, auch wenn die IP bereits passt (`0`/`1`, Standard: `1`); nur `0` oder `1` erlaubt
   - `RECONCILE_INTERVAL_SECONDS`: optionale periodische API-Reconciliation in Sekunden (Standard: `3600`, `0` deaktiviert)

   Fehlende Pflichtvariablen brechen den Start mit einer klaren Fehlermeldung ab.
   `.env` ist in `.gitignore` eingetragen und darf nicht eingecheckt werden.

## Variante 1: Lokales Build

Diese Variante baut das Image aus dem mitgelieferten `Dockerfile` lokal.

```bash
docker compose build
docker compose up -d
```

## Variante 2: Fertiges Image von GHCR

Diese Variante nutzt das bereits gebaute Image aus GitHub Container Registry (GHCR):

- Image: `ghcr.io/begauns/npm-dyndns-updater:api-v1`

Start:

```bash
docker compose -f docker-compose.image.yml up -d
```

## Funktionsweise im Detail

- Das Script `update.sh` läuft in einer Endlosschleife mit einem Intervall von
  `CHECK_INTERVAL_SECONDS`.
- Pro Durchlauf:
  1. Der DynDNS-Hostname aus `DDNS_HOST` wird per `getent ahosts` in eine IPv4-Adresse
     aufgelöst.
  2. Beim Start (oder solange noch kein Cache existiert) wird per `POST /tokens` ein
     Token geholt, die Access-List über exakten Namen gesucht (genau ein Treffer; bei
     0 oder mehreren Treffern wird ein Fehler geloggt und nichts geraten) und per
     `GET /nginx/access-lists/{id}?expand=clients,items` gelesen. Die aktuelle
     `allow`-Adresse wird lokal gecacht.
  3. Mit `FORCE_SYNC_ONCE=1` (Standard) wird beim ersten Sync pro Prozessstart auch bei
     bereits passender IP ein `PUT` mit anschließender Verifikation ausgeführt, damit
     NPM die nginx-Configs neu erzeugt und reloadet. Der erzwungene Sync gilt erst nach
     erfolgreichem `PUT` + Verifikation als erledigt; bei Fehlern wird es im nächsten
     Intervall erneut versucht.
  4. Ist die aufgelöste IP identisch mit dem Cache und ist kein initialer Sync mehr
     ausstehend, erfolgt kein weiterer API-Aufruf (außer optionaler Reconciliation).
  5. Bei einer IP-Änderung wird die Access-List erneut gelesen, alle Clients mit
     `directive: "allow"` erhalten die neue IP (falls kein `allow` existiert, wird ein
     Eintrag ergänzt), andere Direktiven bleiben erhalten und gleiche
     Adresse/Direktive-Paare werden dedupliziert.
  6. Die vollständige Client-Liste wird per `PUT /nginx/access-lists/{id}` geschrieben.
     Danach wird per `GET` verifiziert, dass die neue IP als `allow` enthalten ist.
  7. Schlägt ein API-Aufruf fehl, wird der Fehler geloggt, der Cache zurückgesetzt und
     der nächste Durchlauf versucht es erneut (auch nach einem PUT mit anschließend
     fehlgeschlagener Verifikation).
  8. Optional prüft `RECONCILE_INTERVAL_SECONDS` den API-Zustand auch ohne IP-Wechsel
     periodisch und korrigiert externe Abweichungen; `0` deaktiviert das.
  9. Bei `SIGTERM`/`SIGINT` werden laufende Wartezeiten und aktive `curl`-Aufrufe
     abgebrochen; vor jedem API-Schritt wird ein Abbruch geprüft.
- Tokens, Secrets und Passwörter werden nicht geloggt; das Script läuft ohne `set -x`.
  Die NPM-API-URL sollte wegen der Übertragung des Admin-Passworts nur im LAN, per VPN
  oder über HTTPS erreichbar sein.
- Der Container läuft als unprivilegierter Benutzer; Zugangsdaten werden nur zur Laufzeit
  über Environment-Variablen übergeben und nicht ins Image geschrieben. Tokens werden
  nicht in Prozess-Argumenten geführt; der Authorization-Header liegt nur temporär in
  einer Datei mit Rechten `0600` im temporären Arbeitsverzeichnis und wird danach
  gelöscht.
