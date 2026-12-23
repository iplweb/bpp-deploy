# Pułapki przy zmianie sesji wdrożeniowej i pętli auto-update

Strona dla osoby edytującej `scripts/deploy-with-warning.sh`,
`scripts/site-down-warning.sh`, `scripts/autoupdate.sh` i cele w
`mk/deployment.mk`. Instrukcje operatorskie są osobno:
[Przerwa techniczna](../eksploatacja/przerwa-techniczna.md) i
[Aktualizacje](../eksploatacja/aktualizacje.md).

Wspólna cecha wszystkich opisanych tu błędów: **awaria jest cicha**. Serwis
zostaje zablokowany albo pętla umiera, a jedynym śladem jest brak śladu.

## Przerwa techniczna

### To repozytorium nie zawiera logiki odliczania

Baner, strona 503 i każda zmiana stanu należą do **`django-countdown` (>= 0.3.0)**
w obrazie BPP. My wyłącznie wołamy `manage.py`.

!!! danger "Nie przywracaj ścieżki przez `manage.py shell`"
    Wcześniejsza implementacja pisała wprost do modelu `SiteCountdown`. To
    obchodzi walidację i logikę aplikacji, a przy zmianie schematu w obrazie
    psuje się bez ostrzeżenia. Jeśli brakuje operacji — należy ona do
    `django-countdown`, nie tutaj.

### Domyślny zakres różni się między komendami

To nie jest niekonsekwencja do „posprzątania" — to kontrakt aplikacji nadrzędnej,
a jego zignorowanie zostawia otwarte domeny w trakcie przerwy.

| Komenda | Domyślny cel | Ma `--all`? |
|---|---|---|
| `stop_countdown`, `show_countdown` | **wszystkie** witryny | — |
| `extend_countdown`, `shorten_countdown` | tylko **bieżąca** | tak |
| `start_countdown` | tylko **bieżąca** | **nie** |

Ostatni wiersz jest powodem, dla którego istnieje pętla po `SITE_IDS`. Przy
[multi-hoście](../konfiguracja/multi-host.md) jedna instalacja obsługuje wiele
domen (`DJANGO_BPP_HOSTNAMES` → wiele wierszy `Site`, rozwiązywanych per żądanie
przez `SiteResolutionMiddleware`) — bez tej pętli zablokujesz jedną, a resztę
zostawisz otwartą.

### Nigdy nie ucisz heartbeatu przez `|| true`

Podtrzymanie terminu to `extend_countdown --at-least`, dla którego **pusty cel
jest celowo sukcesem**. Skoro tak, to niezerowy kod wyjścia niesie konkretną
informację: **podłoga dead-man's switcha wygasła**.

