.PHONY: do-migrate stop-denorm-celery start-denorm-celery migrate \
       backup db-backup media-backup config-backup restore dbshell dbshell-psql ps-dbserver \
       dump-local-postgresql-and-copy-to-remote \
       restore-db-stop-servers restore-db-remove-db-rebuild-db-rm-backup \
       restore-remote-db-from-dump restore-remote-db-from-dump-dont-backup \
       upgrade-postgres test-upgrade-postgres \
       push-local-bpp-db-to-remote \
       migrate-collation-dump migrate-collation-fix migrate-collation-load

# Katalog backupow na hoscie. Nowa nazwa: DJANGO_BPP_HOST_BACKUP_DIR
# (stara: DJANGO_BPP_BACKUP_DIR - fallback dla deploymentow ktore jeszcze
# nie przeszly migracji przez init-configs).
ifndef DJANGO_BPP_HOST_BACKUP_DIR
  ifdef DJANGO_BPP_BACKUP_DIR
    DJANGO_BPP_HOST_BACKUP_DIR := $(DJANGO_BPP_BACKUP_DIR)
  endif
endif
DJANGO_BPP_HOST_BACKUP_DIR ?= $(abspath $(BPP_CONFIGS_DIR)/..)/backups

# Wyeksportuj do srodowiska, zeby docker compose widzial te zmienna podczas
# interpolacji w docker-compose.database*.yml (volume mount /backup).
# Dotyczy zarowno deploymentow ktore maja stara nazwe w .env i korzystaja
# z fallbacku powyzej, jak i deploymentow uzywajacych computed default.
export DJANGO_BPP_HOST_BACKUP_DIR

# Prefiks komend klienta Postgresa w kontenerze dbserver:
#   docker compose exec [-T] dbserver $(PG_HASLO_Z_KONTENERA) pg_dump ...
# Haslo czytane WEWNATRZ kontenera z DJANGO_BPP_DB_PASSWORD — oba warianty
# serwisu (lokalna baza i sentinel bazy zewnetrznej) maja service-level
# env_file z $(BPP_CONFIGS_DIR)/.env. NIGDY nie podawaj hasla jako wartosci `-e`:
# wartosc ląduje wtedy w argv `sh -c` i `docker compose` na hoscie, czyli
# kazdy lokalny uzytkownik widzi haslo w `ps` (test_db_password_not_in_argv).
# `$$` - make zamienia na `$`, a pojedyncze cudzyslowy chronia je przed
# powloka hosta, wiec rozwija je dopiero `sh` w kontenerze.
PG_HASLO_Z_KONTENERA = sh -c 'PGPASSWORD="$$DJANGO_BPP_DB_PASSWORD" exec "$$@"' sh

BACKUP_TIMESTAMP := $(shell date +%Y%m%d-%H%M%S)
BACKUP_DIRNAME := db-backup-$(BACKUP_TIMESTAMP)
BACKUP_TAR := $(BACKUP_DIRNAME).tar.gz
BACKUP_FULL_PATH := $(DJANGO_BPP_HOST_BACKUP_DIR)/$(BACKUP_TAR)

MEDIA_BACKUP_TAR := media-backup-$(BACKUP_TIMESTAMP).tar.gz
MEDIA_BACKUP_FULL_PATH := $(DJANGO_BPP_HOST_BACKUP_DIR)/$(MEDIA_BACKUP_TAR)

PARALLEL_JOBS ?= 4

do-migrate:
	docker compose exec appserver python src/manage.py migrate

stop-denorm-celery:
	docker compose stop denorm-queue workerserver celerybeat

start-denorm-celery:
	docker compose up -d --wait denorm-queue workerserver celerybeat

migrate: stop-denorm-celery do-migrate start-denorm-celery

backup: db-backup media-backup config-backup

