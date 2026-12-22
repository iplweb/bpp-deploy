<a href="https://github.com/iplweb/bpp"><img src="https://github.com/iplweb/bpp/raw/dev/src/bpp/static/bpp/images/logo_bpp.png" align="right" width="120" alt="BPP Logo"></a>

# BPP Deploy

[![CI](https://github.com/iplweb/bpp-deploy/actions/workflows/ci.yml/badge.svg)](https://github.com/iplweb/bpp-deploy/actions/workflows/ci.yml)
![Version](https://img.shields.io/badge/version-2026.10.24-blue)

Konfiguracja wdrożeniowa systemu **[BPP (Bibliografia Publikacji Pracowników)](https://github.com/iplweb/bpp)** — orkiestracja Docker Compose z monitoringiem, backupami i automatyczną konfiguracją.

📖 **Pełna dokumentacja:** [iplweb.github.io/bpp-deploy](https://iplweb.github.io/bpp-deploy/)

<p align="center">
  <b>Wsparcie komercyjne zapewnia</b><br><br>
  <a href="https://bpp.iplweb.pl"><img src="https://www.iplweb.pl/images/ipl-logo-large.png" width="150" alt="IPL Web"></a>
</p>

---

To repozytorium zawiera **wyłącznie warstwę wdrożeniową** (Docker Compose, `Makefile`, skrypty, monitoring). Kod aplikacji Django żyje w osobnym repozytorium **[iplweb/bpp](https://github.com/iplweb/bpp)** i wewnątrz obrazów `iplweb/*`.

To README pokazuje **jak zainstalować i uruchomić system BPP**. Wszystkie pozostałe tematy — konfiguracja, monitoring, backupy, upgrade PostgreSQL, przenosiny serwera, rozwiązywanie problemów — opisuje [pełna dokumentacja](https://iplweb.github.io/bpp-deploy/).

## Wymagania sprzętowe

| Zasób | Minimum | Zalecane |
|-------|---------|----------|
| **RAM** | **12 GB** | **16 GB+** |
| **CPU** | 2 rdzenie | 4+ rdzeni |
| **Dysk** | **40 GB** + baza i backupy | **60 GB+**, SSD |

Na dysk składają się: system i obrazy Dockera (ok. 20 GB), 7 nocnych kopii bazy i mediów, archiwum obrazów do odtworzenia bez Docker Huba (ok. 1,5 GB — tworzone tylko, gdy po zapisie zostaje ≥ 10 GB wolnego i dysk jest zajęty najwyżej w 80%) oraz zapas na próbę aktualizacji `make test-upgrade` (2,5× rozmiar bazy). Szczegóły: [Archiwum obrazów](https://iplweb.github.io/bpp-deploy/eksploatacja/backup-i-rclone/#archiwum-obrazow).

Przy 12 GB cały stack się mieści, ale ciasno (baza danych na minimum). Dopiero od 16 GB nadwyżka RAM realnie zasila bazę, aplikację i workery. Podczas pierwszego uruchomienia `make configure-resources` dobiera limity RAM/CPU per usługa pod wykryty host i ostrzega, jeśli host ma poniżej 12 GB. Szczegóły modelu limitów: [Limity zasobów](https://iplweb.github.io/bpp-deploy/konfiguracja/limity-zasobow/).

## Jak zainstalować i uruchomić system BPP przy pomocy bpp-deploy

Wybierz swój system operacyjny. Po zakończeniu kroków właściwych dla Twojego systemu przejdź do **[wspólnych kroków konfiguracji](#wspólne-kroki-konfiguracji)**, identycznych dla wszystkich platform.

| System | Instrukcja |
|--------|------------|
| 🐧 **Linux** (Debian / Ubuntu / Fedora / Arch / openSUSE) | [→ przejdź do instrukcji dla Linuksa](#linux) |
| 🍎 **macOS** (Intel + Apple Silicon) | [→ przejdź do instrukcji dla macOS](#macos) |
| 🪟 **Windows** (10 / 11) | [→ przejdź do instrukcji dla Windows](#windows) |

### Linux

Otwórz **Terminal** (zazwyczaj skrót `Ctrl+Alt+T` lub znajdziesz go w menu aplikacji).

<details>
<summary><b>Debian / Ubuntu</b></summary>

```bash
sudo apt update
sudo apt install -y git make openssl
```

Zainstaluj Docker Engine — oficjalna instrukcja dla [Debian](https://docs.docker.com/engine/install/debian/) lub [Ubuntu](https://docs.docker.com/engine/install/ubuntu/) (zawiera Docker Compose).

> **Podpowiedź:** Możesz też zainstalować Docker poleceniem `make install-docker` po sklonowaniu repo (Debian/Ubuntu — używa `apt` i oficjalnego repozytorium Dockera).

</details>

<details>
<summary><b>Fedora</b></summary>

```bash
sudo dnf install -y git make openssl
```

Zainstaluj Docker Engine — [oficjalna instrukcja dla Fedory](https://docs.docker.com/engine/install/fedora/) (zawiera Docker Compose).

> **Podpowiedź:** Możesz też zainstalować Docker poleceniem `make install-docker` po sklonowaniu repo (używa `dnf` i oficjalnego repozytorium Dockera, włącza usługę `docker`).

</details>

<details>
<summary><b>Arch Linux</b></summary>

```bash
sudo pacman -Sy --noconfirm git make openssl
sudo pacman -Sy --noconfirm docker docker-compose
sudo systemctl enable --now docker
sudo usermod -aG docker $USER
```

Wyloguj się i zaloguj ponownie, aby uprawnienia do Dockera zaczęły działać.

</details>

<details>
<summary><b>openSUSE</b></summary>

```bash
sudo zypper install -y git make openssl
```

Zainstaluj Docker Engine i Docker Compose z pakietów openSUSE — Leap i Tumbleweed (Docker nie publikuje własnych):

```bash
sudo zypper install -y docker docker-compose docker-buildx
sudo systemctl enable --now docker
```

> **Podpowiedź:** To samo robi `make install-docker` po sklonowaniu repo.

> **SELinux:** przy aktywnym SELinuksie (domyślny w nowych instalacjach Leap 16 i Tumbleweed) pakiet Dockera z openSUSE może blokować kontenerom dostęp do katalogów z hosta — [co zrobić](https://iplweb.github.io/bpp-deploy/instalacja/linux/#opensuse-selinux).

</details>

Dodaj użytkownika do grupy `docker`, żeby `make` i `docker compose` działały **bez** `sudo`:

```bash
sudo usermod -aG docker $USER
```

**Wyloguj się i zaloguj ponownie**, aby zmiana zaczęła obowiązywać (lub `newgrp docker` w bieżącym terminalu). Sprawdź: `docker run --rm hello-world` powinno wykonać się bez `sudo`.

> **Uwaga bezpieczeństwa:** członkostwo w grupie `docker` jest równoważne uprawnieniom roota na hoście. Dodawaj do niej tylko zaufane konta administratorów.

Sklonuj repozytorium:

```bash
git clone https://github.com/iplweb/bpp-deploy.git
cd bpp-deploy
```

Więcej: [dokumentacja → Instalacja → Linux](https://iplweb.github.io/bpp-deploy/instalacja/linux/).

### macOS

Otwórz **Terminal** (Spotlight: `Cmd+Spacja`, wpisz „Terminal").

```bash
xcode-select --install      # git + make (potwierdź w oknie dialogowym)
```

Zainstaluj [Docker Desktop dla macOS](https://docs.docker.com/desktop/install/mac-install/) (wybierz **Apple Silicon** dla M1/M2/M3/M4 lub **Intel**), uruchom i poczekaj, aż ikona w pasku menu przestanie się animować.

Sklonuj repozytorium:

```bash
git clone https://github.com/iplweb/bpp-deploy.git
cd bpp-deploy
```

Więcej: [dokumentacja → Instalacja → macOS](https://iplweb.github.io/bpp-deploy/instalacja/macos/).

### Windows

**Najprościej: przez WSL2.** To wbudowany w Windows podsystem Linuksa. Aby uruchomić BPP na Windows, potrzebujesz zainstalować Docker Desktop, który i tak z niego korzysta.

**1. Włącz WSL2.** Kliknij prawym przyciskiem na przycisk Start, wybierz **Terminal (Administrator)** (na Windows 10: **Windows PowerShell (Administrator)**), wpisz `wsl --install` i zrestartuj komputer. Komenda włącza WSL2 i instaluje Ubuntu; jeśli WSL jest już włączony, po prostu to zgłosi. Wymagany jest Windows 11 albo Windows 10 w wersji 2004 (build 19041) lub nowszej, z włączoną wirtualizacją w BIOS/UEFI — dokładnie te same wymagania, co Docker Desktop.

**2. Zainstaluj Docker Desktop.** Otwórz **PowerShell** — naciśnij klawisz Windows, zacznij pisać **powershell** i kliknij aplikację **Windows PowerShell**:

<img src="docs/assets/powershell-icon.png" width="48" alt="Ikona Windows PowerShell">

```powershell
winget install -e --id Docker.DockerDesktop --source winget
```

Uruchom Docker Desktop i poczekaj, aż ikona wieloryba w zasobniku przestanie się animować. Następnie w **Settings → Resources → WSL Integration** włącz suwak przy dystrybucji **Ubuntu** — dzięki temu `docker` i `docker compose` zadziałają wprost w Ubuntu, korzystając z tego samego silnika.

**3. Otwórz Ubuntu.** Kliknij w pasek wyszukiwania obok przycisku Start (albo naciśnij klawisz Windows), wpisz **ubuntu** i kliknij aplikację:

<img src="docs/assets/ubuntu-icon.svg" width="48" alt="Ikona Ubuntu">

Przy pierwszym uruchomieniu Ubuntu poprosi o nazwę użytkownika i hasło — to konto wewnątrz Linuksa, niezależne od konta Windows.

**4. Zainstaluj narzędzia i sklonuj repozytorium.** Od tego momentu instalacja przebiega dokładnie tak, jak na Linuksie — bo to jest Linux:

```bash
sudo apt update && sudo apt install -y git make openssl
cd ~
git clone https://github.com/iplweb/bpp-deploy.git
cd bpp-deploy
```

> **Ważne:** trzymaj repozytorium w systemie plików Linuksa. Nie klonuj go do `/mnt/c/…`, czyli na dysk C:, pulpit ani do Dokumentów — na granicy systemów plików Windows i Linuksa kontenery działają bardzo wolno, a uprawnienia plików nie przenoszą się poprawnie. Do plików zajrzysz z Eksploratora: wpisz w Ubuntu `explorer.exe .` albo otwórz ścieżkę `\\wsl$\Ubuntu\home`.

<details>
<summary><b>Wolę zostać po stronie Windows</b> — instalacja przez Git Bash</summary>

Ta ścieżka **też wymaga WSL2** — Docker Desktop bez niego nie działa, więc krok 1 powyżej wykonaj również tutaj. Różnica polega na tym, że `make` uruchamiasz w Git Bashu po stronie Windows, a nie w Ubuntu.

Otwórz **PowerShell** (klawisz Windows → „powershell") i zainstaluj komplet narzędzi:

```powershell
winget install -e --id Git.Git --source winget
winget install -e --id Docker.DockerDesktop --source winget
winget install -e --id ezwinports.make --source winget
```

Dostajesz **Git Bash** z narzędziami Unix (`bash`, `sed`, `openssl`), **Docker Engine z Docker Compose** oraz **GNU Make 4.4**. `winget` jest wbudowany w Windows 11 i w Windows 10 od wersji 1809 (build 17763); sprawdź `winget --version`, a jeśli go brak — doinstaluj [Instalator aplikacji](https://apps.microsoft.com/detail/9nblggh4nns1) ze Sklepu Microsoft.

> **Podpowiedź:** Jeśli masz już Gita i `make`, a brakuje tylko Dockera — po sklonowaniu repo uruchom w Git Bash `make install-docker`. Zainstaluje Docker Desktop przez winget, a jeśli wingeta nie ma — odeśle do [Instalatora aplikacji](https://apps.microsoft.com/detail/9nblggh4nns1?hl=pl-PL&gl=PL) w Sklepie Microsoft.

Bez wingeta (Windows 10 starszy niż 1809, zablokowany Sklep): pobierz i zainstaluj ręcznie [Git for Windows](https://gitforwindows.org/) oraz [Docker Desktop for Windows](https://www.docker.com/products/docker-desktop/). GNU Make nie wymaga menedżera pakietów — to pojedynczy, samowystarczalny plik. Pobierz [make-4.4.1-without-guile-w32-bin.zip](https://downloads.sourceforge.net/project/ezwinports/make-4.4.1-without-guile-w32-bin.zip) (392 KB, projekt [ezwinports](https://sourceforge.net/projects/ezwinports/files/) — ten sam plik, który instaluje winget), rozpakuj i skopiuj `bin\make.exe` do `C:\Program Files\Git\usr\bin\` (Windows poprosi o potwierdzenie administratora). Ten katalog jest już w PATH Git Basha, a `make.exe` importuje wyłącznie systemowe biblioteki Windows, więc wystarczy ten jeden plik. Jeśli i tak masz już [Chocolatey](https://chocolatey.org/install) albo [Scoop](https://scoop.sh/) — wystarczy `choco install make` (PowerShell jako Administrator) lub `scoop install make`.

Uruchom **Docker Desktop** i poczekaj, aż ikona wieloryba w zasobniku przestanie się animować.

Otwórz **nowe** okno **Git Bash** — kliknij w pasek wyszukiwania obok przycisku Start (albo naciśnij klawisz Windows), wpisz **git bash** i kliknij aplikację, którą poznasz po kolorowym rombie:

<img src="docs/assets/git-bash-icon.png" width="48" alt="Ikona Git Bash">

Git Bash startuje w katalogu domowym użytkownika, więc sklonuj repozytorium na pulpit — dzięki temu katalog `bpp-deploy` będziesz mieć zawsze pod ręką:

```bash
cd Desktop
git clone https://github.com/iplweb/bpp-deploy.git
cd bpp-deploy
```

Na dysku katalog pulpitu nazywa się `Desktop` także w polskiej wersji Windows. Jeśli `cd Desktop` zgłosi brak katalogu, pulpit przejął OneDrive — wpisz wtedy `cd OneDrive/Desktop` albo `cd OneDrive/Pulpit`.

> **Ważne:** Od tego momentu wszystkie komendy `make` uruchamiaj w **Git Bash**, nie w CMD ani PowerShell. Musi to być okno otwarte **po** instalacji — dopiero nowo uruchomiony terminal widzi `make` dopisany do PATH przez winget.

</details>

Więcej: [dokumentacja → Instalacja → Windows](https://iplweb.github.io/bpp-deploy/instalacja/windows/).

## Wspólne kroki konfiguracji

Poniższe kroki wykonujesz po zakończeniu instrukcji właściwych dla Twojego systemu operacyjnego. Są identyczne dla Linux, macOS i Windows.

### 1. Pierwsze uruchomienie

```bash
make
```

Przy pierwszym uruchomieniu `make` zapyta o ścieżkę do **katalogu konfiguracyjnego** (musi znajdować się poza repozytorium — jego nazwa stanie się nazwą projektu Docker Compose; pod Windows możesz podać ścieżkę windowsową, np. `C:\dane\bpp`) i automatycznie: utworzy strukturę katalogów, skopiuje szablony z `defaults/`, wygeneruje losowe hasła i utworzy plik `.env`.

Zapyta też o tryb bazy danych: PostgreSQL w kontenerze (domyślnie) albo **zewnętrzny serwer** — ten trzeba przygotować przed `make` (rola, baza z kolacją ICU `pl-PL`, `pg_hba.conf`); opis krok po kroku: [Baza zewnętrzna](https://iplweb.github.io/bpp-deploy/konfiguracja/baza-zewnetrzna/).

### 2. Sprawdź i dostosuj konfigurację

Otwórz `.env` z katalogu konfiguracyjnego (ścieżka wyświetli się po pierwszym `make`, np. `/home/deploy/moja-instancja/.env`) i ustaw:

- `DJANGO_BPP_HOSTNAME` — nazwę hosta (np. `publikacje.uczelnia.pl`)
- `DJANGO_BPP_CSRF_EXTRA_ORIGINS` — dozwolone originy CSRF

Dodaj certyfikaty SSL:

```bash
# Opcja A: własne certyfikaty — skopiuj cert.pem i key.pem do podkatalogu ssl/
# Opcja B: samopodpisane (snakeoil) do testów:
make generate-snakeoil-certs
# Opcja C: Let's Encrypt (DNS musi wskazywać na serwer, port 80 osiągalny):
make ssl-letsencrypt-issue           # staging - test pipeline'u
make ssl-letsencrypt-issue PROD=1    # prawdziwy cert + flip mode na 'letsencrypt'
```

Szczegóły SSL, multi-host i limitów zasobów: [dokumentacja → Konfiguracja](https://iplweb.github.io/bpp-deploy/konfiguracja/architektura/).

### 3. Uruchom usługi

```bash
make run
```

### 4. Otwórz aplikację w przeglądarce

Główny serwis jest dostępny przez `webserver` (Nginx) na portach `80` i `443`. Otwórz aplikację pod adresem hosta zgodnym z `DJANGO_BPP_HOSTNAME` (lokalnie najprościej `DJANGO_BPP_HOSTNAME=localhost` → `https://localhost/`).

Przy pustej bazie aplikacja przekieruje do `/setup/` — kreatora, w którym tworzysz pierwsze konto administratora.

Narzędzia administracyjne i monitoring są dostępne przez Nginx (chronione uwierzytelnianiem): `https://<hostname>/grafana/`, `/netdata/`, `/flower/`, `/dozzle/`, `/umami/`.

## Dokumentacja

Pełna dokumentacja: **[iplweb.github.io/bpp-deploy](https://iplweb.github.io/bpp-deploy/)**

| Sekcja | Tematy |
|--------|--------|
| [Instalacja](https://iplweb.github.io/bpp-deploy/instalacja/) | Linux / macOS / Windows, pierwsze uruchomienie |
| [Konfiguracja](https://iplweb.github.io/bpp-deploy/konfiguracja/architektura/) | architektura, SSL, multi-host, limity zasobów, PostgreSQL, baza zewnętrzna |
| [Eksploatacja](https://iplweb.github.io/bpp-deploy/eksploatacja/komendy/) | komendy `make`, baza danych, backupy, przenosiny serwera, wydania |
| [Monitoring i logi](https://iplweb.github.io/bpp-deploy/monitoring/przeglad/) | Netdata, Loki, Grafana, alerty ntfy, wolne zapytania |
| [Architektura](https://iplweb.github.io/bpp-deploy/architektura/uslugi/) | usługi, przepływ danych, healthchecks, zadania Ofelii |
| [Rozwiązywanie problemów](https://iplweb.github.io/bpp-deploy/rozwiazywanie-problemow/) | najczęstsze problemy przy starcie |
| [Rozwój pakietu](https://iplweb.github.io/bpp-deploy/rozwoj/testy/) | testy, pre-commit, backwards compatibility |

Podgląd dokumentacji lokalnie:

```bash
pip install -r docs/requirements.txt
mkdocs serve   # http://127.0.0.1:8000
```

## Licencja

MIT
