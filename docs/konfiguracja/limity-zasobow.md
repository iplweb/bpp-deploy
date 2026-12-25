# Limity zasobów

Każdy kontener (poza trzema efemerycznymi — patrz [Bez limitu](#bez-limitu)) ma zmienne
`*_MEM_LIMIT` / `*_CPU_LIMIT`, żeby rozszalały kontener nie zjadł hosta. RAM jest limitem
**twardym** (przekroczenie → OOM kill), CPU **miękkim** (throttling). Domyślne wartości
docierają do każdej instalacji przez `${VAR:-default}` w plikach compose, więc stack działa
out-of-the-box po `git pull && make up`.

!!! warning "Minimalne wymagania sprzętowe"
    **Minimum: 12 GB RAM. Zalecane: 16 GB+ RAM.** Suma stałych limitów (~5,2 GB,
    od 14 GB RAM ~5,6 GB) + minimalne progi usług zmiennych (dbserver/appserver/workerserver
    = 5 GB) + rezerwa OS (2 GB) daje ~12,2 GB. Przy 12 GB jest więc na styk: usługi zmienne
    dostają samo minimum, a skrypt ostrzega o niewielkim przekroczeniu budżetu. Dopiero od 16 GB nadwyżka realnie zasila bazę, aplikację i workery.
    Poniżej 12 GB `configure-resources` ostrzega o ryzyku OOM.

## Model: stałe capy + usługi zmienne

`configure-resources` dzieli usługi na dwie grupy:

- **Stały cap (FIXED)** — usługi o przewidywalnym apetycie na RAM dostają sztywny sufit
  i są **odejmowane od budżetu w pierwszej kolejności**. Przypisywane automatycznie
  (bez pytania); dostrajasz je w `.env`, jeśli kiedykolwiek zajdzie potrzeba.
- **Zmienne (VARIABLE)** — `dbserver`, `appserver` i dwa workery dzielą **pozostałą pulę**
  (budżet − rezerwa OS − suma stałych capów) według wzoru *floor + waga nadwyżki*.

```
pula     = (RAM hosta − rezerwa OS) − Σ(stałe capy)
nadwyżka = pula − Σ(floory)
każda usługa zmienna = floor + nadwyżka × (waga / 100)
```

Jeśli `nadwyżka < 0` (host < 12 GB), skrypt przypisuje same floory i ostrzega o
przekroczeniu budżetu (ryzyko OOM).

## `make configure-resources`

Przy pierwszym uruchomieniu `make` skrypt `configure-resources` jest odpalany
automatycznie — wykrywa RAM i liczbę rdzeni hosta (Linux `/proc/meminfo`+`nproc`,
macOS `sysctl`), przypisuje stałe capy, wylicza podział puli między 3 usługi zmienne
i pyta o akceptację ich wartości (RAM + CPU). Odstąpienie od defaultu redystrybuuje
nadwyżkę między pozostałe usługi zmienne. Możesz wrócić w każdej chwili:
`make configure-resources`.

!!! info "RAM twardy, CPU miękki"
    Docker traktuje limit RAM jako **twardy** (przekroczenie → OOM kill), a CPU jako
    **miękki** (throttling bez zabijania). RAM ustawiaj z zapasem.

Wynik ląduje w `$BPP_CONFIGS_DIR/.env` jako `DBSERVER_MEM_LIMIT`, `REDIS_MEM_LIMIT` itd.
oraz `REDIS_MAXMEMORY` (≈80% limitu Redisa, żeby eviction `volatile-lru` wyprzedził
OOM kill). `.env` staje się jednym źródłem prawdy dla limitów RAM. CPU jest zapisywane
dla 6 usług (3 zmienne + `redis`/`loki`/`netdata`); pozostałe korzystają z CPU z compose.
`netdata` i `redis` mają minimum **1.0 CPU** — niższej wartości kreator nie przyjmie,
a `make up` podnosi niższe `NETDATA_CPU_LIMIT`/`REDIS_CPU_LIMIT` zapisane w `.env`.
Redis obsługuje jednym wątkiem sesje, cache i kolejkę zadań: przy limicie 0,3–0,7 CPU
bywał na produkcji zatrzymywany (do 3,7% okresów CFS, pomiar z 2026-12-22). To górny
limit, nie rezerwacja — bezczynny Redis nie zabiera rdzenia.

## Usługi ze stałym capem

| Serwis | RAM | Uwagi |
|---|---|---|
| `redis` | 1g | broker + cache + result backend; `REDIS_MAXMEMORY` ≈ 80% limitu; `volatile-lru` — przy braku pamięci znikają tylko klucze z terminem ważności, nigdy kolejki Celery; **minimum 1.0 CPU** |
| `netdata` | 768m | dbengine + auto-discovery; **minimum 768m i 1.0 CPU** (podniesione z 320m; `make up` samo podnosi niższe wartości w `.env`) — patrz uwaga niżej o retencji |
| `authserver` | 320m | Django + gunicorn (SSO) |
| `celerybeat` | 480m | scheduler — pojedynczy proces; podniesione z 320m (Django + broker potrafiły dobić do twardego capu → OOM) |
| `denorm-queue` | 320m | most PG `LISTEN` → Celery, pojedynczy proces |
| `alloy` | 512m (320m poniżej 14 GB RAM) | kolektor logów; podniesione z 192m — patrz [Alloy i Grafana](#alloy-grafana) |
| `loki` | 512m | magazyn logów; podniesione z 192m — zmierzone 2026-08-24 na produkcji: `anon-rss` 180 MB, OOM-kill jądra (`CONSTRAINT_MEMCG`), 8 restartów |
| `grafana` | 512m (320m poniżej 14 GB RAM) | podniesione z 192m — jw. |
| `flower` | 128m | historia zadań w RAM ograniczona `FLOWER_MAX_TASKS=10000` |
| `webserver` | 256m | nginx; proxy_buffers + HTTP/3 QUIC |
| `dozzle` | 64m | przeglądarka logów (Go) |
| `ofelia` | 64m | scheduler cron (Go) |
| `autoheal` | 32m | restart kontenerów po unhealthy |
| `umami` | 512m | [statystyki odwiedzin](../monitoring/statystyki-odwiedzin.md); pomijane przy `DJANGO_BPP_UMAMI_ENABLED=0` |
| `umami-db` | 192m | baza statystyk; pomijana jak wyżej |

Razem ≈ **5,6 GB** (poniżej 14 GB RAM ≈ 5,2 GB). Capy te są odejmowane od budżetu, a reszta
trafia do usług zmiennych.

### Alloy i Grafana: za niski limit spowalnia cały serwer { #alloy-grafana }

Przy limicie 192m (domyślnym do grudnia 2026) te kontenery nie ginęły na OOM, tylko bez
przerwy czytały z dysku własny kod wyrzucany z pamięci: na jednej produkcji ~70 MB/s,
przez co BPP po restarcie serwera wstawało ponad 5 minut.

**Starsza instalacja ma stare wartości wpisane w `.env` i aktualizacja ich nie zmienia.**
Ustaw tam `ALLOY_MEM_LIMIT` i `GRAFANA_MEM_LIMIT` na `512m` (przy małej pamięci `320m`)
i zrób `make up`. Objaw: rosnący licznik `max` w
`/sys/fs/cgroup/system.slice/docker-<id kontenera>.scope/memory.events`.

## Usługi zmienne (dzielą pulę)

| Serwis | Floor (minimum) | Waga nadwyżki |
|---|---|---|
| `dbserver` | 1.5g | 40% |
| `appserver` | 2g | 25% |
| `workerserver` | 1.5g | 35% |

`dbserver` dostaje największą wagę (Postgres najlepiej wykorzystuje RAM na
`shared_buffers` i cache stron). `appserver` ma najwyższy floor — gunicorn akumuluje
pamięć (stąd nocny restart `kill 1`).

!!! info "DBSERVER_MEM_LIMIT / DBSERVER_CPU_LIMIT sterują strojeniem Postgresa"
    `make db-autotune` liczy `shared_buffers`, `effective_cache_size`, `work_mem`,
    `max_connections`, WAL i równoległość z **~95%** `DBSERVER_MEM_LIMIT` i z
    `DBSERVER_CPU_LIMIT`, mierzy dysk i zapisuje wynik w `$BPP_CONFIGS_DIR/postgresql/autotune.env`
    (`POSTGRESQL_CONF_*`; własne nadpisania w `.env` wygrywają).
    **Po zmianie limitów** (`make configure-resources`) przelicz:
    `make stop && make db-autotune && make up` — `make up` przypomni o tym ostrzeżeniem.
    Instalacje bez `make db-autotune` stroją się jak dotąd przy starcie kontenera, z limitu
    pamięci cgroup. Nie trzeba ręcznie edytować `postgresql.conf`. Szczegóły:
    [PostgreSQL](postgresql.md#db-autotune). `workerserver` przejął wagę dwóch poprzednich
workerów (20% + 15% = 35%) — patrz [Concurrency Celery](#concurrency-celery) niżej,
bo jego realny apetyt na RAM zależy od liczby procesów-dzieci prefork.

!!! info "Konsolidacja workerów (czerwiec 2026)"
    Wcześniej były **dwa** workery (`workerserver-general` + `workerserver-denorm`),
    każdy z floorem 1.5g i osobnymi zmiennymi `WORKER_GENERAL_*` / `WORKER_DENORM_*`.
    Teraz jeden `workerserver` obsługuje **obie** kolejki (`celery` + `denorm`) ze
    zmiennymi `WORKER_MEM_LIMIT` / `WORKER_CPU_LIMIT`. Stare nazwy nadal działają po
    `git pull && make up` (Compose ma fallback
    `${WORKER_MEM_LIMIT:-${WORKER_GENERAL_MEM_LIMIT:-1536m}}`); `make init-configs`
    przepisuje wartość na nową nazwę, a `make configure-resources` zapisuje świeżo
    policzoną — oba usuwają nieużywane `WORKER_GENERAL_*`/`WORKER_DENORM_*`.

!!! tip "Netdata: cap kontra retencja"
    Cap `netdata` (768m) to limit **twardy**. Jeśli wydłużasz historię metryk przez
    `NETDATA_DBENGINE_TIER0_RETENTION_MB` / `NETDATA_DBENGINE_PAGE_CACHE_MB` w `.env`,
    **podnieś również `NETDATA_MEM_LIMIT`** — inaczej netdata zostanie ubity przez OOM.
    Minimum to **768m RAM i 1.0 CPU**: każde `make up` podnosi niższe
    `NETDATA_MEM_LIMIT`/`NETDATA_CPU_LIMIT` w `.env` do tego progu (wyższe zostawia).
    Plik `netdata.conf` jest [force-syncowany](architektura.md#netdataconf-renderowany-host-side) —
    nie edytuj go ręcznie, używaj knobów `.env`.

## Usługi opcjonalne

Opcjonalny `grobid` (profil `grobid`, odczyt danych z PDF) ma stały cap
`GROBID_MEM_LIMIT=4g` (z opcją `GROBID_MODEL_PRELOAD=1` — 5 GB) i
`GROBID_CPU_LIMIT=1.0`. Gdy profil `grobid` jest w
`COMPOSE_PROFILES`, `configure-resources` doliczy go do stałych capów — pula
bazy, aplikacji i workera zmniejszy się o 4 GB. Po włączeniu profilu uruchom
`make configure-resources` ponownie. Szczegóły:
[architektura](architektura.md#odczyt-danych-z-pdf-opcjonalny-sidecar-grobid).

Opcjonalny `mailpit` (profil `mailpit`, [serwery testowe](../eksploatacja/mailpit.md)):
`MAILPIT_MEM_LIMIT=128m`, `MAILPIT_CPU_LIMIT=0.5`.

## Bez limitu

Cztery usługi celowo nie mają limitu RAM:

- `backup-runner` — orkiestrator backupu (`docker:28-cli`): sam wykonuje tylko
  sekwencję cyklu i busybox `tar`, ciężkie kroki delegowane przez `docker exec`
  liczą się do limitów kontenerów, w których się wykonują (`dbserver`, `rclone`,
  `appserver`)
- `rclone` — skoki pamięci tylko w oknie nocnej wysyłki; OOM-kill w trakcie
  `rclone copy` zamieniałby wolny backup w brak backupu
- `certbot` — krótko żyjące zadanie SSL (wydanie/odnowienie certyfikatu)
- `workerserver-status` — `celery status`, profil `manual`, kończy się natychmiast

## Concurrency Celery

Limit RAM (`WORKER_MEM_LIMIT`) to tylko **twardy sufit**. To, ile worker
realnie zje, zależy od **liczby procesów-dzieci prefork** — Celery w trybie prefork
uruchamia 1 proces-nadzorcę + N dzieci, a **każde dziecko to pełna kopia Django**
(~250 MB RSS). Bez ograniczenia Celery bierze domyślnie **tyle dzieci, ile rdzeni
hosta** — na maszynie 16-rdzeniowej to 16 × ~250 MB ≈ 4 GB z jednego kontenera.

Dlatego obraz `iplweb/bpp_workerserver` (czerwiec 2026+) liczy concurrency
**domyślnie 75% rdzeni** hosta (zostawia zapas dla PostgreSQL, gunicorna appservera
i systemu). Konfiguracja siedzi w `app.conf` (czytana przez `celery_tasks.py`), więc
działa niezależnie od sposobu startu. Sterujesz nią przez `.env` (zmienne
`CELERY_WORKER_*` — wszystkie opcjonalne):

| Zmienna `.env` | Domyślnie | Działanie |
|---|---|---|
| `CELERY_WORKER_CONCURRENCY` | (puste) | Sztywna liczba dzieci. Ustawiona — **wygrywa** nad procentem. |
| `CELERY_WORKER_CONCURRENCY_PERCENT` | `75` | Procent rdzeni hosta (pula prefork), gdy brak jawnego concurrency. 75% = 3/4, min 1. |
| `CELERY_WORKER_MAX_MEMORY_PER_CHILD` | `450000` *(deploy)* | Próg RSS dziecka w **KB** — po przekroczeniu Celery recykluje dziecko (oddaje pamięć do OS). Tnie narost między nocnymi restartami. W compose ustawione na 450 MB; musi być wyraźnie powyżej pamięci świeżego dziecka (ok. 320 MB w grudniu 2026), inaczej każde dziecko kończy się po jednym zadaniu i kolejka się wlecze; w samym obrazie domyślnie brak limitu. |
| `CELERY_WORKER_MAX_TASKS_PER_CHILD` | (puste) | Recykling dziecka po N zadaniach (alternatywa/uzupełnienie powyższego). |
| `CELERY_WORKER_POOL` | `prefork` (Linux) | Typ puli; macOS dev = `threads`. |
| `CELERY_WORKER_PREFETCH_MULTIPLIER` | (Celery: 4) | `worker_prefetch_multiplier`. |
| `CELERY_QUEUE` | `celery,denorm` | Kolejki workera (round-robin, bez ścisłego priorytetu). Ustawione w compose, nie ruszaj. |

!!! warning "Wymaga obrazu z czerwca 2026+"
    Zmienne `CELERY_WORKER_*` oraz domyślne `CELERY_QUEUE=celery,denorm` czyta **obraz**
    `iplweb/bpp_workerserver`. Na starszym obrazie zmienne `CELERY_WORKER_*` są
    ignorowane (Celery bierze rdzenie) — ale konsolidacja i tak działa, bo
    `CELERY_QUEUE=celery,denorm` ustawiamy **jawnie w compose** (stary obraz to honoruje).
    Po `make pull` (nowy obraz) dochodzi domyślne 75% rdzeni i recykling dzieci.

!!! danger "Hosty z dużą liczbą vCPU a mało RAM"
    Concurrency liczy się z **rdzeni**, a `WORKER_MEM_LIMIT` z **RAM hosta** —
    te dwie liczby o sobie nie wiedzą. Na maszynie typu „16 vCPU / 16 GB" 75% rdzeni =
    12 dzieci × ~250 MB ≈ 3 GB może przekroczyć przydzielony limit i wpaść w
    **OOM-kill loop**. Na takich hostach ustaw `CELERY_WORKER_CONCURRENCY` ręcznie
    (np. tyle, by `concurrency × 450 MB < WORKER_MEM_LIMIT`) albo podnieś
    `WORKER_MEM_LIMIT`. `CELERY_WORKER_MAX_MEMORY_PER_CHILD` (domyślnie 450 MB
    w compose) ogranicza wzrost pojedynczego dziecka, ale nie sumy `N × limit`.

### appserver — `WEB_CONCURRENCY` (gunicorn)

`appserver` to osobny model: gunicorn z async `UvicornWorker`. `WEB_CONCURRENCY`
(domyślnie **2** z `docker-compose.application.yml`; sam obraz: 1) = liczba procesów gunicorna, każdy ~200 MB. Async worker
obsługuje wiele połączeń na proces, więc **nie potrzebujesz wielu** — 1–2 wystarczają,
zwłaszcza gdy ciężką robotę pchasz na Celery. To ręczny knob w `.env`; skaluj w górę
tylko jeśli zależy Ci na odporności na blokady CPU lub mniejszych rozłączeniach
WebSocketów przy recyklingu. Pamiętaj: każdy `+1` to ~200 MB do `APPSERVER_MEM_LIMIT`.

**`GUNICORN_LIMIT_CONCURRENCY`** (domyślnie liczone z puli:
`max(25, 2 × DJANGO_BPP_DB_POOL_MAX_SIZE + 10)`, czyli **40**; bez puli **80**;
`0` = bez limitu) to sufit
równoczesnych połączeń **na jeden proces**. Ponad niego appserver od razu oddaje
503. Bez tego limitu każde żądanie otwiera własne połączenie z PostgreSQL i przy
floodzie baza kończy na `too many clients` (incydent z 27.09.2026 —
[Limit globalny](../architektura/rate-limiting.md#limit-globalny)). Zasady doboru:

- Liczą się też otwarte WebSockety i połączenie, które właśnie przyszło, więc
  limit N przepuszcza N−1 równoległych żądań. Suma po procesach (domyślnie
  2 × 40) jest wyższa niż limit nginksa — pierwszy odrzuca nginx, czytelnym 429.
- Bez puli `GUNICORN_LIMIT_CONCURRENCY × WEB_CONCURRENCY` musi zostać **wyraźnie poniżej**
  `max_connections` PostgreSQL (autotune: 100 na każdy 1 GB RAM bazy, maks. 250),
  z zapasem na Celery, authserver i monitoring.
- Wartość z budżetu zapisuje `make up`
  ([Kolejka appservera](pula-polaczen.md#kolejka-appservera)); jawna w `.env`
  wygrywa. Nie podnoś jej bez potrzeby: appserver liczy też żądania, których klient już nie czeka, a nginx
  ich miejsce oddał następnym — przy zatorze po restarcie kolejka 80 żądań na
  6 połączeń z bazą to minuty czekania i `PoolTimeout`. Krótka kolejka odrzuca
  nadmiar od razu. Zostaw zapas na WebSockety (otwarte karty redaktorów).
- Zmienna jest czytana przez obraz BPP z tą zmianą; na starszym obrazie nie działa
  (bez błędu). Nazwa to celowo nie `UVICORN_…`, bo tryb deweloperski
  (`uvicorn --reload`) czyta zmienne `UVICORN_*` sam.

### Pula połączeń appservera — `DJANGO_BPP_DB_POOL_*`

Appserver ma [pulę połączeń z bazą w procesie](pula-polaczen.md) (domyślnie
włączona, `BPP_APPSERVER_DB_POOL`). Sufit połączeń to `WEB_CONCURRENCY` ×
`DJANGO_BPP_DB_POOL_MAX_SIZE` (domyślnie 2 × 15); musi się zmieścić
w `max_connections` razem z usługami bez puli. Łańcuch zależności:
`DBSERVER_MEM_LIMIT` → autotune `max_connections` (100 na 1 GB, maks. 250;
`make up` odczytuje faktyczną wartość z bazy) → minus rezerwa `max(40, 20 + 0,75 × rdzenie)` → pula appservera → kolejka appservera i limit nginksa
([budżet połączeń](pula-polaczen.md#budzet-polaczen)). Dawne `PGBOUNCER_*`
(kontener pgbouncer usunięto w 2026-12) są ignorowane.