# exec -T: target wolaja tez cron/autoupdate/test-upgrade (bez terminala).
db-backup:
	@mkdir -p $(DJANGO_BPP_HOST_BACKUP_DIR)
	@echo "Creating parallel database backup ($(PARALLEL_JOBS) jobs)..."
	@docker compose exec -T dbserver $(PG_HASLO_Z_KONTENERA) pg_dump \
		-Fd \
		-j $(PARALLEL_JOBS) \
		-h $(DJANGO_BPP_DB_HOST) \
		-p $(DJANGO_BPP_DB_PORT) \
		-U $(DJANGO_BPP_DB_USER) \
		$(DJANGO_BPP_DB_NAME) \
		-f /backup/$(BACKUP_DIRNAME)
	@echo "Archiving backup..."
	docker compose exec -T dbserver tar czf /backup/$(BACKUP_TAR) -C /backup $(BACKUP_DIRNAME)
	docker compose exec -T dbserver rm -rf /backup/$(BACKUP_DIRNAME)
	@echo "Backup saved to: $(BACKUP_FULL_PATH)"
	@echo "Restore: tar xzf $(BACKUP_TAR) && pg_restore -Fd -j $(PARALLEL_JOBS) -d $(DJANGO_BPP_DB_NAME) $(BACKUP_DIRNAME)"

media-backup:
	@mkdir -p $(DJANGO_BPP_HOST_BACKUP_DIR)
	@echo "Creating media files backup..."
	docker run --rm \
		-v $(COMPOSE_PROJECT_NAME)_media:/src:ro \
		-v $(DJANGO_BPP_HOST_BACKUP_DIR):/backup \
		--entrypoint tar $(BPP_HELPER_IMAGE) \
		czf /backup/$(MEDIA_BACKUP_TAR) -C /src .
	@echo "Media backup saved to: $(MEDIA_BACKUP_FULL_PATH)"
	@echo "Restore: tar xzf $(MEDIA_BACKUP_TAR) -C /mediaroot/"

# Archiwum katalogu konfiguracyjnego ($BPP_CONFIGS_DIR: .env z kluczem
# szyfrowania sekretow, rclone.conf, ssl/...) -> config-backup-<TS>.tar.gz
# (0600) obok zrzutow bazy, ten sam timestamp co db-/media-backup w `make
# backup`. Efemeryczny kontener (jak media-backup): dziala jako root,
# wiec czyta tez pliki root:root (letsencrypt/), i nie wymaga dzialajacego
# stacku. Ta sama logika co krok 2b nocnego cyklu: scripts/config-backup.sh.
# Odtworzenie: make restore-config FILE=... (Makefile, przed ifdef FIRST_RUN).
config-backup:
	@mkdir -p $(DJANGO_BPP_HOST_BACKUP_DIR)
	@echo "Creating configuration backup..."
	@docker run --rm \
		-v $(BPP_CONFIGS_DIR):/configs:ro \
		-v $(DJANGO_BPP_HOST_BACKUP_DIR):/backup \
		-v $(CURDIR)/scripts:/scripts:ro \
		--entrypoint sh $(BPP_HELPER_IMAGE) \
		/scripts/config-backup.sh $(BACKUP_TIMESTAMP)
	@echo "Restore: make restore-config FILE=$(DJANGO_BPP_HOST_BACKUP_DIR)/config-backup-$(BACKUP_TIMESTAMP).tar.gz"

# Restore z backupow zrobionych przez `make backup` (lub backup-cycle).
# Cala logika w scripts/restore.sh - target jest tylko thin wrapperem.
#
# Uzycie:
#   make restore                          # najnowsza para db+media, z safety-backup
#   make restore PICK=1                   # interaktywny wybor (pary ORAZ pliki .sql)
#   make restore TIMESTAMP=20260428-140218 # konkretna para
#   make restore DBFILE=/.../db.sql       # pojedynczy plik DB (auto-detekcja formatu)
#   make restore DBFILE=/.../db.dump DBFORMAT=custom  # wymus format
#   make restore DB_ONLY=1                # tylko baza (z pary)
#   make restore MEDIA_ONLY=1             # tylko media
#   make restore NO_SAFETY=1              # pomin safety-backup biezacego stanu
#   make restore YES=1                    # noninteractive (auto-yes na confirm)
RESTORE_FLAGS :=
ifdef TIMESTAMP
  RESTORE_FLAGS += --timestamp=$(TIMESTAMP)
endif
ifdef DBFILE
  RESTORE_FLAGS += --db-file=$(DBFILE)
endif
ifdef DBFORMAT
  RESTORE_FLAGS += --db-format=$(DBFORMAT)
