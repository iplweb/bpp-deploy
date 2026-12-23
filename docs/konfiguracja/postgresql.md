# PostgreSQL — wersje i upgrade

Kontener `dbserver` używa **oficjalnego obrazu** `postgres:${DJANGO_BPP_POSTGRESQL_VERSION}`
(wariant Debian, nie `-alpine`), format `MAJOR.MINOR` (np. `18.4`, `17.9`, `16.13`). Wersja
jest sterowana zmienną `DJANGO_BPP_POSTGRESQL_VERSION` w `$BPP_CONFIGS_DIR/.env`. Nowe
instalacje dostają domyślnie **`18.4`** (najnowsza wersja z gałęzi 18).

!!! warning "Domyślna `18.4` dotyczy tylko NOWYCH instalacji"
    `init-configs` wpisuje `18.4` przy pierwszym uruchomieniu. Istniejące instalacje
    zachowują swoją wersję z `.env` — **upgrade majora nigdy nie dzieje się sam**
    (wymaga dump/restore przez `make upgrade-postgres`). Fallback w `docker-compose`
    (`:-16.13`) celowo **pozostaje na `16.13`** jako siatka bezpieczeństwa dla
    pradawnych `.env` bez tej zmiennej — gdyby skoczył na `18.4`, taki klaster PG16
    dostałby obraz PG18 na danych PG16 i nie wstałby.

