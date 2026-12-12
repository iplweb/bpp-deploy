# Dokumentacja eksploatacyjna instalacji BPP

Ten dokument opisuje, jak działa instalacja BPP postawiona z `bpp-deploy`, jak ją
aktualizować, jak robi się kopie zapasowe i jak odtworzyć system na czystej maszynie.
Jest napisany dla **informatyka uczelni albo firmy, która nie zna BPP**, ale
swobodnie administruje Linuksem i Dockerem. Można go czytać i drukować bez reszty
dokumentacji: najważniejsze rzeczy są tutaj, a szczegóły mają odnośniki.

Dokument ma dwie warstwy:

- **część ogólna** (ta strona): to, co jest wspólne dla każdej instalacji,
- **załącznik klienta**: dane jednej konkretnej instalacji (hosty, ścieżki, gdzie
  leżą kopie, kto ma dostęp, znane ryzyka). Szablon jest
  [na końcu strony](#szablon-zalacznika-klienta). Załącznik zawiera dane
  instytucji, więc **nie trafia do tego publicznego repozytorium**: przekazuje go
  wykonawca bezpośrednio uczelni.

!!! danger "W tym dokumencie nie ma żadnych haseł ani kluczy"
    Ani część ogólna, ani załącznik nie zawierają wartości sekretów. Opisują tylko,
    **gdzie** sekret leży i **kto** ma do niego dostęp. Sekrety przekazuje się osobną,
    bezpieczną drogą (np. menedżer haseł instytucji, osobiście).

## 1. Cel i zakres {#cel}

Umowy na opiekę nad BPP zwykle zobowiązują wykonawcę do przekazania dokumentacji
eksploatacyjnej. Typowy zapis brzmi mniej więcej tak:

> Wykonawca przekaże Zamawiającemu dokumentację eksploatacyjną instalacji BPP,
> obejmującą opis architektury i konfiguracji oraz procedury aktualizacji,
> wykonywania kopii zapasowych i odtwarzania systemu, w zakresie umożliwiającym
> przejęcie opieki przez inny podmiot dysponujący odpowiednimi kwalifikacjami.
> Wykonawca aktualizuje dokumentację po każdej istotnej zmianie konfiguracji.

Ten dokument (razem z załącznikiem) jest odpowiedzią na taki zapis. Sprawdzian jest
prosty: **kompetentny administrator Linux/Docker, mając tylko ten dokument, dostęp do
serwera i dostęp do kopii, ma umieć przejąć system, zaktualizować go i odtworzyć
z kopii na czystej maszynie.**

| Rozdział | Na jakie pytanie odpowiada |
|---|---|
| [2. BPP w pigułce](#bpp-w-pigulce) | Co to za system i z czego się składa |
| [3. Architektura](#architektura) | Jakie kontenery, sieci, wolumeny, dokąd płyną dane |
| [4. Konfiguracja](#konfiguracja) | Gdzie są pliki, które zmienne są krytyczne, gdzie są sekrety |
| [5. Dostęp administracyjny](#dostep) | Kto i jak się loguje |
| [6. Monitoring i logi](#monitoring) | Skąd wiadomo, że coś nie działa |
| [7. Zadania okresowe](#zadania-okresowe) | Co system robi sam w nocy |
| [8. Aktualizacje](#aktualizacje) | Jak aktualizować, sprawdzić i wycofać |
| [9. Kopie zapasowe](#kopie) | Co, kiedy, dokąd, jak szyfrowane, jak sprawdzić |
| [10. Odtworzenie na czystej maszynie](#odtworzenie) | Serwer przepadł — co robić |
| [11. Test odtworzenia](#test-odtworzenia) | Jak regularnie sprawdzać, że kopie działają |
| [12. Przejęcie opieki](#przejecie) | Co musi dostać nowa firma |
| [13. Typowe problemy](#typowe-problemy) | Objaw → co zrobić |
| [Szablon załącznika klienta](#szablon-zalacznika-klienta) | Dane konkretnej instalacji |

## 2. BPP w pigułce {#bpp-w-pigulce}

**BPP (Bibliografia Publikacji Pracowników)** to aplikacja WWW (Django + PostgreSQL),
w której uczelnia prowadzi bibliografię dorobku pracowników, liczy punkty i wysyła
dane do PBN. Kod jest otwarty (licencja MIT) i leży w dwóch publicznych
repozytoriach:

| Repozytorium | Co zawiera |
|---|---|
| [iplweb/bpp](https://github.com/iplweb/bpp) | Kod aplikacji. Z niego powstają gotowe obrazy Dockera `iplweb/bpp_*` publikowane na Docker Hubie. |
| [iplweb/bpp-deploy](https://github.com/iplweb/bpp-deploy) | **Warstwa wdrożeniowa**: pliki Docker Compose, `Makefile`, skrypty (kopie, odtworzenie, aktualizacje), szablony konfiguracji, monitoring. To repozytorium jest sklonowane na serwerze. |

Na serwerze **nie buduje się** aplikacji: Docker pobiera gotowe obrazy. Administrator
pracuje prawie wyłącznie poleceniami `make` wydawanymi w katalogu `bpp-deploy`.
`make help` wypisuje wszystkie polecenia, a [Najważniejsze komendy](komendy.md)
grupują je tematycznie.

Wymagania serwera: Linux z Dockerem Engine i pluginem Compose v2.20+, `make`, `git`.
Minimum 12 GB RAM (zalecane 16 GB+), 2 rdzenie (zalecane 4+), minimum 40 GB dysku
(zalecane 60 GB+) plus miejsce na bazę i kopie. Szczegóły:
[Instalacja](../instalacja/index.md).

## 3. Architektura {#architektura}

### 3.1. Kontenery (usługi)

Wszystko działa w kontenerach Dockera, uruchamianych jednym projektem Docker Compose.
Plik `docker-compose.yml` tylko dołącza (`include:`) pliki składowe:

| Plik | Usługi |
|---|---|
| `docker-compose.infrastructure.yml` | `webserver` (nginx z WAF ModSecurity/OWASP CRS), `webserver-init`, `redis` |
| `docker-compose.database.yml` | `dbserver` (PostgreSQL) — albo `docker-compose.database.external.yml`, gdy baza stoi na osobnym serwerze ([baza zewnętrzna](../konfiguracja/baza-zewnetrzna.md)) |
| `docker-compose.pgbouncer.yml` | `pgbouncer` (pula połączeń dla appservera) |
| `docker-compose.application.yml` | `appserver`, `authserver`, `ofelia` (cron), `autoheal`; za profilami: `certbot`, `html2docx`, `grobid`, `motyw-kompilator` |
| `docker-compose.workers.yml` | `workerserver` (Celery), `denorm-queue`, `celerybeat`, `flower`; za profilem: `workerserver-status` |
| `docker-compose.monitoring.yml` | `netdata`, `loki`, `alloy`, `grafana`, `dozzle` |
| `docker-compose.backup.yml` | `backup-runner` (orkiestrator kopii), `rclone` (wysyłka kopii) |

Rola każdej usługi w jednym zdaniu:

| Usługa | Co robi | Czy krytyczna dla użytkowników |
|---|---|---|
| `webserver` | nginx: HTTPS, pliki statyczne, WAF, reverse proxy do appservera | tak |
| `appserver` | aplikacja Django (gunicorn); przy starcie wykonuje migracje bazy | tak |
| `dbserver` | PostgreSQL — **jedyne miejsce z danymi bibliografii** | tak |
| `pgbouncer` | pula połączeń appserver → baza | tak |
| `redis` | cache, sesje użytkowników, kolejka Celery | tak |
| `workerserver` | zadania w tle (eksporty, raporty, wysyłka do PBN, denormalizacja) | częściowo |
| `denorm-queue` | przekazuje zmiany z bazy (`LISTEN`) do kolejki; **zawsze jedna instancja** | częściowo |
| `celerybeat` | harmonogram zadań Celery | częściowo |
| `authserver` | sprawdza logowanie przed panelami administracyjnymi (Grafana, Netdata, Dozzle, Flower) | nie |
| `ofelia` | cron dla kontenerów: kopie, nocne restarty, zadania konserwacyjne | pośrednio (kopie!) |
| `autoheal` | restartuje kontenery, których healthcheck zgłasza błąd | nie |
| `backup-runner` | orkiestruje nocną kopię (sam nic ciężkiego nie robi, woła `docker exec`) | nie, ale bez niego nie ma kopii |
| `rclone` | wysyła kopie na zdalny magazyn | nie, ale bez niego nie ma kopii poza serwerem |
| `netdata`, `loki`, `alloy`, `grafana`, `dozzle`, `flower` | metryki, logi i alerty | nie |

Pełny opis: [Usługi i przepływ danych](../architektura/uslugi.md),
[Healthchecks i autoheal](../architektura/healthchecks-autoheal.md).

### 3.2. Sieci i porty

- Na zewnątrz wystawiony jest **tylko** `webserver`: porty **80/tcp**, **443/tcp**
  i **443/udp** (HTTP/3). Żaden inny kontener nie publikuje portu na hoście, także
  PostgreSQL i Redis.
- Kontenery rozmawiają ze sobą w domyślnej sieci projektu Compose
  (`<projekt>_default`). Dodatkowo jest sieć wewnętrzna bez wyjścia do internetu
  `motyw-kompilator` (tylko appserver ↔ kompilator motywów).
- Panele administracyjne (`/grafana/`, `/netdata/`, `/dozzle/`, `/flower/`) są
  dostępne przez HTTPS pod adresem BPP, ale tylko po zalogowaniu kontem
  **superużytkownika BPP**.
- Kilka kontenerów ma dostęp do gniazda Dockera (`/var/run/docker.sock`): `ofelia`,
  `autoheal`, `backup-runner`, `netdata`, `alloy`, `dozzle`. To konieczne do ich
  pracy (restarty, `docker exec`, zbieranie logów i metryk).
- Zapora hosta: wystarczy wpuścić SSH (dla administratora) oraz 80 i 443 (tcp i udp).
  Ruch wychodzący: patrz [zależności zewnętrzne](#zaleznosci-zewnetrzne).

### 3.3. Wolumeny (gdzie leżą dane) {#wolumeny}

Dane trzymane są w nazwanych wolumenach Dockera. Na hoście mają nazwy
`<COMPOSE_PROJECT_NAME>_<wolumen>` (projekt = nazwa katalogu konfiguracyjnego).

| Wolumen | Zawartość | Czy jest w kopii |
|---|---|---|
| `postgresql_data` | baza danych PostgreSQL | **tak** — jako `pg_dump` (`db-backup-*.tar.gz`) |
| `media` | pliki wgrane przez użytkowników (PDF-y, załączniki) | **tak** — `media-backup-*.tar.gz` |
| `staticfiles` | pliki statyczne (CSS, JS) | nie — odtwarzane z obrazu appservera przy każdym starcie |
| `redis` | cache, sesje, kolejka | nie — po odtworzeniu użytkownicy logują się ponownie |
| `grafana_data`, `loki_data`, `netdata_lib`, `netdata_cache` | historia logów i metryk | nie ([można przenieść ręcznie](backup-i-rclone.md#co-nie-jest-backupowane-przez-make-backup)) |
| `acme-challenge`, `nginx_access_log` | pliki robocze nginx / Let's Encrypt | nie |

Poza wolumenami dane leżą w **trzech katalogach na hoście** — patrz
[4.1](#trzy-katalogi).

### 3.4. Przepływ danych

```
Przeglądarka ──HTTPS──> webserver (nginx + WAF) ──> appserver (Django) ──> pgbouncer ──> dbserver
                              │                         │
                              │ pliki statyczne/media   └──> redis ──> workerserver (Celery)
                              v                                              ^
                        wolumeny staticfiles, media        dbserver ──LISTEN──> denorm-queue

ofelia (cron) ──> zadania w kontenerach, nocne restarty, o 01:45 backup-runner
backup-runner ──docker exec──> pg_dump w dbserver ──> tar ──> katalog kopii na hoście
              ──docker exec──> rclone ──> magazyn zdalny (zaszyfrowany)
kontenery ──logi──> alloy ──> loki ──> grafana;   host + kontenery ──metryki──> netdata ──> ntfy
```

### 3.5. Zależności zewnętrzne {#zaleznosci-zewnetrzne}

Serwer potrzebuje dostępu wychodzącego do poniższych usług. Kolumna „Bez niej” mówi,
co przestaje działać, gdy usługa jest niedostępna.

| Usługa | Do czego | Bez niej |
|---|---|---|
| Docker Hub (`hub.docker.com`) | pobieranie obrazów przy aktualizacji i odtworzeniu | nie da się zaktualizować; odtworzenie możliwe z [archiwum obrazów](backup-i-rclone.md#archiwum-obrazow) |
| GitHub (`github.com`) | `git pull` repozytorium `bpp-deploy` | nie da się zaktualizować warstwy wdrożeniowej; repo jest też w archiwum obrazów (`git bundle`) |
| Magazyn kopii zdalnych (rclone: np. Dropbox, Google Drive, S3, SFTP) | kopie poza serwerem | kopie zostają tylko lokalnie |
| Serwer SMTP (`EMAIL_URL`) | poczta z BPP (reset hasła, powiadomienia) | żaden e-mail nie wychodzi |
| PBN (Polska Bibliografia Naukowa) | wysyłka i pobieranie danych publikacji | integracja z PBN nie działa, reszta BPP tak |
| ORCID, Clarivate, DSpace, CrossRef | integracje konfigurowane w BPP (jeśli używane) | dana integracja |
| Let's Encrypt (tylko tryb `letsencrypt`) | odnawianie certyfikatu | certyfikat wygaśnie |
| ntfy.sh | alerty Netdaty na telefon | brak alertów push |
| GlitchTip/Sentry, Rollbar | zgłaszanie błędów aplikacji i wyników kopii | brak powiadomień |
| Healthchecks.io | alarm „kopia nie przyszła” | brak tego alarmu |
| Freshdesk, Google Analytics (opcjonalnie) | widget pomocy, statystyki | dany dodatek |

Które z tych usług są używane w danej instalacji i na czyich kontach są założone,
mówi załącznik klienta.

## 4. Konfiguracja {#konfiguracja}

### 4.1. Trzy katalogi na hoście {#trzy-katalogi}

| Katalog | Przykład | Zawartość |
|---|---|---|
| Repozytorium `bpp-deploy` | `~/bpp-deploy` | pliki Compose, `Makefile`, `mk/`, `scripts/`, `defaults/` (szablony). Aktualizowane przez `git pull`. Zawiera mały plik `.env` z dwiema zmiennymi: `BPP_CONFIGS_DIR` i `COMPOSE_PROJECT_NAME` (przy bazie zewnętrznej także `BPP_DATABASE_COMPOSE`). |
| Katalog konfiguracyjny (`BPP_CONFIGS_DIR`) | `~/publikacje-uczelnia` | **konfiguracja tej instalacji**: `.env` z sekretami, certyfikaty (`ssl/`, `letsencrypt/`), `rclone/rclone.conf`, konfiguracja monitoringu, `postgresql/autotune.env`, `logs/`. Leży **poza** repozytorium. |
| Katalog kopii (`DJANGO_BPP_HOST_BACKUP_DIR`) | `~/backups` | lokalne kopie: bazy, mediów, konfiguracji, archiwum obrazów. |

Szczegóły: [Struktura katalogów](../konfiguracja/struktura-katalogow.md),
[Architektura konfiguracji](../konfiguracja/architektura.md).

### 4.2. Jak powstaje konfiguracja

- Przy pierwszym `make` skrypt `init-configs` tworzy katalog konfiguracyjny, losuje
  hasła i klucze i zapisuje `.env`. **Na istniejącej instalacji ani przy
  odtwarzaniu nie uruchamia się `make init-configs` ręcznie** — patrz
  [10](#odtworzenie).
- Szablony z `defaults/` są kopiowane do katalogu konfiguracyjnego tylko, gdy pliku
  brakuje. Wyjątek: kilka plików monitoringu (dashboardy Grafany, `alloy/config.alloy`,
  `netdata/netdata.conf`, `loki/local-config.yaml` i pokrewne) jest **nadpisywanych
  przy każdym `make up`**. Ich nie edytuje się ręcznie; ustawienia zmienia się
  zmiennymi w `.env`. Lista: [Architektura konfiguracji](../konfiguracja/architektura.md#pliki-force-syncowane-nadpisywane-przy-kazdym-deploy).
- `make up` sam pilnuje, by `.env` i jego kopie miały prawa `0600`.
- Zmienne, o których decyduje operator (e-mail administratora, SSL, powiadomienia,
  katalog kopii), zmienia się kreatorem `make configure`, a sprawdza
  `make config-check`. Lista: [Zmienne operatora](../konfiguracja/zmienne.md).
- Zmiana w `.env` działa po `make up` (kontenery czytają `.env` przy tworzeniu).
  Wyjątek: zmienne kopii zapasowych (`DJANGO_BPP_BACKUP_*`, `DJANGO_BPP_RCLONE_*`)
  są czytane co noc z pliku.

### 4.3. Zmienne krytyczne

Wszystkie poniższe leżą w `$BPP_CONFIGS_DIR/.env` (chyba że zaznaczono inaczej).

| Zmienna | Po co | Co się stanie, gdy zginie lub się zmieni |
|---|---|---|
| `DJANGO_BPP_FIELD_ENCRYPTION_KEY` | klucz szyfrujący sekrety integracji w bazie (token PBN, tokeny PBN użytkowników, hasło Clarivate, sekret ORCID, hasło DSpace) | **Najważniejszy klucz instalacji.** Bez niego odtworzona baza działa, ale te sekrety są nieczytelne i trzeba je wpisać od nowa, a użytkownicy muszą ponownie zalogować się do PBN. Nigdy nie generować nowego „na próbę”. [Szczegóły](../konfiguracja/architektura.md#klucz-szyfrowania-sekretow-integracji-django_bpp_field_encryption_key) |
| `DJANGO_BPP_DB_NAME`, `_USER`, `_PASSWORD`, `_HOST`, `_PORT` | połączenie z bazą | aplikacja nie połączy się z bazą |
| `DJANGO_BPP_SECRET_KEY` | klucz Django (podpisy sesji, tokenów) | zmiana wyloguje wszystkich i unieważni linki resetu hasła |
| `DJANGO_BPP_HOSTNAME` (lub `DJANGO_BPP_HOSTNAMES`), `DJANGO_BPP_CSRF_EXTRA_ORIGINS` | adres(y) serwisu | przy złej wartości strona odrzuca żądania (400/403) |
| `DJANGO_BPP_MEDIA_ROOT=/mediaroot` | pliki użytkowników trafiają do wolumenu `media` | bez niej pliki lądują poza wolumenem i poza kopią |
| `DJANGO_BPP_HOST_BACKUP_DIR` | katalog kopii na hoście | — |
| `DJANGO_BPP_RCLONE_REMOTE` | nazwa remote'a rclone dla kopii zdalnej (domyślnie `backup_enc:`) | kopia zdalna nie wyjdzie |
| `DJANGO_BPP_BACKUP_ENABLED`, `DJANGO_BPP_BACKUP_KEEP_LAST`, `DJANGO_BPP_RCLONE_KEEP_MONTHS` | włącznik nocnej kopii, retencja lokalna i zdalna | — |
| `DOCKER_VERSION` | przypięta wersja obrazów BPP (brak = `latest`) | — |
| `DJANGO_BPP_POSTGRESQL_VERSION` | wersja PostgreSQL | **nie zmieniać ręcznie o wersję główną** — tylko `make upgrade-postgres` |
| `EMAIL_URL` | serwer poczty wychodzącej | poczta nie wychodzi |
| `DJANGO_BPP_SSL_MODE` | `manual` (certyfikat w `ssl/`) albo `letsencrypt` | — |
| `NTFY_TOPIC`, `SENTRY_DSN`, `ROLLBAR_ACCESS_TOKEN`, `DJANGO_BPP_HEALTHCHECKS_PING_KEY` | kanały powiadomień | brak alertów |
| `BPP_INFRA_FILES_HASH` | suma kontrolna zapisywana przez `make up` | nie edytować |
| `BPP_CONFIGS_DIR`, `COMPOSE_PROJECT_NAME` (w `.env` **repozytorium**) | gdzie jest konfiguracja i jak nazywa się projekt | zła nazwa projektu = Compose „nie widzi” istniejących wolumenów i stawia pustą instalację |

### 4.4. Gdzie są sekrety {#sekrety}

| Sekret | Gdzie leży | Uwagi |
|---|---|---|
| `.env` instalacji (hasło bazy, `DJANGO_BPP_SECRET_KEY`, `DJANGO_BPP_FIELD_ENCRYPTION_KEY`, tokeny powiadomień, SMTP) | `$BPP_CONFIGS_DIR/.env` (0600) | archiwizowany co noc w `config-backup-*.tar.gz` |
| Konfiguracja rclone z hasłem szyfrowania kopii (`crypt`) i tokenem magazynu | `$BPP_CONFIGS_DIR/rclone/rclone.conf` (0600) | też w `config-backup-*`, ale ta kopia sama jest zaszyfrowana tym hasłem — **hasło `crypt` (i drugie hasło/sól, jeśli ustawione) musi leżeć także poza serwerem** |
| Klucz prywatny certyfikatu | `$BPP_CONFIGS_DIR/ssl/` albo `letsencrypt/` | w `config-backup-*` |
| Sekrety integracji (PBN, ORCID, Clarivate, DSpace) | w bazie, zaszyfrowane `DJANGO_BPP_FIELD_ENCRYPTION_KEY` | wpisywane w BPP: Redagowanie → Uczelnia |
| Konta superużytkowników BPP | w bazie | `make createsuperuser`, `make changepassword` |
| Klucze SSH administratorów | na hoście (`~/.ssh/authorized_keys`) | poza BPP |

!!! danger "Kto ma kopię, ma dane i klucz"
    Archiwum `config-backup-*` zawiera `.env` z kluczem szyfrowania. Katalog kopii
    i magazyn zdalny trzeba chronić tak samo jak sam serwer.

## 5. Dostęp administracyjny {#dostep}

- **SSH do serwera.** Administrator loguje się na konto, które jest właścicielem
  katalogów z [4.1](#trzy-katalogi) i należy do grupy `docker`. Do codziennej pracy
  (`make up`, kopie, logi) `sudo` nie jest potrzebne. `sudo` jest potrzebne do
  aktualizacji systemu, Dockera i do restartu hosta. Zalecenia: konta imienne,
  logowanie tylko kluczem, osobny klucz dla każdej osoby. Kto ma dostęp do grupy
  `docker`, ma w praktyce uprawnienia roota na hoście.
- **Panele WWW** (`https://<adres>/grafana/`, `/netdata/`, `/dozzle/`, `/flower/`):
  konto superużytkownika BPP. Nowe konto: `make createsuperuser`.
- **Baza danych:** z serwera, `make dbshell-psql` (psql) albo `make dbshell`
  (powłoka Django). Port bazy nie jest wystawiony na zewnątrz.
- **Powłoka w kontenerach:** `make shell` (appserver), `make shell-dbserver`,
  `make shell-workerserver`.
- **Magazyn kopii zdalnych:** konto w usłudze magazynu (np. Dropbox) + hasło `crypt`.
  Kto je ma, opisuje załącznik klienta.

## 6. Monitoring i logi {#monitoring}

| Narzędzie | Co pokazuje | Jak się dostać |
|---|---|---|
| `make health` | stan kontenerów + błędy z ostatnich 5 minut | SSH |
| `make ps`, `make logs-<usługa>` | lista kontenerów, logi (np. `make logs-appserver`, `make logs-celery`, `make logs-dbserver`) | SSH |
| `make doctor` | menu testów: poczta, ntfy, Rollbar, GlitchTip, stan usług, pełny cykl kopii | SSH |
| Netdata | metryki hosta, kontenerów, PostgreSQL i nginx co sekundę; alerty push na telefon (ntfy) | `/netdata/` |
| Grafana + Loki | przeszukiwanie logów wszystkich kontenerów, dashboardy PostgreSQL i WAF | `/grafana/` |
| Dozzle | logi na żywo | `/dozzle/` |
| Flower | zadania Celery | `/flower/` |
| GlitchTip / Rollbar | błędy aplikacji + wynik każdej nocnej kopii (gdy skonfigurowane) | konto w usłudze |
| Healthchecks.io | alarm, gdy nocna kopia **nie przyszła** (gdy skonfigurowane) | konto w usłudze |

Kontrola po każdej zmianie: `make up` kończy się bramką zdrowia — wypisuje
`✓ Wszystkie uslugi zdrowe.` albo listę kontenerów w złym stanie.

Krótka kontrola okresowa (np. raz w tygodniu):

1. `make health` — wszystkie usługi `healthy`.
2. `ls -lt $DJANGO_BPP_HOST_BACKUP_DIR | head` — są dzisiejsze pliki
   `db-backup-`, `media-backup-`, `config-backup-`.
3. `make rclone-check` — kopia zdalna zgodna z lokalną.
4. `df -h` — wolne miejsce (archiwum obrazów potrzebuje ≥ 10 GB wolnego i ≤ 80% zajętości).
5. Ważność certyfikatu (przeglądarka albo `make ssl-sprawdz-lancuch` dla certyfikatów ręcznych).

Szczegóły: [Monitoring — przegląd](../monitoring/przeglad.md),
[Netdata i alerty](../monitoring/netdata-alerty.md),
[Logowanie](../monitoring/logowanie.md),
[Zgłaszanie błędów](../monitoring/bledy-aplikacji.md).

## 7. Zadania okresowe {#zadania-okresowe}

Harmonogram jest zapisany w etykietach kontenerów w plikach Compose (nie w crontabie
hosta) i wykonuje go kontener `ofelia`. Godziny w czasie polskim (`BPP_CRON_TZ`,
domyślnie `Europe/Warsaw`).

| Godzina | Zadanie |
|---|---|
| 22:00 | przebudowa denormalizacji |
| 01:30 | mapa strony (sitemap) |
| **01:45** | **nocna kopia zapasowa** (`backup-runner`) |
| 03:30, 04:30 | przeliczenia pomocnicze (`rebuild_kolejnosc`, `rebuild_autor_jednostka`) |
| 04:00–04:05 | odnowienie certyfikatu Let's Encrypt (tylko tryb `letsencrypt`) |
| 04:10 | rotacja logu dostępu nginx |
| 05:00–05:25 | nocne restarty appservera i workerów (zapobieganie wyciekom pamięci) |
| sobota 21:30 | synchronizacja z PBN |

Szczegóły: [Zadania okresowe (Ofelia)](../architektura/zadania-ofelia.md).

Na hoście może istnieć jeszcze **jeden** wpis w crontabie użytkownika, oznaczony
`# BPP-AUTOUPDATE` — strażnik automatycznej aktualizacji, jeśli ją włączono
([8.5](#autoupdate)). Inne wpisy w crontabie nie pochodzą z `bpp-deploy`; jeśli są,
opisuje je załącznik klienta.

## 8. Aktualizacje {#aktualizacje}

Są cztery rodzaje aktualizacji. Każdą wykonuje się w katalogu `bpp-deploy`.

| Co | Jak | Przerwa w działaniu |
|---|---|---|
| Aplikacja BPP (obrazy `iplweb/bpp_*`) | `make pull && make up` (z przypiętą wersją: najpierw `make zaspawaj-wersje TAG=…`) | ok. 1–3 min (restart aplikacji, migracje) |
| Warstwa wdrożeniowa (`bpp-deploy`) | `git pull && make up` | jak wyżej |
| PostgreSQL — wersja poprawkowa (np. 16.13 → 16.14) | zmiana `DJANGO_BPP_POSTGRESQL_VERSION` + `make pull && make up` | restart bazy |
| PostgreSQL — wersja główna (np. 16 → 18) | **tylko** `make upgrade-postgres` (zrzut i odtworzenie, z automatycznym wycofaniem przy błędzie) | dłuższa; zaplanować okno |
| System operacyjny, Docker, jądro | narzędzia systemu (`apt`) albo `make base-host-update-upgrade`; restart `make base-host-reboot` | restart hosta |

!!! warning "Przed restartem hosta sprawdź załącznik klienta"
    Niektóre serwery mają znane problemy ze startem po restarcie (np. błąd warstwy
    wirtualizacji). Załącznik klienta wymienia takie ograniczenia. Kontenery mają
    `restart: always`, więc po poprawnym starcie hosta BPP wstaje sam.

### 8.1. Procedura aktualizacji BPP krok po kroku

1. **Sprawdź stan wyjściowy:** `make health`, wolne miejsce `df -h`. Zapisz obecną
   wersję obrazów: `docker compose images` (albo wartość `DOCKER_VERSION` w `.env`).
2. **Uprzedź użytkowników**, jeśli aktualizacja jest w godzinach pracy
   ([przerwa techniczna z ostrzeżeniem](przerwa-techniczna.md):
   `make run-with-warning` wywiesza baner, wdraża i zdejmuje baner).
3. **Próba generalna na kopii bazy** (zalecana przed każdą większą aktualizacją):
   ```bash
   make test-upgrade                  # kandydat = najnowsza wersja z Docker Huba
   make test-upgrade TAG=202612.1412  # albo konkretna wersja
   ```
   Robi świeży zrzut bazy, stawia obok produkcji kopię („shadow stack”), wykonuje
   migracje nową wersją i sprawdza, czy aplikacja wstaje. Produkcja nie jest
   dotykana. Kod wyjścia `0` = można aktualizować. Potrzeba ok. 2,5× rozmiaru bazy
   wolnego miejsca i ok. 3,3 GB wolnej pamięci.
4. **Aktualizacja:**
   ```bash
   git pull                                # nowa wersja bpp-deploy
   make zaspawaj-wersje TAG=<nowa wersja>  # tylko gdy wersja jest przypięta
   make pull && make up
   ```
   `make up` zatrzymuje najpierw usługi korzystające z bazy, odtwarza kontenery,
   czeka, aż wszystkie będą zdrowe, i na końcu sprząta nieużywane obrazy
   (`docker system prune -af`, **bez** wolumenów). Baza, Redis i pgbouncer są
   restartowane tylko wtedy, gdy zmienił się ich obraz albo konfiguracja.
   Jeśli `make up` zapyta o nową zmienną, odpowiedz (Enter = pusta = funkcja wyłączona).
5. **Sprawdź:**
   - bramka zdrowia na końcu `make up`: `✓ Wszystkie uslugi zdrowe.`,
   - `make health`,
   - otwórz stronę główną i zaloguj się,
   - `make logs-appserver` — brak błędów przy starcie i migracjach,
   - po kilku minutach brak nowych błędów w GlitchTip/Rollbar.
6. **Zapisz** datę i wersję w historii zmian załącznika klienta.

### 8.2. Wycofanie aktualizacji

```bash
make zaspawaj-wersje TAG=<poprzednia wersja>
make pull && make up
```

Jeśli nowa wersja zdążyła zmienić schemat bazy w sposób niezgodny ze starą wersją
(stara wersja nie wstaje po powrocie), trzeba też odtworzyć bazę ze zrzutu sprzed
aktualizacji: `make restore` (wybiera najnowszą parę baza + media; konkretną:
`make restore TIMESTAMP=YYYYMMDD-HHMMSS`). **Uwaga:** cofa to też dane wpisane po
zrzucie. `make restore` przed odtworzeniem robi kopię bezpieczeństwa bieżącej bazy.

Warstwę `bpp-deploy` cofa się zwykłym gitem: `git log`, `git checkout <commit>`,
`make up` (a potem z powrotem `git checkout main`).

### 8.3. Przypięcie wersji

Domyślnie obrazy BPP mają tag `latest`, więc każde `make pull` może przynieść nową
wersję. Na produkcji zaleca się **przypięcie** (`make zaspawaj-wersje`), wtedy nowa
wersja wchodzi tylko po świadomej decyzji. Szczegóły:
[Aktualizacje i wersje obrazów](aktualizacje.md).

### 8.4. Aktualizacje bezpieczeństwa

- Obrazy spoza BPP (nginx/WAF, Redis, Grafana itd.) mają wersje zapisane w plikach
  Compose; nowe wersje przychodzą z `git pull` repozytorium `bpp-deploy`.
- PostgreSQL: wersje poprawkowe wg [PostgreSQL — wersje i upgrade](../konfiguracja/postgresql.md).
- System i Docker: zwykły tryb dystrybucji (np. `unattended-upgrades` dla poprawek
  bezpieczeństwa). Aktualizacja Dockera restartuje kontenery.

### 8.5. Automatyczna aktualizacja {#autoupdate}

`make screen-with-autoupdate` + `make setup-autoupdate-cron` uruchamiają pętlę, która
co 2 godziny sprawdza nowe commity i obrazy i sama wdraża (`make run`). Jest
opcjonalna. Czy jest włączona, widać w `crontab -l | grep BPP-AUTOUPDATE` i
`screen -ls`. Wyłączenie: `make remove-autoupdate-cron` i
`screen -S bpp-autoupdate -X quit`. Szczegóły:
[Automatyczna aktualizacja](aktualizacje.md#automatyczna-aktualizacja-make-autoupdate).

## 9. Kopie zapasowe {#kopie}

### 9.1. Co jest w kopii

Nocny cykl (`backup-runner`, 01:45) tworzy w katalogu kopii **trzy pliki z tym samym
znacznikiem czasu**:

| Plik | Zawartość |
|---|---|
| `db-backup-YYYYMMDD-HHMMSS.tar.gz` | zrzut bazy (`pg_dump -Fd`, równoległy) |
| `media-backup-YYYYMMDD-HHMMSS.tar.gz` | wolumen `media` (pliki użytkowników) |
| `config-backup-YYYYMMDD-HHMMSS.tar.gz` | cały katalog konfiguracyjny: `.env` z kluczem szyfrowania, `rclone.conf`, certyfikaty, konfiguracja monitoringu (bez logów); prawa 0600 |

Do tego, gdy zmieniły się obrazy i jest miejsce na dysku, katalog
`obrazy/<znacznik>/` z **archiwum obrazów Dockera** i `git bundle` repozytorium
`bpp-deploy` — pozwala odtworzyć serwer, gdy Docker Hub albo GitHub nie działa.

Komplet = `db-backup` + `media-backup` + `config-backup` z tym samym znacznikiem.
Tego kompletu szuka procedura odtworzenia.

**Nie ma w kopii:** historii logów i metryk, Redisa (cache, sesje), plików statycznych
(odtwarzane z obrazu), konfiguracji systemu operacyjnego hosta (użytkownicy, SSH,
zapora, crontab), samego Dockera.

### 9.2. Kiedy i dokąd

```
01:45  pg_dump + tar mediów + tar konfiguracji ──> katalog kopii na serwerze (DJANGO_BPP_HOST_BACKUP_DIR)
       rotacja lokalna: zostaje DJANGO_BPP_BACKUP_KEEP_LAST najnowszych (domyślnie 7)
       archiwum obrazów (tylko po zmianie obrazów i przy wolnym miejscu)
       rclone copy ──> REMOTE:YYYY-MM/   (jeden katalog na miesiąc)
                       REMOTE:obrazy/<znacznik>/
       retencja zdalna: zostaje DJANGO_BPP_RCLONE_KEEP_MONTHS najnowszych miesięcy (domyślnie 12)
       powiadomienie: GlitchTip/Rollbar (wynik), Healthchecks.io (heartbeat)
```

- **Kopia lokalna** leży na dysku serwera. Chroni przed błędem człowieka i złą
  aktualizacją, ale nie przed utratą serwera.
- **Kopia zdalna** idzie przez rclone do jednego remote'a (`DJANGO_BPP_RCLONE_REMOTE`,
  domyślnie `backup_enc:`). rclone obsługuje wiele magazynów (Dropbox, Google Drive,
  S3, SFTP, WebDAV…). Wysyłka to zawsze `rclone copy`, nigdy `sync`, więc pusty
  katalog lokalny niczego nie skasuje na zdalnym.
- `bpp-deploy` wysyła kopie do **jednego** magazynu zdalnego. Jeśli umowa wymaga
  kopii w dwóch miejscach (np. „na przestrzeni uczelni i poza nią”), sposób
  spełnienia drugiej lokalizacji opisuje załącznik klienta.
- Wyłączenie nocnego cyklu (np. na serwerze testowym): `DJANGO_BPP_BACKUP_ENABLED=0`.

### 9.3. Szyfrowanie

- Kopia zdalna jest szyfrowana po stronie serwera przez remote typu **rclone
  `crypt`** (szyfrowane są treść i nazwy plików). Magazyn widzi tylko zaszyfrowane
  dane. Hasło `crypt` jest w `rclone.conf`.
- Kopia lokalna **nie jest szyfrowana** (leży na serwerze, który i tak ma dane
  w bazie). Pliki `config-backup-*` mają prawa 0600.
- Do odczytania kopii zdalnej potrzeba: dostępu do magazynu **i** hasła `crypt`
  (i drugiego hasła/soli, jeśli ustawione) — albo kompletnego `rclone.conf`.
  Hasło `crypt` musi być przechowywane **poza serwerem** (menedżer haseł instytucji,
  koperta w sejfie), inaczej utrata serwera oznacza utratę dostępu do kopii.

### 9.4. Jak sprawdzić, że kopie działają

| Sprawdzenie | Polecenie / miejsce | Oczekiwany wynik |
|---|---|---|
| Czy powstały pliki dziś w nocy | `ls -lt "$DJANGO_BPP_HOST_BACKUP_DIR" \| head` | trzy pliki z dzisiejszym znacznikiem |
| Log ostatniego cyklu | `docker compose logs ofelia \| grep -i backup_cycle \| tail` | `Backup OK …` z rozmiarami i katalogiem zdalnym |
| Czy kopia zdalna jest kompletna | `make rclone-check` | brak różnic |
| Powiadomienia | GlitchTip/Rollbar, Healthchecks.io | sukces co noc; Healthchecks alarmuje, gdy pingu nie ma |
| Czy da się z kopii odtworzyć system | `make proba-odtworzenia` | `OK` — patrz [11](#test-odtworzenia) |

Ręczne uruchomienie pełnego cyklu (np. przed ryzykowną operacją): `make backup-cycle`.
Sama kopia lokalna bez wysyłki: `make backup`.

Kody wyjścia cyklu: `0` sukces, `1` błąd zrzutu bazy, `2` błąd archiwum mediów,
`3` błąd wysyłki rclone (kopie lokalne powstały). Błąd kopii konfiguracji, archiwum
obrazów i retencji zdalnej nie zmienia kodu, ale jest odnotowany w komunikacie
(`config=…`, `obrazy=…`).

Szczegóły: [Backup i rclone](backup-i-rclone.md).

## 10. Odtworzenie systemu na czystej maszynie {#odtworzenie}

Scenariusz: serwer przepadł (awaria dysku, ransomware, utrata maszyny wirtualnej),
zostały tylko kopie zdalne. Cały serwer stawia jedno polecenie
**`make restore-server`**. Pełny opis:
[Odtworzenie serwera po awarii](odtworzenie-serwera.md).

### 10.1. Co trzeba mieć przed startem

- [ ] Maszynę z Linuksem, Dockerem (Compose v2.20+), `make`, `git` i zasobami jak
      stary serwer ([Instalacja](../instalacja/index.md); `make install-docker`
      instaluje Dockera na Debianie/Ubuntu/Fedorze/openSUSE).
- [ ] Dostęp do kopii zdalnej — **jedno z dwóch**:
    - plik `rclone.conf` z remote'em kopii (przechowywany poza serwerem), albo
    - dostęp do magazynu (np. konto Dropbox) **i hasło `crypt`** (+ drugie hasło/sól,
      jeśli ustawione) oraz ścieżkę zaszyfrowanych danych w magazynie.
- [ ] Wolne miejsce: ok. 4–5× rozmiar `db-backup` + media + archiwum obrazów.
- [ ] Gdy Docker Hub nie działa: `rclone` zainstalowany na hoście (pakiet
      dystrybucji albo binarka z rclone.org).
- [ ] Docelowy DNS (rekord A/AAAA) i certyfikat, jeśli zmienia się adres IP lub host.

`DJANGO_BPP_FIELD_ENCRYPTION_KEY` **nie trzeba mieć osobno** — jest w
`config-backup-*` i procedura odtworzy go z kopii. Trzeba za to pilnować, żeby nic
go nie nadpisało (niżej).

!!! danger "Nie uruchamiaj na nowej maszynie `make` ani `make init-configs`"
    Na świeżym hoście `make` bez argumentów rozpoczyna nową instalację, a
    `init-configs` **wygeneruje nowy klucz szyfrowania** i nowe hasła. Po takim
    starcie sekrety integracji w odtworzonej bazie są nieczytelne. `make restore-server`
    działa bez `.env` i sam odtwarza konfigurację, zanim wywoła cokolwiek innego.

### 10.2. Kroki

```bash
git clone https://github.com/iplweb/bpp-deploy.git ~/bpp-deploy
# GitHub nie działa? Repozytorium jest w archiwum obrazów na zdalnym:
#   rclone copy backup_enc:obrazy/<YYYYMMDD-HHMMSS>/bpp-deploy.bundle ~/
#   git clone ~/bpp-deploy.bundle ~/bpp-deploy
cd ~/bpp-deploy

make restore-server                                  # najnowszy komplet
make restore-server DATA=20261124                    # konkretna noc
make restore-server RCLONE_CONF=~/rclone.conf BPP_CONFIGS_DIR=/home/bpp/uczelnia
```

`BPP_CONFIGS_DIR` podaj taki sam jak na starym serwerze (jest w załączniku klienta) —
od niego zależy nazwa projektu Compose.

Co robi skrypt:

1. Pyta o `rclone.conf` i nazwę remote'a (domyślnie `backup_enc:`). Gdy remote'a nie
   ma, pyta o ścieżkę zaszyfrowanych danych i hasło `crypt` (hasło nie trafia do
   historii powłoki ani listy procesów).
2. Szuka najnowszej nocy z kompletem trzech plików (`DATA=` wskazuje konkretną).
3. Pobiera i sprawdza archiwa (gzip/tar, `toc.dat` w zrzucie, `.env` w konfiguracji),
   pokazuje podsumowanie i prosi o wpisanie `tak`.
4. Odtwarza katalog konfiguracyjny z `config-backup-*` — **razem z
   `DJANGO_BPP_FIELD_ENCRYPTION_KEY`** — i zapisuje `.env` repozytorium.
5. Wczytuje obrazy z archiwum na zdalnym (te, na których serwer działał tamtej nocy);
   bez archiwum pobiera dokładnie te wersje z Docker Huba.
6. Odtwarza bazę i media (`make restore`) i uruchamia `make up`.
7. Sprawdza, czy aplikacja odpowiada na `/health/` i `/`. Wynik dopisuje do
   `$BPP_CONFIGS_DIR/logs/odtworzenie-serwera.log`.

Przy bazie zewnętrznej po kroku 4 trzeba dopisać do `.env` repozytorium
`BPP_DATABASE_COMPOSE=docker-compose.database.external.yml` i uruchomić ponownie.

### 10.3. Po odtworzeniu

- [ ] DNS wskazuje nowy serwer; certyfikat ważny (`ssl/` z kopii albo
      `make ssl-letsencrypt-issue PROD=1`); zmiana nazwy hosta: `DJANGO_BPP_HOSTNAME`
      i `DJANGO_BPP_CSRF_EXTRA_ORIGINS` w `.env`, potem `make up`.
- [ ] Logowanie do BPP działa; widać najnowsze publikacje (porównaj z datą kopii).
- [ ] Integracja z PBN działa (np. podgląd danych z PBN) — to dowód, że klucz
      szyfrowania jest właściwy.
- [ ] `make doctor` → poczta, powiadomienia.
- [ ] Najbliższej nocy powstała nowa kopia i poszła na zdalny (`make rclone-check`).
- [ ] Zapisz zdarzenie w historii zmian załącznika klienta.

Utrata danych = czas od ostatniej nocnej kopii (przy kopii o 01:45 — do ok. 24 h).

### 10.4. Wariant ręczny (kopie już leżą na dysku)

```bash
git clone https://github.com/iplweb/bpp-deploy.git ~/bpp-deploy && cd ~/bpp-deploy
make restore-config FILE=~/backups/config-backup-<TS>.tar.gz BPP_CONFIGS_DIR=/home/bpp/uczelnia
make restore            # baza + media z tego samego <TS>
make up
```

Gdy stary serwer jeszcze działa i chodzi o przeniesienie na nową maszynę, prostsza
jest [przeprowadzka trzech katalogów](przenosiny-serwera.md).

### 10.5. Gdy klucz szyfrowania przepadł

Jeśli nie ma żadnej kopii konfiguracji z właściwym kluczem: odtwórz bazę i media,
pozwól wygenerować nowy klucz, a potem wpisz ponownie w BPP (Redagowanie → Uczelnia)
token aplikacji PBN, hasło Clarivate, sekret ORCID i hasło DSpace. Użytkownicy muszą
raz ponownie zalogować się do PBN. Dane bibliograficzne nie są tym kluczem szyfrowane
i nie przepadają.

## 11. Test odtworzenia {#test-odtworzenia}

Kopia, której nikt nie próbował odtworzyć, jest tylko nadzieją.

**Test na serwerze produkcyjnym, bez ryzyka dla produkcji:**

```bash
cd ~/bpp-deploy
make proba-odtworzenia                 # najnowszy komplet ze zdalnego
make proba-odtworzenia DATA=20261124   # konkretna noc
```

Pobiera komplet ze zdalnego, rozpakowuje i sprawdza archiwa, porównuje klucz
szyfrowania z kopii z produkcyjnym (`klucz zgodny`), stawia bazę, media i aplikację
w osobnym „shadow stacku” i sprawdza, czy aplikacja odpowiada. Produkcja i jej `.env`
nie są zmieniane. Na końcu wypisuje jedną linię wyniku (gotowy wiersz do protokołu)
i dopisuje ją do `$BPP_CONFIGS_DIR/logs/odtworzenie-serwera.log`. Uruchamiać
w godzinach małego ruchu.

**Pełny test na czystej maszynie** (np. raz w roku albo na serwerze testowym):
`make restore-server` według [10](#odtworzenie), najlepiej raz w wariancie
`OBRAZY=archiwum` (bez Docker Huba). To jedyny test, który sprawdza też dostęp do kopii
**spoza** serwera (hasło `crypt` z menedżera haseł, konto magazynu).

Częstotliwość: dokumentacja `bpp-deploy` zaleca raz na kwartał; umowa może wymagać
innej (np. co 6 miesięcy) — obowiązuje częstsza. Wynik `BLAD` traktuj jak awarię
kopii. Wyniki zapisuj w tabeli „Historia testów odtworzenia” w załączniku klienta.

## 12. Przejęcie opieki przez inny podmiot {#przejecie}

### 12.1. Co nowy administrator musi dostać

| Element | Skąd | Uwagi |
|---|---|---|
| Ten dokument + aktualny załącznik klienta | wykonawca / uczelnia | |
| Dostęp SSH do serwera (produkcja, test) z prawem do grupy `docker` i `sudo` | IT uczelni (właściciel maszyny) | własne konto imienne i klucz |
| Dostęp do konsoli maszyny wirtualnej / hypervisora albo osoba, która ją obsłuży | IT uczelni | potrzebny, gdy serwer nie wstaje |
| Konto superużytkownika BPP | `make createsuperuser` na serwerze | |
| Dostęp do magazynu kopii zdalnych + hasło `crypt` (+ sól) **albo** `rclone.conf` | osoby wskazane w załączniku | bez tego nie da się odtworzyć serwera z kopii zdalnej |
| Informacja, gdzie jest druga lokalizacja kopii (jeśli jest) | załącznik | |
| Dane konta SMTP używanego przez BPP | IT uczelni | wartość jest w `.env`; przy zmianie serwera poczty trzeba ją podmienić |
| Certyfikat SSL (kto wystawia, kiedy wygasa) | IT uczelni | tryb `manual`: plik w `ssl/`; tryb `letsencrypt`: automat |
| Dostęp do DNS albo osoba, która go zmieni | IT uczelni | |
| Konto PBN i dane integracji (token aplikacji, ORCID, inne) | uczelnia / biblioteka | sekrety są w bazie; nowy podmiot ich nie potrzebuje, dopóki działa klucz szyfrowania |

Kod BPP i `bpp-deploy` jest publiczny (GitHub, Docker Hub) — nie trzeba niczego
przekazywać, by móc go pobrać i aktualizować.

### 12.2. Pierwsze kroki po przejęciu

1. Zaloguj się, `make health`, `make doctor` (pozycja *config* i *health*).
2. Sprawdź kopie: dzisiejsze pliki, `make rclone-check`, `make proba-odtworzenia`.
3. **Przepnij kanały powiadomień na siebie.** Zmienne `SENTRY_DSN`,
   `ROLLBAR_ACCESS_TOKEN`, `NTFY_TOPIC`, `DJANGO_BPP_HEALTHCHECKS_PING_KEY`,
   `DJANGO_BPP_SLACK_WEBHOOK`, `DJANGO_BPP_ADMIN_EMAIL` mogą wskazywać konta
   poprzedniego wykonawcy. Ustaw własne (`make configure`) i `make up`.
4. **Wymień dostęp poprzedniego wykonawcy:** usuń jego klucze z `authorized_keys`,
   jego konta systemowe i konta w BPP; zmień hasło konta magazynu kopii.
5. Rozważ zmianę hasła `crypt` kopii zdalnych. Uwaga: nowe hasło dotyczy tylko nowych
   kopii — stare kopie nadal otwiera stare hasło, więc przechowuj oba do końca
   retencji.
6. **Nie zmieniaj** `DJANGO_BPP_FIELD_ENCRYPTION_KEY` ręcznie. Rotacja tylko narzędziem
   BPP (`zaszyfruj_sekrety --rotuj`, dokumentacja BPP).
7. Sprawdź crontab użytkownika i roota (`crontab -l`, `sudo crontab -l`) — wpisy spoza
   `bpp-deploy` opisuje załącznik.
8. Sprawdź, czy włączona jest automatyczna aktualizacja ([8.5](#autoupdate)) i zdecyduj,
   czy ją zostawić.
9. Zaktualizuj załącznik klienta (kontakty, dostęp, historia zmian).

### 12.3. Przejęcie awaryjne (wykonawca nie odpowiada)

Wszystko, czego potrzeba, jest na serwerze uczelni i w kopiach: repozytorium
`bpp-deploy`, katalog konfiguracyjny z `.env`, katalog kopii. Uczelnia, mając dostęp
roota do własnego serwera, może nadać dostęp nowemu administratorowi i przejść
[12.2](#przejecie) bez udziału poprzedniego wykonawcy. Jedyne, czego nie da się
odzyskać z samego serwera po jego utracie, to **hasło `crypt` kopii zdalnych i dostęp
do magazynu** — dlatego muszą być wcześniej przekazane uczelni.

## 13. Typowe problemy {#typowe-problemy}

| Objaw | Co zrobić |
|---|---|
| Strona nie odpowiada | `make health`; `make logs-appserver`; `docker compose ps -a`. Kontener `restarting`/`unhealthy` → jego logi. Po restarcie hosta: czy działa Docker (`systemctl status docker`). |
| `make up` kończy się listą niezdrowych usług | `make logs-<usługa>`; często brak miejsca na dysku albo błąd w `.env` (`make config-check`). |
| Brak miejsca na dysku | `df -h`; `docker system df`; zmniejsz `DJANGO_BPP_BACKUP_KEEP_LAST`; `make docker-clean`. Nie kasuj wolumenów `postgresql_data` ani `media`. |
| Nie przyszła nocna kopia | `docker compose logs ofelia \| grep -i backup`; `docker compose ps backup-runner rclone`; ręcznie `make backup-cycle`. |
| `rclone` zgłasza błąd tokenu / `certificate signed by unknown authority` | [Awaria TLS w backupie](backup-i-rclone.md#awaria-tls-certificate-signed-by-unknown-authority); wygasła autoryzacja magazynu → `make rclone-config` (reconnect). |
| Po odtworzeniu integracja z PBN zgłasza błąd odszyfrowania | `.env` z innego okresu niż baza — odtwórz `config-backup` z tej samej nocy (`make restore-config`). |
| E-maile z BPP nie wychodzą | `make config-check` (pusty `EMAIL_URL`), `make test-email`. |
| Certyfikat wygasa | tryb `manual`: nowy plik do `ssl/`, `make update-ssl-certs`; tryb `letsencrypt`: `make ssl-letsencrypt-renew`. [SSL](../konfiguracja/ssl.md) |
| 403 przy zapisie w panelu redakcyjnym | WAF zablokował żądanie — [Rozwiązywanie problemów](../rozwiazywanie-problemow.md), [WAF](../architektura/waf.md). |
| Strona wolna | Netdata (CPU, RAM, dysk), Grafana → slow queries; `make db-connection-stats`, `make pgbouncer-stats`. |
| Po `git pull` coś się rozjechało | `make up` (uzupełnia `.env`); w ostateczności `make refresh`. |
| Serwer nie wstaje po restarcie hosta | konsola maszyny (hypervisor), logi startu; patrz znane ryzyka w załączniku klienta. |

Więcej: [Rozwiązywanie problemów](../rozwiazywanie-problemow.md).

## Utrzymanie tego dokumentu

- Część ogólna jest w repozytorium `bpp-deploy` i zmienia się razem z kodem.
- Załącznik klienta aktualizuje wykonawca **po każdej istotnej zmianie
  konfiguracji**: nowy serwer lub adres, zmiana miejsca lub hasła kopii, zmiana
  dostępu, aktualizacja wersji głównej PostgreSQL, zmiana systemu operacyjnego,
  wykonany test odtworzenia. Każda zmiana = nowy wiersz w historii zmian i nowa
  wersja dokumentu.

## Szablon załącznika klienta {#szablon-zalacznika-klienta}

Skopiuj poniższe tabele do osobnego dokumentu (nie do tego repozytorium) i wypełnij.
Pole, którego nie da się ustalić, oznacz „DO UZUPEŁNIENIA: <skąd wziąć>”.
**Nie wpisuj wartości haseł ani kluczy** — tylko gdzie leżą i kto ma dostęp.

### A. Dokument

| Pole | Wartość |
|---|---|
| Instytucja | |
| Umowa (numer, okres, paragraf o dokumentacji) | |
| Wersja dokumentu, data | |
| Część ogólna (adres i wersja/commit) | |
| Autor / osoba odpowiedzialna za aktualizację | |

### B. Kontakty

| Rola | Osoba | E-mail / telefon |
|---|---|---|
| Osoby kontaktowe zamawiającego | | |
| Zgłaszanie incydentów (zamawiający) | | |
| IT zamawiającego (serwer, sieć, hypervisor) | | |
| Wykonawca — kontakt techniczny | | |
| Wykonawca — zgłoszenia | | |

### C. Serwery

| Pole | Produkcja | Test |
|---|---|---|
| Nazwa (FQDN) i adres BPP | | |
| Adres IP | | |
| Wirtualizacja / sprzęt | | |
| System operacyjny, jądro | | |
| CPU / RAM / dysk | | |
| Właściciel maszyny, kto ma dostęp do konsoli | | |
| Ograniczenia (np. zakaz restartu, okna serwisowe) | | |

### D. Oprogramowanie i wersje

| Pole | Produkcja | Test |
|---|---|---|
| Wersja BPP (tag obrazu, czy przypięta `DOCKER_VERSION`) | | |
| Wersja / commit `bpp-deploy`, gałąź | | |
| PostgreSQL (wersja, wbudowany czy zewnętrzny) | | |
| Docker / Compose | | |
| Automatyczna aktualizacja (tak/nie) | | |

### E. Ścieżki i nazwy

| Pole | Produkcja | Test |
|---|---|---|
| Konto systemowe (właściciel instalacji) | | |
| Katalog `bpp-deploy` | | |
| `BPP_CONFIGS_DIR` / `COMPOSE_PROJECT_NAME` | | |
| `DJANGO_BPP_HOST_BACKUP_DIR` | | |
| Tryb SSL, skąd certyfikat, data wygaśnięcia | | |
| Wpisy w crontabie spoza `bpp-deploy` | | |

### F. Kopie zapasowe

| Pole | Wartość |
|---|---|
| Harmonogram | |
| Kopia lokalna: miejsce, retencja (`DJANGO_BPP_BACKUP_KEEP_LAST`) | |
| Kopia zdalna: usługa, nazwa remote'a, ścieżka, retencja (`DJANGO_BPP_RCLONE_KEEP_MONTHS`) | |
| Druga lokalizacja (jeśli wymagana umową) | |
| Szyfrowanie (typ, gdzie jest hasło, kto ma do niego dostęp) | |
| Kto ma dostęp do magazynu zdalnego | |
| Archiwum obrazów (działa / pomijane — dlaczego) | |
| Monitoring kopii (GlitchTip/Rollbar, Healthchecks — nazwa kontroli) | |
| Wymagania umowy (częstotliwość, retencja, RPO, test odtworzenia) i czy są spełnione | |

### G. Monitoring i powiadomienia

| Kanał | Ustawiony? | Kto dostaje |
|---|---|---|
| Netdata → ntfy | | |
| GlitchTip / Rollbar | | |
| Healthchecks.io | | |
| E-mail administratora (`DJANGO_BPP_ADMIN_EMAIL`) | | |
| Monitoring dostępności z zewnątrz | | |

### H. Dostęp

| Pole | Wartość |
|---|---|
| Sposób logowania SSH (konto, klucze, VPN, ograniczenia IP) | |
| Kto ma dostęp SSH (imiennie) | |
| Kto ma `sudo` | |
| Superużytkownicy BPP | |
| Gdzie są przechowywane sekrety (menedżer haseł, sejf) | |

### I. Integracje zewnętrzne

| Usługa | Używana? | Konto / uwagi |
|---|---|---|
| PBN | | |
| SMTP | | |
| ORCID / DSpace / inne | | |
| Logowanie zewnętrzne (OIDC, LDAP) | | |

### J. Znane ryzyka i odstępstwa

| Ryzyko / odstępstwo | Skutek | Co robić | Status |
|---|---|---|---|

### K. Historia testów odtworzenia

| Data | Tryb (`proba` / pełny) | Kopia | Czas | Wynik | Szczegóły |
|---|---|---|---|---|---|

### L. Historia zmian dokumentu

| Wersja | Data | Zmiana | Autor |
|---|---|---|---|
