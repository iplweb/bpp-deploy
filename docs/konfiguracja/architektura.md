# Architektura konfiguracji

## Modularny Docker Compose (dyrektywa `include`)

Wymaga Compose v2.20+. Główna orkiestracja jest rozbita na pliki tematyczne:

```
docker-compose.yml                    # Główna orkiestracja
├── docker-compose.monitoring.yml     # Netdata, Loki, Grafana, Alloy, Dozzle
├── docker-compose.database.yml       # PostgreSQL + wolumen postgresql_data  (domyslnie)
│   └ docker-compose.database.external.yml   # baza zewnetrzna — podmiana przez ${BPP_DATABASE_COMPOSE}
├── docker-compose.infrastructure.yml # Nginx, Redis
├── docker-compose.application.yml    # appserver, authserver, ofelia, autoheal + wolumeny staticfiles/media
├── docker-compose.workers.yml        # workerserver, denorm-queue, workerserver-status, celerybeat, flower
└── docker-compose.backup.yml         # backup-runner (orkiestrator) + rclone
```

Wolumeny są definiowane w pliku, który jest ich właścicielem, ale referowane między
plikami (np. `staticfiles`/`media` zdefiniowane w `application.yml`, używane przez workery).

Każdy wpis `include:` ma `env_file: ${BPP_CONFIGS_DIR}/.env`, żeby interpolacja `${VAR}`
działała w dołączanym YAML-u. `BPP_CONFIGS_DIR` jest odczytywany z repo-lokalnego `.env`
automatycznie przez Compose — `docker compose up` działa bezpośrednio, bez `make`.

## Katalog konfiguracyjny (`BPP_CONFIGS_DIR`)

Konfiguracja żyje **poza repozytorium** (np. `~/publikacje-uczelnia/`). Tworzony przy
pierwszym `make` przez `init-configs`. Zawartość: `.env`, `ssl/`, `rclone/`, `alloy/`,
`loki/`, `netdata/{go.d,health.d}/`, `grafana/provisioning/{datasources,dashboards}/`.
Bind-mountowany bezpośrednio do kontenerów.

Katalog `defaults/` repozytorium trzyma szablonowe configi kopiowane przez `init-configs`
**bez nadpisywania istniejących** (`copy_if_missing`) — więc dostrojone przez użytkownika
configi (`loki/`, `netdata/health.d/`, `netdata/go.d/`) przeżywają aktualizacje.

### Prawa do `.env` — tylko właściciel (0600) {: #prawa-do-env }

`${BPP_CONFIGS_DIR}/.env` trzyma hasło bazy, klucz szyfrowania pól
(`DJANGO_BPP_FIELD_ENCRYPTION_KEY`), hasła SMTP i tokeny integracji, więc nie może być
czytelny dla innych kont na serwerze. Pilnuje tego `scripts/ensure-config-files.sh`
przy każdym `make up` / `refresh` / `run`: jeśli `.env` albo któraś z jego kopii
`.env.*` w katalogu konfiguracyjnym (np. `.env.przed-restore-*`, `.env.bak.*`) ma
jakiekolwiek prawa dla grupy lub innych, zdejmuje je (`chmod go-rwx`, typowo
`0664` → `0600`) i wypisuje jedną linię:

```
  ~ ograniczono prawa do pliku z sekretami (teraz tylko wlasciciel): /sciezka/.env
```

Nowy `.env` z `make init-configs` od razu powstaje jako `0600`. Starsze instalacje
naprawiają się same przy najbliższym `make up` — bez ręcznych kroków.

Kto czyta `.env` (i dlaczego `0600` niczego nie psuje):

- `docker compose` (`env_file:` i interpolacja `${VAR}`) oraz Makefile — uruchamiane
  przez operatora, właściciela pliku. Do kontenerów trafiają wartości, nie plik.
- `backup-runner` montuje cały katalog konfiguracyjny `:ro` (archiwum konfiguracji),
  ale działa jako root.

Pilnowanie jest *fail-open*: na Windows / Git Bash `chmod` bywa bez efektu — wtedy nie
ma komunikatu ani błędu; gdy `chmod` się nie uda (np. plik należy do innego konta),
pojawia się ostrzeżenie, a deploy idzie dalej. Jeśli `make` uruchamiasz z konta, które
nie jest właścicielem `.env` (a tylko należy do jego grupy), przekaż plik właściwemu
kontu (`chown`) — po zmianie tylko właściciel może go przeczytać.

## Pliki force-syncowane (nadpisywane przy każdym deploy)

!!! warning "Wyjątek od `copy_if_missing`"
    Poniższe artefakty są **nadpisywane z `defaults/` przy każdym `ensure-config-files`**
    (czyli każdym `make up` / `refresh` / `run`) przez `copy_always` (tylko gdy treść
    się różni):

    - `grafana/provisioning/dashboards/*`
    - `grafana/provisioning/datasources/datasources.yaml.tpl`
    - `netdata/netdata.conf`
    - `netdata/go.d/docker.conf`
    - `alloy/config.alloy`
    - `loki/local-config.yaml`

To dlatego, że są to wersjonowane, „read-only-w-UI" artefakty: zaktualizowany dashboard
albo datasource w repo ma trafić na żywe wdrożenie automatycznie z `git pull && make up`,
bez ręcznego `cp`.

### `netdata.conf` — renderowany host-side

`netdata.conf` jest renderowany z `defaults/netdata/netdata.conf.tpl` (tak jak
`go.d/postgres.conf.tpl`) — bo `netdata.conf` nie umie interpolować `${VAR}`, a hostname
wdrożenia musi trafić do `[registry] registry to announce = https://<host>/netdata`.
Ten URL steruje przyciskiem **„View node"** w powiadomieniach ntfy — bez nadpisywania
istniejąca instalacja trzymałaby stary config i przycisk wskazywałby `registry.my-netdata.io`.