endif
ifdef PICK
  RESTORE_FLAGS += --pick
endif
ifdef DB_ONLY
  RESTORE_FLAGS += --db-only
endif
ifdef MEDIA_ONLY
  RESTORE_FLAGS += --media-only
endif
ifdef NO_SAFETY
  RESTORE_FLAGS += --no-safety-backup
endif
ifdef YES
  RESTORE_FLAGS += --yes
endif

restore:
	@bash scripts/restore.sh $(RESTORE_FLAGS)

dbshell:
	docker compose exec appserver python src/manage.py dbshell

dbshell-psql:
	@docker compose exec dbserver $(PG_HASLO_Z_KONTENERA) \
		psql -h $(DJANGO_BPP_DB_HOST) -p $(DJANGO_BPP_DB_PORT) \
		     -U $(DJANGO_BPP_DB_USER) $(DJANGO_BPP_DB_NAME)

# Autotune dla ZEWNETRZNEJ bazy: gotowiec postgresql.conf + ALTER SYSTEM
# z parametrow serwera bazy, plus porownanie z biezacymi ustawieniami.
# Niczego nie zmienia. Wzory: dbserver/autotune.sh (to samo co baza w Dockerze).
#   make db-autotune-external RAM=16G CPU=8
.PHONY: db-autotune-external
db-autotune-external:
	@bash scripts/db-autotune-external.sh "$(or $(RAM),$(BPP_DB_RAM))" "$(or $(CPU),$(BPP_DB_CPUS))" "$(or $(DISK),$(BPP_DB_DISK))"

# Strojenie bazy w DOCKERZE liczone na hoscie: RAM/CPU z DBSERVER_MEM_LIMIT /
# DBSERVER_CPU_LIMIT + pomiar dysku (fio) -> $BPP_CONFIGS_DIR/postgresql/autotune.env
# (nadpisania: POSTGRESQL_CONF_* w .env).
# Bez zatrzymywania BPP; nowe ustawienia wchodza przy najblizszym make up / run.
# Klasa dysku inna niz "szybki" przy dzialajacej bazie: odmowa zapisu (FORCE=1 = przyjmij).
#   make db-autotune
#   make db-autotune DIR=/sciezka/na/dysku/z/danymi
.PHONY: db-autotune db-autotune-auto
db-autotune:
	@DIR="$(DIR)" FORCE="$(FORCE)" bash scripts/db-autotune.sh

# Krok `make up` (PRZED ensure-config-files — suma plikow startowych ma objac
# nowy autotune.env): pierwsze strojenie tylko przy zatrzymanym dbserverze
# i braku pliku; przy skonfigurowanym hoscie najwyzej ostrzezenie o zmianie
# limitow. Fail-open (exit 0). Logika: scripts/db-autotune.sh --auto.
db-autotune-auto:
	@bash scripts/db-autotune.sh --auto

ps-dbserver:
	@docker compose exec dbserver $(PG_HASLO_Z_KONTENERA) \
		psql -P pager=off -h $(DJANGO_BPP_DB_HOST) -p $(DJANGO_BPP_DB_PORT) \
		     -U $(DJANGO_BPP_DB_USER) template1 \
		     -c 'select pid as process_id, usename as username, datname as database_name, client_addr as client_address, application_name, backend_start, state, state_change, query from pg_stat_activity;'

dump-local-postgresql-and-copy-to-remote:
	pg_dump -Fp $(DJANGO_BPP_DB_NAME) | gzip > local.pgdump.gz
	docker compose cp local.pgdump.gz dbserver:/

restore-db-stop-servers:
	docker compose stop appserver workerserver denorm-queue celerybeat