Sesja ma to głośno zalogować i pracować dalej (nieudany `exec` w środku
recreate'u jest spodziewany). Zamiana na `|| true` zamienia jedyny sygnał
o wygasłej blokadzie w ciszę.

`maintenance_until` służy tu dwóm panom naraz — jest ETA pokazywanym
użytkownikom **i** dead-man's switchem. Godzi je `max(ETA operatora, teraz + FLOOR)`,
czyli dokładnie to, co `--at-least` liczy po stronie bazy.

### Sonda obecności nie może wchodzić w `grep -q`

```bash
# ŹLE — losowa cicha degradacja
manage.py help | grep -q start_countdown
```

Pod `set -o pipefail`: `grep -q` zamyka potok na pierwszym dopasowaniu, producent
ginie od SIGPIPE (141), a **udane** dopasowanie zwraca porażkę. Efekt: wdrożenie
schodzi do trybu „bez ostrzeżenia", losowo i bez komunikatu.

Poprawnie: wczytaj całe wyjście do zmiennej, dopasuj w bashu. Pilnuje tego
`test_site_down_warning_contract` w `tests/test_makefile.sh`.

### Bramka zdrowia musi być wyłączona, a `post-deploy-check` karmiony `</dev/null`

Sesja woła `make run` z `BPP_SKIP_HEALTH_GATE=1` (ten sam powód co w
`autoupdate.sh`), a `scripts/post-deploy-check.sh` uruchamia **jawnie**, z
przekierowanym stdin. Bez tego prompt `[s]`hell/`[d]`octor potrafi zawiesić
sesję **w momencie, gdy serwis jest zablokowany** — czyli przerwa techniczna
trwa, dopóki ktoś nie zauważy pytania na ekranie.

### Zachowanie przy przerwaniu zależy od fazy

| Przerwanie | Co zrobić |
|---|---|
| w trakcie banera (przed odcięciem) | `stop_countdown` — nic się jeszcze nie stało |
| po odcięciu / po błędzie `make run` | **zostaw blokadę** — stack jest w nieznanym stanie |

W drugim przypadku blokada wygaśnie sama, gdy przestanie bić heartbeat. To jest
projekt, nie niedoróbka: lepiej pokazać stronę przerwy niż serwis na wpół
zmigrowanej bazie.

### Zależność od `proxy_intercept_errors`

Strona odliczania to **503 z Django**. Włączenie `proxy_intercept_errors`
gdziekolwiek w konfiguracji nginksa sprawi, że nginx połknie je i pokaże
statyczne `maintenance.html` — użytkownik straci licznik i godzinę powrotu.
Dyrektywa jest domyślnie wyłączona i
[celowo tego nie zmieniamy](../architektura/waf.md#dlaczego-444-a-nie-403).

## Pętla auto-update

### Znacznik prac serwisowych: sprawdzaj plik, i to po zajęciu locka {#prace-serwisowe}

`scripts/autoupdate.sh` sprawdza `.prace-serwisowe` **po** zajęciu locka. Kto
zakłada znacznik (iplweb-hosts `upgrade.yml`), czeka potem, aż lock zwolni żywy
cykl. Cykl, który zajął lock wcześniej, dokończy się przed pracami, a każdy
późniejszy zobaczy znacznik. Sprawdzenie przed lockiem zostawiałoby okno, w
którym cykl zaczyna `make run` na zatrzymanym stosie.

Dlatego cykl, który przeszedł sprawdzenie, eksportuje `BPP_PRACE_SERWISOWE_OK=1`:
znacznik założony w trakcie jego pracy nie może zatrzymać jego `make run` na bramce
`up`. Inaczej zostałby `git pull` i nowe obrazy przy starych kontenerach, a następny
cykl nie widziałby już nic nowego ([obraz pobrany, a niewdrożony](#obrazy-niewdrozone)).

Pętla i bramka `make up` patrzą na **istnienie pliku**, nie na kod wyjścia
`scripts/prace-serwisowe.sh`. Brak skryptu (stary checkout, test w kopii repo)
dawał kod 127, a ten wyglądał jak „prace trwają” i po cichu wyłączał auto-update.

### Zamknięcie sesji screen nie kończy pętli {#petla-duch}

**Objaw:** w logu jest „koncze sesje screen", `screen -ls` pokazuje tylko nową
sesję, a `ps` — **dwa** procesy `make autoupdate`; starszy ma PPID=1 i wyjście na
`/dev/pts/N (deleted)`. Produkcja (2026-11): duch żył tydzień.

**Przyczyna** (odtworzone na screenie 4.9, make 4.4, dash — za każdym razem):

1. `screen -X quit` zamyka terminal, a jądro wysyła SIGHUP **tylko liderowi sesji
   terminala**. Liderem jest `make` (`exec env … make autoupdate`). Zmierzone
   programem z obsługą SIGHUP: lider dostaje sygnał od razu, jego dziecko — dopiero
   gdy lider się zakończy.
2. `make` po SIGHUP **czeka na swoje dzieci**, zanim się zakończy. Dzieckiem jest
   `sh -c 'while true …'`, które sygnału nie dostało i nigdy się nie kończy.

Dotyczy więc **każdego** zamknięcia sesji — także ręcznego `screen -X quit`.

**Skutek gorszy niż podwójna praca.** Duch pobiera obrazy i woła `make run`, ale
zapis na nieistniejący terminal zwraca EIO: komendy recept i sam `make` kończą się
błędem przed `up` (na prawdziwym Makefile i atrapie dockera: `compose pull`,
`compose build`, koniec). Nowa pętla zastaje obrazy już pobrane — patrz
[następna sekcja](#obrazy-niewdrozone).

**Poprawka** siedzi w całości w `scripts/autoupdate.sh`, bo tylko on działa w pętlach
już uruchomionych (`mk/deployment.mk` mają zamrożony): na starcie cyklu skrypt
sprawdza, czy jego stdout to `/dev/pts/N (deleted)` — jeśli tak, kończy pętlę, nie
robiąc nic więcej; samorestart po `screen -X quit` kończy pętlę od razu. Dzięki temu
sprzątają się też duchy powstałe przed poprawką.

!!! danger "Anti-fixy — nie rób tego"
    - **Nie wracaj do `exec screen … -X quit`** jako ostatniego kroku — po nim nie
      ma już kto zakończyć pętli.
    - **Nie rozpoznawaj ducha po `$STY` ani po PPID** — `$STY` dziedziczy też tmux
      uruchomiony wewnątrz screena, a PID-y są używane ponownie. Fałszywe wykrycie
      to cicha śmierć auto-update.
    - **Nie loguj po `kill "$PPID"`** — koniec lidera wysyła SIGHUP także nam,
      wpis przepada (sprawdzone).
    - **Nie zabijaj rodzica bez sprawdzenia jego komendy** — przy wywołaniu z crona
      albo z ręki rodzicem jest coś innego.

### Obraz pobrany, a niewdrożony {#obrazy-niewdrozone}

Porównanie ID przed i po `pull` nie widzi obrazu, który pobrał ktoś inny: ręczne
`make pull`, przerwany cykl, deploy zakończony błędem. Wdrożenie przepadało do
następnej wersji obrazu. Sekcja 2b porównuje więc obrazy **działających
kontenerów** z obrazami spod ich tagów.

!!! danger "Anti-fixy — nie rób tego"
    - **Nie usuwaj zwłoki** (`AUTOUPDATE_ZALEGLE_MINUTES`) — w fazie banera
      `make run-with-warning` obrazy są pobrane, a kontenery stare; bez zwłoki pętla
      odpaliłaby drugie, równoległe `make run`.
    - **Nie usuwaj pliku `.autoupdate-zalegle`** ani nie ponawiaj wpisu `wdrazano` —
      kontener, który mimo deployu zostaje na starym ID, oznaczałby pełny redeploy
      co cykl, jak w [przypadku `none`](#przejscia-zdo-none-nie-sa-zmiana-wersji).
    - **Nie porównuj kontenerów spoza `docker compose config --services`** — usług
      z wyłączonym profilem `make up` nie odtwarza, różnica nigdy by nie znikła.

Dla **commitów** takiej ścieżki nie ma: po `git pull` i nieudanym `make run`
następny cykl nie widzi zmian w gicie.

### Zwolnij lock **przed** `screen -X quit`

Samorestart pętli kończy własną sesję screen, a zaraz potem samą pętlę. Skrypt
może wtedy zginąć w połowie kroku, więc katalog-lock trzeba zwolnić, a `trap`
wyczyścić, *zanim* padnie `screen -X quit`.

!!! danger "Osierocony lock zabija auto-update na zawsze"
    Każdy kolejny cykl kończy się wtedy na „inny cykl trwa" — jedna linia w logu
    jako jedyny ślad po tym, że host przestał się aktualizować. Pilnuje tego
    jawna asercja w `scripts/test-autoupdate.sh`.

### Osierocony lock: przejmuj tylko martwego właściciela

Na produkcji (2026-09-10) cykl się nie dokończył, a pętla przez dwie doby
kończyła każdą iterację na „inny cykl trwa". Które przerwania osierocają lock
(zmierzone na bashu 5.2, katalog-lock + `trap EXIT`):

| Przerwanie | Lock |
|---|---|
| SIGHUP, SIGTERM (`kill`) | zwolniony — `trap EXIT` się wykonuje. Samo `screen -X quit` SIGHUP-a skryptowi [nie wysyła](#petla-duch) |
| SIGKILL (`kill -9`, OOM killer) | **osierocony** |
| restart / awaria hosta | **osierocony** — katalog leży na dysku |

Dlatego lock ma plik `owner` (`pid`, `boot`, `started`), a przejęcie następuje
tylko po **dowodzie** śmierci właściciela: inny identyfikator rozruchu, brak
procesu o tym PID albo PID zajęty przez proces, który nie jest `autoupdate.sh`.
Każdy z tych warunków, a także pozostałe bezpieczniki niżej, ma w
`scripts/test-autoupdate.sh` test, który gaśnie po jego usunięciu (sprawdzone
mutacjami).

Decyzje, których nie należy „upraszczać":

- **Żywego właściciela nie przejmujemy po wieku** — ponad
  `AUTOUPDATE_LOCK_MAX_AGE_MINUTES` tylko ostrzegamy. Deploy może jeszcze trwać,
  a przejęcie oznaczałoby dwa równoległe `make run`. Wiek decyduje sam wyłącznie
  o locku **bez** pliku `owner` (starsza wersja skryptu), bo tam nie ma PID-u
  do sprawdzenia.
- **Sam `kill -0` nie wystarcza** — PID po restarcie hosta (albo po dniach
  pracy) bywa nadany innemu procesowi. Stąd identyfikator rozruchu i porównanie
  komendy procesu.
- **Pusty wynik `ps` znaczy „nie ma procesu" tylko, gdy `ps` działa** — skrypt
  najpierw pyta `ps` o własny PID. Bez tej sondy brak/niekompatybilny `ps`
  (np. busybox bez `-p`) sprawiłby, że każdy żywy lock wyglądałby na martwy.
- **Przejęcie pod osobną blokadą** (`<lock>.takeover`, też `mkdir`) z ponowną
  oceną pod nią — bez niej dwa procesy mogą naraz uznać lock za martwy, a drugi
  skasuje świeży lock pierwszego. Osierocona blokada przejmowania (starsza niż
  minuta) jest usuwana, inaczej ten sam błąd wróciłby piętro wyżej.
- **Żadnego `rm -rf` na katalogu locka** — usuwamy tylko `owner`/`owner.tmp`
  i robimy `rmdir`. Pomyłkowy `AUTOUPDATE_LOCK_DIR` wskazujący na cudzy katalog
  kończy się błędem `rmdir`, a nie jego skasowaniem.
- **`owner` zapisywany przez plik tymczasowy + `mv`** — czytający widzi plik
  pełny albo żaden, nigdy pusty w połowie zapisu.
- **Zwolnienie musi skasować `owner`, zanim zrobi `rmdir`** — sam `rmdir` na
  niepustym katalogu po cichu zawodzi. Każdy cykl zostawiałby wtedy lock, który
  następny przejmowałby jako „martwy" — błąd schowany za mechanizmem, który
  miał go łapać.

### Nie próbuj zamiast tego przerywać pętli kodem wyjścia

Kuszące „niech `while` zrobi `break`, a strażnik podniesie" **nie może zadziałać**:
ta zmiana siedzi w pliku, który działająca sesja rozwinęła przy starcie i trzyma
zamrożony. Poprawka nigdy by się nie wdrożyła sama — a to jest cały cel
mechanizmu. Stąd zabicie sesji z zewnątrz.

Co jest zamrożone, a co odświeża się samo:
[Samorestart pętli](../eksploatacja/aktualizacje.md#samorestart-petli).

### `docker image inspect` na brakującym tagu drukuje pustą linię

Zanim zawiedzie, wypisuje na **stdout** pusty wiersz. Naiwne
`$(docker image inspect … || echo none)` daje więc wpis dwuliniowy, który
psuje porównanie parami. Konieczne jest `| head -1` plus `${id:-none}`.

### Przejścia z/do `none` nie są zmianą wersji

Brak lokalnego **tagu** to nie jest nowszy obraz. Pomijanie takich przejść niczego
nie gubi i zapobiega wdrażaniu produkcji w kółko — pełne uzasadnienie
z przypadkiem produkcyjnym:
[Samo zniknięcie tagu](../eksploatacja/aktualizacje.md#automatyczna-aktualizacja-make-autoupdate).

**Loguj, który obraz się zmienił.** Bezimienne „Wykryto nowszy obraz Docker."
przy 18 obrazach było nie do zdiagnozowania.

## Restart hosta

### `restart: unless-stopped`, nie `always` {#restart-unless-stopped}

Z `restart: always` demon Dockera przy każdym swoim starcie (reboot, aktualizacja
pakietu docker z apt) podnosi **każdy** kontener, także zatrzymany celowo przez
`docker compose stop`. Robi to wszystko naraz, bez kolejności z `depends_on`, a
appserver, który wstanie przed Redisem, sypie błędami (GlitchTip BPP-5F, 2026-12-18:
reboot bpp.umlub.pl przy aktualizacji systemu). Do tego zatrzymanie na czas prac
serwisowych nie przeżywało rebootu.

`unless-stopped` różni się od `always` tylko tym jednym przypadkiem: kontener
zatrzymany ręcznie zostaje zatrzymany po restarcie demona. Wyjście procesu
(awaria, `kill 1` z Ofelii, restart przez autoheal) restartuje go tak samo.

Kolejność przy starcie i wyłączaniu hosta zapewniają jednostki systemd z
iplweb-hosts (rola `bpp`, `roles/bpp/tasks/systemd.yml`):

- `bpp-stop.service` przy wyłączaniu, przed zatrzymaniem Dockera, robi
  `docker compose stop` (najpierw zależne, Redis i PostgreSQL na końcu);
- `bpp-start.service` przy starcie robi `docker compose up -d --no-recreate --wait`
  z ponawianiem, chyba że leży znacznik prac serwisowych.

**Host bez tych jednostek** (spoza iplweb-hosts): po `make stop` i reboocie BPP
zostaje zatrzymany, podnieś go `make up-quick`. Zwykły reboot bez wcześniejszego
`make stop` podnosi kontenery jak dawniej (demon zatrzymuje je sam, to nie jest
zatrzymanie ręczne). Stare kontenery dostają nową politykę dopiero po
przetworzeniu (`make up` robi `--force-recreate`).

Pilnuje tego `test_restart_policy_unless_stopped` w `tests/test_makefile.sh`.

### Obraz BPP sam czeka na bazę i Redisa {#obraz-czeka-na-zaleznosci}

Jednostki systemd porządkują start tylko wtedy, gdy host wyłączono czysto.
Zostają trzy przypadki, w których demon Dockera podnosi kontenery sam, naraz
i bez `depends_on`:

- twardy pad hosta (zanik zasilania, panic) — `bpp-stop.service` się nie wykonał,
- restart samego demona bez wyłączania hosta (aktualizacja pakietu docker),
- host bez jednostek z iplweb-hosts.

Dlatego kolejność startu pilnuje też sam obraz BPP
([iplweb/bpp#1519](https://github.com/iplweb/bpp/pull/1519)). Entrypointy
`appserver`, `workerserver`, `celerybeat` i `denorm-queue` zaczynają od
`czekaj_na_zaleznosci.py`, który sprawdza (Redisa i bazę co sekundę, migracje co 5 s):

| Usługa | Czeka na |
|---|---|
| `appserver` | Redis, baza (przed migracjami) |
| `workerserver`, `denorm-queue` | Redis, baza, zastosowane migracje (`migrate --check`) |
| `celerybeat` | Redis |

Brak DNS (nazwa `dbserver`/`redis` nie rozwiązuje się, dopóki tamten kontener
nie wstanie), zamknięty port i „the database system is starting up” to dla
niego czekanie, nie błąd. Otwarty port nie wystarcza: baza jest gotowa po
udanym `SELECT 1`, Redis po `+PONG`.

**W logach** czekanie wygląda tak — jedna linia co 30 s, to nie jest awaria:

```
[czekaj] czekam (0 s): redis redis:6379: [Errno -2] Name or service not known
[czekaj] redis: gotowe po 6 s.
```

Zmienne (opcjonalne, w `$BPP_CONFIGS_DIR/.env`; trafiają do kontenerów przez
`env_file`, bez zmian w Compose):

| Zmienna | Domyślnie | Znaczenie |
|---|---|---|
| `BPP_CZEKAJ_TIMEOUT` | `0` | Limit czekania w sekundach; `0` = bez limitu. Po limicie kontener kończy się i restartuje go `restart: unless-stopped`. |
| `BPP_CZEKAJ_LOG_CO` | `30` | Co ile sekund powtarzać linię `[czekaj]` (samo sprawdzanie jest częstsze). |
| `BPP_CZEKAJ_WYLACZ` | — | `1` = nie czekaj wcale (zachowanie starych obrazów). |

Co z tego wynika dla wdrożenia:

- **`bpp-start.service` przestaje być warunkiem poprawnego startu** — na nowym
  obrazie stos wstaje poprawnie także bez niego. Zostaje przydatny: `up --wait`
  daje jeden werdykt „stos zdrowy” po starcie systemu i respektuje znacznik prac
  serwisowych.
- **`bpp-stop.service` jest nadal potrzebny.** Czekanie dotyczy startu; przy
  wyłączaniu demon zatrzymuje wszystko naraz i worker traci bazę w trakcie zadania.
- **`depends_on` w Compose zostaje.** Porządkuje `make up` i jest jedyną ochroną
  na starych obrazach, które nie czekają.
- `workerserver` czekający dłużej niż `start-period` swojego healthchecku
  (120 s) zostanie zrestartowany przez autoheal; czekanie zaczyna się wtedy od
  nowa. Jest to nieszkodliwe.

Stare obrazy (sprzed tej zmiany) ignorują zmienne `BPP_CZEKAJ_*` i zachowują
się jak dotąd.

## `make up`

### Najpierw stop konsumentów, potem `--force-recreate` {#kolejnosc-restartu}

**Objaw, który tu prowadzi:** po każdym wdrożeniu do Sentry/GlitchTip (i Rollbara)
wpada seria błędów, których w działającym systemie nie ma:
`OperationalError: could not translate host name "dbserver"`,
`Error -3 connecting to redis:6379`, kombu
`AttributeError: 'NoneType' object has no attribute 'hostname'` przy
`WorkerShutdown`.

**Przyczyna:** `docker compose up` odtwarza kontenery w
kolejności zależności — najpierw `dbserver` i `redis`, dopiero potem
ich konsumentów (dawniej na siłę przy każdym `make up`, od
[tej zmiany](#infra-bez-force-recreate) — przy zmianie obrazu lub konfiguracji). Stary `appserver` i workery Celery żyją więc dalej, kiedy baza
i Redis już zniknęły (nazwa hosta przestaje się rozwiązywać), i zgłaszają to,
co widzą. `depends_on` porządkuje start i `down`, ale **nie** chroni przed
odtworzeniem zależności pod działającym konsumentem. Odtworzone na zabawkowym
projekcie Compose (`docker events`): `stop db` → `stop app` → `start db` →
`start app` — między pierwszym a drugim krokiem `app` żyje bez bazy.

**Poprawka:** pierwszy krok recepty `up` to `scripts/stop-db-consumers.sh`,
który robi `docker compose stop -t ${BPP_DEPLOY_STOP_TIMEOUT:-30}` na
konsumentach. Lista jest **wyliczana**, nie wpisana na sztywno: działające
kontenery projektu, które przechodnio zależą (`depends_on`) od `dbserver`
albo `redis` — zależności czytane z labela
`com.docker.compose.depends_on`, który Compose nadaje kontenerom. Dziś wychodzi
`appserver`, `authserver`, `workerserver`, `denorm-queue`, `celerybeat`,
`flower`, `ofelia` (przez `appserver`) i `workerserver-status`, jeśli akurat
działa. Z listy wypadają usługi, których nie ma już w compose (sieroty, np.
kontener `pgbouncer` po jego usunięciu): Compose 5.8 zatrzymuje sierotę po nazwie
bez błędu, ale starsza wersja v2 mogłaby odpowiedzieć „no such service” i zgubić
zatrzymanie całej listy; sierotę i tak usuwa zaraz potem `up --remove-orphans`. **Nie** wychodzą: `webserver` (nginx ma pokazywać stronę serwisową),
monitoring, `backup-runner`, `rclone`, `html2docx`, `grobid`, `motyw-kompilator` — żaden nie
ma `depends_on` na bazę/Redisa.

Skrypt jest **fail-open**: brak kontenerów (świeża instalacja), błąd
`docker compose ps`/`inspect`/`stop` → komunikat i exit 0, `up` idzie dalej jak
dawniej. Kontrakt pilnuje `test_up_stops_consumers_first` w
`tests/test_makefile.sh` — wykonuje prawdziwą receptę `make up` na atrapie
dockera i sprawdza **kolejność wywołań** (sprawdzone: bez poprawki test gaśnie).

!!! danger "Anti-fixy — nie rób tego"
    - **Nie usuwaj kroku „bo `depends_on` wystarczy"** — nie wystarcza, patrz wyżej.
      Objaw powrotu: znów seria fałszywych błędów połączeń po każdym wdrożeniu.
    - **Nie zatrzymuj `webservera`** — w czasie przerwy nginx serwuje
      `maintenance.html` (odmowa połączenia → `error_page 502 =503`, z `Retry-After`). Bez niego użytkownik dostaje
      zerwane połączenie.
    - **Nie każ skryptowi wywracać deployu** przy błędzie — to optymalizacja
      zgłoszeń błędów, nie warunek wdrożenia.
    - **Nie hardkoduj listy usług** — nowy konsument (np. kolejny worker) dopisany
      w compose musi trafić na listę sam, przez `depends_on`.

**`denorm-queue` ma `stop_signal: SIGINT`.** Jego PID 1 to goły
`python manage.py denorm_queue` bez handlera SIGTERM, a PID 1 w kontenerze
ignoruje sygnały bez handlera — `docker stop` czekał cały timeout i kończył
SIGKILL-em. Ponieważ Compose zatrzymuje usługi w odwrotnej kolejności zależności,
blokowało to też `workerserver` i `appserver` za nim (zmierzone: 30 s przestoju
więcej). SIGINT Python obsługuje zawsze (`KeyboardInterrupt`): wyjście w < 1 s,
kod 0. **Nie usuwaj tego „bo domyślny sygnał wystarczy"** — nie wystarcza.

**Wpływ na przerwę — zmierzone na lokalnym stacku** (wtedy jeszcze z pgbouncerem:
`dbserver`, `redis`, `pgbouncer`, `appserver`, `authserver`, `workerserver`, `denorm-queue`,
`celerybeat`, `flower`, `ofelia`; obraz BPP 202611.1407):

| | Przed | Po |
|---|---|---|
| czas od początku do „wszystko zdrowe" | 46 s | 46 s (stop 5 s + up 41 s) |
| `appserver` niedostępny | ~26 s, ale bez bazy już od 1. sekundy | ~24 s |
| linie z błędami połączeń w logach | 11 (`could not translate host name "dbserver"`, `Error 111 connecting to redis:6379`, `denorm-queue` padł dwa razy) | **0** |

Czas zatrzymywania nie jest nowy — `--force-recreate` i tak zatrzymywał każdy
z tych kontenerów; teraz dzieje się to wcześniej. Różnica jest w tym, **co
widzi użytkownik**, gdy baza jest odtwarzana: dawniej `appserver` żył bez bazy
i odpowiadał błędami, teraz nginx pokazuje stronę serwisową. Najgorszy przypadek
wydłużenia: zajęty worker Celery, który wykorzystuje cały timeout
(`BPP_DEPLOY_STOP_TIMEOUT`, 30 s zamiast domyślnych 10 s Compose).

**Przerwa techniczna (`make run-with-warning`):** strona odliczania to 503
z Django, więc zatrzymany `appserver` jej nie serwuje — w tym oknie nginx pokazuje
statyczne `maintenance.html`. Nie jest to regresja: bez bazy (odtwarzanej i tak
przy każdym `make up`) Django też nie odczyta stanu odliczania, a heartbeat
(`docker compose exec appserver …`) nie działał już w trakcie recreate'u —
blokada trzyma się na podłodze `--at-least` zapisanej w bazie.

**`make up-quick` celowo bez tego kroku** — nie ma `--force-recreate`, więc
odtwarza tylko usługi, które się zmieniły; bezwarunkowy stop konsumentów
dokładałby przerwę na każdym wywołaniu. Zostaje ryzyko szczątkowe: gdy po `pull`
zmieni się obraz `redis`/`postgres`, `up-quick` odtworzy go pod działającą
aplikacją (te same fałszywe błędy, jednorazowo).

### `dbserver` i `redis` bez `--force-recreate` {#infra-bez-force-recreate}

`make up` odtwarza **na siłę** (`--force-recreate`) wszystko **poza** stanową
infrastrukturą. `dbserver` i `redis` idą osobnym
`docker compose up -d --wait` bez tej flagi — Compose odtwarza je sam, gdy coś
się w nich naprawdę zmieni. Zysk: baza nie jest restartowana przy każdym
wdrożeniu (zostaje ciepły cache `shared_buffers`, nie ma ~11 s czekania na
`dbserver` healthy), a `appserver` wstaje od razu po zatrzymaniu.

**Co Compose wykrywa sam** (sprawdzone na Compose 5.8 na zabawkowym projekcie —
„Running" = bez zmian, „Started/Recreated" = odtworzony):

| Zmiana | Wykryta bez `--force-recreate`? |
|---|---|
| nowy obraz pod tym samym tagiem (po `make pull` / build) | **tak** |
| treść pliku z `env_file` (`$BPP_CONFIGS_DIR/.env`) | **tak** |
| `environment`, `labels`, `command`, `deploy.resources`, `volumes` (lista) | **tak** — wchodzą do hasha konfiguracji |
| **treść** pliku bind-mountowanego | **nie** |
| nic się nie zmieniło, nie było `pull` | nie ma czego wykrywać — `--force-recreate` wystartowałby ten sam obraz |

**Kto czyta bind-mounty tylko przy starcie** — i dlatego reszta zostaje na
`--force-recreate`:

| Usługa | Pliki czytane przy starcie | Decyzja |
|---|---|---|
| `dbserver` | `dbserver/docker-entrypoint-autotune.sh`, `dbserver/autotune.sh` | bez force; suma plików w labelu |
| `redis` | brak (tylko `command` z env + wolumen `/data`) | bez force |
| `webserver`, `webserver-init` | `defaults/webserver/*`, skrypty `docker-entrypoint.d`, certy | **force** |
| `grafana`, `alloy`, `loki`, `netdata` | konfiguracje force-synced w `$BPP_CONFIGS_DIR` | **force** |
| `ofelia` | **labele innych kontenerów** (harmonogram czytany przy starcie) | **force** |
| `backup-runner`, `rclone` | `scripts/` (czytane przy każdym cyklu, nie przy starcie) | force (jak dotąd) |
| Django, workery | obraz + env | force (jak dotąd; i tak są zatrzymywane przed `up`) |

**Mechanizm sumy:** `scripts/infra-files-hash.sh --zapisz` (krok
`ensure-config-files`, czyli prerekwizyt `make up`) liczy `cksum` z plików
startowych `dbserver/` i zapisuje do `$BPP_CONFIGS_DIR/.env` jako `BPP_INFRA_FILES_HASH`.
`dbserver` ma label
`pl.iplweb.bpp.pliki-startowe: "${BPP_INFRA_FILES_HASH:-}"`, więc zmiana pliku po
`git pull` zmienia konfigurację usługi i Compose odtwarza kontener. Do `.env`,
a nie jako zmienna eksportowana z Makefile — inaczej gołe `docker compose up`
(bez make) widziałoby pusty label i restartowało bazę, a następny `make up` —
znowu. Fail-open: błąd liczenia = brak zapisu, `up` idzie dalej.

**`unexport BPP_INFRA_FILES_HASH` w `Makefile` jest konieczny.** Make wczytuje
i eksportuje cały `.env` przy starcie, czyli **przed** przeliczeniem sumy, a w Compose
środowisko wygrywa z `.env`. Bez `unexport` label dostawał starą sumę. Skrypty mimo to
wchodziły od razu, bo nowa suma trafia do kontenera także przez `env_file` i to ona
wymuszała odtworzenie. Label doganiał ją dopiero przy następnym `make up`, które
**restartowało bazę drugi raz, bez powodu**. Zmierzone na prawdziwym `dbserver`
(Compose 5.8, jedna zmiana skryptu, potem trzy razy `up`):

| `up` po zmianie skryptu | Bez `unexport` | Z `unexport` |
|---|---|---|
| 1. | odtworzony, nowe skrypty, label **stary** | odtworzony, nowe skrypty, label nowy |
| 2. (nic się nie zmieniło) | **odtworzony znowu** | bez zmian |
| 3. (nic się nie zmieniło) | bez zmian | bez zmian |

Pilnuje tego `test_db_budget` (razem z `BPP_BUDGET_*`, ten sam mechanizm).

**Zgodność wstecz:** pierwszy `make up` po aktualizacji dopisuje zmienną do `.env`,
co zmienia env `dbserver` → jednorazowe odtworzenie (zmierzone). To samo raz
po usunięciu pgbouncera (z sumy wypadł `pgbouncer/entrypoint.sh`).
Sam `unexport` bazy nie odtwarza, chyba że poprzedni `make up` zostawił w labelu
starą sumę: wtedy pierwszy `make up` wykonuje ten zaległy, drugi restart.
Później tylko przy realnej zmianie. Żadnej ręcznej edycji. Gdy
`docker compose config --services` zawiedzie, lista usług jest pusta i druga
komenda robi `up --force-recreate` **całego** stacka — czyli dawne zachowanie.

!!! danger "Anti-fixy — nie rób tego"
    - **Nie dodawaj bind-mountu czytanego przy starcie do `dbserver`
      bez dopisania go do `PLIKI` w `scripts/infra-files-hash.sh`.** Objaw:
      po `git pull && make up` kontener dalej działa na starej wersji skryptu,
      bez żadnego śladu w logach. Pilnuje tego `test_infra_files_hash` tylko dla
      plików, które zna.
    - **Nie przenoś na tę listę `webservera`, monitoringu ani `ofelii`** — czytają
      bind-mounty/labele tylko przy starcie; bez `--force-recreate` zmiany
      w `defaults/webserver/*` czy konfiguracjach force-synced nie dotarłyby do
      kontenera.
    - **Nie „upraszczaj" do jednego `up` bez `--force-recreate`** z tego samego
      powodu.
    - **Nie usuwaj stopu konsumentów, „bo baza już się nie restartuje"** —
      restartuje się przy każdej zmianie obrazu Postgresa/Redisa, konfiguracji
      albo plików startowych.

**Potrzebny ręczny restart bazy** (np. zawieszony proces): `docker compose restart
dbserver` albo `make refresh` (zatrzymuje i odtwarza cały stack).

**Pomiar (ten sam lokalny stack co wyżej, jeszcze z pgbouncerem; nic się nie zmieniło):**

| | `--force-recreate` całości | infrastruktura bez force |
|---|---|---|
| czas do „wszystko zdrowe" | 46 s | **28 s** |
| `appserver` niedostępny | ~24 s | **~12 s** |
| błędy połączeń w logach | 0 | 0 |

Zmiana pliku startowego (wtedy `pgbouncer/entrypoint.sh`) → komunikat
`pliki startowe … zmienione` i odtworzenie usług (47 s, 0 błędów).

## Umami za profilem {#umami-za-profilem}

`umami*` są włączone domyślnie, a mimo to mają `profiles: [statystyki]`.
`docker compose up --wait` kończy się błędem, gdy którakolwiek usługa jest niezdrowa,
więc bez profilu padnięty licznik zatrzymywałby `make up` przed sprzątaniem
i bramką. Stawia je `scripts/umami-up.sh` (zawsze kod 0), a
`post-deploy-check.sh` wypisuje dla nich tylko uwagę. `stop`, `rm` i `down` muszą
podawać `--profile statystyki`, inaczej Compose tych usług nie rusza.

## Testy

```bash
make test-deploy-with-warning   # sesja wdrożeniowa (mocki docker/make)
bash scripts/test-autoupdate.sh # pętla auto-update
make test-makefile              # asercje kontraktowe (statyczne)
```

Dwa pierwsze są **osobnymi krokami CI** i oba przechodzą przez ścieżkę
`make run` — regresja w jednym zwykle zapala się też w drugim.
