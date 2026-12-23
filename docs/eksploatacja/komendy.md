# Najważniejsze komendy

```bash
make help             # Pełna lista wszystkich targetów Make (źródło prawdy)
```

`make help` jest źródłem prawdy — poniżej tematyczny przegląd najważniejszych targetów.

## Wdrożenie

```bash
make run                # Pełne wdrożenie (pull, build, configs, up)
make up                 # Start wszystkich usług (recreate; baza/redis tylko przy zmianie) + sprzątanie Dockera
make up-quick           # Szybki start bez recreation (bez sprzątania)
make refresh            # prune + pull + recreate (po update obrazu)
make wait               # Czeka na build z GH Actions, potem make refresh
make stop               # Zatrzymaj usługi
make umami-panel        # Statystyki odwiedzin: stan + adres panelu
make restart-appserver  # Restart serwera aplikacji
```

### Wdrożenie z uprzedzeniem użytkowników

```bash
make run-with-warning                      # pull → baner 5 min → run → odblokowanie
make run-with-warning MINUTES=10 SERVICE=20 MESSAGE="Aktualizacja raportów"

make enable-site-down-warning              # sam baner, bez wdrożenia
make extend-site-down-warning MINUTES=+10  # przesuń deklarowany powrót
make status-site-down-warning              # stan przerwy (JSON=1 = dane maszynowe)
make disable-site-down-warning             # awaryjne odblokowanie strony
```

Pełny opis (fazy, zachowanie przy błędzie, multi-host, zabezpieczenie na wypadek
padniętej sesji): [Przerwa techniczna z ostrzeżeniem](przerwa-techniczna.md).

