# pgbouncer (usunięty)

!!! info "Strona historyczna"
    Od grudnia 2026 deployment **nie ma** kontenera pgbouncer. Appserver
    trzyma połączenia z bazą w puli we własnym procesie i łączy się z
    PostgreSQL wprost — patrz [Pula połączeń z bazą](pula-polaczen.md).

## Dlaczego

pgbouncer (tryb `session`) stał przed bazą tylko dla appservera i oszczędzał
mu nawiązywania połączeń. Ten sam zysk daje pula psycopg 3 wewnątrz BPP — bez
osobnej usługi, jej healthchecka, kolejki (`query_wait_timeout`), drugiego
logowania SCRAM na każdym żądaniu i drugiego sufitu połączeń, który trzeba było
uzgadniać z limitem nginksa.

## Co się dzieje przy aktualizacji

Nic nie trzeba robić ręcznie — `git pull && make up` (albo autoupdate):

- appserver łączy się z `DJANGO_BPP_DB_HOST`/`DJANGO_BPP_DB_PORT`, z pulą
  w procesie włączoną domyślnie;
- osierocony kontener `pgbouncer` usuwa `make up` (`--remove-orphans`);
- `BPP_BUDGET_POOL` znika z `.env` przy pierwszym `make up`;
- `dbserver` jest raz odtwarzany (zmienia się suma jego plików startowych) —
  w trakcie deployu, gdy appserver i workery są już zatrzymane.

Stare zmienne w `$BPP_CONFIGS_DIR/.env` są **ignorowane**; `make up`,
`make config-check` i `make doctor` wypisują ostrzeżenie z ich listą, żeby
można je było usunąć:

| Zmienna | Co z nią |
|---|---|
| `BPP_APPSERVER_DB_HOST`, `BPP_APPSERVER_DB_PORT` | ignorowane — appserver używa `DJANGO_BPP_DB_HOST`/`_PORT` |
| `PGBOUNCER_*` (`POOL_SIZE`, `MAX_CLIENT_CONN`, `IDLE_SESSION_TIMEOUT`, `VERSION`, `MEM_LIMIT`, `CPU_LIMIT`) | ignorowane |
| `BPP_APPSERVER_DB_POOL` | **działa dalej** — `1` jak dotąd, a `0` wyłącza pulę |

Jeśli `BPP_APPSERVER_DB_HOST` wskazywał świadomie **inny** serwer niż
`DJANGO_BPP_DB_HOST`, ostrzeżenie mówi o tym wprost — appserver łączy się teraz
z tym samym serwerem co reszta usług.

`make pgbouncer-stats` i `make test-pgbouncer` zniknęły; stan połączeń
pokazuje `make db-connection-stats`, łańcuch limitów — `make db-budget`.