Pokrętła dla użytkownika (retencja dbengine) są parametryzowane przez `.env`
(`NETDATA_DBENGINE_TIER0_RETENTION_MB`, `NETDATA_DBENGINE_PAGE_CACHE_MB`), żeby
force-overwrite nie kasował ręcznego strojenia. **Nie edytuj `netdata.conf` ręcznie —
strój przez `.env`.**

### `config.alloy` — dlaczego force-sync

Pipeline logów w Alloy (wykrywanie poziomu, rozkładanie trafień WAF-a na pola) to
**kod wersjonowany, nie konfiguracja użytkownika** — nie ma w nim ani jednego
pokrętła opisanego jako do edycji; wszystko, co operator stroi, siedzi w `.env`.

Przy `copy_if_missing` ten plik był **zamrożony w stanie z dnia instalacji na
zawsze**. Dotknęło to konkretnej zmiany: mapowanie severity OWASP CRS na poziom
logu, dodane w commicie `60ea290` i opisane w dokumentacji jako działające, nie
dotarło na żadne istniejące wdrożenie. Ta sama pułapka co przy
`datasources.yaml.tpl`, tylko wykryta później.

!!! danger "Nie edytuj `config.alloy` ręcznie"
    Zmiany przepadną przy najbliższym `make up`. Jeśli potrzebujesz innego
    zachowania pipeline'u logów — to zmiana w repo, nie w katalogu konfiguracyjnym.

