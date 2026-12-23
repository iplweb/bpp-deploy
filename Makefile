# BPP Deploy - Makefile
# Wersja: patrz `make version`
#
# Przy pierwszym uruchomieniu `make` bez .env, zostaniesz poproszony o podanie
# ścieżki do katalogu konfiguracyjnego. Szczegóły w .env.sample.

# --- First-run detection ---
ifeq ($(wildcard .env),)
  FIRST_RUN := 1
else
  include .env
  ifeq ($(strip $(BPP_CONFIGS_DIR)),)
    FIRST_RUN := 1
  endif
endif

# --- Znacznik prac serwisowych (scripts/prace-serwisowe.sh) ---
#
# Plik .prace-serwisowe = BPP zatrzymany CELOWO (apt + reboot z iplweb-hosts, restart
# bazy zewnetrznej, prace admina). Dopoki lezy, make odmawia KAZDEGO celu spoza listy
# ponizej: domyslnie zabronione, bo cel, ktory podnosi kontenery, latwo przeoczyc
# (`compose run` podnosi zaleznosci, `make restart` robi `up -d`). Na liscie sa tylko
# cele, ktore niczego nie uruchamiaja: odczyt, logi, `exec` do DZIALAJACYCH
# kontenerow, kopie zapasowe, testy jednostkowe, sam znacznik i petla auto-update
# (ona sama pomija cykle przy znaczniku). test-upgrade* stawia kandydata - zabroniony.
# BPP_PRACE_SERWISOWE_OK=1 wymusza (swiadoma naprawa w trakcie prac); petla auto-update
# ustawia je sama dla cyklu, ktory sprawdzil znacznik pod lockiem.
# Testy: scripts/test-prace-serwisowe.sh.
PRACE_SERWISOWE_PLIK := $(or $(BPP_PRACE_SERWISOWE_FILE),$(dir $(abspath $(firstword $(MAKEFILE_LIST)))).prace-serwisowe)
PRACE_SERWISOWE_DOZWOLONE := help version prace-serwisowe-% \
	ps ps-dbserver logs logs-% health doctor config-check debug-show-current-settings \
	status-site-down-warning celery-inspect-% celery-stats \
	shell shell-% dbshell dbshell-psql \
	backup db-backup media-backup config-backup backup-cycle rclone-sync rclone-check \
	rclone-config images-save stop umami-panel \
	autoupdate screen-with-autoupdate setup-autoupdate-cron remove-autoupdate-cron \
	git-bez-klucza git-na-klucz test test-% ntfy-test
PRACE_SERWISOWE_ZABRONIONE_TESTY := test-upgrade test-upgrade-clean test-upgrade-postgres
ifneq ($(wildcard $(PRACE_SERWISOWE_PLIK)),)
ifneq ($(BPP_PRACE_SERWISOWE_OK),1)
_prace_odmowa := $(strip $(filter-out $(PRACE_SERWISOWE_DOZWOLONE),$(MAKECMDGOALS)) \
	$(filter $(PRACE_SERWISOWE_ZABRONIONE_TESTY),$(MAKECMDGOALS)))
ifneq ($(_prace_odmowa),)
$(error BPP: trwaja prace serwisowe ($(shell sed -n 's/^powod=//p' '$(PRACE_SERWISOWE_PLIK)'), $(shell sed -n 's/^kto=//p' '$(PRACE_SERWISOWE_PLIK)')) - `make $(_prace_odmowa)` moze podniesc kontenery, odmawiam. Stan: make prace-serwisowe-status. Po pracach: make prace-serwisowe-wylacz. Swiadomie mimo prac: BPP_PRACE_SERWISOWE_OK=1 make $(MAKECMDGOALS))
endif
endif
endif

# --- Testy: dzialaja w OBU trybach ---
#
# Definiowane PRZED `ifdef FIRST_RUN` swiadomie. Swiezo sklonowane repo nie ma
# repo-lokalnego .env, a wtedy Makefile definiuje wylacznie `setup` — czyli
# `make test` nie istnialoby dokladnie tam, gdzie jest najbardziej potrzebny:
# na maszynie deweloperskiej, przed pushem.
#
# Skrypty wolane BEZPOSREDNIO, a nie przez `$(MAKE) test-waf`: tamte targety
# siedza w mk/misc.mk, includowanym dopiero w galezi normalnej.
#
# Zaden z nich nie potrzebuje .env ani dzialajacej instalacji BPP — tylko
# dockera. Kolejnosc od najtanszego: alloy ~30 s, Makefile ~3 min (stawia
# nginksa), WAF ~3 min (stawia webserver + atrape backendu).
#
# CI (.github/workflows/ci.yml) wola te same trzy skrypty w OSOBNYCH jobach,
# dla rownoleglosci i czytelnych nazw. Ten target jest dla petli lokalnej.
# Dokladajac tu czwarty skrypt, dopisz go takze do CI — inaczej rozjada sie
# ciche pokrycie: lokalnie zielone, na PR-ze nieuruchamiane.
.PHONY: test
test:
	@bash scripts/test-config-path.sh
	@bash scripts/test-prace-serwisowe.sh
	@bash scripts/test-grafana-datasources.sh
	@bash scripts/test-ssl-chain.sh
	@bash scripts/test-rclone.sh
	@bash scripts/test-images.sh
	@bash scripts/test-restore-server.sh
	@./scripts/test-alloy.sh
	@bash tests/test_makefile.sh
	@./scripts/test-nginx-limits.sh
	@./scripts/test-waf.sh