> **Skąd autotune?** Wcześniej `dbserver` używał własnego obrazu `iplweb/bpp_dbserver` —
> jest on **wycofany**, a jego jedynym dodatkiem ponad stockowego postgresa był *autotune*.
> Teraz montujemy dwa skrypty autotune (`dbserver/autotune.sh`,
> `dbserver/docker-entrypoint-autotune.sh` — wersjonowane w repo, bind-mount read-only) na
> obraz oficjalny. Wrapper inicjuje bazę, generuje `/postgresql_optimized.conf` i startuje
> normalnie. Bez buildu, bez `python3`. Skąd biorą się wartości — z `.env` (`make db-autotune`)
> albo, na instalacjach bez tego kroku, liczone w kontenerze z limitu pamięci: patrz
> [Strojenie: `make db-autotune`](#db-autotune).

`DJANGO_BPP_POSTGRESQL_VERSION_MAJOR` (auto-derived z `_VERSION`) trzyma sam major.
W trybie external napędza tag sentinela (`postgres:<major>-alpine`); w trybie
lokalnym compose go nie czyta — jest trzymany spójnie z `_VERSION` przez
`make upgrade-postgres`. Nocny `pg_dump` cyklu backupu wykonuje się przez
`docker exec` **w kontenerze `dbserver`** (odpowiednio: w sentinelu), więc wersja
klienta zawsze równa się wersji serwera — `backup-runner` (orkiestrator na
`docker:28-cli`) obrazu Postgresa w ogóle nie ma. Zmienna `BPP_BACKUP_PG_IMAGE`,
która kiedyś kierowała backup-runner na obraz alpine, jest **martwa**: nic jej nie
czyta, w starym `.env` jest tolerowana i ignorowana. Szczegóły:
[Backup i rclone](../eksploatacja/backup-i-rclone.md).

Wybór wersji następuje przy pierwszym uruchomieniu `make` — `init-configs` zapyta
`Wersja PostgreSQL [18.4]:`. Lista tagów:
[hub.docker.com/_/postgres](https://hub.docker.com/_/postgres).

!!! note "Kolacja (sortowanie) i PGDATA"
    Świeża inicjalizacja bazy używa `POSTGRES_INITDB_ARGS=--locale-provider=icu
    --icu-locale=pl-PL` (poprawne sortowanie polskich znaków). Dotyczy to **tylko nowych
    instalacji** — istniejące wolumeny zachowują swoją oryginalną kolację, ten argument
    nigdy nie re-kolacjonuje danych. `PGDATA` jest przypięte do `/var/lib/postgresql/data`:
    stock `postgres:18+` domyślnie używa innej ścieżki, więc bez pinu istniejący wolumen
    zostałby zignorowany, a baza zainicjowana od zera.

!!! warning
    Upgrade major wymaga dump/restore — użyj `make upgrade-postgres`, **nie** edytuj
    zmiennej ręcznie.

### Dwa kontrakty kontenera `dbserver` (przy edycji Compose)

Stockowy obraz `postgres` nie wnosi tego, co dawał własny `iplweb/bpp_dbserver` —
dwie rzeczy musimy dokładać sami i obie łatwo usunąć jako „zbędne".

!!! danger "`dbserver` wymaga **serwisowego** `env_file`"
    `env_file` na poziomie `include:` służy **wyłącznie interpolacji** `${VAR}`
    w YAML-u — **nie** jest wstrzykiwany do kontenera. Bez własnego
    `env_file: ${BPP_CONFIGS_DIR}/.env` w definicji usługi kontener nie zobaczy
    `POSTGRES_USER`/`POSTGRES_PASSWORD`/`POSTGRES_DB`, czyli nie zainicjuje bazy.

Stockowy postgres **nie ma wbudowanego healthchecku**, a `appserver`
i `authserver` czekają na `service_healthy`. Dlatego `dbserver` definiuje własny:

```yaml
healthcheck:
  test: ["CMD-SHELL", "pg_isready -U \"$$POSTGRES_USER\" -d \"$$POSTGRES_DB\""]
```

Podwojone `$$` jest [obowiązkowe](../rozwoj/pulapki-wdrozenia.md) — Compose
interpolowałby `$POSTGRES_USER` po swojej stronie i do kontenera trafiłby pusty
łańcuch.

## Strojenie: `make db-autotune` {#db-autotune}

Ustawienia PostgreSQL (`shared_buffers`, `max_connections`, `work_mem`, WAL,
równoległość, **parametry dysku**) liczy **host**, a kontener tylko je przepisuje.

```bash
make db-autotune      # BPP działa; liczy i zapisuje $BPP_CONFIGS_DIR/postgresql/autotune.env
```

Nic się przy tym nie zatrzymuje. Baza przeczyta plik przy najbliższym wdrożeniu
(`make up`, `make run`, auto-update), które i tak odtwarza kontenery, więc strojenie nie
kosztuje osobnej przerwy. `make up` tylko po to, żeby ustawienia weszły od razu, odtwarza
cały stack — ok. 2–3 minuty niedostępności.

**Skąd wartości:**

- **pamięć / WAL / równoległość** — te same wzory co dotąd (`dbserver/autotune.sh`,
  pgtune), ale z RAM-u i rdzeni **przydzielonych bazie**: `DBSERVER_MEM_LIMIT` ×
  `POSTGRESQL_RAM_PERCENT` (0,95) i `DBSERVER_CPU_LIMIT` zaokrąglone w górę (np.
  `1.5` → 2 rdzenie), nie z całego hosta. Brak zmiennej w `.env` = domyślne z
  compose (`2g`, `2.0`). Dopiero gdy limitu nie da się odczytać, skrypt liczy od
  RAM-u/rdzeni hosta — i mówi to głośno. `POSTGRESQL_RAM_THIS_MUCH_GB` (w MB, sic)
  i `POSTGRESQL_NPROC` nadal wygrywają, jeśli są ustawione.
- **dysk** — pomiar na systemie plików, na którym leży wolumen danych PostgreSQL
  (źródło mountu `/var/lib/postgresql/data` kontenera `dbserver`; świeża instalacja:
  katalog Dockera). `fio`: losowy odczyt bloków 8 kB, kolejka 1, `O_DIRECT` (z pominięciem
  cache stron), plik 256 MB, 5 s. Średnia latencja wyznacza klasę:

| Klasa | Latencja | `random_page_cost` | `effective_io_concurrency` | `maintenance_io_concurrency` | Typowo |
|---|---|---|---|---|---|
| szybki | < 0,5 ms | 1.1 | 200 | 100 | SSD, NVMe |
| średni | 0,5–2 ms | 1.5 | 32 | 16 | dysk sieciowy (Ceph, SAN, chmura), wolny SSD |
| wolny | ≥ 2 ms | 4.0 | 2 | 10 | dysk talerzowy (HDD) |

Po co: domyślne `random_page_cost = 4.0` zakłada dysk talerzowy i na SSD zniechęca
planera do indeksów. Typ dysku z `/sys/block/*/queue/rotational` (z rozwinięciem LVM,
`dm-crypt`, RAID `md`) jest wypisywany tylko informacyjnie — maszyny wirtualne często
zgłaszają `rotational=1` dla dysku na SSD, dlatego decyduje pomiar.

**`fio`** — gdy go nie ma, skrypt go instaluje (`apt-get`, `dnf` albo `zypper`; przez
`sudo`, jeśli nie jesteś rootem) i wypisuje, co robi. Gdy instalacja się nie uda (brak
`sudo`, brak sieci), mierzy metodą zapasową: GNU `dd` z `iflag=direct` w pętli, minus
koszt uruchamiania `dd` — z ostrzeżeniem, że wynik jest mniej wiarygodny (odróżnia HDD,
dysk sieciowy i SSD, ale nie SSD od NVMe). Bez żadnego pomiaru parametry dysku zostają
domyślne PostgreSQL, chyba że sysfs jednoznacznie mówi „fizyczny SSD/NVMe" albo „HDD".

Plik testowy powstaje obok danych (w katalogu wolumenu, nie w samym `PGDATA`) i jest
kasowany po pomiarze. Katalog Dockera bywa niedostępny dla zwykłego użytkownika — wtedy
skrypt szuka zapisywalnego katalogu **na tym samym systemie plików** (katalog
konfiguracyjny, backupów, repozytorium, `$HOME`, `/var/tmp`), a w ostateczności używa
`sudo`. `make db-autotune DIR=/ścieżka` mierzy wskazany katalog.

**Wynik: `$BPP_CONFIGS_DIR/postgresql/autotune.env`** — osobny plik, który należy
w całości do `make db-autotune`: każde uruchomienie pisze go **od nowa** (tryb 0644,
nie ma w nim sekretów). Czytelne zmienne z jednym prefiksem, pod komentarzem z datą,
danymi wejściowymi i wynikiem pomiaru:

```bash
# Wygenerowane przez make db-autotune (2026-12-04 14:03) — plik jest
# w CALOSCI nadpisywany przy kazdym uruchomieniu. ...
# RAM bazy: 5836 MB (DBSERVER_MEM_LIMIT=6g x 0.95); rdzenie: 4 (DBSERVER_CPU_LIMIT=3.5)
# Dysk: /var/lib/docker/volumes/... -> /dev/nvme0n1p2 (ext4), nvme0n1:nvme
# Pomiar: fio fio-3.41: srednio 0.06 ms, 15682 IOPS -> klasa szybki
# wejscie: DBSERVER_MEM_LIMIT=6g POSTGRESQL_RAM_PERCENT=0.95 DBSERVER_CPU_LIMIT=3.5
POSTGRESQL_CONF_shared_buffers=1459MB
POSTGRESQL_CONF_max_connections=250
...
POSTGRESQL_CONF_random_page_cost=1.1
POSTGRESQL_CONF_effective_io_concurrency=200
POSTGRESQL_CONF_maintenance_io_concurrency=100
```

`dbserver` montuje katalog `postgresql/` tylko do odczytu, a `dbserver/conf-z-env.sh`
zamienia każdą linię `POSTGRESQL_CONF_<parametr>=<wartość>` na
`<parametr> = '<wartość>'` w `/postgresql_optimized.conf` — niczego nie liczy ani nie
wykrywa.

**Własne wartości — w `.env`, nie w `autotune.env`.** Reguła jest jedna:
`POSTGRESQL_CONF_<parametr>=<wartość>` w `$BPP_CONFIGS_DIR/.env` **wygrywa** z plikiem.
Tak dopiszesz dowolny inny parametr (np. `POSTGRESQL_CONF_log_min_duration_statement=500`)
albo trwale nadpiszesz wyliczony (`POSTGRESQL_CONF_work_mem=16MB`). Pusta wartość
(`POSTGRESQL_CONF_work_mem=`) wyrzuca parametr z pliku — zostaje domyślny PostgreSQL.
Ręczne poprawki w `autotune.env` zniknęłyby przy następnym `make db-autotune`.
`make db-autotune` wypisuje, które parametry są nadpisane w `.env`.

Nazwa parametru: litery, cyfry, `_` i `.`; inne są pomijane z ostrzeżeniem w logu
`dbserver`. Zmiana pliku albo `.env` dociera do bazy przy `make up` — Compose odtwarza
`dbserver` (krótka przerwa w dostępie do bazy): przy `.env` dlatego, że zmienia się
środowisko kontenera, przy `autotune.env` — bo plik jest wliczany do sumy plików
startowych (`scripts/infra-files-hash.sh`, label usługi).

??? note "Dlaczego katalog, a nie `env_file`"
    Brakujący plik z `env_file` (składnia krótka) wywraca **każde** polecenie
    `docker compose` — także `config` i `pull` — a opcjonalny `env_file` (`required: false`)
    jest dopiero od Compose 2.24, podczas gdy repo wymaga 2.20. Brakujący katalog do
    bind-mountu Docker po prostu zakłada; `make up` (`ensure-config-files`) robi to
    wcześniej sam, żeby katalog nie należał do roota.

**Tryb zgodności.** Gdy nie ma ani pliku, ani **żadnej** zmiennej `POSTGRESQL_CONF_*`
w `.env`, kontener stroi się jak dotąd — `autotune.sh` z limitu pamięci cgroup, bez
pomiaru dysku (`random_page_cost` 4.0) — i wypisuje w logu podpowiedź `make db-autotune`.
Gdy jest choćby jedno ustawienie, autotune w kontenerze **nie działa wcale**: samo
`POSTGRESQL_CONF_log_min_duration_statement` w `.env` bez `autotune.env` oznacza
domyślne PostgreSQL (`shared_buffers = 128MB`). `POSTGRESQL_UNSAFE_BUT_FAST`
(środowiska testowe) `make db-autotune` wlicza do pliku — po wyłączeniu flagi uruchom
go ponownie.

**Kiedy liczy się samo (`make up`):** tylko gdy nie ma jeszcze `autotune.env` **i**
`dbserver` nie działa — czyli przy pierwszym `make up` świeżej instalacji albo po
`make stop`. Przy działającym `dbserverze` `make up` niczego nie mierzy (wynik byłby
zakłócony), tylko wypisuje jedną linię z podpowiedzią. Gdy plik już jest, `make up`
nie mierzy nigdy; jeśli od pomiaru zmieniły się limity bazy (np.
`make configure-resources` przeliczył `DBSERVER_MEM_LIMIT`), wypisuje ostrzeżenie
„przelicz: `make db-autotune` (bez zatrzymywania BPP), potem `make up`". Bez sudo z hasłem — w `make up`
instalacja `fio` próbuje tylko `sudo -n`. Pomija się w trybie bazy zewnętrznej, na
macOS/Windows i przy `BPP_SKIP_DB_AUTOTUNE=1`.

**Pomiar przy działającej bazie.** Ruch może latencję tylko zawyżyć, więc klasa „szybki"
jest wiarygodna i jawne `make db-autotune` zapisuje ją od razu. Klasa „średni" albo
„wolny" może być skutkiem ruchu: skrypt nic nie zapisuje i kończy się błędem. Powtórz
pomiar przy mniejszym ruchu, a gdy wynik się powtarza, przyjmij go: `make db-autotune
FORCE=1`.

**Migracja istniejących instalacji** — na każdym hoście, przed zwykłym wdrożeniem:

```bash
make db-autotune     # sprawdź wypisane wartości i klasę dysku
make run             # wdrożenie jak zwykle; dbserver wstaje z nowymi ustawieniami
```

Bez tego kroku nic się nie psuje: baza dalej stroi się sama w kontenerze, tylko bez
parametrów dysku. Różnica po migracji: rdzenie liczone są z `DBSERVER_CPU_LIMIT`, a nie
ze wszystkich rdzeni hosta, więc `max_worker_processes`/`max_parallel_*` mogą spaść
(zgodnie z limitem CPU kontenera).

Hosty, na których działała wczesna wersja tej funkcji (blok
`# >>> make db-autotune … # <<< make db-autotune` w `.env`), migrują się same: najbliższe
`make up` albo `make db-autotune` przenosi blok do `postgresql/autotune.env` i usuwa go
z `.env` (wypisuje to).

## JIT wyłączony {#jit}

Od grudnia 2026 baza BPP działa z **`jit = off`**. Kontener `dbserver` dopisuje to
na **początku** `/postgresql_optimized.conf` (`dbserver/docker-entrypoint-autotune.sh`),
a `make db-autotune-external` drukuje `jit = off` w gotowcu dla bazy zewnętrznej.

**Dlaczego.** JIT (kompilacja zapytania do kodu maszynowego przez LLVM) opłaca się
przy zapytaniach analitycznych liczonych w sekundach. PostgreSQL włącza go, gdy
*szacowany* koszt zapytania przekroczy `jit_above_cost` (domyślnie 100 000). Zapytania
BPP trwają zwykle kilkadziesiąt milisekund, ale planer potrafi ich koszt mocno
przeszacować. Wtedy sama kompilacja trwa dłużej niż wykonanie.

Pomiar na kopii bazy UMLub (grudzień 2026, PostgreSQL 18, pusty cache):

| Strona / raport | Bez JIT | Z JIT |
|---|---|---|
| Lista autorów | 234 ms | 467 ms |
| Strona autora (1447 prac), jednostki, źródła, rok | bez różnicy (±2%) | |
| Admin: wyszukiwanie autora, listy publikacji | bez różnicy | |
| Raport ewaluacji 2022–2025 | 4,9 s | 5,0 s |
| Raport slotów uczelni (zadanie Celery) | 7,9 s | 7,9 s |

JIT włączył się tylko w dwóch zapytaniach listy autorów (literki alfabetu i liczba
autorów): ok. 90 ms pracy plus 110–120 ms kompilacji. W raportach nie włączył się
ani razu: raport ewaluacji ma zapytanie trwające 2 s, ale z szacowanym kosztem
poniżej progu, a raport slotów to tysiące małych zapytań. Nie znalazł się żaden
przypadek, w którym JIT by pomógł.

**Kiedy zaczyna działać.** Plik konfiguracji powstaje przy starcie kontenera.
Zmiana `dbserver/docker-entrypoint-autotune.sh` zmienia sumę `BPP_INFRA_FILES_HASH`
(`scripts/infra-files-hash.sh`), więc najbliższe `make up` po `git pull` odtwarza
`dbserver`, a baza na kilka sekund się restartuje. Na hostach z `make autoupdate`
dzieje się to samo, gdy tylko zmiana trafi do `main`. Sprawdzenie:

```bash
docker compose exec dbserver psql -U "$DJANGO_BPP_DB_USER" -d "$DJANGO_BPP_DB_NAME" -Atc 'SHOW jit'
```

Nie ustawiaj tego przez `ALTER SYSTEM`. Wpis w `postgresql.auto.conf` wygrywa z
plikiem konfiguracji na zawsze, więc późniejsze `POSTGRESQL_CONF_jit` przestałoby działać.

**Włączenie z powrotem na jednym serwerze:** `POSTGRESQL_CONF_jit=on` w
`$BPP_CONFIGS_DIR/.env` i restart `dbserver`. Wpis z `.env` trafia niżej w pliku
i wygrywa. Pusta wartość (`POSTGRESQL_CONF_jit=`) **nie** włącza JIT: oznacza
„brak nadpisania”, czyli zostaje `off`.

### Kiedy wrócić do JIT

Pomiar powtórz, gdy zajdzie któraś z tych zmian:

1. **Nowa wersja główna PostgreSQL** (np. 16 → 18 na serwerach klientów). Zmieniają
   się wtedy planer, szacunki kosztów i sam JIT.
2. **Nowy ciężki raport lub zadanie liczone jednym dużym zapytaniem SQL**:
   agregaty po całej bibliografii, przepisanie ewaluacji albo raportu slotów na
   SQL zbiorczy, widoki zmaterializowane, eksporty liczone w bazie. JIT pomaga tam,
   gdzie jedno zapytanie przez sekundy liczy wyrażenia na milionach wierszy.
3. **Klient wielokrotnie większy od UMLub** (rząd wielkości więcej rekordów lub
   autorów).

**Warunek włączenia:** zmierzony zysk co najmniej 20% czasu całej operacji, na którą
ktoś czeka (strona, raport, zadanie), i przy tym brak pogorszenia o więcej niż 10%
na stronach publicznych i w module redagowania przy pustym cache.

**Jak włączać:**

- **Najpierw punktowo w kodzie BPP:** `SET LOCAL jit = on` w transakcji tego
  jednego raportu lub zadania, któremu JIT pomaga. Reszta zostaje bez JIT.
- **Globalnie tylko z wysokim progiem**, np. `POSTGRESQL_CONF_jit=on` razem z
  `POSTGRESQL_CONF_jit_above_cost=5000000`. Domyślne 100 000 jest dla BPP za niskie,
  bo przeszacowane zwykłe zapytania przekraczają je bez trudu.

**Jak mierzyć:** w BPP robi to komenda `manage.py pomiar_jit` (bpp, PR 1338;
opis: `docs/deweloper/postgresql-jit.md` w repozytorium BPP). Zbiera zapytania SQL
z typowych stron i raportów, a potem każde odtwarza kilka razy z `SET jit = on`
i `SET jit = off`. `EXPLAIN (ANALYZE)` przy
`jit = on` pokazuje w sekcji `JIT` czas samej kompilacji. Do tego mierz czas
całych stron i raportów. Mierz na kopii bazy największego klienta, przy pustym
cache i na wolnej maszynie.

## Minor upgrade (ten sam major, np. 16.13 → 16.14)

Format PGDATA jest binarnie kompatybilny w obrębie tego samego majora, więc wystarczy
zmiana tagu i restart:

```bash
# 1. W $BPP_CONFIGS_DIR/.env zmień: DJANGO_BPP_POSTGRESQL_VERSION=16.14
# 2. Pobierz nowy obraz i odśwież kontener:
docker compose pull dbserver
docker compose up -d dbserver
```

## Major upgrade (np. 16.13 → 18.3)

Między różnymi major wersjami **nie ma binarnej kompatybilności formatu PGDATA** — każdy
nowy kontener musi wystartować na pustym, świeżo zainicjalizowanym wolumenie. Dane przenosi
się metodą *logical dump & restore*:

```bash
make upgrade-postgres
```

Skrypt (`scripts/upgrade-postgres.sh`) interaktywnie wykonuje kroki:

1. `make db-backup` — świeży `pg_dump -Fd -j N` w `$DJANGO_BPP_HOST_BACKUP_DIR`
2. Stop usług zależnych (app, workery, beat, denorm-queue, flower, authserver)
3. Stop+rm `dbserver`
4. Kopia wolumenu `${COMPOSE_PROJECT_NAME}_postgresql_data` → `..._pg<old>_<ts>`
   (zostaje do ręcznego usunięcia po weryfikacji)
5. Usunięcie `postgresql_data` — nowy kontener potrzebuje pustego wolumenu
6. Bump `DJANGO_BPP_POSTGRESQL_VERSION` (+ `_MAJOR`) w `.env`
7. `docker compose pull dbserver` + `up -d dbserver` → initdb na nowym majorze
8. `pg_restore -Fd -j N` z tarballa
9. `make up` + `make migrate` + smoke-test logów appservera (kolejność istotna:
   `make migrate` robi `docker compose exec appserver …`, więc wymaga już
   działającego appservera — `make up` musi być pierwsze)

### Wymagania

- Obraz `postgres:<MAJOR.MINOR>` — oficjalny obraz Docker, wszystkie majory są zawsze
  dostępne (krok 1 robi `docker pull` i wyłapie literówkę w wersji; skrypt nie buduje obrazu).
- Wolne miejsce: ~2.5× rozmiar PGDATA (tarball + kopia wolumenu).
- Stack musi być uruchomiony (`make up`), żeby wykonać `pg_dump`.

### Auto-rollback

Jeśli nowy `dbserver` padnie na kroku [8/10] (błąd init, timeout healthchecku,
niekompatybilny layout wolumenu — np. PG18+), skrypt pyta `„Wykonac auto-rollback?"`.
Po potwierdzeniu: revert bumpu `.env`, usunięcie zepsutego `postgresql_data`, restore
z `BACKUP_VOLUME`, start starego `dbserver`. Backup volume usuwany po sukcesie, tarball
zostaje jako DR.

### Resume po błędzie (`--from-step=N`)

Skrypt zapisuje stan do `$BPP_CONFIGS_DIR/.upgrade-rollback-<ts>` (zaraz po potwierdzeniu,
przed krokiem 1; po kroku 3 dopisuje ścieżkę tarballa). Jeśli krok padnie (np. 8), wznów
bez powtarzania dumpu/kopii wolumenu:

```bash
bash scripts/upgrade-postgres.sh --from-step=8
# auto-wykrywa najnowszy plik stanu, lub podaj --rollback-file=<path>
```

Trap błędu (`on_error`) drukuje dokładną komendę resume. Krok 5 padnie, gdy
`BACKUP_VOLUME` już istnieje (usuń ręcznie); krok 9 zgłasza konflikty przy częściowo
załadowanych danych. `--help` po pełny opis.

### Manualny rollback

Stary wolumen + tarball zostają. Kroki znajdziesz w `$BPP_CONFIGS_DIR/.upgrade-rollback-<ts>`.

## Tryb external

Pełny opis przygotowania serwera i podłączenia BPP: [Baza zewnętrzna](baza-zewnetrzna.md).

`BPP_DATABASE_COMPOSE=docker-compose.database.external.yml`: upgrade samej bazy wykonujesz
po swojej stronie (managed service, RDS blue/green, `pg_upgradecluster` itp.), a skrypt
wykrywa to i pokazuje 3-krokową instrukcję — opcjonalnie bumpuje `_VERSION` + `_MAJOR` i
odświeża sentinel (nocny `pg_dump` wykonuje się w nim przez `docker exec`).

### Autotune dla bazy zewnętrznej {#autotune-external}

Bazę w Dockerze stroi [`make db-autotune`](#db-autotune). Zewnętrznego serwera nie
widzimy, więc jego parametry podajesz sam — dostajesz gotowiec do wklejenia, policzony
**tymi samymi wzorami**:

```bash
make db-autotune-external RAM=16G CPU=8 DISK=ssd   # parametry SERWERA BAZY, nie tego hosta
```

`DISK=` (opcjonalny; `ssd` — także NVMe, `siec`, `hdd`) dokleja `random_page_cost`
i `effective_`/`maintenance_io_concurrency` według [tej samej tabeli](#db-autotune).
Dysku obcego serwera stąd nie zmierzymy — wybierz klasę sam (albo zmierz go `fio`
na tamtym serwerze). Bez `DISK=` tych parametrów w gotowcu nie ma.

Wynik ma trzy części:

1. **fragment `postgresql.conf`** — na koniec pliku albo jako osobny plik w `conf.d/`;
2. **to samo jako `ALTER SYSTEM SET …`** + `SELECT pg_reload_conf();` — gdy nie masz
   dostępu do plików serwera; z listą parametrów, które wchodzą dopiero po
   **restarcie** PostgreSQL (`max_connections`, `shared_buffers`, `wal_buffers`,
   `max_worker_processes`);
3. **porównanie z tym, co baza ma teraz** (tylko w trybie external, przy działającym
   sentinelu `dbserver`) — który parametr się zmieni i czy wymaga restartu.

Komenda **niczego nie zmienia** — ani w bazie, ani w `.env`.

Po co to jest: `max_connections` ustawione za wysoko jak na RAM bazy (każde połączenie
może zająć kilka razy `work_mem`) kończy się padnięciem bazy pod skanem botów, zanim
zadziała jakikolwiek limit połączeń. Autotune liczy oba parametry razem z tego samego
RAM-u (100 połączeń na 1 GB, maks. 250). Zakładamy serwer **dedykowany** bazie — jeśli
dzieli maszynę z czymś innym, podaj `RAM=` tyle, ile ma dostać PostgreSQL.

Po zmianie `max_connections` zrób `make up` — przeliczy
[budżet połączeń](pula-polaczen.md#budzet-polaczen) (limit nginksa względem puli
appservera; `make db-budget` ostrzega, gdy pula nie mieści się w `max_connections`).