restore-db-remove-db-rebuild-db-rm-backup:
	@if [ "$(YES)" != "1" ]; then \
		echo "!!! UWAGA: ta operacja BEZPOWROTNIE skasuje baze '$(DJANGO_BPP_DB_NAME)'"; \
		echo "    (dropdb --force) i odtworzy ja z /local.pgdump."; \
		echo "    Aby pominac to pytanie w skryptach/automatyzacji: make <target> YES=1"; \
		printf "    Wpisz 'yes' aby kontynuowac: "; \
		read ans; \
		[ "$$ans" = "yes" ] || { echo "Przerwano — baza nietknieta."; exit 1; }; \
	fi
	@docker compose exec dbserver $(PG_HASLO_Z_KONTENERA) \
		dropdb --force -h $(DJANGO_BPP_DB_HOST) -p $(DJANGO_BPP_DB_PORT) \
		       -U $(DJANGO_BPP_DB_USER) $(DJANGO_BPP_DB_NAME)
	@docker compose exec dbserver $(PG_HASLO_Z_KONTENERA) \
		createdb -h $(DJANGO_BPP_DB_HOST) -p $(DJANGO_BPP_DB_PORT) \
		         -U $(DJANGO_BPP_DB_USER) $(DJANGO_BPP_DB_NAME)
	docker compose exec dbserver gzip -d /local.pgdump.gz
	@docker compose exec dbserver $(PG_HASLO_Z_KONTENERA) \
		psql -h $(DJANGO_BPP_DB_HOST) -p $(DJANGO_BPP_DB_PORT) \
		     -U $(DJANGO_BPP_DB_USER) $(DJANGO_BPP_DB_NAME) -f /local.pgdump
	docker compose exec dbserver rm /local.pgdump

restore-remote-db-from-dump: db-backup restore-db-stop-servers restore-db-remove-db-rebuild-db-rm-backup up logs

restore-remote-db-from-dump-dont-backup: restore-db-stop-servers restore-db-remove-db-rebuild-db-rm-backup up logs

push-local-bpp-db-to-remote: dump-local-postgresql-and-copy-to-remote restore-remote-db-from-dump

# Major version upgrade Postgresa (np. 15 -> 18). Cala logika w skrypcie -
# Makefile target jest tylko thin wrapperem.
upgrade-postgres:
	@bash scripts/upgrade-postgres.sh

# Integration test dla upgrade-postgres.sh (16.13 -> 18.3 na izolowanej piaskownicy).
# Tworzy wlasny COMPOSE_PROJECT_NAME, BPP_CONFIGS_DIR i docker-compose.test.yml.
# Podmienia tymczasowo repo .env (cleanup trap przywraca). Oba iplweb/bpp_dbserver
# obrazy (psql-16.13 i psql-18.3) sa pullowane przez test + skrypt.
test-upgrade-postgres:
	@bash scripts/test-upgrade-postgres.sh

# Migracja kolacji libc pl_PL -> stockowy postgres. Trzy kroki (thin wrappery
# na scripts/pg-collation-migrate-{1-dump,2-fix,3-load}.sh). Pelny opis:
# docs/eksploatacja/migracja-collation-stock-pg.md.
#   make migrate-collation-dump  [STOP_APP=1] [YES=1]
#   make migrate-collation-fix   DUMPSQL=/.../db-backup-*.sql
#   make migrate-collation-load  SQL=/.../*-nocollation.sql [RECREATE=1] [YES=1]
COLLATION_DUMP_FLAGS :=
ifdef STOP_APP
  COLLATION_DUMP_FLAGS += --stop-app
endif
ifdef YES
  COLLATION_DUMP_FLAGS += --yes
endif

migrate-collation-dump:
	@bash scripts/pg-collation-migrate-1-dump.sh $(COLLATION_DUMP_FLAGS)

migrate-collation-fix:
	@if [ -z "$(DUMPSQL)" ]; then \
		echo "Uzycie: make migrate-collation-fix DUMPSQL=/.../db-backup-YYYYMMDD-HHMMSS.sql" >&2; \
		exit 1; \
	fi
	@bash scripts/pg-collation-migrate-2-fix.sh "$(DUMPSQL)"

COLLATION_LOAD_FLAGS :=
ifdef RECREATE
  COLLATION_LOAD_FLAGS += --recreate-volume
endif
ifdef YES
  COLLATION_LOAD_FLAGS += --yes
endif

migrate-collation-load:
	@if [ -z "$(SQL)" ]; then \
		echo "Uzycie: make migrate-collation-load SQL=/.../db-backup-...-nocollation.sql [RECREATE=1]" >&2; \
		exit 1; \
	fi
	@bash scripts/pg-collation-migrate-3-load.sh "$(SQL)" $(COLLATION_LOAD_FLAGS)