# --- Odtworzenie konfiguracji: dziala w OBU trybach ---
#
# Definiowany PRZED `ifdef FIRST_RUN` z tego samego powodu co `test`: na
# swiezym hoscie (odtwarzanie po awarii) nie ma repo-lokalnego .env, wiec
# istnieje tylko `setup` -> init-configs, ktory wygenerowalby NOWE sekrety,
# w tym nowy DJANGO_BPP_FIELD_ENCRYPTION_KEY (zaszyfrowane sekrety w bazie
# stalyby sie nieczytelne). Na swiezym hoscie podaj BPP_CONFIGS_DIR=...
# Logika w scripts/restore-config.sh. Patrz docs/eksploatacja/backup-i-rclone.md.
.PHONY: restore-config
restore-config:
	@FILE="$(FILE)" ONLY_ENV="$(ONLY_ENV)" BPP_CONFIGS_DIR="$(BPP_CONFIGS_DIR)" \
		bash scripts/restore-config.sh

# --- Odtworzenie CALEGO serwera z kopii zdalnej: dziala w OBU trybach ---
#
# Czysta maszyna: Docker + repo, BEZ `make` (FIRST_RUN -> setup -> init-configs
# wygenerowalby NOWY klucz szyfrowania - dlatego przed `ifdef FIRST_RUN`).
# Skrypt sam odtwarza konfiguracje PRZED jakimkolwiek wywolaniem make.
#   make restore-server                       # najnowszy komplet db+media+config
#   make restore-server DATA=20261124         # konkretna noc
#   make restore-server RCLONE_CONF=~/rclone.conf BPP_CONFIGS_DIR=/home/bpp/uczelnia
# Proba na dzialajacym serwerze (shadow stack): make proba-odtworzenia.
.PHONY: restore-server
restore-server:
	@DATA="$(DATA)" RCLONE_CONF="$(RCLONE_CONF)" REMOTE="$(REMOTE)" CRYPT_REMOTE="$(CRYPT_REMOTE)" \
		OBRAZY="$(OBRAZY)" STAGE_DIR="$(STAGE_DIR)" BPP_CONFIGS_DIR="$(BPP_CONFIGS_DIR)" \
		bash scripts/restore-server.sh

# --- Wczytanie archiwum obrazow: dziala w OBU trybach ---
#
# Swiezy host po awarii, Docker Hub niedostepny: obrazy z zestawu
# scripts/images-archive.sh (make images-save / nocny cykl). Przed `ifdef
# FIRST_RUN` z tego samego powodu co restore-config - na hoscie bez .env
# istnieje tylko `setup`. Logika i weryfikacja w scripts/images-load.sh.
.PHONY: images-load
images-load:
	@FILE="$(FILE)" bash scripts/images-load.sh

ifdef FIRST_RUN

.DEFAULT_GOAL := setup

.PHONY: setup

setup:
	@if ! command -v docker >/dev/null 2>&1; then \
	  echo ""; \
	  echo "=== Docker nie jest zainstalowany ==="; \
	  echo ""; \
	  echo "Docker jest wymagany do dzialania BPP Deploy."; \
	  echo "Zainstaluj go poleceniem:"; \
	  echo ""; \
	  echo "    make install-docker"; \
	  echo ""; \
	  exit 1; \
	fi
	@if ! docker compose version >/dev/null 2>&1; then \
	  echo ""; \
	  echo "=== Docker Compose nie jest zainstalowany ==="; \
	  echo ""; \
	  echo "Docker Compose (plugin) jest wymagany do dzialania BPP Deploy."; \
	  echo "Zainstaluj go poleceniem:"; \
	  echo ""; \
	  echo "    make install-docker"; \
	  echo ""; \
	  exit 1; \
	fi
	@echo ""
	@echo "=== BPP Deploy - pierwsze uruchomienie ==="
	$(MAKE) init-configs
	$(MAKE) generate-grafana-datasources
	$(MAKE) configure-resources

