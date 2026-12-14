# pgbouncer — pula połączeń dla appservera

Appserver łączy się z PostgreSQL przez **pgbouncer** w trybie `session`.
Włączone domyślnie, bez żadnej zmiany w `.env`.

## Po co

Django w appserverze otwiera nowe połączenie z bazą przy **każdym** żądaniu
i zamyka je na końcu. Pomiar na publikacje.up.lublin.pl (27.09.2026): samo
połączenie kosztowało **18 ms**, a pierwsze zapytanie na świeżym połączeniu
kolejne ~8 ms (zimny cache katalogu) — przy medianie całego żądania 100 ms.

pgbouncer trzyma gotowe połączenia z bazą i oddaje je kolejnym żądaniom. Znika
tworzenie procesu PostgreSQL i zimny cache; zostaje tańsze logowanie do samego
pgbouncera (SCRAM).

To **nie** jest ochrona przed zalewem ruchu — tę dają
[limity nginx i appservera](../architektura/rate-limiting.md#limit-globalny).

## Co idzie przez pulę

| Serwis | Połączenie z bazą |
|---|---|
| appserver | **przez pgbouncer** |
| authserver, workerserver, celerybeat, denorm-queue, flower | bezpośrednio |
| netdata (`bpp_monitor`) | bezpośrednio — ma widzieć prawdziwy serwer |
| backup / restore | `docker exec` w `dbserver` — bez zmian |

pgbouncer łączy się z `DJANGO_BPP_DB_HOST`/`DJANGO_BPP_DB_PORT` — czyli
z `dbserver` albo z [bazą zewnętrzną](postgresql.md). Ta sama konfiguracja
w obu trybach. Logowanie tym samym kontem co dotąd
(`DJANGO_BPP_DB_USER`/`_PASSWORD`).

## Zmienne (`$BPP_CONFIGS_DIR/.env`)

| Zmienna | Domyślnie | Znaczenie |
|---|---|---|
| `BPP_APPSERVER_DB_HOST` | `pgbouncer` | dokąd łączy się appserver |
| `BPP_APPSERVER_DB_PORT` | `6432` | port dla powyższego |
| `BPP_APPSERVER_DB_POOL` | `false` | [pula połączeń w procesie appservera](#pula-polaczen-w-procesie-appservera) |
| `PGBOUNCER_POOL_SIZE` | `80`, obniżane przez [budżet](#budzet-polaczen) | maks. połączeń pgbouncera do bazy |
| `PGBOUNCER_MAX_CLIENT_CONN` | `1000` | maks. połączeń appservera do pgbouncera |
| `PGBOUNCER_IDLE_SESSION_TIMEOUT` | `600` | po ilu sekundach bezczynności PostgreSQL zamyka sesję z puli, a pgbouncer zwalnia jej miejsce (`idle_session_timeout` na backendach puli; `0` = nigdy); chroni pulę przed sesjami, które appserver zgubił |
| `PGBOUNCER_VERSION` | `v1.25.2-p0` | tag obrazu `edoburu/pgbouncer` |
| `PGBOUNCER_MEM_LIMIT` / `_CPU_LIMIT` | `64m` / `2` | [limity zasobów](limity-zasobow.md) |

Pusta wartość = domyślna; błędna liczba = `OSTRZEZENIE` w logu i domyślna.

Appserver bezpośrednio do bazy (z pominięciem puli):

```
BPP_APPSERVER_DB_HOST=dbserver     # albo host bazy zewnętrznej
BPP_APPSERVER_DB_PORT=5432
```

potem `make up`. Usługa `pgbouncer` dalej działa i dalej musi być zdrowa.

## Pula połączeń w procesie appservera

BPP z psycopg 3 (od RC z grudnia 2026) potrafi trzymać otwarte połączenia
z bazą w puli wewnątrz procesu appservera. Żądanie nie loguje się wtedy do
pgbouncera od nowa (na produkcji ok. 9 ms na żądaniu, głównie SCRAM).

```
BPP_APPSERVER_DB_POOL=1
```

potem `docker compose up -d --no-deps appserver`. Tylko appserver:
`denorm-queue` ma pulę wyłączoną na sztywno (trzyma `LISTEN` na swoim
połączeniu), pozostałe serwisy jej nie dostają. **Nie** wpisuj
`DJANGO_BPP_DB_POOL` wprost do `.env` — dostałyby ją wszystkie serwisy.

Rozmiar puli: `DJANGO_BPP_DB_POOL_MIN_SIZE` (domyślnie 2),
`DJANGO_BPP_DB_POOL_MAX_SIZE` (10), `DJANGO_BPP_DB_POOL_TIMEOUT` (10 s),
`DJANGO_BPP_DB_POOL_MAX_LIFETIME` (3600 s) — bez puli nic nie robią.
W trybie `session` każde połączenie z puli zajmuje jedno miejsce w puli
pgbouncera: `MAX_SIZE` × liczba procesów appservera musi zmieścić się
w `PGBOUNCER_POOL_SIZE` razem z resztą ruchu appservera.

**Pula jest sufitem równoczesnych żądań.** Appserver ma najwyżej
`WEB_CONCURRENCY` × `DJANGO_BPP_DB_POOL_MAX_SIZE` połączeń (domyślnie 1 × 10;
przy `WEB_CONCURRENCY=2` — 20), bez względu na to, czy idzie przez pgbouncer,
czy wprost do bazy. Żądanie ponad ten sufit czeka na wolne połączenie
`DJANGO_BPP_DB_POOL_TIMEOUT` (10 s) i kończy się błędem 500 (`PoolTimeout`).
Dlatego przy włączonej puli [budżet połączeń](#budzet-polaczen) obniża limit
nginksa do rozmiaru puli: nadmiar dostaje od razu 429, a nie 500 po 10 s.
Otwarte WebSockety (`/asgi/notifications/`, także od botów) nie zajmują
miejsc w tym limicie — nginx nie liczy żądań z nagłówkiem `Upgrade`
([limit globalny](../architektura/rate-limiting.md#limit-globalny)), więc
nawet niski sufit (10) nie zostanie zjedzony przez karty z powiadomieniami.

Incydent z 13.12.2026 (UP Lublin): appserver wprost do bazy z pulą
`2 × 10 = 20`, nginx wpuszczał 60 żądań naraz. Przy zalewie scrapera ok. 40
żądań czekało na pulę — 73 błędy `PoolTimeout`.

Obraz BPP starszy niż wersja z psycopg 3 zmienną ignoruje.

## Pula a `max_connections`

Do tego samego serwera łączą się też bezpośrednio Celery, denorm-queue
i reszta. Przy starcie pgbouncer odczytuje `max_connections` i — jeśli pula
się nie mieści — **przycina ją** z ostrzeżeniem w logu:

```
bpp-pgbouncer: OSTRZEZENIE: PGBOUNCER_POOL_SIZE=80 przekracza max_connections=100 minus rezerwa 40 — przycinam do 60. Obniz BPP_NGINX_GLOBAL_CONN do <= 60 albo podnies DBSERVER_MEM_LIMIT (autotune: 100 polaczen na 1 GB).
```

## Budżet połączeń {#budzet-polaczen}

Ogniwa łańcucha „bot → nginx → appserver → pgbouncer → PostgreSQL" muszą do
siebie pasować. Jeśli nginx wpuszcza więcej żądań naraz, niż pula ma połączeń,
nadmiar **czeka w kolejce pgbouncera** do 15 s (`query_wait_timeout`) i kończy się
timeoutem, zamiast od razu dostać czytelne **429**. Dlatego `make up` liczy
budżet z jednego źródła — RAM-u bazy:

```text
RAM bazy        → max_connections   (te same wzory co autotune dbservera: 100 na 1 GB, maks. 250)
max_connections → pula pgbouncera   (minus rezerwa max(40, 20 + ¾ × rdzenie) na połączenia bezpośrednie)
pula            → nginx: żądań naraz (BPP_NGINX_GLOBAL_CONN; ponad to 429)

z BPP_APPSERVER_DB_POOL dochodzi drugie ogniwo:
appserver → pula w procesie (WEB_CONCURRENCY × DJANGO_BPP_DB_POOL_MAX_SIZE) → pgbouncer albo wprost baza
nginx: żądań naraz = min(powyższe, pula w procesie)
```

Podgląd całego łańcucha (tylko do odczytu):

```bash
make db-budget
```

Skąd RAM bazy:

| Tryb bazy | Źródło |
|---|---|
| w Dockerze | `DBSERVER_MEM_LIMIT` × `POSTGRESQL_RAM_PERCENT` (0,95) — tak samo jak autotune; gdy jest `POSTGRESQL_CONF_max_connections` (w `.env` albo w `postgresql/autotune.env` z [`make db-autotune`](postgresql.md#db-autotune); `.env` wygrywa), budżet bierze `max_connections` wprost stamtąd |
| zewnętrzna | **`BPP_DB_RAM`** w `.env` (np. `BPP_DB_RAM=16G`). Bez niej budżetu nie ma — zostają domyślne limity, a pula jest przycinana tylko do `max_connections` odczytanego z bazy |

Zasady:

- budżet **tylko obniża** wartości domyślne (pula 80, nginx 60) — nigdy ich nie podnosi;
- przy włączonej [puli w procesie appservera](#pula-polaczen-w-procesie-appservera)
  limit nginksa to też najwyżej `WEB_CONCURRENCY` × `DJANGO_BPP_DB_POOL_MAX_SIZE`
  (domyślnie 1 × 10 = 10) — także dla bazy zewnętrznej bez `BPP_DB_RAM`;
  `make db-budget` pokazuje to ogniwo i ostrzega, gdy jawne `BPP_NGINX_GLOBAL_CONN`
  jest większe od puli, gdy pula appservera idącego wprost do bazy nie mieści się
  w `max_connections` minus rezerwa albo gdy przy pgbouncerze jest większa od jego puli;
- jawne `PGBOUNCER_POOL_SIZE` i `BPP_NGINX_GLOBAL_CONN` w `.env` **wygrywają**;
  `make db-budget` i log startu nginksa ostrzegają, gdy łamią budżet;
- wynik `make up` zapisuje w `.env` jako `BPP_BUDGET_POOL` i `BPP_BUDGET_NGINX_CONN` —
  **nie edytuj ich**, są przeliczane przy każdym `make up`;
- pgbouncer przy starcie i tak przycina pulę do **prawdziwego** `max_connections`
  (patrz wyżej) — to siatka bezpieczeństwa, gdy baza zewnętrzna ma inne
  `max_connections`, niż wynika z `BPP_DB_RAM`.

Przykład: baza w Dockerze z `DBSERVER_MEM_LIMIT=512m` → `max_connections` 47 →
pula 10 → nginx przepuszcza 10 żądań naraz, jedenaste dostaje 429 od razu.

Przykład z pulą appservera: `BPP_APPSERVER_DB_POOL=1`, `WEB_CONCURRENCY=2`,
domyślne `DJANGO_BPP_DB_POOL_MAX_SIZE` (10) → pula w procesie 20 → nginx
przepuszcza 20 żądań naraz zamiast 60.

## Diagnostyka

```bash
make pgbouncer-stats        # stan puli: kolejka, wolne/zajęte, sesje wiszące bez zapytań
make db-connection-stats    # kto trzyma połączenia z PostgreSQL, rozbite na kontenery
docker compose logs pgbouncer | grep bpp-pgbouncer     # konfiguracja przy starcie
docker compose logs pgbouncer | grep stats             # co 60 s; pole "wait" > 0 = kolejka
```

Obie komendy są tylko do odczytu. Przy podejrzeniu „baza nie wyrabia” idź po
kolei:

1. **`make db-connection-stats`** — ile z `max_connections` jest zajęte i przez kogo.
   Przy działającej puli pgbouncer ma twardy sufit (`PGBOUNCER_POOL_SIZE`), więc
   jeśli PostgreSQL odrzuca klientów (`too many clients` /
   `zbyt wielu klientów`), przepełnienie robi **reszta**: usługi łączące się
   bezpośrednio. Kolumna `idle-tx` > 0 przez dłużej niż minutę to otwarta
   transakcja trzymająca blokady.
2. **`make pgbouncer-stats`** — czy pula jest pełna. `w kolejce` > 0 znaczy, że
   appserver czeka na wolne połączenie (po 15 s dostaje błąd).

!!! warning "`idle` w PostgreSQL nie znaczy „wolne” w puli"
    Pula pracuje w trybie `session`: połączenie z bazą jest przypisane do
    klienta na **całe jego połączenie**, także między zapytaniami. Backend
    pgbouncera widoczny w `pg_stat_activity` jako `idle` może więc być wolnym
    połączeniem puli albo sesją, którą appserver trzyma i nic na niej nie robi.
    Rozróżnia je dopiero `make pgbouncer-stats` (`Serwery: N przypisane
    klientom | M wolne`).

Sekcja „czas od ostatniego zapytania” w `make pgbouncer-stats` wyłapuje sesje,
które trzymają połączenie, ale nie pytają bazy. Jedna próbka nic nie
rozstrzyga — **powtórz pomiar za kilkanaście minut pod ruchem**:

- liczba **stała**, mniej więcej równa liczbie procesów gunicorna, to narzut
  startowy (każdy worker trzyma jedno połączenie) — niegroźny;
- liczba **rosnąca** znaczy, że appserver nie oddaje połączeń po żądaniu
  i w końcu zapcha pulę. Doraźnie pomaga wyższe `PGBOUNCER_POOL_SIZE` (o ile
  `max_connections` ma zapas — patrz `make db-connection-stats`), przyczyna jest
  w obrazie BPP.

Długie zapytanie też ma dawny czas ostatniego zapytania — porównaj z kolumną
`active` w `make db-connection-stats`.

## Awarie

pgbouncer jest infrastrukturą jak `dbserver`: gdy jest `unhealthy`, appserver
nie startuje, a `make up` kończy się błędem. Celery, denorm i panele działają
dalej.

Przyczyna jest w logu pgbouncera (`docker compose logs pgbouncer`). Gdy brzmi
`server login failed: … database "…" does not exist`, pgbouncer jest zdrowy —
po drugiej stronie nie ma bazy z `DJANGO_BPP_DB_NAME`. Przy
[bazie zewnętrznej](baza-zewnetrzna.md) ten przypadek łapie już wcześniej
healthcheck `dbserver`a (wartownik się loguje), więc pgbouncer nawet nie
rusza.
