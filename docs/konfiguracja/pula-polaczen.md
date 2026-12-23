# Pula połączeń z bazą (appserver)

Appserver trzyma otwarte połączenia z PostgreSQL w **puli wewnątrz własnego
procesu** (psycopg 3, `DJANGO_BPP_DB_POOL`). Włączone domyślnie, bez żadnej
zmiany w `.env`. Appserver łączy się z bazą wprost — z `DJANGO_BPP_DB_HOST`
i `DJANGO_BPP_DB_PORT`, tak samo jak pozostałe usługi.

Do grudnia 2026 tę rolę pełnił osobny kontener **pgbouncer**; został usunięty
z deploymentu — patrz [pgbouncer (usunięty)](pgbouncer.md).

## Po co

Bez puli Django (`CONN_MAX_AGE=0`) otwiera nowe połączenie z bazą przy
**każdym** żądaniu i zamyka je na końcu. Na instalacji produkcyjnej samo
połączenie kosztowało ok. 18 ms, a pierwsze zapytanie na świeżym połączeniu
kolejne ~8 ms (zimny cache katalogu) — przy medianie całego żądania 100 ms.
Pula oddaje kolejnym żądaniom gotowe, rozgrzane połączenie.

To **nie** jest ochrona przed zalewem ruchu — tę dają
[limity nginx i appservera](../architektura/rate-limiting.md#limit-globalny).

## Kto ma pulę

| Serwis | Połączenie z bazą |
|---|---|
| appserver | **pula w procesie** (domyślnie) |
| denorm-queue | bez puli — **na sztywno** (trzyma `LISTEN` na swoim połączeniu) |
| authserver, workerserver, celerybeat, flower | bez puli |
| netdata (`bpp_monitor`) | bez puli |
| backup / restore | `docker exec` w `dbserver` — bez zmian |

Wszystkie łączą się z `DJANGO_BPP_DB_HOST`/`DJANGO_BPP_DB_PORT` — czyli
z `dbserver` albo z [bazą zewnętrzną](baza-zewnetrzna.md).

## Zmienne (`$BPP_CONFIGS_DIR/.env`)

| Zmienna | Domyślnie | Znaczenie |
|---|---|---|
| `BPP_APPSERVER_DB_POOL` | `true` | pula w procesie appservera; `0`/`false` = wyłączona |
| `DJANGO_BPP_DB_POOL_MIN_SIZE` | `2` | ile połączeń pula trzyma zawsze otwartych (na proces) |
| `DJANGO_BPP_DB_POOL_MAX_SIZE` | `15` | maks. połączeń puli **na proces** appservera |
| `DJANGO_BPP_DB_POOL_TIMEOUT` | `10` | ile sekund żądanie czeka na wolne połączenie, zanim dostanie 500 (`PoolTimeout`) |
| `DJANGO_BPP_DB_POOL_MAX_LIFETIME` | `3600` | po ilu sekundach pula wymienia połączenie na nowe |
| `WEB_CONCURRENCY` | `2` | liczba procesów appservera — każdy ma własną pulę |

`WEB_CONCURRENCY` i `DJANGO_BPP_DB_POOL_MAX_SIZE` ustawia bpp-deploy
(`docker-compose.application.yml`; sam obraz BPP dałby 1 × 10), pozostałe
`DJANGO_BPP_DB_POOL_*` pochodzą z BPP; bez puli nic nie robią.
Po zmianie: `make up` (albo `docker compose up -d --no-deps appserver`).

**Nie** wpisuj `DJANGO_BPP_DB_POOL` wprost do `.env` — dostałyby ją wszystkie
serwisy z `env_file`. Pulą steruje wyłącznie `BPP_APPSERVER_DB_POOL`, które
compose zamienia na `DJANGO_BPP_DB_POOL` tylko w appserverze.

### Wyłączenie puli

```
BPP_APPSERVER_DB_POOL=0
```

potem `make up`. Appserver wraca do połączenia na każde żądanie
(`CONN_MAX_AGE=0`). Tak samo zachowuje się obraz BPP starszy niż wersja
z psycopg 3 — zmienną ignoruje i łączy się z bazą wprost, bez puli.

## Pula jest sufitem równoczesnych żądań

Appserver ma najwyżej `WEB_CONCURRENCY` × `DJANGO_BPP_DB_POOL_MAX_SIZE`
połączeń (domyślnie 2 × 15 = 30; przy `WEB_CONCURRENCY=4` — 60). Żądanie ponad ten
sufit czeka na wolne połączenie `DJANGO_BPP_DB_POOL_TIMEOUT` (10 s) i kończy
się błędem 500 (`PoolTimeout`). Dlatego [budżet połączeń](#budzet-polaczen)
obniża limit nginksa do rozmiaru puli: nadmiar dostaje od razu 429, a nie 500
po 10 s.

Otwarte WebSockety (`/asgi/notifications/`, także od botów) nie zajmują
miejsc w tym limicie — nginx nie liczy żądań z nagłówkiem `Upgrade`
([limit globalny](../architektura/rate-limiting.md#limit-globalny)), więc
nawet niski sufit (10) nie zostanie zjedzony przez karty z powiadomieniami.

Incydent z 13.12.2026 (instalacja produkcyjna): pula `2 × 10 = 20`, nginx
wpuszczał 60 żądań naraz. Przy zalewie scrapera ok. 40 żądań czekało na
pulę — kilkadziesiąt błędów `PoolTimeout`.

Większy ruch równoległy = większe `DJANGO_BPP_DB_POOL_MAX_SIZE` albo więcej
procesów (`WEB_CONCURRENCY`) — o ile mieści się to w `max_connections`
(niżej).

## Budżet połączeń {#budzet-polaczen}

Ogniwa łańcucha „bot → nginx → appserver → PostgreSQL" muszą do siebie
pasować. `make up` pyta bazę o `max_connections` i liczy z tego oraz z rozmiaru
puli appservera:

```text
baza            → max_connections        (SHOW max_connections; gdy baza milczy — wyliczenie z jej RAM-u)
max_connections → dla appservera         (minus rezerwa max(40, 20 + ¾ × rdzenie) na usługi bez puli:
                                          Celery, denorm-queue, beat, authserver, monitoring, superuser)
pula appservera = WEB_CONCURRENCY × DJANGO_BPP_DB_POOL_MAX_SIZE
nginx: żądań naraz = min(60, dla appservera, pula appservera)   (ponad to 429)
kolejka appservera = max(25, 2 × DJANGO_BPP_DB_POOL_MAX_SIZE + 10) na proces   (ponad to 503)
```

Bez puli (`BPP_APPSERVER_DB_POOL=0`) każde równoczesne żądanie to osobne
połączenie z bazą, więc sufitem nginksa jest samo „dla appservera”, a kolejka
appservera zostaje taka, jaką ustawia obraz BPP (80 na proces).

Podgląd całego łańcucha (tylko do odczytu):

```bash
make db-budget
```

### Skąd `max_connections` {#skad-max-connections}

Wprost z bazy: `SHOW max_connections` przez kontener `dbserver` (w trybie bazy
zewnętrznej — przez wartownika, tymi samymi danymi logowania co BPP). `make
db-budget` przy wartości podaje jej źródło:

| Opis w `make db-budget` | Znaczenie |
|---|---|
| `odczytane z bazy: SHOW max_connections` | baza odpowiedziała |
| `… — baza nie odpowiedziala` | pierwszy start, zatrzymana baza, złe hasło: wartość z ustawień albo RAM-u bazy (tabela niżej) |
| `domyslne PostgreSQL: …` | baza w Dockerze ma ustawienia `POSTGRESQL_CONF_*`, ale bez `max_connections`, albo `.env` kasuje je pustą wartością (`POSTGRESQL_CONF_max_connections=`): PostgreSQL użyje wtedy swojego domyślnego 100, a nie wyliczenia z RAM-u |
| `… dzialajaca baza ma jeszcze N, zmiana wejdzie przy make up` | baza w Dockerze: zmieniono jej RAM lub strojenie, a kontener działa jeszcze ze starym; budżet liczy się już z nowej wartości, bo ten sam `make up` go odtworzy |

Pytanie ma limit czasu (najwyżej kilkanaście sekund) i nigdy nie zatrzymuje `make up`.
Jeśli zmienisz `max_connections` na serwerze zewnętrznym, budżet uwzględni to przy
następnym `make up`.

Skąd RAM bazy, gdy baza nie odpowiada:

| Tryb bazy | Źródło |
|---|---|
| w Dockerze | `DBSERVER_MEM_LIMIT` × `POSTGRESQL_RAM_PERCENT` (0,95) — tak samo jak autotune; gdy jest `POSTGRESQL_CONF_max_connections` (w `.env` albo w `postgresql/autotune.env` z [`make db-autotune`](postgresql.md#db-autotune); `.env` wygrywa), budżet bierze `max_connections` wprost stamtąd, a gdy są tylko inne `POSTGRESQL_CONF_*` — domyślne 100 PostgreSQL (tak samo wystartuje baza) |
| zewnętrzna | **`BPP_DB_RAM`** w `.env` (np. `BPP_DB_RAM=16G`), opcjonalne. Bez niej budżet liczy się wtedy tylko z puli appservera |

Zasady:

- budżet **tylko obniża** domyślny limit nginksa (60) — nigdy go nie podnosi;
- rozmiaru puli budżet nie zmienia — `make db-budget` (i `make up`)
  **ostrzega**, gdy pula nie mieści się w `max_connections` minus rezerwa
  (przy pełnym obciążeniu baza odpowie wtedy `too many clients`);
- jawne `BPP_NGINX_GLOBAL_CONN` w `.env` **wygrywa**; `make db-budget` i log
  startu nginksa ostrzegają, gdy jest większe od puli (albo, bez puli, od
  miejsca dla appservera);
- jawne `GUNICORN_LIMIT_CONCURRENCY` w `.env` też **wygrywa** (`0` = bez limitu);
- wynik `make up` zapisuje w `.env` jako `BPP_BUDGET_NGINX_CONN`
  i `BPP_BUDGET_GUNICORN_LIMIT` — **nie edytuj ich**, są przeliczane przy każdym `make up`. Dawne `BPP_BUDGET_POOL`
  (pula pgbouncera) `make up` usuwa samo.

Przykład: domyślne ustawienia (pula 2 × 15) → nginx przepuszcza 30 żądań
naraz, trzydzieste pierwsze dostaje 429 od razu. `WEB_CONCURRENCY=2` i
`DJANGO_BPP_DB_POOL_MAX_SIZE=6` → pula 12 → nginx 12.

### Kolejka appservera {#kolejka-appservera}

`GUNICORN_LIMIT_CONCURRENCY` liczy **na proces** wszystkie otwarte połączenia: żądania,
WebSockety (karty z powiadomieniami) i żądania, na które klient już nie czeka,
a których miejsce nginx oddał następnym. Stałe 80 przy małej puli to za dużo:
na instalacji z 12 procesami po 6 połączeń zator po restarcie trwał kilka minut
i kończył się błędami `PoolTimeout`. Krótsza kolejka odrzuca nadmiar od razu (503).

| `DJANGO_BPP_DB_POOL_MAX_SIZE` | Kolejka na proces |
|---|---|
| 6 | 25 |
| 15 (domyślnie) | 40 |
| 20 | 50 |

Gdy redaktorzy trzymają otwartych bardzo dużo kart i dostają 503 mimo małego
ruchu, ustaw większe `GUNICORN_LIMIT_CONCURRENCY` w `.env`.

Przykład bez puli: baza w Dockerze z `DBSERVER_MEM_LIMIT=512m` →
`max_connections` 47 → dla appservera 10 (minimum) → nginx 10.

## Diagnostyka

```bash
make db-budget              # łańcuch max_connections (z bazy) → pula → kolejka → nginx
make db-connection-stats    # kto trzyma połączenia z PostgreSQL, rozbite na kontenery
```

Obie komendy są tylko do odczytu. Przy podejrzeniu „baza nie wyrabia”:

1. **`make db-connection-stats`** — ile z `max_connections` jest zajęte i przez
   kogo. Appserver z pulą ma twardy sufit, więc jeśli PostgreSQL odrzuca
   klientów (`too many clients` / `zbyt wielu klientów`), przepełnienie robi
   **reszta**: usługi bez puli. Połączenia appservera w stanie `idle` to wolne
   połączenia jego puli. Kolumna `idle-tx` > 0 przez dłużej niż minutę to
   otwarta transakcja trzymająca blokady.
2. Błędy `PoolTimeout` w logu appservera (`make logs-appserver`, GlitchTip)
   znaczą, że żądania czekały na pulę dłużej niż `DJANGO_BPP_DB_POOL_TIMEOUT` —
   sprawdź `make db-budget` (czy limit nginksa nie jest wyższy od puli) i
   `make rate-limit-stats`.
