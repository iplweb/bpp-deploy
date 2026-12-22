# Statystyki odwiedzin (Umami)

Każda instalacja BPP ma własny licznik odwiedzin: [Umami](https://umami.is/),
działający na serwerze uczelni, bez ciasteczek i bez wysyłania danych na zewnątrz.
Jest **domyślnie włączony** — pojawia się przy pierwszym `make up` po aktualizacji,
bez żadnych kroków ręcznych.

Strony zlicza samo BPP: wstawia skrypt licznika, gdy w `.env` są
`DJANGO_BPP_UMAMI_ENABLED=1` i `DJANGO_BPP_UMAMI_WEBSITE_ID`. Wymaga to wersji BPP,
która te zmienne obsługuje; ze starszą Umami działa, ale niczego nie dostaje.

## Panel — `make umami-panel`

Panel nie jest wystawiony do internetu. Na serwerze uruchom:

```bash
make umami-panel
```

Polecenie pokazuje stan usług i gotową komendę tunelu, np.:

```bash
ssh -N -L 3300:172.25.0.4:3000 uzytkownik@serwer
```

Uruchom ją **na swoim komputerze** i otwórz <http://localhost:3300/>. Użytkownik:
`admin`, hasło: `UMAMI_ADMIN_PASSWORD` z `$BPP_CONFIGS_DIR/.env`. Adres kontenera
zmienia się po jego odtworzeniu — wtedy uruchom `make umami-panel` jeszcze raz.
Tunel do adresu kontenera działa na Linuksie; Docker Desktop (macOS, Windows) nie
daje hostowi dostępu do adresów kontenerów.

W panelu jest jedna strona „BPP” na instalację. Przy kilku uczelniach na jednym
serwerze rozdziela je filtr **Hostname**.

!!! warning "Zmiana hasła w panelu"
    Po zmianie hasła wpisz nowe także do `UMAMI_ADMIN_PASSWORD`. Inaczej
    `umami-init` przy następnym `make up` zgłosi, że nie może się zalogować
    (licznik działa dalej). Nie włączaj logowania dwuskładnikowego dla konta
    `admin` — skutek jest ten sam.

## Zmienne w `.env`

| Zmienna | Domyślnie | Znaczenie |
|---|---|---|
| `DJANGO_BPP_UMAMI_ENABLED` | `1` | `0` = bez licznika; `make up` zdejmuje kontenery, dane zostają w wolumenie `umami_data` |
| `DJANGO_BPP_UMAMI_WEBSITE_ID` | losowy UUID | Identyfikator strony, wspólny dla BPP i Umami. **Nie zmieniaj** — statystyki zaczną się od zera |
| `DJANGO_BPP_UMAMI_RETENCJA_MIESIECY` | `24` | Starsze dane kasuje co noc zadanie Ofelii (04:20); `0` = nigdy |
| `UMAMI_ADMIN_PASSWORD` | losowe | Hasło do panelu |
| `UMAMI_DB_PASSWORD`, `UMAMI_APP_SECRET` | losowe | Wewnętrzne, nie zmieniaj |
| `UMAMI_MEM_LIMIT`, `UMAMI_DB_MEM_LIMIT` | `512m`, `192m` | [Limity pamięci](../konfiguracja/limity-zasobow.md) |

Zmiana wchodzi po `make up`. Wyłączaj przez `ENABLED=0`, nie przez skasowanie
identyfikatora: pusty zostanie wygenerowany na nowo.

## Jak to jest zbudowane

- **Trzy usługi** w `docker-compose.statystyki.yml`: `umami`, `umami-db` (własny mały
  PostgreSQL) i jednorazowa `umami-init`, która zmienia domyślne hasło i zakłada
  stronę o ustalonym identyfikatorze.
- **Osobna baza**, a nie baza BPP: działa tak samo przy [bazie
  zewnętrznej](../konfiguracja/baza-zewnetrzna.md), nie zajmuje połączeń BPP i nie
  dotyczy jej `make upgrade-postgres`.
- **Sieć `statystyki`** jest wewnętrzna: Umami nie ma internetu i widzi tylko swoją
  bazę oraz webserver.
- **Z internetu dostępne są dwa adresy**: `/_licznik/s.js` (GET) i
  `/_licznik/api/send` (POST, do 16 KB). nginx nie przekazuje do Umami ciasteczek,
  podaje prawdziwy adres klienta i [ogranicza tempo](../architektura/rate-limiting.md).
  Pozostałe adresy Umami (logowanie, API) nie są wystawione.
- **Awaria licznika nie szkodzi BPP.** Usługi są za profilem `statystyki`, więc
  główne `docker compose up --wait` na nie nie czeka; stawia je osobny krok
  `scripts/umami-up.sh`, który najwyżej wypisze ostrzeżenie. Gdy Umami nie działa,
  nginx odpowiada pustym skryptem i kodem 204 zamiast błędu.

## Backup i odtworzenie

Nocny cykl zapisuje `umami-backup-<data>.sql.gz` obok pozostałych kopii (ta sama
rotacja i wysyłka na zdalny). Nieudany zrzut to tylko adnotacja `statystyki=BLAD`.
`make backup` i `make restore-server` statystyk **nie obejmują**.

Odtworzenie na działającej instalacji (zastępuje obecne statystyki):

```bash
docker compose stop umami
sudo gunzip -c /sciezka/umami-backup-20270101-014500.sql.gz \
  | docker compose exec -T umami-db psql -U umami -d umami -v ON_ERROR_STOP=1 -q
docker compose start umami
```

Na nowym serwerze najpierw odtwórz konfigurację (`make restore-config`), żeby
identyfikator strony i hasła były te same.

## Prywatność

Licznik nie używa ciasteczek ani innych zapisów w przeglądarce. Adres IP służy
w chwili odsłony do ustalenia przybliżonej lokalizacji (z bazy wbudowanej w Umami)
i do wyliczenia nieodwracalnego identyfikatora sesji; do bazy nie trafia.

Zapisywane są: adres strony w BPP razem z parametrami (także wpisana fraza
wyszukiwania, jeśli jest w adresie), tytuł strony, strona, z której przyszedł
czytelnik, czas, przeglądarka, system, rodzaj urządzenia, rozmiar ekranu, język oraz
kraj, region i miasto.

Gotowy akapit do polityki prywatności uczelni (do sprawdzenia przez inspektora
ochrony danych; przy zmienionej retencji popraw liczbę miesięcy):

> Serwis Bibliografia Publikacji Pracowników prowadzi statystyki odwiedzin za pomocą
> programu Umami, zainstalowanego na serwerze, na którym działa serwis. Statystyki nie
> używają plików cookies i nie są przekazywane podmiotom prowadzącym zewnętrzne usługi
> analityczne. Zapisywane są: adres i tytuł odwiedzonej strony serwisu (wraz
> z parametrami wyszukiwania zawartymi w adresie), adres strony, z której nastąpiło
> przejście, data i godzina, rodzaj przeglądarki, systemu i urządzenia, rozmiar ekranu,
> język oraz przybliżona lokalizacja (kraj, region, miasto). Adres IP jest używany
> wyłącznie w chwili odwiedzin do ustalenia przybliżonej lokalizacji i wyliczenia
> skrótu, który pozwala policzyć odwiedziny, i nie jest zapisywany w statystykach.
> Dane służą do oceny wykorzystania serwisu i są usuwane po 24 miesiącach.

## Gdy coś nie działa

| Objaw | Co zrobić |
|---|---|
| „UWAGA: statystyki odwiedzin nie dzialaja” po `make up` | `make umami-panel`, potem `docker compose logs umami umami-db` |
| Umami działa, panel pusty | Sprawdź, czy w źródle strony BPP jest `/_licznik/s.js` (wersja BPP) i czy przeglądarka go nie blokuje |
| `umami-init: BLAD: haslo admina jest inne…` | Wpisz aktualne hasło do `UMAMI_ADMIN_PASSWORD` i zrób `make up` |