else
# === Normal operation (BPP_CONFIGS_DIR is set) ===

-include $(BPP_CONFIGS_DIR)/.env
ifneq ($(wildcard $(BPP_CONFIGS_DIR)/.env),)
  export $(shell sed 's/=.*//' $(BPP_CONFIGS_DIR)/.env)
endif
export BPP_CONFIGS_DIR

# Budzet polaczen liczy sie W TRAKCIE `make up` (scripts/db-budget.sh --zapisz),
# a `export` wyzej wzial wartosci sprzed przeliczenia. Srodowisko wygrywa w
# Compose z .env, wiec kontenery dostawalyby stary budzet az do nastepnego `up`.
# Tak samo suma plikow startowych bazy (scripts/infra-files-hash.sh --zapisz):
# stara w labelu dbservera = drugi, zbedny restart bazy przy nastepnym `up`.
unexport BPP_BUDGET_NGINX_CONN BPP_BUDGET_GUNICORN_LIMIT BPP_INFRA_FILES_HASH

# Obraz dla jednorazowych `docker run --rm` (tar/cp na wolumenach): ten sam,
# na ktorym chodzi backup-runner. Dzialajacy kontener trzyma go przed
# `docker system prune -af` z konca `make up` - `alpine` znikal po kazdym
# deployu i backup/restore sciagaly go od nowa z Docker Huba. Default musi
# byc zgodny z docker-compose.backup.yml (pilnuje test_helper_image).
BPP_HELPER_IMAGE := $(if $(strip $(BPP_ORCHESTRATOR_IMAGE)),$(strip $(BPP_ORCHESTRATOR_IMAGE)),docker:28-cli@sha256:625d9431a9f54c5a2bc90f24f0e1c3d55b1349fd857dd85035f98c2c9acbdd4d)
export BPP_HELPER_IMAGE

.DEFAULT_GOAL := help

include mk/deployment.mk
include mk/database.mk
include mk/shell.mk
include mk/logs.mk
include mk/celery.mk
include mk/configs.mk
include mk/docker.mk
include mk/django.mk
include mk/doctor.mk
include mk/rclone.mk
include mk/ssl.mk
include mk/misc.mk
include mk/version.mk

BPP_VERSION := $(shell git describe --tags --abbrev=0 2>/dev/null || echo "brak")