Analogicznie **`webserver-init`** (jednorazowy serwis w
`docker-compose.infrastructure.yml`) naprawia przy każdym `make up` uprawnienia
wolumenu access logu oraz kluczy prywatnych — nginx w obrazie CRS chodzi jako
uid 101 i bez tego nie wstaje. Szczegóły: [SSL](ssl.md#uprawnienia-kluczy-prywatnych).

### `loki/local-config.yaml` — renderowany host-side

Ostatni config monitoringu, który został przeniesiony na force-sync (sierpień 2026).
Przedtem był `copy_if_missing`, czyli — tak jak `config.alloy` przed `60ea290` —
**zamrożony w stanie z dnia instalacji na zawsze**: żadna zmiana schematu, limitów
czy compactora nie docierała na działające wdrożenia. Widać to po obejściu, które
z tego wynikło: wyłączenie wbudowanego wykrywania poziomu logu w Loki musiało
pojechać **flagą CLI** w `docker-compose.monitoring.yml`, bo kluczem w tym pliku
nie miało jak — patrz [Logowanie](../monitoring/logowanie.md#poziom-logu-detected_level).

Blokadą była jedna rzecz: retencja per-stream, którą operator ma prawo dopasować do
swojego dysku. Siedzi teraz w `.env` (`LOKI_RETENTION_DEFAULT`, `_APPSERVER`,
`_DBSERVER`, `_WEBSERVER`), a plik jest renderowany z
`defaults/loki/local-config.yaml.tpl` — dokładnie tym samym mechanizmem co
`netdata.conf`. **Nie edytuj `local-config.yaml` ręcznie — strój przez `.env`**
([tabela wartości](../monitoring/logowanie.md#loki-retencja-czasowa-per-service)).

Istniejące instalacje nie wymagają żadnego ręcznego kroku: przy pierwszym `make up`
wartości zostają odczytane ze starego pliku i przepisane do `.env`, więc ręczne
strojenie przeżywa aktualizację.

!!! note "Dlaczego migracja czyta stary plik, zamiast wpisać stałe z repo"
    Wpisanie wartości domyślnych zresetowałoby po cichu retencję dostrojoną przez
    operatora — przy zwykłym `git pull && make up`, czyli dokładnie to, czego
    zabrania [kontrakt kompatybilności wstecznej](../rozwoj/backwards-compatibility.md).
    Stąd odczyt `awk`-iem z istniejącego `local-config.yaml`.

    Render ma dwie osłony, obie dlatego, że **Loki z niepoprawnym `duration`
    w ogóle nie wstaje** — a operator odczytałby to jako awarię monitoringu, nie
    jako literówkę w `.env`: przepuszczana jest wyłącznie postać
    `<liczba><jednostka>`, a podmiana pliku jest odrzucana, jeśli przetrwał
    w nim którykolwiek placeholder `__RETENTION_*`.

    Świeże instalacje: `init-configs` woła `ensure-config-files` **zanim powstanie
    `.env`**, więc pierwszy render używa wartości domyślnych z repo, a pierwszy
    `make up` dopisuje zmienne i renderuje ponownie bajt w bajt (`cmp` nie widzi
    zmiany). Ta sama sekwencja co przy `ALTCHA_HMAC_KEY` — dlatego `init-configs`
    nie dostaje drugiej kopii tej logiki.

### `netdata/go.d/docker.conf` — renderowany host-side

Do września 2026 był `copy_if_missing` z interwałem `update_every: 3`. Kolektor go.d
`docker` przy **każdym** zbiorze woła `Info`, `ImageList` i 4× `ContainerList(all)`.
Na Dockerze 29+ z magazynem obrazów containerd (`io.containerd.snapshotter.v1`)
samo `ImageList` kosztuje ~0,6 s CPU w `dockerd` **i** drugie tyle w `containerd`,
więc netdata trzymała oba demony na ~35% rdzenia bez przerwy (bez netdaty: ~3%).

Plik jest teraz renderowany z `defaults/netdata/go.d/docker.conf.tpl` z interwałem
**30 s**. **Nie edytuj go ręcznie — strój przez `.env`:** `NETDATA_DOCKER_UPDATE_EVERY`
(sekundy, liczba ≥ 1; śmieć → ostrzeżenie i 30). Te metryki to liczniki
kontenerów/obrazów i stanów health; CPU/RAM/IO per kontener zbiera `cgroups.plugin`
z cgroupfs, bez udziału Docker API, więc rzadszy interwał ich nie dotyczy.

Istniejące instalacje nie wymagają ręcznego kroku: jeśli operator przestroił
`update_every` w starym pliku (stary nagłówek do tego zachęcał), wartość zostaje
przeniesiona do `.env` przed pierwszym renderem. Wyjątkiem jest `3` — to stary
domyślny interwał z repo, czyli właśnie ten błąd, więc nie jest traktowany jako
strojenie. Migracja czyta wyłącznie plik **bez** nagłówka `AUTO-GENERATED`, żeby
wyrenderowane `30` nie zostało przy następnym `make up` zamrożone w `.env`.

### `datasources.yaml.tpl` — dlaczego force-sync

Z `copy_if_missing` zaktualizowana instalacja trzymałaby stary `.tpl`, więc zmiana typu
„Grafana łączy się przez read-only rolę `bpp_monitor` zamiast superusera aplikacji"
nigdy nie dotarłaby do istniejących wdrożeń. Renderowany `datasources.yaml` (ze skryptu
`scripts/generate-grafana-datasources.sh`, który czyta `.env` z dysku — **nie**
parse-time export make'a, więc świeżo wygenerowane `DJANGO_BPP_PG_MONITOR_PASSWORD` nie
jest renderowane jako puste przy pierwszym `make up`) jest plikiem żywym; `.tpl` to jego
źródło.

**Hasła `bpp_monitor` nie ma w `datasources.yaml`.** Skrypt zostawia w pliku
dosłowne `${DJANGO_BPP_PG_MONITOR_PASSWORD}`, a Grafana podstawia je przy
provisioningu ze **swojego środowiska** (`docker-compose.monitoring.yml`
przekazuje jej tę jedną zmienną). Pliku nie da się zamknąć na `0600` — to
bind-mount, a Grafana działa jako uid 472 i nie przeczytałaby pliku operatora —
więc rozwiązaniem jest brak sekretu w pliku, a nie uprawnienia.

Dashboardy usunięte z `defaults/` są zostawiane na miejscu (nie kasowane); dashboardy
tworzone w UI Grafany żyją w jej bazie i nie są ruszane.

## Staticfiles — kontrakt z obrazem appservera

Wolumen `staticfiles` jest wypełniany przez `appserver` (mount `/staticroot`) i serwowany
przez `webserver`/nginx (mount `/var/www/html/staticroot`). Źródłem jest
`/app/staticroot.baked/` wbudowane w obraz appservera na etapie build (gdy dostępne jest
`node_modules` — runtime już go nie ma).

1. Entrypoint appservera w Fazie 2 robi `cp -rf /app/staticroot.baked/. "$STATIC_ROOT/"`.
2. `cp -rf` zasiewa pusty wolumen **i** przy upgrade obrazu **zawsze nadpisuje**.
   Wariant `-u` był tu pułapką: mtime w `.baked` pochodzi z czasu builda obrazu, więc
   restart późniejszy niż build (typowe przy szybkich deployach) powodował, że `-u`
   pomijał kopiowanie i wolumen zostawał ze starymi plikami.
3. Pliki, których nie ma w `.baked` (np. custom branding wgrany po wdrożeniu),
   przeżywają — `cp` nie kasuje treści spoza źródła.
4. Runtime **nie** odpala `collectstatic` — katalog `.baked` to ten sam output. Fallback
   odpala `collectstatic` tylko dla obrazów sprzed `.baked`.

Pliki tekstowe w `.baked` są **prekompresowane gzipem już na etapie builda obrazu**
(a wyjście django-compressora w `CACHE/` — przy starcie kontenera), dzięki czemu
`gzip_static on` po stronie nginksa ma co serwować. Powód, dla którego nie wolno
tego robić później, na wolumenie: [Pułapki — kompresja odpowiedzi](../rozwoj/pulapki-kompresji.md).

`STATIC_ROOT=/staticroot/` w `.env` nadpisuje domyślne `/app/staticroot` z obrazu.
Po `make refresh` lub `make prune-orphan-volumes` wolumen jest ponownie wypełniany z `.baked`.

### Kasowanie starych plików CSS/JS { #stare-pliki-cache }

Każdy start appservera zapisuje w `/staticroot/CACHE/` pliki `output.<hash>.css|js`,
a zmiana treści to nowa nazwa, więc przy częstych aktualizacjach katalog rósł nawet
o 2 GB miesięcznie. Ofelia codziennie o 04:40 uruchamia `scripts/staticroot-sprzatanie.py`,
który usuwa pliki starsze niż **`DJANGO_BPP_STATICROOT_DNI`** dni (domyślnie `7`,
`0` = wyłączone) oraz katalogi `CACHE-<wersja>` po starych wydaniach. Zostają pliki
z manifestu, ze stron błędu 500 i te, do których prowadzi świeży wpis w cache'u.

Razem z plikiem znikają wpisy django-compressora w Redisie, które na niego wskazują.
**Nie kasuj tych plików samym `find -delete`**: compressor przez 30 dni podaje gotowy
link bez sprawdzania, czy plik istnieje, i strony zostają bez stylów.

Podgląd bez kasowania:

```bash
docker compose exec appserver python /usr/local/bin/staticroot-sprzatanie.py --probnie
```

## Media (pliki uploadowane) — `DJANGO_BPP_MEDIA_ROOT`

Pliki wgrywane przez użytkowników (załączniki, PDF-y, eksporty) trafiają do wolumenu
`media`, montowanego pod `/mediaroot` we **wszystkich** kontenerach Django (appserver,
authserver, workery Celery; `backup-runner` montuje go read-only).

`DJANGO_BPP_MEDIA_ROOT=/mediaroot` w `.env` jest **wymagane**. Bez niego Django bierze
swój wbudowany domyślny `MEDIA_ROOT` (`~/bpp-media`, czyli `/root/bpp-media` w
kontenerze), który **nie leży na wolumenie** — pliki użytkowników:

- znikają przy każdym `docker compose up`/`recreate` (są w warstwie kontenera, nie w
  wolumenie),
- **nie trafiają do backupu** (`backup-cycle.sh` taruje `/mediaroot`, nie `/root`).

Zmienna jest ustawiana automatycznie:

- **nowe instalacje** — wpisywana do `.env` przez `make init-configs` (obok
  `STATIC_ROOT`),
- **istniejące instalacje** — dopisywana (append-only, nie nadpisuje wartości ustawionej
  ręcznie) przez `scripts/ensure-config-files.sh` przy każdym `make up`/`refresh`, więc
  `git pull && make up` na starym `.env` naprawia ją bez ręcznych kroków.

Możesz nadpisać wartość ręcznie w `.env` (np. inny punkt montowania) — self-heal jej nie
ruszy. **Bez cudzysłowów** — `validate-env-quotes` odrzuca wartości w cudzysłowach.

## Captcha zgłoszeń publikacji — `ZGLOS_CAPTCHA_ENABLED` i `ALTCHA_HMAC_KEY`

Publiczny formularz zgłaszania publikacji jest dostępny bez logowania, więc widzą go też
boty. Chroni go **ALTCHA** — captcha typu proof-of-work: przeglądarka liczy zadanie
obliczeniowe w tle, bez klikania w zdjęcia. Jest self-hosted (żadnych usług zewnętrznych,
żadnych danych osobowych wysyłanych na zewnątrz).

Captcha dotyczy **wyłącznie niezalogowanych**. Zalogowany użytkownik nie zobaczy jej
nigdy, a obok widgetu jest podpowiedź, że zalogowanie pomija weryfikację.

Dwie zmienne w `.env`:

| Zmienna | Wartość | Znaczenie |
|---|---|---|
| `ALTCHA_HMAC_KEY` | 64 znaki hex (losowe) | Klucz podpisujący wyzwania ALTCHA |
| `ZGLOS_CAPTCHA_ENABLED` | `1` / `0` | Włącza captchę (`0` = wyłączona) |

Obie ustawiają się automatycznie, bez ręcznego kroku — dopisuje je
`scripts/ensure-config-files.sh` przy każdym `make up`/`refresh` (a `make init-configs`
woła ten skrypt pod spodem, więc nowe instalacje dostają je tak samo). Na starym `.env`
wystarczy `git pull && make up`.

Klucz jest generowany **raz** i potem nietykany — kolejne `make up` go nie rotują
(rotacja unieważniłaby wyzwania trzymane przez otwarte w przeglądarkach formularze).

**Aby wyłączyć captchę**, ustaw w `.env`:

```
ZGLOS_CAPTCHA_ENABLED=0
```

Wartość przeżyje kolejne `git pull && make up` — self-heal nie nadpisuje istniejących
wartości. Samo **usunięcie linii nie wystarczy**: zostanie dopisana z powrotem.

!!! warning "Nie włączaj captchy bez losowego klucza"
    `ZGLOS_CAPTCHA_ENABLED=1` przy braku (albo placeholderze) `ALTCHA_HMAC_KEY` daje
    captchę **możliwą do podrobienia** — klucz podpisujący jest wtedy znany publicznie.
    Automatyka pilnuje kolejności (klucz zawsze przed flagą). Django sygnalizuje zły stan
    ostrzeżeniem `zglos_publikacje.W001` przy starcie. Jeśli dopisujesz zmienne ręcznie —
    dopisz **obie**:

    ```bash
    openssl rand -hex 32   # wynik wklej jako ALTCHA_HMAC_KEY
    ```

Captcha wymaga obrazu BPP z ALTCHA (wydania od `202607.1398` wzwyż). Na starszym obrazie
zmienne są nieszkodliwe — Django ich po prostu nie czyta.

## Klucz szyfrowania sekretów integracji — `DJANGO_BPP_FIELD_ENCRYPTION_KEY`

BPP przechowuje w bazie sekrety integracji: token aplikacji PBN, tokeny PBN
użytkowników, hasło Clarivate, sekret klienta ORCID i hasło API DSpace. Są one
szyfrowane (Fernet) kluczem z tej zmiennej.

| Zmienna | Wartość | Znaczenie |
|---|---|---|
| `DJANGO_BPP_FIELD_ENCRYPTION_KEY` | klucz Fernet (44 znaki, base64 URL-safe) | Szyfruje sekrety integracji w bazie |
| `DSPACE_CREDENTIALS_KEY` | klucz Fernet (opcjonalnie) | Dawna nazwa — jeśli jest w `.env`, zostaw ją: BPP odczyta nią wcześniej zaszyfrowane wartości |

Klucz ustawia się automatycznie — dopisuje go `scripts/ensure-config-files.sh` przy
każdym `make up`/`refresh` (a `make init-configs` woła ten skrypt, więc nowe instalacje
dostają go tak samo). Na starym `.env` wystarczy `git pull && make up`. Istniejąca
wartość **nigdy** nie jest podmieniana.

Po dodaniu klucza do działającej instalacji BPP szyfruje istniejące wartości przy
migracji bazy. Jeśli obraz BPP był już zaktualizowany wcześniej (bez klucza), dokończ
szyfrowanie ręcznie:

```bash
docker compose exec appserver python src/manage.py zaszyfruj_sekrety
```

Ręczne wygenerowanie klucza (bez Pythona):

```bash
openssl rand -base64 32 | tr '+/' '-_'
```

!!! danger "Backup klucza razem z `.env`"
    Klucz jest jedyną drogą do odczytania zaszyfrowanych sekretów. `${BPP_CONFIGS_DIR}/.env`
    jest archiwizowany automatycznie razem z bazą (nocny cykl i `make backup` —
    patrz [Backup konfiguracji](../eksploatacja/backup-i-rclone.md#backup-konfiguracji-env));
    odtwarzanie: `make restore-config FILE=...`. Backup konfiguracji zawiera klucz,
    więc katalog backupów chroń tak jak sam serwer.
    **Utrata klucza** = sekrety w bazie stają się nieczytelne: trzeba ponownie wpisać
    w BPP (Redagowanie → Uczelnia) token aplikacji PBN, hasło Clarivate, sekret ORCID
    i hasło DSpace, a użytkownicy muszą raz ponownie zalogować się do PBN.
    Nie zmieniaj klucza ręcznie — rotację opisuje dokumentacja BPP
    (`zaszyfruj_sekrety --rotuj`, kilka kluczy po przecinku).

Starsze obrazy BPP zmienną ignorują — jest nieszkodliwa.

## Widget wsparcia Freshdesk — `DJANGO_BPP_FRESHDESK_WIDGET_*`

Zakładka **„Pomoc"** w prawym dolnym rogu stron BPP otwiera formularz zgłoszenia
z Freshdeska. BPP używa **dwóch osobnych widgetów**: jednego dla zalogowanych, drugiego
dla anonimów (np. z captchą skonfigurowaną po stronie Freshdeska). Zalogowanego
użytkownika można dodatkowo **uwierzytelnić w widgecie tokenem JWT**. Serwer BPP
podpisuje wtedy jego imię i e-mail, a Freshdesk wie, że zgłoszenie pochodzi od
prawdziwego konta BPP. Pola nie da się podmienić w przeglądarce.

Zmienne wpisuje się w `${BPP_CONFIGS_DIR}/.env` (NIE w `.env` obok
`docker-compose.yml`). Plik ładują przez `env_file` appserver i workery, więc
po zmianie wystarczy `make up`:

| Zmienna | Domyślnie | Znaczenie |
|---|---|---|
| `DJANGO_BPP_FRESHDESK_WIDGET_ID` | `205000000433` | ID widgetu dla **zalogowanych**. Pusta wartość wyłącza zakładkę dla zalogowanych. |
| `DJANGO_BPP_FRESHDESK_WIDGET_ID_ANON` | *(pusta)* | ID widgetu dla **niezalogowanych**. Pusta = anonimowi nie widzą zakładki (jak dotąd). Przy JWT służy też zalogowanym, dla których nie da się wydać tokenu (np. konto bez e-maila). |
| `DJANGO_BPP_FRESHDESK_WIDGET_JWT_SECRET` | *(pusta)* | Sekret do podpisywania tokenów JWT. Pusta = bez uwierzytelniania (imię i e-mail tylko wstępnie wpisane w formularz). |

ID widgetu to liczba z kodu osadzenia w Freshdesku (`.../widgets/<ID>.js`). Sekret JWT:
Freshdesk **Admin → Account → Security → Widget settings** (Freshdesk Omni:
**Admin → Data and Security → Ticket Security**). Przykład:

```
DJANGO_BPP_FRESHDESK_WIDGET_ID_ANON=205000000999
DJANGO_BPP_FRESHDESK_WIDGET_JWT_SECRET=wklej-tu-sekret-z-freshdeska
```

**Bez cudzysłowów**, bo `validate-env-quotes` odrzuca wartości w cudzysłowach.

!!! warning "Sekret JWT jest wspólny dla całego konta Freshdesk"
    Kto zna sekret, może podpisać token z **dowolnym** adresem e-mail i wysyłać
    zgłoszenia w cudzym imieniu, także jako użytkownik innej uczelni. Sekret nie jest
    przypisany do instancji: ten sam trafia na każdy serwer, na którym włączysz JWT.
    Ustawiaj go tylko na serwerach, nad którymi masz pełną kontrolę (dostęp do `.env`).
    Nigdy nie commituj go do repozytorium.

Przy włączonym JWT widget dla zalogowanych nie otwiera się bez tokenu. Zalogowany bez
tokenu dostaje widget anonimowy, a gdy `..._ANON` jest pusty, zakładka kieruje do
support.iplweb.pl.

Wartości najwygodniej ustawić kreatorem: `make up` sam zapyta o nie raz, a zmienić je można
przez `make configure` (grupa *Freshdesk*). Opis kreatora:
[Zmienne operatora](zmienne.md).

Szczegóły działania (endpoint `/freshdesk/widget-token/`, odnawianie tokenu, użytkownicy
bez e-maila) opisuje dokumentacja BPP: *Administrator → Widget wsparcia Freshdesk*.
Zmienne działają od wydania BPP zawierającego osobne widgety (PR iplweb/bpp#868). Na
starszym obrazie są nieszkodliwe, bo Django ich nie czyta.

## Logowanie przez Keycloak (OIDC) — zaufane domeny i wiązanie istniejących kont

BPP potrafi logować przez Keycloaka obok zwykłego hasła (metody działają równolegle —
OIDC niczego nie przejmuje). Tożsamość wiąże się z kontem po parze **`(issuer, sub)`**,
nie po adresie e-mail: `sub` nadaje serwer tożsamości i jest niezmienny, a e-mail da się
w realmie po prostu wpisać. Gdyby BPP dopasowywało po adresie, ktoś z prawem edycji
własnego adresu mógłby przejąć cudze konto.

Skutek uboczny tej zasady: **konto założone przed wdrożeniem SSO nie ma jeszcze wpisu
`(issuer, sub)`**. Przy pierwszym logowaniu przez Keycloaka BPP widzi, że konto z tym
adresem już istnieje, i odmawia — nie zakłada drugiego i nie „przejmuje" istniejącego:

```
failed to get or create user: OIDC: konto z tym adresem już istnieje —
połącz je z SSO przez profil (re-auth hasłem), nie tworzę konta.
```

Domyślna ścieżka to **Profil użytkownika → „Połącz konto z SSO"**, z potwierdzeniem
hasłem. Wymaga to jednak **hasła lokalnego** — w instalacji, gdzie logowanie idzie
wyłącznie przez Keycloaka, konta go nie mają i ta droga jest zamknięta.

Dla takich instalacji są trzy zmienne w `.env`:

| Zmienna | Wartość | Znaczenie |
|---|---|---|
| `DJANGO_BPP_OIDC_GRACE_BIND` | `1` / `0` | Włącza jednorazowe dowiązanie istniejącego konta przy logowaniu |
| `DJANGO_BPP_OIDC_TRUSTED_EMAIL_DOMAINS` | domeny po przecinku | Adresy w tych domenach uznajemy za instytucjonalne |
| `DJANGO_BPP_OIDC_GRACE_BIND_PRIVILEGED` | `1` / `0` | Pozwala dowiązać także konto z uprawnieniami |

Przykład:

```
DJANGO_BPP_OIDC_GRACE_BIND=1
DJANGO_BPP_OIDC_TRUSTED_EMAIL_DOMAINS=uczelnia.edu.pl,student.uczelnia.edu.pl
DJANGO_BPP_OIDC_GRACE_BIND_PRIVILEGED=1
```

Każda z nich ma wariant z prefiksem skrótu uczelni (`DJANGO_BPP_OIDC_<SKROT>_…`), który
ma pierwszeństwo przed wariantem bez prefiksu — przydatne w instalacji multi-host.
Wszystkie trzy domyślnie są **wyłączone**; instalacja, która ich nie ustawi, zachowuje
się dokładnie jak dotąd. Nie trzeba nic zmieniać w Compose — zmienne docierają do Django
hurtowym `env_file`.

### Dlaczego lista domen, a nie `email_verified`

Realmy oparte o LDAP często wystawiają **dwa** adresy: instytucjonalny w claimie `mail`
i prywatny w `email`. BPP domyślnie bierze `mail`. Flaga `email_verified` opisuje
natomiast claim `email`, czyli akurat ten prywatny — dla adresu pochodzącego z katalogu
instytucji jest po prostu nieadekwatna. Dlatego zaufanie bierze się z **domeny**: adres
z właściwego claimu, w wypisanej domenie, jest wiarygodny niezależnie od `email_verified`.

Dopasowanie domen jest **dokładne** — bez subdomen i bez wieloznaczników. Domenę
studencką trzeba wypisać osobno obok pracowniczej.

Kolejność claimów da się przestawić przez `DJANGO_BPP_OIDC_EMAIL_CLAIMS` (lista po
przecinku), gdy realm trzyma adres instytucjonalny gdzie indziej.

!!! warning "Lista domen jest jedynym zabezpieczeniem trybu uprzywilejowanego"
    `DJANGO_BPP_OIDC_GRACE_BIND_PRIVILEGED=1` pozwala dowiązać konto administratora —
    z `is_staff`, uprawnieniami i tokenem PBN. Rolę bramki przejmuje wtedy w całości
    lista domen plus założenie, że **użytkownik nie może samodzielnie zmienić sobie
    adresu w katalogu instytucji**. Zanim to włączysz, potwierdź to z działem IT.

    Blokada wzajemna chroni przed przypadkiem: bez `TRUSTED_EMAIL_DOMAINS` ta flaga
    **nie robi nic**. Zostają też trzy bezpieczniki — dokładnie jedno konto z danym
    adresem, konto aktywne i brak tożsamości w tym samym realmie (konta związanego już
    z innym `sub` nie da się przejąć).

!!! danger "`GRACE_BIND_PRIVILEGED` włączaj na czas migracji kont, nie na stałe"
    Dopóki flaga jest włączona, **przejęcie konta administratora BPP sprowadza się
    do zalogowania się do Keycloaka z jego adresem e-mail**. Wystarczy, że w realmie
    da się:

    - założyć konto samemu (self-registration),
    - zmienić sobie adres w profilu Keycloaka (zamiast tylko w katalogu LDAP),
    - albo zalogować się przez zewnętrznego dostawcę tożsamości (Google, inny realm),
      który przyniesie dowolny adres z zaufanej domeny,

    a pierwsze logowanie dowiąże konto z `is_staff` i tokenem PBN do obcej osoby.
    Zalecenie: włącz na dzień–dwa, kiedy administratorzy logują się pierwszy raz
    przez SSO, potem usuń zmienną i `make up`. Sprawdź z działem IT wszystkie trzy
    punkty wyżej, zanim ją włączysz.

!!! danger "Nie „naprawiaj" tego czyszczeniem adresu e-mail"
    Skasowanie adresu na istniejącym koncie faktycznie usuwa kolizję — i tworzy **drugie,
    puste konto**, a to prawdziwe, z uprawnieniami i powiązanym autorem, zostaje
    osierocone. Objaw znika, problem się mnoży.

Wiązanie jest **jednorazowe**: po pierwszym udanym logowaniu konto ma wpis
`(issuer, sub)` i dalej rozpoznaje się już po nim, niezależnie od tych ustawień.

Funkcja wymaga obrazu BPP z tą zmianą (`feat(oidc): zaufanie po domenie
instytucjonalnej`, PR #753). Na starszym obrazie zmienne są nieszkodliwe — Django ich
po prostu nie czyta.

## Fallback HTML→DOCX — opcjonalny sidecar `html2docx`

Eksport do DOCX robi **pandoc z obrazu appservera** i to wystarcza w większości
instalacji. Na nielicznych hostach (np. wirtualizacja VMWare ESX) pandoc potrafi
się wywalić core dumpem — dla takich przypadków jest **opcjonalny sidecar HTTP**
`iplweb/html2docx`, do którego Django odsyła konwersję.

Sidecar jest **domyślnie wyłączony**. Włączenie to **dwa** kroki opt-in — w
**dwóch różnych** plikach `.env`:

| Krok | Plik | Wpis |
|---|---|---|
| 1. Uruchom kontener | `.env` w **katalogu repo** `bpp-deploy` | `COMPOSE_PROFILES=html2docx` |
| 2. Wskaż go Django | `.env` w `$BPP_CONFIGS_DIR` | `DJANGO_BPP_HTML2DOCX_URL=http://html2docx:3030/convert` |

Sam krok 1 podnosi kontener, ale nikt do niego nie zagląda; sam krok 2 kieruje
Django pod adres, którego nie ma. Brak `DJANGO_BPP_HTML2DOCX_URL` to **miękka
degradacja** — fallback jest po prostu wyłączony, nic się nie wywraca.

Sidecar nie ma publikowanego portu (żyje tylko w wewnętrznej sieci `sidecary`,
jako `html2docx:3030`, widoczny wyłącznie dla appservera i workerservera —
[Sieci](../architektura/sieci.md)) ani `docker.sock` — poprzednia implementacja
uruchamiała konwersję przez `docker run` z gniazda Dockera podmontowanego do
appservera i to właśnie zdjęcie tego gniazda było celem zmiany. Obraz wersjonuje
się niezależnie od `DOCKER_VERSION` — pin przez `HTML2DOCX_VERSION`. Domyślnie
Compose używa `latest` przypiętego do digestu (build z 2026-07-24; tag `1.0.0`
to starszy build), więc każdy host ma ten sam obraz. Własna wartość
`HTML2DOCX_VERSION` (np. `1.0.0`) wygrywa.

!!! info "Stara flaga `DJANGO_BPP_ENABLE_HTML2DOCX_IMAGE` jest martwa"
    Do lipca 2026 fallback włączała flaga `DJANGO_BPP_ENABLE_HTML2DOCX_IMAGE=true`,
    która powodowała `docker pull` obrazu przy `make up`. Ten mechanizm został
    usunięty. Flaga w istniejących `.env` jest **nieszkodliwa** (nikt jej już nie
    czyta) — nie trzeba jej kasować, ale nic już nie robi.

## Odczyt danych z PDF — opcjonalny sidecar `grobid`

BPP potrafi odczytać metadane pracy (tytuł, autorów, DOI, czasopismo,
streszczenie) z jej pliku PDF: kafelek **„Plik PDF”** w importerze publikacji
i uzupełnianie danych w formularzu **„Zgłoś publikację”**. Odczyt wykonuje
[GROBID](https://github.com/kermitt2/grobid) (licencja Apache 2.0) — osobny
kontener `grobid`. Opis funkcji dla administratora BPP:
[Odczyt danych z plików PDF (GROBID)](https://iplweb.github.io/bpp/administrator/odczyt-pdf-grobid/).

!!! warning "Wymaga ok. 4 GB RAM — włączaj tylko na hostach 16 GB+"
    GROBID trzyma modele rozpoznawania dokumentu w pamięci: **stale ~3,4 GB**,
    niezależnie od liczby przetwarzanych plików. Kontener ma twardy limit
    `GROBID_MEM_LIMIT=4g` (przy 2–3 GB kończy się OOM). Na hoście z 8 GB RAM
    i bazą w Dockerze **nie włączaj** — GROBID odbierze bazie pamięć podręczną.
    CPU nie ma znaczenia (pierwszy plik ~15 s, kolejne ~1 s; limit 1 CPU).

Serwis jest **domyślnie wyłączony**. Włączenie to **dwa** kroki opt-in — w
**dwóch różnych** plikach `.env` — plus przeliczenie limitów:

| Krok | Plik | Wpis |
|---|---|---|
| 1. Uruchom kontener | `.env` w **katalogu repo** `bpp-deploy` | `COMPOSE_PROFILES=grobid` (z innymi profilami: `html2docx,grobid`) |
| 2. Przelicz limity | — | `make configure-resources` (odejmuje 4 GB GROBID-a od puli bazy/aplikacji/workera) |
| 3. Wskaż go Django | `.env` w `$BPP_CONFIGS_DIR` | `DJANGO_BPP_GROBID_URL=http://grobid:8070` |

Potem `make up`. Brak `DJANGO_BPP_GROBID_URL` to **miękka degradacja** — funkcji
po prostu nie ma w UI. Adres bez kontenera też niczego nie wywraca: odczyt PDF
zgłosi „Usługa odczytu PDF (GROBID) jest niedostępna”.

### Opcja premium: modele wczytane na starcie

Domyślnie GROBID wczytuje modele dopiero przy pierwszym pliku, więc pierwszy
PDF po starcie kontenera czeka ok. 40 s, a kolejne idą w ok. 1 s. Opcja
`GROBID_MODEL_PRELOAD=1` w `.env` w `$BPP_CONFIGS_DIR` montuje
`grobid/grobid-preload.yaml` (`modelPreload: true`) — modele są w pamięci od
startu, pierwszy plik trwa ok. 7 s. Pamięć: ok. 3,1 GB zaraz po starcie,
ok. 3,4 GB w pracy, dlatego limit kontenera to **5 GB**: po ustawieniu opcji
uruchom `make configure-resources` (liczy `grobid:5120`) albo ustaw
`GROBID_MEM_LIMIT=5120m` ręcznie, potem
`docker compose up -d --no-deps grobid`. Każda niepusta wartość zmiennej
włącza wariant — żeby wyłączyć, usuń wiersz.

### Rozgrzewka po każdym starcie kontenera

Nawet z modelami wczytanymi na starcie **pierwszy** plik po starcie kontenera
trwa dłużej niż kolejne — na produkcji 11–24 s (bez preloadu ok. 40 s), potem
ok. 1 s. To rozgrzewka Javy (JIT), natywnych bibliotek i `pdfalto`, a nie
modele. Żeby tego kosztu nie płacił pierwszy użytkownik, robi to healthcheck
kontenera (`grobid/healthcheck.sh`, montowany tylko do odczytu):

1. `GET /api/isalive` — dopóki GROBID nie odpowiada, kontener jest `starting`
   (`start_period: 300s`, wczytywanie modeli nie liczy się jako błąd),
2. raz po **każdym** starcie kontenera — `make up`, `restart: unless-stopped` po
   awarii, `docker restart` — wysyła syntetyczny `grobid/rozgrzewka.pdf`
   (kilka KB, zmyślony tytuł i autorzy) na `/api/processHeaderDocument`, ten
   sam endpoint, którego używa BPP, i zapisuje znacznik w `/tmp` kontenera,
3. potem już tylko `isalive` co 15 s.

Kontener jest `healthy` **dopiero po rozgrzewce**, więc `make up --wait` czeka
na nią (zmierzone lokalnie: `healthy` ok. 18 s po starcie, pierwszy plik
użytkownika ok. 1 s zamiast 7–14 s). Znacznik zawiera czas startu PID 1
kontenera: zwykły plik w `/tmp` przeżywa `docker restart` (warstwa zapisywalna
kontenera zostaje) i po restarcie rozgrzewka by się nie wykonała.

Pamięć: rozgrzewka przetwarza nagłówek jednego małego pliku — ładuje te same
modele, które i tak załadowałby pierwszy prawdziwy plik, więc nie podnosi
zużycia ponad ok. 3,4 GB (limit 4/5 GB bez zmian).

`grobid` **nie** ma labela `autoheal=true`: nieudana rozgrzewka albo
nieodpowiadający GROBID dają `unhealthy` (widać w `make up` i
`post-deploy-check`), ale nie pętlę restartów. Diagnoza:
`docker inspect --format '{{json .State.Health}}' <kontener grobid>` — skrypt
wypisuje `rozgrzewka OK w N s` albo `rozgrzewka nieudana`.

Szczegóły kontenera:

- obraz `grobid/grobid:0.9.1-crf` (~0,5 GB, amd64 + arm64), pin przez
  `GROBID_VERSION`; wariantu `-full` (~15 GB, modele deep learning, chce GPU)
  nie używamy,
- `grobid/grobid.yaml` montowany tylko do odczytu: **bez preloadu modeli**
  (BPP używa tylko odczytu nagłówka, więc modele pełnego tekstu i bibliografii
  nie trafiają do pamięci) i **jeden wątek** z kolejką 30 s — to obniża zużycie
  pamięci z OOM przy 4 GB do ~3,4 GB. Ten sam plik jest w repo `bpp`
  (`docker/grobid/grobid.yaml`) — przy zmianie wersji obrazu porównaj go
  z domyślną konfiguracją nowego obrazu,
- sterta Javy mała (`-Xmx512m`) — modele siedzą w pamięci natywnej, poza stertą,
- bez publikowanego portu, tylko w wewnętrznej sieci `sidecary` (`grobid:8070`,
  widoczny wyłącznie dla appservera i workerservera — [Sieci](../architektura/sieci.md));
  GROBID nie łączy się z internetem (sieć nie ma wyjścia) — dane z CrossRef
  dociąga BPP. GROBID parsuje PDF-y także od anonimów (formularz zgłoszeń),
  więc nie widzi Redisa, bazy ani paneli.

## Kompilator motywów — serwis `motyw-kompilator`

BPP ma **konfigurator wyglądu** (`/bpp/konfigurator-wygladu/`): administrator
ustawia kolory, czcionki, menu, przyciski, tryb jasny/ciemny i klika
„Zastosuj”. CSS motywu buduje osobny serwis `motyw-kompilator`. Ten sam
serwis przebudowuje zapisane motywy po aktualizacji BPP (appserver przy
starcie uruchamia `manage.py odswiez_motywy`) — wygląd sam „migruje” do nowej
wersji.

Serwis to **gotowy obraz `node:22-alpine`** — bez własnego obrazu BPP.
Serwer i pliki kompilatora czyta z wolumenu `staticfiles` (tylko do
odczytu), który appserver przy każdym starcie wypełnia plikami swojej
wersji, więc kompilator zawsze pasuje do appservera. Po aktualizacji BPP
nowe pliki wczytuje sam; gdy zmienia się sam serwer, proces się kończy
i Docker (`restart: unless-stopped`) uruchamia nową wersję.

Serwis jest **włączony domyślnie**. Wykonuje kod JS (kompilator Sass) na
danych od użytkownika, dlatego jest **odizolowany**:

- własna sieć `motyw-kompilator` z `internal: true` — bez wyjścia do internetu,
  widzi go tylko appserver (`motyw-kompilator:8095`),
- bez bazy, sekretów (`.env`) i publikowanego portu; jedyny wolumen to
  `staticfiles` **tylko do odczytu** — publiczne pliki, które i tak serwuje
  nginx (media, backupy i konfiguracja są poza zasięgiem),
- system plików tylko do odczytu, użytkownik `node`, `cap_drop: ALL`,
  `no-new-privileges`, limity pamięci, CPU i liczby procesów
  (`MOTYW_KOMPILATOR_MEM_LIMIT`, `MOTYW_KOMPILATOR_CPU_LIMIT`).

Adres kompilatora appserver dostaje z compose
(`DJANGO_BPP_MOTYW_KOMPILATOR_URL`, nadpisanie przez `BPP_MOTYW_KOMPILATOR_URL`
w `.env` repo).

Na hoście ze starszą wersją BPP (bez konfiguratora) w wolumenie nie ma plików
kompilatora — serwis tylko czeka na nie, healthcheck przechodzi, a `make up`
działa jak dotąd. Nic nie trzeba ustawiać.

Gdy kompilator nie działa, BPP degraduje się łagodnie: konfigurator proponuje
**zapisanie** motywu (zostanie zbudowany i zastosowany później), a zapisany
wcześniej motyw zostaje bez przebudowy.

## Pierwsze uruchomienie — dwa przebiegi `make`

```bash
make    # Pierwszy raz: pyta o katalog konfiguracyjny, hostname, admina,
        # webhook, katalog backupów, wersję PostgreSQL. Generuje losowe hasła.
make    # Drugi raz: startuje usługi normalnie.
```

Patrz [Pierwsze uruchomienie](../instalacja/pierwsze-uruchomienie.md).