!!! note "Najpierw zatrzymanie aplikacji, potem odtworzenie"
    Zanim `make up` (a więc `make run`, auto-update i `make run-with-warning`)
    odtworzy kontenery, **zatrzymuje usługi korzystające z bazy i Redisa**:
    `appserver`, `authserver`, workery Celery, `denorm-queue`, `celerybeat`,
    `flower` i `ofelia`. Dzięki temu baza i Redis nie znikają spod działającej
    aplikacji, a do Sentry/GlitchTip/Rollbara nie trafia przy każdym wdrożeniu seria
    fałszywych błędów połączenia. Nginx działa dalej i w tym czasie pokazuje stronę
    serwisową. Czas na łagodne zamknięcie (m.in. dokończenie krótkich zadań Celery)
    to 30 s, zmienny przez `BPP_DEPLOY_STOP_TIMEOUT` w `.env`. `make up-quick` tego
    kroku nie robi. Szczegóły: [Pułapki wdrożenia](../rozwoj/pulapki-wdrozenia.md#kolejnosc-restartu).

!!! note "Baza i Redis restartują się tylko przy zmianie"
    `make up` odtwarza aplikację, nginx i monitoring zawsze, ale `dbserver`
    i `redis` — tylko gdy zmienił się ich obraz (po `make pull`),
    `.env`, limity zasobów albo skrypty startowe z repozytorium (`dbserver/`;
    ich sumę `make up` trzyma w `.env` jako
    `BPP_INFRA_FILES_HASH` — nie edytuj). Baza nie jest więc restartowana przy każdym
    wdrożeniu, a przerwa jest krótsza. Ręczny restart bazy:
    `docker compose restart dbserver` albo `make refresh`. Szczegóły:
    [Pułapki wdrożenia](../rozwoj/pulapki-wdrozenia.md#infra-bez-force-recreate).

!!! note "Sprzątanie Dockera po `make up` / `make run`"
    Po **udanym** starcie (`--wait` — wszystkie usługi zdrowe) `make up` (a więc i
    `make run`) uruchamia `docker system prune -af` i wypisuje tylko ile miejsca
    zwolniono (`Zwolniono na dysku: …`). Usuwa to nieużywane obrazy (w tym stare
    wersje obrazów BPP po aktualizacji), zatrzymane kontenery, niepodpięte sieci i
    cache builda. **Bez `--volumes`** — nazwane wolumeny z danymi (`postgresql_data`,
    `media`, `staticfiles`) są bezpieczne. Uwaga: `-af` usuwa **wszystkie** nieużywane
    obrazy na hoście, także spoza BPP — na maszynie współdzielonej z innymi projektami
    używaj `make up-quick` (nie sprząta). Opcjonalny serwis `html2docx` (gdy
    włączony profilem `COMPOSE_PROFILES=html2docx`) jest już **UP przed** prune,
    więc jego obraz jest w użyciu i prune go nie usunie.

### Prace serwisowe (BPP celowo zatrzymany)

```bash
make prace-serwisowe-wlacz POWOD="wymiana dysku"   # Załóż znacznik
make prace-serwisowe-status                        # Czy i od kiedy trwają prace
make prace-serwisowe-wylacz                        # Zdejmij znacznik po pracach
```

Znacznik (plik `.prace-serwisowe` w katalogu repo) mówi: „BPP jest zatrzymany
celowo, nie podnoś go sam”. Przeżywa reboot. Dopóki leży:

- pętla auto-update pomija cykle (nie zrobi `make run` w trakcie prac),
- każdy cel `make` spoza listy dozwolonych (`PRACE_SERWISOWE_DOZWOLONE` w `Makefile`:
  m.in. `make up`, `make run`, `make migrate`) odmawia; dozwolone są cele, które
  stosu nie podnoszą (`shell`, `dbshell`, kopie, `health`, `prace-serwisowe-*`).
  `BPP_PRACE_SERWISOWE_OK=1 make run` wymusza,
- start BPP przy starcie systemu (jednostka `bpp-start` z iplweb-hosts) nie podnosi stosu.

Zakłada go samo `make upgrade` w iplweb-hosts (apt + reboot) i zatrzymanie klientów
bazy zewnętrznej; po udanym starcie BPP zdejmuje. Gdy prace się nie udały, znacznik
**zostaje** — host stoi, aż ktoś sprawdzi, co padło, i zdejmie go ręcznie.

## Baza danych

```bash
make migrate          # Migracje Django (bezpiecznie zatrzymuje workery denorm)
make db-backup        # Backup bazy (równoległy pg_dump, tar.gz)
make dbshell          # Django database shell
make dbshell-psql     # Bezpośredni psql
make upgrade-postgres # Upgrade major wersji PostgreSQL (np. 16.13 → 18.3)
make db-autotune      # Strojenie PostgreSQL: limity bazy + pomiar dysku (fio) -> postgresql/autotune.env; stack zatrzymany
                      #   (make stop && make db-autotune && make up; DIR=/ścieżka, FORCE=1)
make db-autotune-external RAM=16G CPU=8 DISK=ssd  # Gotowiec postgresql.conf dla bazy zewnętrznej
```

Szczegóły: [Baza danych](baza-danych.md), [PostgreSQL](../konfiguracja/postgresql.md).

## Shell i konta

```bash
make shell              # Shell w appserverze
make shell-python       # Python shell (Django)
make shell-plus         # shell_plus (django-extensions)
make shell-dbserver     # Shell w kontenerze bazy
make shell-workerserver # Shell w workerze
make createsuperuser    # Utwórz superusera Django
make changepassword     # Zmień hasło użytkownika
```

## Monitoring i logi

```bash
make health           # Szybki healthcheck wszystkich usług
make ps               # Lista kontenerów
make logs             # Logi wszystkich usług
make logs-appserver   # Logi serwera aplikacji
make logs-celery      # Logi workerów Celery
make logs-dbserver    # Logi bazy
make logs-denorm      # Logi denormalizacji
make logs-netdata     # Logi Netdaty (metryki + alerty)
make celery-stats     # Statystyki zadań Celery
make celery-status    # Status workerów
make request-stats    # Szczytowy req/s i odmowy 429/444 per IP z logów nginx
make rate-limit-stats # Który limit nginx daje 429: strefa, IP, vhost, ścieżki, godziny
make db-budget           # Budżet połączeń: max_connections (z bazy) → pula i kolejka appservera → limit nginx (429)
make db-connection-stats  # Kto trzyma połączenia z PostgreSQL (per kontener, limit)
```

`make request-stats` czyta access logi nginx-a (`docker logs` kontenera
`webserver`) i pokazuje, ile żądań na sekundę w piku robi każdy IP — rozbite na
`/admin/`, `/api/` i resztę. Służy do doboru limitów requestów bez zgadywania.
Przy każdym IP pokazuje też odmowy (`429` — limit, `444` — WAF/blokada
brzegu) i osobną tabelę IP z największą liczbą 429. Knoby:
`SINCE=24h TOP=30 make request-stats` (domyślnie `SINCE=72h`, `TOP=15`);
`RESOLVE=1` dopisuje reverse DNS i właściciela bloku (AS, kraj) —
[jak to czytać](../architektura/rate-limiting.md#pomiar-przed-strojeniem).

`make rate-limit-stats` odpowiada na „kto i dlaczego dostaje 429”: czyta error
log nginx-a, gdzie przy każdej odmowie stoi **nazwa strefy** — limit globalny
(`bpp_global`, `bpp_global_conn`, strojony w `.env`) czy per IP (`bpp_general`,
`bpp_api`, `bpp_admin`). Pokazuje odmowy wg strefy z udziałem najczęściej
odrzucanego IP, top IP, rozbicie na vhosty, ścieżki i godziny. Knoby jak wyżej
(`SINCE`, domyślnie `24h`; `TOP`; `RESOLVE=1`) —
[jak to czytać](../architektura/rate-limiting.md#ktory-limit).

`make db-connection-stats` i `make db-budget` (oba tylko do odczytu) odpowiadają
na „baza odrzuca klientów / strona czeka na bazę”: pierwsze pokazuje, który
kontener ile połączeń trzyma względem `max_connections`, drugie — czy pula
i kolejka appservera oraz limit nginksa pasują do `max_connections`. Jak czytać wynik:
[Pula połączeń → Diagnostyka](../konfiguracja/pula-polaczen.md#diagnostyka).

Szczegóły: [Monitoring i logi](../monitoring/przeglad.md),
[Rate limiting (nginx)](../architektura/rate-limiting.md).

## Diagnostyka powiadomień / usług

!!! note "Automatyczna bramka zdrowia po deployu"
    `make up` i `make run` kończą się **lekką, read-only bramką**
    (`scripts/post-deploy-check.sh`) sprawdzającą stan kontenerów
    (`unhealthy` / `restarting`). Gdy wszystko OK — wypisuje
    `✓ Wszystkie uslugi zdrowe.` i kończy kodem **0** (cicho). Gdy coś jest w złym
    stanie: w terminalu pyta `[s] shell · [d] make doctor · [dowolny klawisz]
    wyjście` (auto-wyjście po 30 s) i kończy kodem **≠ 0**; w trybie
    nieinteraktywnym (CI / cron / `make up | tee`) wypisuje problem i zwraca
    **≠ 0** bez pytania. Bramka **nie** wysyła maili/pushy/Rollbara — testy
    powiadomień zostają na żądanie (poniżej). Aby ją pominąć (np. własna
    automatyka wołająca `make up` pod `set -e`), ustaw `BPP_SKIP_HEALTH_GATE=1`
    w środowisku.

Deploy (`make run`) **nie** wysyła już automatycznie testowych maili ani nie testuje
Rollbara — diagnostykę uruchamiasz na żądanie. Najprościej przez interaktywne menu:

```bash
make doctor           # menu: mail / ntfy / rollbar / sentry / health / backup / wszystko
```

Pojedyncze testy (każdy robi dokładnie jedną rzecz) można też wywołać wprost:

```bash
make test-email       # Wyślij testowe e-maile (wymaga DJANGO_BPP_ADMIN_EMAIL)
make test-rollbar     # Wyślij testowe zdarzenie do Rollbara (wymaga ROLLBAR_ACCESS_TOKEN)
make test-sentry      # Wyślij testowe zdarzenie do GlitchTip/Sentry (wymaga SENTRY_DSN)
make test-ntfy        # Wyślij testowy push na ntfy (wymaga NTFY_TOPIC)
make ntfy-test        # Deprecated alias dla test-ntfy
```

W menu pozycja **wszystko** = mail + ntfy + rollbar + sentry (GlitchTip) po kolei (dawne zachowanie
po deployu, ale na żądanie). `health` i `backup` (pełny cykl: pg_dump + media +
rclone + powiadomienie Rollbar) to osobne pozycje menu.

## Celery / denormalizacja

```bash
make celery-stats         # Statystyki zadań
make denorm-rebuild       # Pełna przebudowa denormalizacji
make denorm-purge-queues  # Czyszczenie kolejek denorm
make denorm-flush         # Flush denorm
```

## Konfiguracja

```bash
make update-configs           # Regeneruj datasources.yaml z szablonu
make update-ssl-certs         # Przeładuj nginx po zmianie certyfikatów
make init-configs             # Uzupełnij brakujące pliki/zmienne (idempotentne)
make configure-resources      # Dostrój limity RAM/CPU
make configure-rate-limits    # Interaktywnie: limity ruchu nginx (globalne + spowalnianie per IP)
make configure               # Interaktywnie: zmienne operatora (admin, SSL, powiadomienia, backup, Freshdesk)
make config-check            # Sprawdź poprawność zmiennych operatora w .env (też w make doctor)
make docs-config-table       # (dla deweloperów) przegeneruj tabelę w docs/konfiguracja/zmienne.md
make generate-snakeoil-certs  # Wygeneruj samopodpisane certyfikaty SSL
make ssl-letsencrypt-issue    # Wystaw cert Let's Encrypt (PROD=1 dla prawdziwego)
make ssl-letsencrypt-renew    # Manualny renew certów LE
make ssl-sprawdz-lancuch      # Raport: które ręczne certy nie mają certyfikatu pośredniego
make ssl-napraw-lancuch       # Doklej brakujący cert pośredni (AIA) + przeładuj nginx
```

Szczegóły: [SSL](../konfiguracja/ssl.md), [Limity zasobów](../konfiguracja/limity-zasobow.md), [kreator limitów ruchu](../architektura/rate-limiting.md#kreator), [zmienne operatora](../konfiguracja/zmienne.md).

## Backup

```bash
make db-backup        # Pojedynczy pg_dump (równoległy, tar.gz)
make backup           # Baza + media + konfiguracja (jeden timestamp)
make config-backup    # Archiwum katalogu konfiguracyjnego (.env z kluczem szyfrowania)
make restore-config FILE=...   # Odtworzenie konfiguracji (z potwierdzeniem i kopią)
make backup-cycle     # Pełen cykl: pg_dump + tar mediów i konfiguracji + rclone copy + retencja zdalna
make images-save      # Archiwum obrazów Dockera + git bundle (FORCE=1, MONITORING=1)
make images-load FILE=...   # Wczytanie archiwum obrazów (działa bez .env), weryfikacja z manifestem
make restore-server   # CZYSTA maszyna: cały serwer z kopii zdalnej (DATA=YYYYMMDD, RCLONE_CONF=...)
make proba-odtworzenia      # Próba odtworzenia z kopii zdalnej w shadow stacku (produkcja nietknięta)
make rclone-config    # Konfiguracja zdalnego backupu (Google Drive, S3, ...)
make rclone-sync      # Wymuszona wysyłka do chmury (bez retencji — ta należy do cyklu nocnego)
make rclone-check     # Sprawdzenie spójności kopii zdalnej
```

Szczegóły: [Backup i rclone](backup-i-rclone.md), [Odtworzenie serwera po awarii](odtworzenie-serwera.md).

## Konserwacja

```bash
make invalidate              # Wyczyść cache (cacheops + page cache), BEZ wylogowywania
make check-quic              # Sprawdź, czy UDP/443 (HTTP/3 QUIC) dochodzi z zewnątrz
make docker-clean            # Sprzątanie Dockera
make prune-orphan-volumes    # Usuń osierocone wolumeny
make open-docker-volume      # Otwórz wolumen do podglądu
make rmrf                    # Niebezpieczne, pyta o potwierdzenie
```

`make invalidate` woła się automatycznie na końcu `make up`; ręcznie przydaje się
po zmianie danych „obok" aplikacji. Czyści cache zapytań (`manage.py invalidate all`)
oraz **chirurgicznie** wyrenderowany page cache — po wzorcu klucza, nie
`FLUSHDB`. To celowe: page cache i **sesje** dzielą tę samą bazę Redisa, więc
flush całej bazy wylogowywałby wszystkich przy każdym deployu.

## Testy

```bash
make test-waf                # Czy WAF blokuje ataki i przepuszcza legalny ruch BPP
make test-nginx-limits       # Czy globalny limit ruchu do appservera działa (wspólna pula dla wszystkich IP)
make test-alloy              # Czy pipeline logów nadaje poprawny poziom i pola modsec_*
make test-docker-versions    # Logika mapowania digest ↔ CalVer
make test-config-path        # Normalizacja ścieżki katalogu konfiguracyjnego
make test-grafana-datasources # Render datasources.yaml (działa bez gettexta)
make test-upgrade            # Próba generalna: migracje + start kandydata na kopii bazy
make test-deploy-with-warning # Sesja wdrożenia z ostrzeżeniem (mocki, bez Dockera)
make test-prace-serwisowe    # Znacznik prac serwisowych i bramka przed `make up`
```

`test-waf`, `test-nginx-limits` i `test-alloy` **nie wymagają `.env`, działającej instalacji ani sieci
produkcyjnej** — stawiają własne kontenery i sprzątają po sobie. Kod wyjścia = liczba
niezgodności, więc nadają się do CI.

- **`make test-waf`** stawia atrapę backendu i webserver z *prawdziwą* konfiguracją
  z `defaults/webserver/`, po czym strzela baterią zapytań o znanym z góry wyniku.
  Payloady ataku to prawdziwe próby sqlmap z lipca 2026. Szczegóły:
  [WAF](../architektura/waf.md#sprawdzenie-czy-waf-dziala-make-test-waf).
- **`make test-nginx-limits`** stawia produkcyjny obraz nginx przed atrapą
  appservera i sprawdza [limit globalny](../architektura/rate-limiting.md#limit-globalny)
  na żywo: klient z innego IP dostaje 429 po wyczerpaniu puli przez pierwszego,
  nadmiar równoległych żądań dostaje 429, a WebSockety i `/static/` są poza
  limitem. `LIMITS_TEST_KEEP=1` zostawia kontenery.
- **`make test-config-path`** sprawdza `scripts/lib-config-path.sh` — czyli to, co
  `make init-configs` robi ze ścieżką podaną przez użytkownika: ścieżki windowsowe
  (`C:\dane\bpp`, także wklejone w cudzysłowach), tyldę, białe znaki i wykrywanie
  katalogu wewnątrz repozytorium. Windows symulowany atrapami `cygpath`/`uname`
  w `PATH`, więc test jest wiarygodny również na Linuksie i macOS. Bez sieci
  i Dockera, trwa ułamek sekundy.
- **`make test-grafana-datasources`** renderuje `datasources.yaml` z *prawdziwego*
  szablonu, mając **`envsubst` wycięty z `PATH`** — czyli w warunkach Windows, który
  nie ma gettexta. Sprawdza też, że hasła z metaznakami (`&`, `\`, `/`) przechodzą
  dosłownie i że pusty sekret `bpp_monitor` nadal jest odrzucany.
- **`make test-alloy`** przepuszcza *prawdziwy* `defaults/alloy/config.alloy` przez
  zestaw prawdziwych linii logu, podmieniając wyłącznie źródło (plik zamiast Dockera)
  i ujście (`loki.echo` zamiast zapisu do Loki). Sprawdza `detected_level` oraz pola
  `modsec_*`. `ALLOY_TEST_KEEP=1` zostawia kontener do obejrzenia.

!!! note "Na maszynie bez repo-owego `.env`"
    Bez pliku `.env` obok `docker-compose.yml` Makefile wchodzi w tryb pierwszego
    uruchomienia i wystawia **tylko** cel `setup` — `make test-alloy` zgłosi wtedy
    „No rule to make target". Skrypty można wołać wprost:
    `./scripts/test-alloy.sh`, `./scripts/test-waf.sh`, `./scripts/test-nginx-limits.sh`.

## Wydanie i wersja

```bash
make release          # Tag + push: YYYY.MM.DD lub YYYY.MM.DD.N (calendar versioning)
make version          # Wyświetl bieżącą wersję
```

Szczegóły: [Wydanie](wydanie.md).

## Zarządzanie hostem

```bash
make base-host-update-upgrade  # Aktualizacja systemu (apt update + full-upgrade)
make base-host-reboot          # Restart hosta
make install-docker            # Instalacja Dockera na hoście
```

`make install-docker` rozpoznaje system samodzielnie:

- **Linux (Debian/Ubuntu)** — `docker-ce` z oficjalnego repozytorium apt Dockera;
  skrypt sam podbija uprawnienia przez `sudo`.
- **Linux (Fedora)** — `docker-ce` z oficjalnego repozytorium dnf Dockera i włączenie
  usługi `docker`.
- **Linux (openSUSE Leap i Tumbleweed)** — pakiety dystrybucji (`docker`,
  `docker-compose`, `docker-buildx`) i włączenie usługi `docker`; ostrzega, gdy
  [SELinux](../instalacja/linux.md#opensuse-selinux) może blokować BPP.
- **Windows (Git Bash)** — Docker Desktop przez
  `winget install -e --id Docker.DockerDesktop --source winget`. Gdy wingeta brak,
  komenda odsyła do [Instalatora aplikacji](https://apps.microsoft.com/detail/9nblggh4nns1?hl=pl-PL&gl=PL)
  ze Sklepu Microsoft. Po instalacji uruchom Docker Desktop z menu Start.

Inne dystrybucje Linuksa (np. Arch) i macOS — patrz
[Instalacja](../instalacja/index.md).

## Aktualizacje i wersje obrazów

```bash
make zaspawaj-wersje          # Przypnij DOCKER_VERSION do wersji działającego appservera
make zaspawaj-wersje TAG=...  # Przypnij jawnie podaną wersję (tag CalVer)
make test-upgrade             # Próba generalna: migracje + start kandydata na kopii bazy
make test-upgrade TAG=...     # Próba generalna jawnie wskazanego kandydata
make test-upgrade-clean       # Sprzątnięcie shadow stacka po nieudanej próbie
make autoupdate               # Pętla: co ~2h sprawdź nowy obraz/commit → auto-deploy
make screen-with-autoupdate   # Odpal pętlę auto-update w tle, w sesji screen
make setup-autoupdate-cron    # Wpis cron pilnujący pętli (przeżywa reboot i crash sesji)
make remove-autoupdate-cron   # Usuń wpis cron auto-aktualizacji
make test-autoupdate-cron     # Unit-testy scripts/setup-autoupdate-cron.sh
make git-bez-klucza           # origin po HTTPS — git fetch bez agenta/klucza SSH (push nadal SSH)
make git-na-klucz             # origin z powrotem po SSH
make test-git-remote          # Unit-testy scripts/git-remote.sh
```

Pełny opis przepływu bezpiecznej aktualizacji (pinowanie wersji, shadow stack,
rollback): [Aktualizacje i wersje obrazów](aktualizacje.md).
Nienadzorowana pętla auto-update (`make autoupdate` pod `screen`):
[Automatyczna aktualizacja](aktualizacje.md#automatyczna-aktualizacja-make-autoupdate).
Strażnik pilnujący, żeby pętla żyła:
[Strażnik w cronie](aktualizacje.md#straznik-w-cronie-make-setup-autoupdate-cron).