help:
	@echo ""
	@echo "BPP Docker Deployment $(BPP_VERSION)"
	@echo ""
	@echo "  =================================================="
	@echo "  Katalog konfiguracyjny: $(BPP_CONFIGS_DIR)"
	@echo "  =================================================="
	@echo ""
	@echo "  Deployment:"
	@echo "    run                  - Full deployment (pull, build, configs, up)"
	@echo "    up                   - Start all services (force recreate)"
	@echo "    up-quick             - Quick start without recreation"
	@echo "    stop                 - Stop all services"
	@echo "    pull                 - Pull latest Docker images"
	@echo "    refresh              - Full refresh (prune, pull, recreate)"
	@echo "    restart-appserver    - Restart application server only"
	@echo "    wait                 - Wait for Docker build, then pull and restart"
	@echo "    umami-panel          - Statystyki odwiedzin (Umami): stan + adres panelu"
	@echo "    test-upgrade         - Proba generalna: migracje + start kandydata na kopii bazy (TAG=...)"
	@echo "    test-upgrade-clean   - Sprzatniecie shadow stacka po nieudanym test-upgrade"
	@echo ""
	@echo "  Przerwa techniczna (ostrzezenie dla uzytkownikow):"
	@echo "    run-with-warning         - Deploy z uprzedzeniem: pull -> baner N min -> run -> odblokowanie"
	@echo "                               Parametry: MINUTES=5 SERVICE=10 MESSAGE='...' SITE_IDS='1 2'"
	@echo "    enable-site-down-warning - Sam baner (bez deployu)"
	@echo "    disable-site-down-warning - Zdejmij baner/blokade (odblokuj strone)"
	@echo "    extend-site-down-warning - Przesun deklarowany powrot: MINUTES=+10 albo MINUTES=-5"
	@echo "    status-site-down-warning - Stan przerwy (JSON=1 dla danych maszynowych)"
	@echo ""
	@echo "  Auto-aktualizacja:"
	@echo "    autoupdate             - Petla: nowy obraz/commit -> make run (pierwszy plan)"
	@echo "    screen-with-autoupdate - Start petli w tle, w sesji screen"
	@echo "    setup-autoupdate-cron  - Wpis cron pilnujacy petli (przezywa reboot i crash)"
	@echo "    remove-autoupdate-cron - Usun wpis cron auto-aktualizacji"
	@echo "    test-autoupdate        - Unit-testy scripts/autoupdate.sh"
	@echo "    test-prace-serwisowe   - Unit-testy znacznika prac serwisowych"
	@echo "    test-autoupdate-cron   - Unit-testy scripts/setup-autoupdate-cron.sh"
	@echo "    git-bez-klucza         - origin po HTTPS: git fetch bez agenta/klucza SSH (push nadal SSH)"
	@echo "    git-na-klucz           - origin z powrotem po SSH (pobieranie i push)"
	@echo "    test-git-remote        - Unit-testy scripts/git-remote.sh"
	@echo ""
	@echo "  Database:"
	@echo "    migrate              - Run Django migrations (stops workers safely)"
	@echo "    backup               - Run db-backup + media-backup"
	@echo "    backup-cycle         - Full cycle: backup + rclone sync + Rollbar notify"
	@echo "    db-backup            - Create parallel database backup (tar.gz)"
	@echo "    media-backup         - Create media files backup (tar.gz)"
	@echo "    images-save          - Archiwum obrazow Dockera + git bundle (FORCE=1, MONITORING=1)"
	@echo "    images-load          - Wczytaj archiwum obrazow i sprawdz z manifestem (FILE=...)"
	@echo "    restore-server       - CZYSTA maszyna: caly serwer z kopii zdalnej (DATA=YYYYMMDD, RCLONE_CONF=...)"
	@echo "    proba-odtworzenia    - Proba odtworzenia z kopii zdalnej w shadow stacku (produkcja nietknieta)"
	@echo "    restore              - Restore db+media from tar.gz pair (newest by default)"
	@echo "                           Flags: PICK=1 TIMESTAMP=... DB_ONLY=1 MEDIA_ONLY=1 NO_SAFETY=1 YES=1"
	@echo "    db-autotune          - Strojenie PostgreSQL z limitow bazy + pomiar dysku (fio) -> postgresql/autotune.env (stack zatrzymany)"
	@echo "    dbshell              - Django database shell"
	@echo "    dbshell-psql         - Direct PostgreSQL shell"
	@echo ""
	@echo "  Shell access:"
	@echo "    shell                - Bash in application container"
	@echo "    shell-python         - Django Python shell"
	@echo "    shell-plus           - Django shell_plus (enhanced)"
	@echo "    shell-dbserver       - Bash in database container"
	@echo "    netdata-shell        - Bash in netdata container"
	@echo "    createsuperuser      - Create Django admin user"
	@echo "    changepassword       - Change admin password"
	@echo ""
	@echo "  Logs & monitoring:"
	@echo "    logs                 - View all service logs"
	@echo "    logs-appserver       - View application server logs"
	@echo "    logs-celery          - View Celery worker logs"
	@echo "    logs-dbserver        - View database logs"
	@echo "    logs-denorm          - View denorm-queue logs"
	@echo "    logs-netdata         - Tail netdata logs"
	@echo "    ps                   - Show running containers"
	@echo "    request-stats        - Peak req/s per IP (admin/api/reszta) z access logow nginx"
	@echo "    rate-limit-stats     - Ktory limit nginx daje 429 (strefa, IP, vhost, sciezki, godziny)"
	@echo "    db-connection-stats  - Kto trzyma polaczenia z PostgreSQL (per kontener, limit)"
	@echo "    health               - Quick health check of all services"
	@echo "    check-quic           - Verify HTTP/3 (QUIC) UDP port availability"
	@echo "    (powiadomienia ntfy/mail/rollbar: patrz sekcja Diagnostyka)"
	@echo ""
	@echo "  Celery/Background tasks:"
	@echo "    celery-stats         - View active tasks and queues"
	@echo "    celery-status        - Check Celery worker status"
	@echo "    denorm-rebuild       - Rebuild denormalization tables"
	@echo "    denorm-purge-queues  - Clear denormalization queue"
	@echo ""
	@echo "  Configuration:"
	@echo "    update-configs       - Regenerate templated configs (datasources.yaml)"
	@echo "    update-ssl-certs     - Reload nginx to pick up new SSL certs"
	@echo "    init-configs         - Re-initialize config directory structure"
	@echo "    configure-resources  - Tune Docker memory/CPU limits for this host"
	@echo "    configure-rate-limits - Interaktywnie: limity ruchu nginx (globalne + spowalnianie per IP)"
	@echo "    configure            - Interaktywnie: zmienne operatora (admin, SSL, powiadomienia, backup, Freshdesk...)"
	@echo "    config-check         - Sprawdz poprawnosc zmiennych operatora w .env"
	@echo "    create-monitoring-user - Create read-only bpp_monitor PG role (Grafana/Netdata)"
	@echo "    grant-pg-monitor     - (deprecated alias) -> create-monitoring-user"
	@echo "    pg-monitoring-setup  - slow-query log + pg_stat_statements + bpp_monitor"
	@echo "    generate-snakeoil-certs - Generate self-signed SSL certificates"
	@echo "    ssl-letsencrypt-issue   - Issue Let's Encrypt cert (staging; PROD=1 for real cert)"
	@echo "    ssl-letsencrypt-renew   - Renew Let's Encrypt certs (idempotent, daily Ofelia auto)"
	@echo "    test-letsencrypt        - Unit-tests dla scripts/letsencrypt.sh (mocked docker, no network)"
	@echo "    ssl-napraw-lancuch      - Doklej brakujacy cert posredni (AIA) do recznych certow + reload nginx"
	@echo "    ssl-sprawdz-lancuch     - Tylko raport: ktore reczne certy maja niekompletny lancuch"
	@echo "    test-ssl-chain          - Testy ssl-fix-chain.sh (atrapa PKI, no network)"
	@echo "    validate-env-quotes  - Sprawdz czy .env nie zawiera wartosci w cudzyslowach"
	@echo "    fix-env-quotes       - Auto-strip cudzyslowy z .env (z backupem .bak.<ts>)"
	@echo "    zaspawaj-wersje      - Przypnij DOCKER_VERSION do wersji dzialajacego appservera (lub TAG=...)"
	@echo "    test-docker-versions - Unit-testy logiki wersji obrazow (mock curl/docker, no network)"
	@echo "    test-config-path     - Unit-testy sciezki katalogu konfiguracyjnego (Windows C:\\..., no network)"
	@echo "    test-grafana-datasources - Render datasources.yaml bez gettexta (no network)"
	@echo "    test-rclone          - Uklad zdalnego backupu + retencja: copy-nie-sync (no network)"
	@echo "    test-images          - Archiwum obrazow: images-save/images-load (mock docker, no network)"
	@echo "    test-restore-server  - Odtworzenie serwera: wybor kompletu, kolejnosc, crypt, proba (mocki)"
	@echo "    test-winget-ids      - Czy ID pakietow winget z instrukcji Windows nadal istnieja (siec)"
	@echo ""
	@echo "  Host management:"
	@echo "    base-host-update-upgrade - Update system packages"
	@echo "    base-host-reboot    - Reboot host"
	@echo "    install-docker       - Install Docker on this host (Debian, Ubuntu, Fedora, openSUSE, Windows)"
	@echo ""
	@echo "  Docker maintenance:"
	@echo "    docker-clean         - Clean unused Docker resources"
	@echo "    prune-orphan-volumes - Remove orphan volumes"
	@echo "    open-docker-volume   - Open Docker volume in shell"
	@echo "    rmrf                 - Remove all containers (dangerous!)"
	@echo ""
	@echo "  Django utilities:"
	@echo "    invalidate           - Invalidate Django cache"
	@echo ""
	@echo "  Diagnostyka (deploy NIE testuje juz nic automatycznie):"
	@echo "    doctor               - Interaktywne menu: mail/ntfy/rollbar/health/backup"
	@echo "    test-email           - Test email configuration"
	@echo "    test-rollbar         - Test Rollbar configuration"
	@echo "    test-sentry          - Test GlitchTip/Sentry (SENTRY_DSN)"
	@echo "    test-ntfy            - Test ntfy push notification"
	@echo "    ntfy-test            - Deprecated alias for test-ntfy"
	@echo ""
	@echo "  Testy (nie wymagaja .env ani dzialajacej instalacji — tylko dockera):"
	@echo "    test                 - Wszystkie trzy zestawy, od najtanszego (~6-8 min)"
	@echo "    test-alloy           - Sam pipeline logow Alloy: detected_level + modsec_* (~30 s)"
	@echo "    test-nginx-limits    - Globalny limit ruchu do appservera na zywym nginksie (~30 s)"
	@echo "    test-waf             - Sam WAF: ModSecurity + OWASP CRS na realnych payloadach (~3 min)"
	@echo ""
	@echo "  Versioning:"
	@echo "    version              - Show current version (from git tags)"
	@echo "    release              - Tag current commit with CalVer date"
	@echo ""

endif

# These targets are available in both first-run and normal modes
include mk/init.mk
include mk/remote.mk
include mk/monitoring.mk
