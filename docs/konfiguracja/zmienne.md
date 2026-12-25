# Zmienne operatora — `make configure`

Większość zmiennych w `${BPP_CONFIGS_DIR}/.env` jest generowana albo ma rozsądną wartość
domyślną. Kilkanaście zależy jednak wyłącznie od Ciebie: e-mail administratora, tryb SSL,
powiadomienia, katalog backupów, widgety Freshdesk. Zebrane są w jednym rejestrze
(`scripts/config-registry.tsv`), z którego korzystają:

- **`make init-configs`**: pyta o nie przy instalacji,
- **`make up`** (także `make run`, `up-quick`, `refresh`): pyta **raz** o te, których
  w `.env` jeszcze nie ma, np. po aktualizacji, która dodała nową zmienną,
- **`make configure`**: menu grup do przejrzenia i zmiany wartości,
- **`make config-check`** i **`make doctor`** (pozycja *config*): sprawdzają, czy wartości są
  poprawne (e-mail wygląda jak e-mail, ID widgetu jest liczbą itd.), zgłaszają błąd przy
  [braku serwera pocztowego](#email-url) i ostrzegają przed
  [niezgodną polityką haseł](#polityka-hasel),
- tabela niżej na tej stronie, generowana z rejestru.

## Kreator: `make configure`

```bash
make configure
```

```
=== Konfiguracja BPP — /home/bpp/publikacje-uczelnia/.env ===
  1) Administrator   (1)
  2) SSL             (2)
  3) Powiadomienia   (2)
  4) Google          (2)
  5) Backup          (3)
  6) Freshdesk       (3)
  z) zapisz i wyjdz    q) wyjdz bez zapisu
Wybierz:
```

Po wyborze grupy kreator pyta po kolei o jej zmienne. **Enter** zostawia wartość
z nawiasu, **`-`** ustawia pustą (= funkcja wyłączona). Zmiany trafiają do `.env`
dopiero po **`z`**, a `q` je porzuca. Nowe wartości działają po `make up`.

Sekrety (np. sekret JWT Freshdeska, token Rollbara) nie pojawiają się na ekranie ani
przy wpisywaniu, ani w podsumowaniu. Kreator pokazuje tylko ich długość.

## Pytanie przy `make up` — „raz i już” {#pytanie-przy-make-up}

Jeśli nowa wersja bpp-deploy wprowadza zmienną, o której musisz zdecydować (np. ID
widgetów Freshdesk), `make up` zatrzyma się przed startem kontenerów i zapyta o nią.

**Pusta odpowiedź (Enter) też jest odpowiedzią.** Zapisuje się wtedy `ZMIENNA=` (pusta
wartość = funkcja wyłączona) i przy następnym `make up` kreator już o nią nie pyta.
O tym, że decyzja zapadła, świadczy **sama obecność zmiennej** w `.env`. Jeśli zmienisz
zdanie, uruchom `make configure`.

Kreator **nie pyta**, gdy nie ma kogo pytać. Wtedy niczego nie zapisuje i `make up`
idzie dalej:

- `make up` bez terminala (cron, CI, `| tee`): wypisuje tylko jedną linię z przypomnieniem,
- automatyczne aktualizacje i przerwa techniczna (`make autoupdate`,
  `make run-with-warning`), a także `restore` i `upgrade-postgres`. Wszystkie te ścieżki
  ustawiają `BPP_SKIP_HEALTH_GATE=1`. Pytania można też wyłączyć ręcznie przez
  `BPP_NO_CONFIG_PROMPT=1 make up`,
- nikt nie odpowiada przez 120 s (`BPP_CONFIG_PROMPT_TIMEOUT`), np. przy `ssh -t`
  bez człowieka po drugiej stronie.

Przerwanie w połowie (Ctrl-D, timeout) **nie zapisuje niczego**, także odpowiedzi już
udzielonych, bo brak odpowiedzi nie jest decyzją. Kreator zapyta znowu przy następnym
`make up`.

Zmienne z kolumną *Pytanie* = `nie` (np. tryb SSL, retencja backupów) mają wartość
domyślną, którą `init-configs` wpisuje bez pytania. `make up` o nie nie pyta, a zmienić je
można tylko w `make configure`.

## Dozwolone znaki

`.env` czytają trzy programy: Docker Compose (interpoluje `$`), `make` (dla niego `#`
to komentarz, a `$` to składnia) i skrypty. Dlatego kreator nie przyjmuje w wartościach
`$`, `#`, cudzysłowów, `\` ani `` ` ``. Sekrety mogą zawierać tylko litery, cyfry
i `. _ ~ + / = -`.

## Błąd: brak serwera pocztowego (`EMAIL_URL`) {#email-url}

Bez `EMAIL_URL` w `.env` BPP wysyła pocztę na `smtp://127.0.0.1:25` **wewnątrz kontenera**,
gdzie nie ma serwera SMTP. Żaden e-mail nie wychodzi: powiadomienia o zgłoszeniach
publikacji, reset hasła, raporty, maile do administratorów. W logach nie ma przy tym nic,
co ktoś by zauważył.

Dlatego `make config-check` i `make doctor` (pozycja *config*) kończą się **błędem**, gdy
`EMAIL_URL` jest pusty albo wskazuje na `127.0.0.1`/`localhost`, a `make test-email`
w ogóle nie próbuje wysyłać. Deployu (`make up`, `make run`) to nie blokuje.

Ustawienia poczty (także osobny nadawca i serwer dla każdej uczelni w instalacji
wielouczelnianej, `EMAIL_URL_<SKRÓT>`) opisuje dokumentacja BPP:
[Poczta wychodząca](https://iplweb.github.io/bpp/administrator/zaawansowane/#poczta-wychodzaca).

Serwer testowy, który nie ma wysyłać maili do ludzi: [Mailpit](../eksploatacja/mailpit.md).

### Ostrzeżenie: poczta bez szyfrowania {#email-bez-tls}

`EMAIL_URL=smtp://…` (bez `+tls` / `+ssl`) wysyła login i hasło SMTP oraz treść
maili — w tym linki resetu hasła — otwartym tekstem. `make config-check` i
`make doctor` pokazują wtedy ostrzeżenie (nie błąd: relay w sieci uczelni na
porcie 25 bez logowania bywa świadomym wyborem). Jeśli serwer pozwala, użyj
`smtp+tls://serwer:587` (STARTTLS) albo `smtp+ssl://serwer:465`.

## Błąd: niebezpieczne znaki w haśle Redisa {#haslo-redisa}

`DJANGO_BPP_REDIS_PASSWORD` (opt-in, [Sieci → Hasło Redisa](../architektura/sieci.md#haslo-redisa))
trafia do URL-a `redis://:HASLO@redis:6379/…`. `make config-check` kończy się
błędem, gdy hasło ma znaki spoza liter, cyfr i `. _ ~ -`. Bezpieczne hasło:
`openssl rand -hex 32`.

## Ostrzeżenie: niezgodna polityka haseł {#polityka-hasel}

Od BPP 2026.10 ([iplweb/bpp#892](https://github.com/iplweb/bpp/pull/892)) hasło ma co
najmniej 15 znaków i system **nie wymusza** cyklicznej zmiany hasła (zalecenie NIST
SP 800-63B). Jeśli `.env` instalacji nadal ustawia starą politykę, `make up`,
`make config-check` i `make doctor` pokazują ostrzeżenie `⚠ UWAGA: niezgodna polityka
hasel`:

| Zmienna w `.env` | Kiedy ostrzega |
|---|---|
| `DJANGO_BPP_PASSWORD_DURATION_SECONDS` | wartość różna od `0` (np. `2592000` = zmiana co 30 dni) albo nie-liczba |
| `DJANGO_BPP_PASSWORD_MIN_LENGTH` | mniej niż `15` albo nie-liczba |

Ostrzeżenie **nie blokuje** deployu, bo inna polityka może być świadomą decyzją uczelni.
Jeśli to pozostałość po starej konfiguracji, usuń zmienną z `.env` i zrób `make up`.
Wymuszenie zmiany hasła po podejrzeniu wycieku robi się w BPP poleceniem
`manage.py wymus_zmiane_hasel`, nie przez rotację.

## Lista zmiennych

<!-- rejestr:start (generowane: make docs-config-table, nie edytuj recznie) -->

### Administrator

| Zmienna | Typ | Domyślnie | Pytanie przy instalacji / `make up` | Może być pusta | Opis |
|---|---|---|---|---|---|
| `DJANGO_BPP_ADMIN_EMAIL` | email | `admin@example.com` | tak | nie | E-mail administratora BPP (konto admina, maile o bledach) |

### SSL

| Zmienna | Typ | Domyślnie | Pytanie przy instalacji / `make up` | Może być pusta | Opis |
|---|---|---|---|---|---|
| `DJANGO_BPP_SSL_MODE` | jedno z: manual/letsencrypt | `manual` | nie | nie | Skad nginx bierze certyfikat: manual = ssl/, letsencrypt = letsencrypt/live/&lt;host&gt;/ |
| `DJANGO_BPP_LETSENCRYPT_EMAIL` | email | = `DJANGO_BPP_ADMIN_EMAIL` | nie | nie | E-mail dla Let's Encrypt (powiadomienia o wygasajacych certyfikatach) |

### Powiadomienia

| Zmienna | Typ | Domyślnie | Pytanie przy instalacji / `make up` | Może być pusta | Opis |
|---|---|---|---|---|---|
| `DJANGO_BPP_SLACK_WEBHOOK` | url | *(pusta)* | tak | tak | Slack webhook URL (pusta = bez powiadomien na Slacka) |
| `ROLLBAR_ACCESS_TOKEN` | sekret | *(pusta)* | tak | tak | Rollbar access token typu post_server_item (pusta = backup-cycle bez powiadomien) |
| `SENTRY_DSN` | sekret | *(pusta)* | nie | tak | DSN GlitchTip/Sentry (bledy aplikacji + notyfikacje backupu; pusta = wylaczone, Rollbar dziala niezaleznie) |
| `SENTRY_CLIENT_DSN` | sekret | *(pusta)* | nie | tak | DSN GlitchTip/Sentry dla bledow z przegladarki (widoczny w zrodle strony - osobny projekt niz SENTRY_DSN; pusta = wylaczone) |
| `DJANGO_BPP_HEALTHCHECKS_PING_KEY` | sekret | *(pusta)* | tak | tak | Ping key projektu Healthchecks.io - heartbeat nocnego backupu (pusta = bez heartbeatu) |

### Google

| Zmienna | Typ | Domyślnie | Pytanie przy instalacji / `make up` | Może być pusta | Opis |
|---|---|---|---|---|---|
| `DJANGO_BPP_GOOGLE_ANALYTICS_PROPERTY_ID` | tekst | *(pusta)* | tak | tak | Google Analytics Property ID (pusta = bez GA) |
| `DJANGO_BPP_GOOGLE_VERIFICATION_CODE` | tekst | *(pusta)* | tak | tak | Google Search Console verification code (pusta = brak) |

### Backup

| Zmienna | Typ | Domyślnie | Pytanie przy instalacji / `make up` | Może być pusta | Opis |
|---|---|---|---|---|---|
| `DJANGO_BPP_BACKUP_ENABLED` | flaga 1/0 | `1` | nie | nie | Nocny cykl backupu (Ofelia 01:45): 0 = pomijany bez zadnych powiadomien; reczne make backup / backup-cycle dzialaja zawsze |
| `DJANGO_BPP_HOST_BACKUP_DIR` | sciezka | `backups/` obok katalogu konfiguracyjnego | tak | nie | Katalog backupow na hoscie (sciezka bezwzgledna) |
| `DJANGO_BPP_BACKUP_KEEP_LAST` | liczba | `7` | nie | nie | Ile ostatnich kopii kazdego typu trzymac lokalnie |
| `DJANGO_BPP_RCLONE_REMOTE` | tekst | `backup_enc:` | nie | nie | Remote rclone dla kopii zdalnych (nazwa z rclone.conf zakonczona dwukropkiem) |

### Freshdesk

| Zmienna | Typ | Domyślnie | Pytanie przy instalacji / `make up` | Może być pusta | Opis |
|---|---|---|---|---|---|
| `DJANGO_BPP_FRESHDESK_WIDGET_ID` | id | `205000000433` | tak | tak | ID widgetu Freshdesk dla ZALOGOWANYCH (pusta = brak zakladki Pomoc dla zalogowanych) |
| `DJANGO_BPP_FRESHDESK_WIDGET_ID_ANON` | id | *(pusta)* | tak | tak | ID widgetu Freshdesk dla ANONIMOW (pusta = anonimowi nie widza zakladki Pomoc) |
| `DJANGO_BPP_FRESHDESK_WIDGET_JWT_SECRET` | sekret | *(pusta)* | tak | tak | Sekret JWT widgetu (Freshdesk: Admin &gt; Account &gt; Security &gt; Widget settings; pusta = bez JWT) |

### Statystyki odwiedzin

| Zmienna | Typ | Domyślnie | Pytanie przy instalacji / `make up` | Może być pusta | Opis |
|---|---|---|---|---|---|
| `DJANGO_BPP_UMAMI_ENABLED` | flaga 1/0 | `1` | nie | nie | Wlasny licznik odwiedzin Umami, bez ciasteczek (0 = wylaczony; zmiana po make up) |
| `DJANGO_BPP_UMAMI_RETENCJA_MIESIECY` | liczba | `24` | nie | nie | Po ilu miesiacach kasowac statystyki odwiedzin (0 = nigdy) |

### Wyszukiwanie AI

| Zmienna | Typ | Domyślnie | Pytanie przy instalacji / `make up` | Może być pusta | Opis |
|---|---|---|---|---|---|
| `BPP_AI_SEARCH_ENABLED` | flaga 1/0 | `0` | nie | nie | Wyszukiwanie wlasnymi slowami, tylko dla osob wprowadzajacych dane (1 = wlaczone, wymaga klucza; pytania trafiaja do dostawcy modelu) |
| `BPP_AI_API_KEY` | sekret | *(pusta)* | nie | tak | Klucz API dostawcy modelu, domyslnie Mistral (serwery w UE); pusta = brak klucza na serwerze |
| `BPP_AI_DAILY_BUDGET_PLN` | liczba | `10` | nie | nie | Dzienny limit wydatkow na AI w zlotych; po przekroczeniu BPP przestaje pytac model do konca dnia |
| `BPP_AI_MONTHLY_BUDGET_PLN` | liczba | `40` | nie | nie | Miesieczny limit wydatkow na AI w zlotych; ustaw nizej niz limit u dostawcy |

<!-- rejestr:end -->

Zmienne strojenia (poza rejestrem, opisane przy swojej funkcji): limity nginksa
`BPP_NGINX_*` — [Rate limiting](../architektura/rate-limiting.md) (w tym
[rozmiar ciała żądania](../architektura/rate-limiting.md#rozmiar-ciala-zadania)
i [IP klienta za proxy](../architektura/rate-limiting.md#real-ip)); podsieć paneli
`BPP_SIEC_PANELE` i hasło Redisa `DJANGO_BPP_REDIS_PASSWORD` —
[Sieci Dockera](../architektura/sieci.md); wspólne hasło na serwer testowy
`BPP_BRAMA_HASLO` (login: `BPP_BRAMA_LOGIN`) — [Brama](../architektura/utwardzenie-brzegu.md#brama).

Szczegóły poszczególnych funkcji: [SSL](ssl.md),
[backup i rclone](../eksploatacja/backup-i-rclone.md),
[widget Freshdesk](architektura.md#widget-wsparcia-freshdesk-django_bpp_freshdesk_widget_).

## Wyszukiwanie AI { #wyszukiwanie-ai }

Szukanie publikacji „własnymi słowami”. BPP zamienia pytanie osoby z prawem
wprowadzania danych na zapytanie do bazy za pomocą zewnętrznego modelu językowego.
Wymaga wersji BPP, która ma tę funkcję; starsza ignoruje zmienne `BPP_AI_*`.

1. Załóż klucz API u dostawcy (domyślnie [Mistral](https://admin.mistral.ai/), serwery w UE).
   Osobny klucz dla każdej instalacji pozwala śledzić jej zużycie. Ustaw też limit wydatków
   po stronie dostawcy.
2. `make configure` → *Wyszukiwanie AI*: wpisz klucz, limity i włącz funkcję (`1`).
3. `make up`: kontenery dostają nowe wartości dopiero po odtworzeniu.

Domyślnie funkcja jest wyłączona, a sam klucz jej nie włącza. Uczelnia może ją też wyłączyć
albo podać własny klucz w BPP: *Uczelnia* → zakładka *AI*.

## Dla deweloperów: dodanie zmiennej

Nowa zmienna, o którą operator ma być zapytany, to **jeden wiersz** w
`scripts/config-registry.tsv` (format opisany w nagłówku pliku), a potem
`make docs-config-table`. Nie trzeba dopisywać `ensure_env_var` w `init-configs.sh`
ani migracji `.env`, bo brak zmiennej po prostu wywoła pytanie przy `make up`. Zmienna musi
mieć wartość domyślną w miejscu, które ją czyta (Compose `${VAR:-…}` albo ustawienia
Django), bo autoupdate i CI o nią nie zapytają.
