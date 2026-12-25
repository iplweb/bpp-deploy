# Sieci Dockera — kto z kim rozmawia

Do grudnia 2026 wszystkie kontenery stały w jednej sieci projektu (`default`).
Każdy widział każdego: GROBID, który parsuje PDF-y od anonimów, miał drogę do
Redisa (kolejka Celery, cache z obiektami pickle), do bazy i do Grafany.
Przejęcie jednego kontenera przez spreparowany plik dawało od razu dostęp do
całej reszty.

Teraz kontenery są w kilku sieciach i każdy jest tylko tam, gdzie musi:

| Sieć | `internal` | Kto w niej jest | Po co |
|---|---|---|---|
| `default` | nie | webserver, appserver, authserver, workerserver, denorm-queue, celerybeat, ofelia, autoheal, backup-runner, rclone, certbot, mailpit ([opcjonalny](../eksploatacja/mailpit.md)), wartownik bazy zewnętrznej | ruch nginx → appserver/authserver i wyjście do internetu (PBN, Crossref, poczta, baza zewnętrzna) |
| `dane` | **tak** | redis, dbserver (lokalny), appserver, authserver, workerserver, workerserver-status, denorm-queue, celerybeat, flower, grafana, netdata | Redis i baza tylko dla swoich klientów |
| `sidecary` | **tak** | appserver, workerserver, grobid, html2docx | GROBID i html2docx wołane przez BPP; same nie widzą nic poza nim |
| `panele` | nie | webserver (stały adres), grafana, loki, alloy, dozzle, flower, netdata | panele administracyjne za nginksem i ich zaplecze |
| `statystyki` | **tak** | webserver, authserver, umami, umami-db, umami-init | [licznik odwiedzin](../monitoring/statystyki-odwiedzin.md): przyjmuje dane od anonimów, więc nie widzi bazy BPP ani Redisa; authserver loguje się do niego za superużytkownika |
| `motyw-kompilator` | **tak** | appserver, motyw-kompilator | kompilator motywów ([Architektura konfiguracji](../konfiguracja/architektura.md#kompilator-motywow-serwis-motyw-kompilator)) |

`internal` = bez wyjścia do internetu (Docker nie daje tej sieci bramy).

Najważniejsze konsekwencje:

- **Webserver nie widzi Redisa ani bazy.** Przechodzi przez niego cały ruch
  z internetu; jego przejęcie nie daje już bezpośredniego dostępu do danych.
- **GROBID i html2docx widzą wyłącznie appserver i workerserver.** Nie mają
  internetu (GROBID działa z `consolidateHeader=0`, Crossref dociąga BPP).
- **Grafana przyjmuje nagłówek `X-WEBAUTH-USER` tylko od webservera.**
  Logowanie do Grafany to nagłówek ustawiany przez nginx po sprawdzeniu sesji
  superusera BPP (`auth_request`). Grafana wpuszczała go od każdego, kto do niej
  dotarł — kontener w tej samej sieci mógł wysłać `X-WEBAUTH-USER: admin`
  i zostać adminem. Teraz `GF_AUTH_PROXY_WHITELIST` ma tylko stały adres
  webservera w sieci `panele`, a Basic Auth i formularz logowania są wyłączone
  (`GF_AUTH_BASIC_ENABLED=false`, `GF_AUTH_DISABLE_LOGIN_FORM=true`). Bez tego
  drugiego whitelist nic by nie dał: wbudowane konto `admin` ma domyślne hasło
  obrazu, bo formularza i tak nikt nie widział.
- **`panele` nie jest `internal`**: Netdata wysyła alarmy (ntfy.sh), Grafana
  może mieć kanały powiadomień, a przy [bazie zewnętrznej](../konfiguracja/baza-zewnetrzna.md)
  Grafana i Netdata łączą się z nią właśnie przez tę sieć.

## Podsieć paneli: `BPP_SIEC_PANELE` {#bpp-siec-panele}

Sieć `panele` ma jawną podsieć, bo webserver musi mieć w niej stały adres
(`.10`). Domyślnie:

| Zmienna w `$BPP_CONFIGS_DIR/.env` | Domyślnie | Znaczenie |
|---|---|---|
| `BPP_SIEC_PANELE` | `10.213.250` | Trzy pierwsze oktety podsieci `/24`. Webserver dostaje `.10`, pozostałe kontenery adresy z puli `.128/25` (nikt nie zajmie `.10` przed webserverem). |

Zmień ją, gdy `10.213.250.0/24` koliduje z siecią hosta albo z siecią, z którą
kontenery muszą się łączyć (np. baza zewnętrzna w tej podsieci). Objaw kolizji:
`make up` kończy się błędem `Pool overlaps with other one on this address
space` albo kontenery nie mogą dosięgnąć adresu z tej podsieci. Po zmianie:
`make up` (Compose odtworzy sieć i kontenery w niej).

## Hasło Redisa: `DJANGO_BPP_REDIS_PASSWORD` {#haslo-redisa}

Segmentacja ogranicza, **kto** dociera do Redisa. Hasło jest drugą warstwą — na
wypadek, gdyby któryś z klientów (appserver, worker) został przejęty albo sieć
`dane` kiedyś się poszerzyła. Działa jako **opt-in**:

| `DJANGO_BPP_REDIS_PASSWORD` | Redis | Flower | BPP |
|---|---|---|---|
| brak / puste (domyślnie) | bez hasła, jak dawniej | `redis://redis:6379/1` | bez hasła |
| ustawione | `requirepass` | `redis://:HASLO@redis:6379/1` | z hasłem (od wersji BPP, która tę zmienną czyta) |

!!! danger "Włączaj DOPIERO po aktualizacji BPP do wersji z obsługą hasła"
    Hasło czyta obraz BPP (appserver, workery, authserver). Starszy obraz łączy
    się z Redisem bez hasła i dostaje `NOAUTH Authentication required` —
    strona, sesje i kolejka Celery przestają działać. Kolejność:

    1. zaktualizuj BPP (`make update` / nowy `DOCKER_VERSION`) do wersji, która
       w notach wydania wymienia `DJANGO_BPP_REDIS_PASSWORD`;
    2. wygeneruj hasło: `openssl rand -hex 32`;
    3. dopisz `DJANGO_BPP_REDIS_PASSWORD=<hasło>` do `$BPP_CONFIGS_DIR/.env`;
    4. `make up` — Redis wstanie z hasłem, reszta z nowym środowiskiem;
    5. `make config-check` i `make doctor`.

    Wycofanie: usuń zmienną (albo zostaw pustą) i `make up`.

- **Tylko litery, cyfry i `. _ ~ -`.** Hasło trafia do URL-a `redis://:HASLO@…`
  (Flower, Celery); `/`, `@`, `:`, `%` rozbiłyby go. `make config-check` odrzuca
  inne znaki. `openssl rand -hex 32` daje bezpieczne hasło.
- Hasło **nie trafia do linii poleceń** procesu (widocznej w `ps` na hoście):
  redis-server czyta je ze standardowego wejścia (`redis-server -`). W kontenerze
  Redisa jest w zmiennej `REDISCLI_AUTH`, więc `docker compose exec redis
  redis-cli` działa bez podawania hasła.
- Kopie zapasowe nie zawierają Redisa (tylko cache, sesje i kolejka), więc
  zmiana hasła nie dotyka backupu. Shadow-stack `make test-upgrade` /
  `make restore-server` ma własnego Redisa bez hasła i hasło w nim zeruje.

## Pierwsze `make up` po aktualizacji

Zmiana sieci i polecenia startowego Redisa sprawia, że Compose **jednorazowo
odtworzy** `redis` i `dbserver` (zwykle tego nie robi, patrz
[Pułapki wdrożenia](../rozwoj/pulapki-wdrozenia.md#infra-bez-force-recreate)).
Dane bazy są na wolumenie i zostają; Redis traci cache i sesje — **użytkownicy
muszą zalogować się ponownie**. Kolejność jest bezpieczna: `make up` najpierw
zatrzymuje konsumentów bazy i Redisa. Ręcznych kroków nie ma.

## Dodajesz nową usługę?

Zdecyduj, z kim ma rozmawiać, i wpisz jej `networks:` jawnie:

- potrzebuje bazy albo Redisa → `dane` (+ `default`, jeśli potrzebuje internetu),
- jest wołana przez BPP i parsuje dane z zewnątrz → `sidecary`,
- jest panelem za nginksem → `panele` (i dopisz `location` z `auth_request`),
- nic z powyższych → bez `networks:` (zostaje w `default`).

Usługa bez `networks:` NIE widzi Redisa ani bazy — to celowe. Mapę pilnuje
`test_compose_network_segmentation` w `tests/test_makefile.sh`; po zmianie
dopisz tam usługę.
