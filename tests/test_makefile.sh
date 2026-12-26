#!/usr/bin/env bash
#
# Testy Makefile — weryfikacja first-run i normal operation paths.
# Uruchomienie: ./tests/test_makefile.sh
#
# Testy działają na tymczasowych katalogach i nie modyfikują repozytorium.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PASS=0
FAIL=0
SKIP=0
ERRORS=""

green()  { printf "\033[32m%s\033[0m\n" "$*"; }
red()    { printf "\033[31m%s\033[0m\n" "$*"; }
yellow() { printf "\033[33m%s\033[0m\n" "$*"; }
cyan()   { printf "\033[36m%s\033[0m\n" "$*"; }

pass() { green "  PASS: $1"; PASS=$((PASS + 1)); }
fail() { red "  FAIL: $1"; FAIL=$((FAIL + 1)); ERRORS="${ERRORS}\n  - ${1}"; }
skip() { cyan "  SKIP: $1"; SKIP=$((SKIP + 1)); }

# Pod BPP_REQUIRE_DOCKER=1 (ustawiane przez linuksowy job CI, ktory MA dockera)
# brak wymaganego srodowiska to FAIL, nie SKIP — inaczej joby bez dockera
# (macOS/Windows runnery) raportuja zielono praktycznie nic nie asertujac, a
# regresja w renderowaniu nginx/ACME przechodzi niezauwazona.
skip_or_fail() {
    if [ "${BPP_REQUIRE_DOCKER:-0}" = "1" ]; then
        fail "$1 [BPP_REQUIRE_DOCKER=1: wymagane srodowisko niedostepne]"
    else
        skip "$1"
    fi
}

assert_file_exists()    { if [ -f "$2" ]; then pass "$1"; else fail "$1 ($2 not found)"; fi; }
assert_file_not_exists() { if [ ! -e "$2" ]; then pass "$1"; else fail "$1 ($2 exists)"; fi; }
assert_dir_exists()     { if [ -d "$2" ]; then pass "$1"; else fail "$1 ($2 not found)"; fi; }
assert_file_contains()  { if grep -q "$2" "$3" 2>/dev/null; then pass "$1"; else fail "$1 (missing '$2')"; fi; }
assert_file_not_contains() { if ! grep -q "$2" "$3" 2>/dev/null; then pass "$1"; else fail "$1 (found '$2')"; fi; }
assert_file_not_empty() { if [ -s "$2" ]; then pass "$1"; else fail "$1 ($2 is empty)"; fi; }

# rm -rf z fallbackiem na sudo. Potrzebne po testach uzywajacych docker run,
# ktore zostawiaja pliki nalezace do root (default user w kontenerze) — na
# Linuxie (GHA Ubuntu) host user != root, wiec plain rm dostaje EACCES.
# macOS Docker Desktop user-mapuje volumes wiec rm dziala bez sudo. GHA ma
# passwordless sudo. Lokalnie bez sudo — sudo wisi/faila, fallback na rm
# pokaze oryginalny blad permission denied (degradacja akceptowalna,
# user widzi dlaczego cleanup nie zadzialal).
rm_rf_root() {
    sudo -n rm -rf "$@" 2>/dev/null || rm -rf "$@"
}

setup_temp() {
    WORK_DIR=$(mktemp -d)
    REPO_COPY="$WORK_DIR/bpp-deploy"
    # -L dereferencuje symlinki (np. AGENTS.md -> CLAUDE.md) — na Windows Git
    # Bash bez Developer Mode tworzenie symlinkow zawodzi.
    cp -rL "$REPO_DIR" "$REPO_COPY"
    rm -f "$REPO_COPY/.env"
    CONFIG_DIR="$WORK_DIR/test-instance"
}

cleanup_temp() { rm -rf "$WORK_DIR"; }

# ============================================================
# TEST 1: setup (first-run) tworzy .env i uruchamia init-configs
# ============================================================

test_first_run_setup() {
    yellow "=== Test 1: First-run setup tworzy .env i konfigurację ==="

    if ! command -v docker >/dev/null 2>&1; then
        skip_or_fail "docker niedostepny — pomijam setup-path (wymaga 'docker' i 'docker compose')"
        return
    fi

    setup_temp

    # Uruchom setup z podaną ścieżką przez stdin
    echo "$CONFIG_DIR" | make -C "$REPO_COPY" >/dev/null 2>&1 || true

    assert_file_exists "Repo .env created" "$REPO_COPY/.env"
    assert_file_contains "Repo .env has BPP_CONFIGS_DIR" "BPP_CONFIGS_DIR=" "$REPO_COPY/.env"
    assert_dir_exists "Config dir created" "$CONFIG_DIR"
    assert_file_exists "Config .env generated" "$CONFIG_DIR/.env"
    cleanup_temp
}

# ============================================================
# TEST 2: setup z pustym BPP_CONFIGS_DIR w .env
# ============================================================

test_first_run_empty_env() {
    yellow "=== Test 2: Pusty BPP_CONFIGS_DIR triggers setup ==="

    if ! command -v docker >/dev/null 2>&1; then
        skip_or_fail "docker niedostepny — pomijam setup-path (wymaga 'docker' i 'docker compose')"
        return
    fi

    setup_temp
    echo "BPP_CONFIGS_DIR=" > "$REPO_COPY/.env"

    echo "$CONFIG_DIR" | make -C "$REPO_COPY" >/dev/null 2>&1 || true

    # Powinien nadpisać .env z nową ścieżką
    assert_file_contains ".env updated" "BPP_CONFIGS_DIR=$CONFIG_DIR" "$REPO_COPY/.env"
    assert_dir_exists "Config dir created" "$CONFIG_DIR"

    cleanup_temp
}

# ============================================================
# TEST 3: init-configs tworzy strukturę katalogów
# ============================================================

test_init_configs_creates_structure() {
    yellow "=== Test 3: init-configs tworzy strukturę katalogów ==="

    setup_temp
    mkdir -p "$CONFIG_DIR"

    make -C "$REPO_COPY" init-configs BPP_CONFIGS_DIR="$CONFIG_DIR" >/dev/null 2>&1

    assert_dir_exists "ssl" "$CONFIG_DIR/ssl"
    assert_dir_exists "rclone" "$CONFIG_DIR/rclone"
    assert_dir_exists "alloy" "$CONFIG_DIR/alloy"
    assert_dir_exists "netdata" "$CONFIG_DIR/netdata"
    assert_dir_exists "netdata/go.d" "$CONFIG_DIR/netdata/go.d"
    assert_dir_exists "netdata/health.d" "$CONFIG_DIR/netdata/health.d"
    assert_dir_exists "grafana datasources" "$CONFIG_DIR/grafana/provisioning/datasources"
    assert_dir_exists "grafana dashboards" "$CONFIG_DIR/grafana/provisioning/dashboards"

    cleanup_temp
}

# ============================================================
# TEST 4: init-configs kopiuje szablony z defaults
# ============================================================

test_init_configs_copies_templates() {
    yellow "=== Test 4: init-configs kopiuje szablonowe pliki ==="

    setup_temp
    mkdir -p "$CONFIG_DIR"

    make -C "$REPO_COPY" init-configs BPP_CONFIGS_DIR="$CONFIG_DIR" >/dev/null 2>&1

    assert_file_exists "alloy config" "$CONFIG_DIR/alloy/config.alloy"
    assert_file_exists "netdata.conf" "$CONFIG_DIR/netdata/netdata.conf"
    assert_file_exists "netdata postgres collector" "$CONFIG_DIR/netdata/go.d/postgres.conf"
    assert_file_exists "netdata nginx collector" "$CONFIG_DIR/netdata/go.d/nginx.conf"
    assert_file_exists "netdata web_log collector" "$CONFIG_DIR/netdata/go.d/web_log.conf"
    assert_file_exists "netdata ntfy notify" "$CONFIG_DIR/netdata/health_alarm_notify.conf"
    assert_file_exists "grafana dashboards.yaml" "$CONFIG_DIR/grafana/provisioning/dashboards/dashboards.yaml"
    assert_file_exists "grafana datasources.yaml.tpl" "$CONFIG_DIR/grafana/provisioning/datasources/datasources.yaml.tpl"

    cleanup_temp
}

# ============================================================
# TEST 5: init-configs generuje .env z losowymi hasłami
# ============================================================

test_init_configs_generates_env() {
    yellow "=== Test 5: init-configs generuje .env z losowymi hasłami ==="

    setup_temp
    mkdir -p "$CONFIG_DIR"

    make -C "$REPO_COPY" init-configs BPP_CONFIGS_DIR="$CONFIG_DIR" >/dev/null 2>&1

    assert_file_exists ".env" "$CONFIG_DIR/.env"
    assert_file_not_empty ".env" "$CONFIG_DIR/.env"
    assert_file_contains "DB password" "DJANGO_BPP_DB_PASSWORD=" "$CONFIG_DIR/.env"
    assert_file_contains "DB name" "DJANGO_BPP_DB_NAME=bpp" "$CONFIG_DIR/.env"
    assert_file_contains "Hostname" "DJANGO_BPP_HOSTNAME=" "$CONFIG_DIR/.env"

    local db_pass
    db_pass=$(grep 'DJANGO_BPP_DB_PASSWORD=' "$CONFIG_DIR/.env" | cut -d= -f2)

    if [ -n "$db_pass" ]; then pass "DB password non-empty"; else fail "DB password non-empty"; fi
    if [ ${#db_pass} -ge 16 ]; then pass "DB password >= 16 chars (${#db_pass})"; else fail "DB password >= 16 chars (${#db_pass})"; fi

    cleanup_temp
}

# ============================================================
# TEST 6: init-configs generuje DJANGO_BPP_HOST_BACKUP_DIR w .env
# ============================================================

test_init_configs_generates_backup_dir() {
    yellow "=== Test 6: init-configs generuje DJANGO_BPP_HOST_BACKUP_DIR w .env ==="

    setup_temp
    mkdir -p "$CONFIG_DIR"

    make -C "$REPO_COPY" init-configs BPP_CONFIGS_DIR="$CONFIG_DIR" >/dev/null 2>&1

    assert_file_contains "DJANGO_BPP_HOST_BACKUP_DIR in .env" "DJANGO_BPP_HOST_BACKUP_DIR=" "$CONFIG_DIR/.env"

    cleanup_temp
}

# ============================================================
# TEST 7: init-configs nie nadpisuje istniejących plików
# ============================================================

test_init_configs_no_overwrite() {
    yellow "=== Test 7: init-configs nie nadpisuje istniejących plików ==="

    setup_temp
    mkdir -p "$CONFIG_DIR"

    # Pierwsze uruchomienie — generuj pliki
    make -C "$REPO_COPY" init-configs BPP_CONFIGS_DIR="$CONFIG_DIR" >/dev/null 2>&1

    # Zapamiętaj oryginalne zawartości
    local original_pass
    original_pass=$(grep 'DJANGO_BPP_DB_PASSWORD=' "$CONFIG_DIR/.env" | cut -d= -f2)
    # Zmodyfikuj szablonowe pliki, żeby sprawdzić zachowanie przy re-inicie.
    # UWAGA na dwie klasy plikow:
    #   - FORCE-SYNCOWANE (copy_always): netdata.conf, alloy/config.alloy,
    #     grafana/provisioning/dashboards/*, datasources.yaml.tpl — nadpisywane
    #     ZAWSZE. netdata.conf jest dodatkowo renderowany z .tpl (announce URL),
    #     wiec go tu nie ruszamy.
    #   - copy_if_missing: cala reszta, m.in. health_alarm_notify.conf.
    # Sprawdzamy PO JEDNYM przedstawicielu kazdej klasy.
    echo "# custom alloy config" > "$CONFIG_DIR/alloy/config.alloy"
    echo "# custom netdata notify config" > "$CONFIG_DIR/netdata/health_alarm_notify.conf"

    # Drugie uruchomienie — nie powinno nadpisać
    make -C "$REPO_COPY" init-configs BPP_CONFIGS_DIR="$CONFIG_DIR" >/dev/null 2>&1

    # Sprawdź .env
    local new_pass
    new_pass=$(grep 'DJANGO_BPP_DB_PASSWORD=' "$CONFIG_DIR/.env" | cut -d= -f2)
    if [ "$original_pass" = "$new_pass" ]; then
        pass ".env unchanged after re-init"
    else
        fail ".env changed after re-init"
    fi

    # Sprawdź szablonowe pliki konfiguracyjne
    # config.alloy jest FORCE-SYNCOWANY — recznie wpisana tresc MA zniknac.
    # Dwie asercje zamiast jednej: sama nieobecnosc podmienionej tresci przeszlaby
    # takze wtedy, gdyby plik zostal skasowany albo wyzerowany.
    assert_file_not_contains "alloy config force-synced (podmieniona tresc znika)" \
        "# custom alloy config" "$CONFIG_DIR/alloy/config.alloy"
    assert_file_contains "alloy config odtworzony z defaults/" \
        "loki.process" "$CONFIG_DIR/alloy/config.alloy"

    assert_file_contains "netdata config preserved" "# custom netdata notify config" "$CONFIG_DIR/netdata/health_alarm_notify.conf"

    cleanup_temp
}

# ============================================================
# TEST 8: Różne instancje dostają różne hasła
# ============================================================

test_passwords_are_random() {
    yellow "=== Test 8: Losowe hasła są unikalne ==="

    setup_temp
    local cfg_a="$WORK_DIR/instance-a"
    local cfg_b="$WORK_DIR/instance-b"
    mkdir -p "$cfg_a" "$cfg_b"

    make -C "$REPO_COPY" init-configs BPP_CONFIGS_DIR="$cfg_a" >/dev/null 2>&1
    make -C "$REPO_COPY" init-configs BPP_CONFIGS_DIR="$cfg_b" >/dev/null 2>&1

    local pass_a pass_b
    pass_a=$(grep 'DJANGO_BPP_DB_PASSWORD=' "$cfg_a/.env" | cut -d= -f2)
    pass_b=$(grep 'DJANGO_BPP_DB_PASSWORD=' "$cfg_b/.env" | cut -d= -f2)

    if [ "$pass_a" != "$pass_b" ]; then
        pass "Different instances get different passwords"
    else
        fail "Both instances got same password: $pass_a"
    fi

    cleanup_temp
}

# ============================================================
# TEST 9: Normal path — make help działa
# ============================================================

test_normal_path_help() {
    yellow "=== Test 9: Normal path — make help ==="

    setup_temp
    mkdir -p "$CONFIG_DIR"
    make -C "$REPO_COPY" init-configs BPP_CONFIGS_DIR="$CONFIG_DIR" >/dev/null 2>&1
    echo "BPP_CONFIGS_DIR=$CONFIG_DIR" > "$REPO_COPY/.env"

    local outfile="$WORK_DIR/help.txt"
    make -C "$REPO_COPY" help > "$outfile" 2>&1

    assert_file_contains "help shows Deployment" "Deployment" "$outfile"
    assert_file_contains "help shows db-backup" "db-backup" "$outfile"
    assert_file_contains "help shows config dir" "$CONFIG_DIR" "$outfile"

    cleanup_temp
}

# ============================================================
# TEST 10: Normal path — targets rozpoznawane (dry-run)
# ============================================================

test_normal_path_targets() {
    yellow "=== Test 10: Normal path — targets dostępne ==="

    setup_temp
    mkdir -p "$CONFIG_DIR"
    make -C "$REPO_COPY" init-configs BPP_CONFIGS_DIR="$CONFIG_DIR" >/dev/null 2>&1
    echo "BPP_CONFIGS_DIR=$CONFIG_DIR" > "$REPO_COPY/.env"

    for target in up stop health logs db-backup migrate update-configs init-configs \
                  run-with-warning enable-site-down-warning disable-site-down-warning \
                  extend-site-down-warning status-site-down-warning; do
        local outfile="$WORK_DIR/target_${target}.txt"
        make -C "$REPO_COPY" --dry-run "$target" > "$outfile" 2>&1 || true
        if grep -q "No rule to make target" "$outfile"; then
            fail "Target '$target' exists"
        else
            pass "Target '$target' exists"
        fi
    done

    cleanup_temp
}

# ============================================================
# TEST 10a: przerwa techniczna — kontrakty, ktorych nie widac w testach jednostkowych
# ============================================================

# scripts/test-deploy-with-warning.sh sprawdza zachowanie na mockach. Tutaj
# pilnujemy trzech rzeczy, ktore latwo cofnac "porzadkujac" kod, a ktore
# kosztuja awaria produkcyjna.
test_site_down_warning_contract() {
    yellow "=== Test 10a: przerwa techniczna — kontrakty ==="

    local deploy="$REPO_DIR/scripts/deploy-with-warning.sh"
    local warn="$REPO_DIR/scripts/site-down-warning.sh"

    # 1. Bez BPP_SKIP_HEALTH_GATE=1 prompt bramki zdrowia [s]/[d] zawiesza sesje
    #    pod pseudo-TTY screena — przy ZABLOKOWANEJ stronie (kontrakt z CLAUDE.md).
    # shellcheck disable=SC2016  # to WZORZEC grep-a: `$MAKE` ma zostac literalne
    assert_file_contains "sesja wola make run z BPP_SKIP_HEALTH_GATE=1" \
        'BPP_SKIP_HEALTH_GATE=1 "\$MAKE" run' "$deploy"

    # 2. Sonda wsparcia NIE moze byc potokiem do `grep -q`: pod `pipefail`
    #    wczesne zamkniecie potoku przez grep-a daje producentowi SIGPIPE (141),
    #    wiec UDANE dopasowanie zwraca blad. Objaw: losowa cicha degradacja do
    #    deployu bez ostrzezenia.
    if grep -qE 'manage help --commands.*\|.*grep' "$warn"; then
        fail "sonda wsparcia uzywa potoku do grep-a (SIGPIPE + pipefail)"
    else
        pass "sonda wsparcia czyta cale wyjscie przed dopasowaniem"
    fi

    # 3. Heartbeat bez `|| true` — pusty cel jest dla --at-least sukcesem, wiec
    #    niezerowy kod naprawde znaczy "ochrona przerwy przestala dzialac".
    if grep -qE 'extend_countdown --at-least.*\|\| *true' "$warn"; then
        fail "heartbeat wyciszony przez '|| true'"
    else
        pass "heartbeat nie jest wyciszany przez '|| true'"
    fi

    assert_file_contains "heartbeat uzywa --at-least (idempotentna podloga)" \
        'extend_countdown --at-least' "$warn"

    # 4. Blokade zdejmujemy WYLACZNIE po pelnym sukcesie: przerwanie po odcieciu
    #    ma ja zostawic, bo stack jest w nieznanym stanie.
    assert_file_contains "trap rozroznia faze banera i blokady" \
        'blocked)' "$deploy"
}

# ============================================================
# TEST 11: docker-compose — bind mounty, brak starych volumes
# ============================================================

test_compose_bind_mounts() {
    yellow "=== Test 11: docker-compose — bind mounty ==="

    for f in infrastructure monitoring backup; do
        local file="$REPO_DIR/docker-compose.${f}.yml"
        assert_file_contains "$f.yml uses BPP_CONFIGS_DIR" "BPP_CONFIGS_DIR" "$file"
    done

    for vol in ssl_certs rabbitmq_config grafana_provisioning alloy_config prometheus_data rclone_config; do
        if grep -rq "^  ${vol}:" "$REPO_DIR"/docker-compose.*.yml 2>/dev/null; then
            fail "Named volume '$vol' still defined"
        else
            pass "No named volume '$vol'"
        fi
    done

    for f in infrastructure application workers; do
        local file="$REPO_DIR/docker-compose.${f}.yml"
        if grep -q 'env_file' "$file"; then
            assert_file_contains "$f.yml env_file" 'BPP_CONFIGS_DIR' "$file"
        fi
    done

    # webserver-init MUSI istniec i MUSI poprzedzac webserver.
    #
    # Obraz owasp/modsecurity-crs:nginx startuje nginksa jako uid 101. Swiezy
    # wolumen nazwany Docker tworzy jako root:root, a klucze prywatne powstaja
    # jako root 0600 (openssl i certbot) — bez poprawki uprawnien nginx dostaje
    # [emerg] Permission denied i CALY SERWIS LEZY. Zdarzylo sie na produkcji
    # 2026-08-04 (access log).
    #
    # `scripts/test-waf.sh` sprawdza, ze sam mechanizm wystarcza nginksowi do
    # startu, ale robi to wlasnym `docker run` — nie zauwazylby, gdyby serwis
    # zniknal z compose. Stad te asercje.
    local infra="$REPO_DIR/docker-compose.infrastructure.yml"
    assert_file_contains "webserver-init zadeklarowany" '^  webserver-init:' "$infra"
    assert_file_contains "webserver-init chownuje wolumen access logu" \
        'chown -R nginx:nginx /var/log/nginx-shared' "$infra"
    assert_file_contains "webserver-init naprawia certy manualne" \
        'chown -R 0:nginx /etc/ssl/private' "$infra"
    # `$$d`, nie `$d` — patrz test_compose_shell_vars_escaped. Ta asercja
    # sprawdza tylko, ze krok w ogole istnieje; czy DZIALA (tzn. czy zmienna
    # przezyla interpolacje Compose) weryfikuje dopiero tamten test, bo grep
    # po zrodle YAML-a interpolacji nie widzi.
    # shellcheck disable=SC2016  # to WZORZEC grep-a: `$$d` ma zostac literalne
    assert_file_contains "webserver-init naprawia certy Let's Encrypt" \
        'chgrp -R nginx "\$\$d"' "$infra"
    assert_file_contains "webserver-init dziala jako root" 'user: "0:0"' "$infra"
    assert_file_contains "webserver czeka na webserver-init" \
        'condition: service_completed_successfully' "$infra"

    # Klucz konta ACME NIE moze byc udostepniany nginksowi — mozna nim wystawiac
    # i odwolywac certy. Poprawka obejmuje wylacznie live/ i archive/.
    if grep -q 'chgrp -R nginx /etc/letsencrypt/accounts' "$infra"; then
        fail "webserver-init udostepnia klucz konta ACME (accounts/)"
    else
        pass "webserver-init nie rusza klucza konta ACME"
    fi

    # Bez tego odnowienie certu miedzy restartami zostawiloby klucz nieczytelny
    # dla nginksa i reload odbilby sie o Permission denied — cert wygaslby mimo
    # poprawnego renew.
    assert_file_contains "renew certbota poprawia uprawnienia klucza" \
        'chgrp -R 101 /etc/letsencrypt/live' \
        "$REPO_DIR/docker-compose.application.yml"
    assert_file_contains "letsencrypt.sh ma hook uprawnien" \
        'LE_DEPLOY_HOOK=' "$REPO_DIR/scripts/letsencrypt.sh"

    # Klucz snakeoil nie moze zostac z domyslnym 0600 openssl-a.
    # shellcheck disable=SC2016  # jw. — `$_key` to fragment wzorca, nie zmienna
    assert_file_contains "snakeoil: klucz 0640" \
        'chmod 0640 "\$_key"' "$REPO_DIR/scripts/generate-snakeoil-certs.sh"
}

# ============================================================
# TEST 11a: Compose nie zjada zmiennych shellowych z `command:`
# ============================================================

# Compose interpoluje `$VAR` ZANIM odda string do kontenera i nie odroznia
# zmiennej shella od swojej. `$d` z petli `for d in ...` znika, zostaje pusty
# string — `[ -d "" ]` jest zawsze falszywe, wiec petla za kazdym razem robi
# `continue` i naprawa uprawnien Let's Encrypt CICHO NIE WYKONUJE SIE WCALE.
# `set -e` nic nie zglosi, bo formalnie nic nie zawiodlo.
#
# Objaw widoczny dla operatora: `make up` wypisuje
#   WARN The "d" variable is not set. Defaulting to a blank string.
#
# Ten test celowo patrzy na WYRENDEROWANY `docker compose config`, a nie na
# tekst YAML-a. Asercja po zrodle nie widzi interpolacji — dokladnie dlatego
# poprzednia wersja tego pliku sprawdzala literalne `chgrp -R nginx "$d"`
# i przez caly czas byla zielona przy niedzialajacej funkcji.
test_compose_shell_vars_escaped() {
    yellow "=== Test 11a: interpolacja Compose nie zjada zmiennych shella ==="

    if ! command -v docker >/dev/null 2>&1; then
        skip_or_fail "docker niedostepny — pomijam render compose config"
        return
    fi

    local cfg_dir out err
    cfg_dir=$(mktemp -d)
    out="$cfg_dir/rendered.yml"
    err="$cfg_dir/stderr.txt"

    # Minimalny .env: bez BACKUP_DIR compose wywala sie twardo na spec wolumenu
    # (`invalid spec: :/backup:`) i nie dochodzi do renderowania w ogole.
    printf 'DJANGO_BPP_HOST_BACKUP_DIR=%s\n' "$cfg_dir" > "$cfg_dir/.env"

    if ! (cd "$REPO_DIR" && BPP_CONFIGS_DIR="$cfg_dir" docker compose config \
            > "$out" 2> "$err"); then
        fail "docker compose config nie wyrenderowal sie ($(tail -1 "$err"))"
        rm_rf_root "$cfg_dir"
        return
    fi

    # `docker compose config` re-serializuje wynik jako plik compose, wiec
    # zescapowane `$$` zostaje `$$` (round-trip). Renderowane `$$d` jest wiec
    # dowodem POPRAWNOSCI: gdyby w zrodle bylo `$d`, tu bylby pusty string.
    # shellcheck disable=SC2016  # `$$d` to wzorzec grep-a, ma zostac literalne
    if grep -q '\[ -d "\$\$d" \]' "$out"; then
        pass "webserver-init: zmienna petli \$d przetrwala interpolacje"
    else
        fail "webserver-init: \$d zjedzone przez Compose (brak '[ -d \"\$\$d\" ]')"
    fi

    if grep -q '\[ -d "" \]' "$out"; then
        fail "webserver-init: pusty test katalogu — petla zawsze robi continue"
    else
        pass "webserver-init: brak pustego '[ -d \"\" ]' w komendzie"
    fi

    # Objaw, ktory widzi operator w logu `make up`. Compose bez TTY loguje
    # w logfmt i escape'uje cudzyslowy (`The \"d\" variable`), z TTY nie —
    # wzorzec musi lapac oba warianty, inaczej test przechodzi na zielono
    # przy realnym warningu.
    if grep -Eq 'The \\?"d\\?" variable is not set' "$err"; then
        fail "compose config ostrzega o zmiennej 'd' (niezescapowane \$d)"
    else
        pass "compose config nie ostrzega o zmiennej 'd'"
    fi

    # --- lancuch certow (ssl-fix-chain.sh) w webserver-init -----------------
    # Na RENDERZE, nie na zrodle: liczy sie to, co Compose naprawde odpali.
    local init
    init=$(awk '/^  webserver-init:$/ {on=1; print; next}
                on && /^  [a-z][a-z0-9_-]*:$/ {exit}
                on {print}' "$out")
    # Separator w `source:` zalezy od hosta: na Windows Compose renderuje
    # `C:\...\scripts\ssl-fix-chain.sh` — wzorzec przyjmuje oba.
    if echo "$init" | grep -q 'target: /opt/bpp/ssl-fix-chain.sh' \
        && echo "$init" | grep -Eq 'source: .*scripts[/\\]ssl-fix-chain\.sh'; then
        pass "webserver-init montuje scripts/ssl-fix-chain.sh"
    else
        fail "webserver-init nie montuje scripts/ssl-fix-chain.sh"
    fi
    if echo "$init" | grep -q 'ssl-fix-chain.sh --auto /etc/ssl/private'; then
        pass "webserver-init uruchamia ssl-fix-chain w trybie --auto (nie blokuje startu)"
    else
        fail "webserver-init: brak 'ssl-fix-chain.sh --auto /etc/ssl/private'"
    fi
    # PRZED chown/chmod — inaczej kopia oryginalu zostaje z uprawnieniami
    # procesu, a nie 0640 root:nginx.
    local n_fix n_chown
    n_fix=$(echo "$init" | grep -n 'ssl-fix-chain.sh --auto' | head -1 | cut -d: -f1)
    n_chown=$(echo "$init" | grep -n 'chown -R 0:nginx /etc/ssl/private' | head -1 | cut -d: -f1)
    if [ -n "$n_fix" ] && [ -n "$n_chown" ] && [ "$n_fix" -lt "$n_chown" ]; then
        pass "ssl-fix-chain odpala sie przed ustawieniem uprawnien ssl/"
    else
        fail "ssl-fix-chain musi byc PRZED 'chown -R 0:nginx /etc/ssl/private'"
    fi
    # shellcheck disable=SC2016  # `$$?` to wzorzec grep-a, ma zostac literalne
    if echo "$init" | grep -q 'kod \$\$?'; then
        pass "webserver-init: kod wyjscia \$? przetrwal interpolacje"
    else
        fail "webserver-init: \$? zjedzone przez Compose (brak 'kod \$\$?')"
    fi

    rm_rf_root "$cfg_dir"
}

# ============================================================
# TEST 11b: dashboard WAF-a liczy wylacznie trafienia regul
# ============================================================

test_waf_audit_only_rules() {
    yellow "=== Test 11b: WAF — audit log tylko z trafien regul ==="

    local infra="$REPO_DIR/docker-compose.infrastructure.yml"
    local waf="$REPO_DIR/defaults/grafana/provisioning/dashboards/waf.json"

    # `SecAuditEngine RelevantOnly` loguje transakcje takze wtedy, gdy zadna
    # regula sie nie zapalila — wystarczy, ze status pasuje do
    # SecAuditLogRelevantStatus (domyslnie: kazde 4xx poza 404 i kazde 5xx).
    # Bez nadpisania do audit logu wpadaja 401 z auth_request na panelach,
    # 429 z limit_req i 5xx z lezacego appservera. Produkcja 2026-08-05.
    assert_file_contains "audit log nie loguje po kodzie statusu" \
        'MODSEC_AUDIT_LOG_RELEVANT_STATUS' "$infra"

    # Druga warstwa: nawet gdyby ktos przywrocil domyslna wartosc (to jawny
    # knob w .env), panele nie moga liczyc wpisow bez reguly. Kazde zapytanie
    # po audit logu MUSI miec oba filtry.
    local audyt filtr
    audyt="$(grep -c 'modsec_src = \\"audit\\"' "$waf")"
    filtr="$(grep -c 'modsec_src = \\"audit\\" | modsec_rule_id != \\"\\"' "$waf")"
    if [ "$audyt" -gt 0 ] && [ "$audyt" -eq "$filtr" ]; then
        pass "waf.json: wszystkie $audyt zapytan audytowych filtruja modsec_rule_id"
    else
        fail "waf.json: $filtr z $audyt zapytan audytowych filtruje modsec_rule_id"
    fi
}

# ============================================================
# TEST 11d: globalny limit nginx wpiety w KAZDY location do appservera
# ============================================================
# Zachowanie limitu sprawdza scripts/test-nginx-limits.sh na zywym nginksie.
# Tu pilnujemy pokrycia: limit_req/limit_conn licza sie raz na zadanie
# glowne, wiec include musi siedziec w locationie, ktory robi
# `try_files $uri @proxy_to_app` — a nie w samym @proxy_to_app, gdzie po
# per-IP limit_req zostalby po cichu pominiety. Nowy location bez include
# = cala sciezka poza globalnym limitem, i zaden inny test by tego nie zauwazyl.

test_nginx_global_limits_wired() {
    yellow "=== Test 11d: globalny limit nginx — pokrycie locationow ==="

    local loc="$REPO_DIR/defaults/webserver/_bpp-locations.conf"
    local infra="$REPO_DIR/docker-compose.infrastructure.yml"
    local skrypt="defaults/webserver/25-render-bpp-limits.sh"

    # Opoznienia limit_req (spowalnianie per IP) nginx loguje na notice; obraz
    # CRS ma error_log na ${LOGLEVEL} = warn -> bez tego rate-limit-stats nie
    # widzi spowolnionych. test-nginx-limits ustawia LOGLEVEL sam, wiec nie
    # zauwazylby usuniecia go z compose — stad ta asercja.
    if grep -qE '^[[:space:]]+LOGLEVEL: "\$\{LOGLEVEL:-notice\}"' "$infra"; then
        pass "webserver: LOGLEVEL=notice (opoznienia bpp_ip_slow trafiaja do logu)"
    else
        fail "webserver: brak LOGLEVEL notice w $infra — 'delaying request' gina przy warn"
    fi

    # awk: dla kazdego location, ktory przekazuje do @proxy_to_app, sprawdz
    # czy w tym samym bloku jest include globalnego limitu.
    local bez_limitu
    bez_limitu="$(awk '
        /^location / { nazwa = $0; ma_proxy = 0; ma_limit = 0; next }
        /^[[:space:]]+try_files .*@proxy_to_app/ { ma_proxy = 1 }
        /include \/etc\/nginx\/conf\.d\/bpp-global-limits\.inc;/ { ma_limit = 1 }
        /^}/ { if (ma_proxy && !ma_limit) print nazwa; ma_proxy = 0 }
    ' "$loc")"
    local ile_proxy
    ile_proxy="$(grep -cE '^[[:space:]]+try_files .*@proxy_to_app' "$loc")"
    if [ "$ile_proxy" -gt 0 ] && [ -z "$bez_limitu" ]; then
        pass "wszystkie $ile_proxy locationy do appservera maja globalny limit"
    else
        fail "locationy do appservera bez globalnego limitu: ${bez_limitu:-brak locationow}"
    fi

    assert_file_contains "compose montuje 25-render-bpp-limits.sh" \
        "$skrypt:/docker-entrypoint.d/25-render-bpp-limits.sh:ro" "$infra"

    # Bez bitu wykonywalnosci entrypoint nginksa wypisuje "Ignoring" i jedzie
    # dalej — include nie powstaje, a nginx pada na [emerg] (brak pliku).
    local tryb
    tryb="$(git -C "$REPO_DIR" ls-files -s "$skrypt" | cut -c1-6)"
    if [ "$tryb" = "100755" ]; then
        pass "$skrypt jest wykonywalny w git"
    else
        fail "$skrypt ma tryb '$tryb' w git (wymagany 100755)"
    fi
}

# ============================================================
# TEST 11d2: NGINX2Root guard (99-bpp-nginx2root-guard.sh)
# ============================================================
# `make up` nie pobiera obrazow, a tag owasp/modsecurity-crs:nginx plywa —
# lokalny obraz moze miec nginx 1.30.6 (podatny) przy szablonach z h2/h3 ON.
# Guard ma wtedy wylaczyc h2/h3 w WYRENDEROWANEJ konfiguracji, a na zalatanym
# nginksie nic nie ruszac. Odpalamy prawdziwy skrypt na hoscie ze stubem
# `nginx -v` w PATH i BPP_NGINX_CONF_ROOT na katalogu tymczasowym.

test_nginx2root_guard() {
    yellow "=== Test 11d2: NGINX2Root guard ==="

    local skrypt="$REPO_DIR/defaults/webserver/99-bpp-nginx2root-guard.sh"
    local infra="$REPO_DIR/docker-compose.infrastructure.yml"
    local d wersja oczekiwane

    assert_file_contains "compose montuje 99-bpp-nginx2root-guard.sh" \
        "99-bpp-nginx2root-guard.sh:/docker-entrypoint.d/99-bpp-nginx2root-guard.sh:ro" "$infra"
    local tryb
    tryb="$(git -C "$REPO_DIR" ls-files -s defaults/webserver/99-bpp-nginx2root-guard.sh | cut -c1-6)"
    if [ "$tryb" = "100755" ]; then
        pass "guard jest wykonywalny w git"
    else
        fail "guard ma tryb '$tryb' w git (wymagany 100755; bez +x entrypoint go pomija)"
    fi

    # wersja:oczekiwanie (wylacz = guard ma zdjac h2/h3, zostaw = bez zmian)
    for przypadek in 1.30.6:wylacz 1.30.7:zostaw 1.31.8:wylacz 1.31.9:zostaw \
                     1.29.9:wylacz 1.32.0:zostaw 2.0.0:zostaw smieci:wylacz; do
        wersja="${przypadek%%:*}"
        oczekiwane="${przypadek##*:}"
        d=$(mktemp -d)
        mkdir -p "$d/bin" "$d/conf.d"
        printf '#!/bin/sh\necho "nginx version: nginx/%s" >&2\n' "$wersja" > "$d/bin/nginx"
        chmod +x "$d/bin/nginx"
        printf 'http {\n    http2 on;\n}\n' > "$d/nginx.conf"
        printf '%s\n' "server {" "    listen 443 ssl;" "    listen 443 quic;" \
            "    listen [::]:443 quic;" "    http2 on;" \
            "    add_header Alt-Svc 'h3=\":443\"; ma=86400' always;" "}" > "$d/conf.d/vhost-a.conf"
        cp "$d/conf.d/vhost-a.conf" "$d/vhost.orig"
        cp "$d/nginx.conf" "$d/nginx.orig"

        local rc=0
        PATH="$d/bin:$PATH" BPP_NGINX_CONF_ROOT="$d" sh "$skrypt" >/dev/null 2>&1 || rc=$?
        if [ "$rc" != "0" ]; then
            fail "guard ($wersja): exit $rc — nie moze blokowac startu nginksa"
        fi

        if [ "$oczekiwane" = "zostaw" ]; then
            if cmp -s "$d/vhost.orig" "$d/conf.d/vhost-a.conf" && cmp -s "$d/nginx.orig" "$d/nginx.conf"; then
                pass "guard ($wersja): zalatany — konfiguracja nietknieta"
            else
                fail "guard ($wersja): zalatany nginx, a konfiguracja zmieniona"
            fi
        else
            if grep -q 'http2 off;' "$d/nginx.conf" \
                && grep -q 'http2 off;' "$d/conf.d/vhost-a.conf" \
                && ! grep -q 'quic' "$d/conf.d/vhost-a.conf" \
                && grep -q "Alt-Svc 'clear' always" "$d/conf.d/vhost-a.conf" \
                && grep -q 'listen 443 ssl;' "$d/conf.d/vhost-a.conf"; then
                pass "guard ($wersja): podatny — h2/h3 wylaczone, TLS zostaje"
            else
                fail "guard ($wersja): podatny nginx, a h2/h3 nie zostaly wylaczone"
            fi
        fi
        rm -rf "$d"
    done
}

# ============================================================
# TEST 11d3: regula WAF 10015 (whoami) — dokladny zakres
# ============================================================
# CRS 4.31 przestal skanowac REQUEST_FILENAME regula 932260, wiec test-waf.sh
# na biezacym obrazie nie zauwazy rozszerzenia sciezki. Na instalacjach ze
# starszym obrazem (tag plywa) takie rozszerzenie nadal byloby dziura.

test_waf_whoami_zakres() {
    yellow "=== Test 11d3: zakres reguly WAF 10015 (whoami) ==="

    local szablon="$REPO_DIR/defaults/webserver/modsecurity-override.conf.template"
    local regula
    # Od SecRule, w ktorej stoi id:10015, do pierwszej pustej linii po niej.
    regula="$(awk '/^SecRule/ { blok = "" }
        { blok = blok $0 "\n" }
        /id:10015,/ { trafiona = 1 }
        trafiona && /^$/ { exit }
        trafiona { wynik = blok }
        END { printf "%s", wynik }' "$szablon")"

    if printf '%s\n' "$regula" | grep -qF 'SecRule REQUEST_FILENAME "@streq /api/v1/whoami/"'; then
        pass "10015: dokladna sciezka /api/v1/whoami/ (@streq)"
    else
        fail "10015 nie uzywa @streq /api/v1/whoami/ — wykluczenie objeloby inne sciezki"
    fi
    if [ "$(printf '%s\n' "$regula" | grep -o 'ctl:[^"]*')" = "ctl:ruleRemoveTargetById=932260;REQUEST_FILENAME" ]; then
        pass "10015: zdejmuje tylko 932260 i tylko z REQUEST_FILENAME"
    else
        fail "10015 ma inne akcje ctl niz ruleRemoveTargetById=932260;REQUEST_FILENAME"
    fi
}

# ============================================================
# TEST 11e: appserver wprost do bazy (pgbouncer usuniety), pula w procesie
# ============================================================
# Na WYRENDEROWANYM `docker compose config` (grep po zrodle nie widzi
# interpolacji). `-p` jawnie: nazwa projektu z repo-lokalnego .env (np.
# pozostalosc po init-configs z katalogiem tmp.XXXX) potrafi byc niepoprawna.

_render_compose() {
    # $1 = katalog konfiguracji z .env; wynik na stdout
    (cd "$REPO_DIR" && BPP_CONFIGS_DIR="$1" docker compose -p bpp-compose-test config 2>"$1/stderr.txt")
}

test_external_sentinel_logs_in() {
    yellow "=== Test 11f: wartownik bazy zewnetrznej loguje sie, nie tylko pinguje ==="
    # pg_isready mowi "accepting connections" (rc=0) takze wtedy, gdy bazy
    # z -d nie ma albo haslo jest zle — wartownik bylby zielony, a stack
    # padalby dopiero na appserverze z przyczyna schowana w jego logach.
    # Sonda musi sie naprawde zalogowac.

    if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
        skip_or_fail "docker niedostepny — pomijam render compose config"
        return
    fi

    local cfg out db hc
    cfg=$(mktemp -d)
    printf 'DJANGO_BPP_HOST_BACKUP_DIR=%s\nDJANGO_BPP_DB_HOST=baza.example\nDJANGO_BPP_DB_PORT=5432\n' \
        "$cfg" > "$cfg/.env"

    if ! out="$(cd "$REPO_DIR" && BPP_CONFIGS_DIR="$cfg" \
            BPP_DATABASE_COMPOSE=docker-compose.database.external.yml \
            docker compose -p bpp-compose-test config 2>"$cfg/stderr.txt")"; then
        fail "compose config (external) nie wyrenderowal sie ($(tail -1 "$cfg/stderr.txt"))"
        rm_rf_root "$cfg"; return
    fi

    db="$(svc_block dbserver <(printf '%s\n' "$out") || true)"
    assert_svc_contains "external: dbserver to wartownik (sleep infinity)" "- infinity" "$db"
    hc="$(printf '%s\n' "$db" | awk '/^    healthcheck:$/ {inb=1; next} inb && /^    [a-z]/ {exit} inb')"
    assert_svc_contains "external: sonda loguje sie przez psql" "psql -h" "$hc"
    assert_svc_contains "external: sonda wykonuje zapytanie" "select 1" "$hc"
    # shellcheck disable=SC2016  # `$$` ma zostac literalne — tak compose config zwraca escape
    assert_svc_contains "external: sonda celuje w DJANGO_BPP_DB_NAME" '-d "$$DJANGO_BPP_DB_NAME"' "$hc"
    if printf '%s\n' "$hc" | grep -q 'pg_isready'; then
        fail "external: sonda wartownika wrocila do pg_isready (zielona przy braku bazy)"
    else
        pass "external: sonda wartownika bez pg_isready"
    fi
    assert_svc_contains "external: haslo dla psql w srodowisku" "PGPASSWORD:" "$db"

    rm_rf_root "$cfg"
}

# ============================================================
# TEST 11f2: segmentacja sieci Dockera (docs/architektura/sieci.md)
# ============================================================
# Sprawdzamy WYRENDEROWANY compose (`docker compose config`), nie zrodlo YAML:
# liczy sie to, w jakich sieciach kontener NAPRAWDE wyladuje. Glowne
# niezmienniki:
#   - GROBID i html2docx (parsuja pliki od anonimow) tylko w `sidecary` —
#     bez Redisa, bazy, paneli i internetu,
#   - Redis i lokalna baza tylko w `dane` (internal) — webserver ich nie widzi,
#   - webserver w `panele` ze STALYM adresem, ktory jest jedynym adresem na
#     GF_AUTH_PROXY_WHITELIST Grafany (inaczej kazdy kontener moglby podac
#     X-WEBAUTH-USER: admin), a Grafana bez logowania haslem.
_svc_sieci() {  # SERWIS PLIK_CONFIG -> posortowane nazwy sieci w jednej linii
    # Bez `exit` w awk na koncu potoku: pod `pipefail` wczesniejsze ogniwo
    # dostaje SIGPIPE i caly skrypt konczy sie bledem (na CI, nie lokalnie).
    local blok
    blok="$(svc_block "$1" "$2")"
    printf '%s\n' "$blok" \
        | awk '/^    networks:$/ && !d {inb=1; next} inb && /^    [a-z]/ {inb=0; d=1} inb && /^      [a-z][a-z-]*:/ {sub(/^ +/, ""); sub(/:.*/, ""); print}' \
        | sort | tr '\n' ' ' | sed 's/ $//'
}

test_compose_network_segmentation() {
    yellow "=== Test 11f2: segmentacja sieci (sidecary / dane / panele) ==="
    if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
        skip_or_fail "docker niedostepny — pomijam render compose config"
        return
    fi

    local cfg out f
    cfg=$(mktemp -d)
    printf 'DJANGO_BPP_HOST_BACKUP_DIR=%s\n' "$cfg" > "$cfg/.env"
    f="$cfg/config.yml"
    if ! (cd "$REPO_DIR" && BPP_CONFIGS_DIR="$cfg" COMPOSE_PROFILES=grobid,html2docx,statystyki,mailpit \
            docker compose -p bpp-compose-test config >"$f" 2>"$cfg/stderr.txt"); then
        fail "compose config nie wyrenderowal sie ($(tail -1 "$cfg/stderr.txt"))"
        rm_rf_root "$cfg"; return
    fi

    local para svc oczek jest
    for para in "grobid=sidecary" "html2docx=sidecary" "redis=dane" "dbserver=dane" \
                "webserver=default panele statystyki" "umami=statystyki" \
                "umami-db=statystyki" "umami-init=statystyki" "appserver=dane default motyw-kompilator sidecary" \
                "workerserver=dane default sidecary" "authserver=dane default statystyki" \
                "celerybeat=dane default" "denorm-queue=dane default" \
                "flower=dane panele" "grafana=dane panele" "netdata=dane panele" \
                "dozzle=panele" "mailpit=default" "loki=panele" "alloy=panele"; do
        svc="${para%%=*}"; oczek="${para#*=}"
        jest="$(_svc_sieci "$svc" "$f")"
        if [ "$jest" = "$oczek" ]; then
            pass "sieci: $svc -> $oczek"
        else
            fail "sieci: $svc w '$jest' (oczekiwane '$oczek')"
        fi
    done

    # Sieci wewnetrzne naprawde sa `internal` (bez wyjscia do internetu).
    local sieci
    sieci="$(awk '/^networks:$/ {inb=1; next} inb && /^[a-z]/ {exit} inb' "$f")"
    local blok_sieci
    for svc in dane sidecary motyw-kompilator statystyki; do
        blok_sieci="$(printf '%s\n' "$sieci" \
            | awk -v s="^  $svc:" '$0 ~ s && !d {inb=1; next} inb && /^  [a-z]/ {inb=0; d=1} inb')"
        if [[ "$blok_sieci" == *"internal: true"* ]]; then
            pass "siec $svc jest internal"
        else
            fail "siec $svc NIE jest internal"
        fi
    done

    # Whitelist Grafany == staly adres webservera w `panele`.
    local ip_web whitelist
    ip_web="$(svc_block webserver "$f" | awk '/ipv4_address:/ {print $2}')"
    whitelist="$(svc_block grafana "$f" | awk -F': ' '/GF_AUTH_PROXY_WHITELIST:/ {print $2}')"
    if [ -n "$ip_web" ] && [ "$ip_web" = "$whitelist" ]; then
        pass "Grafana przyjmuje X-WEBAUTH-USER tylko od webservera ($ip_web)"
    else
        fail "GF_AUTH_PROXY_WHITELIST='$whitelist' != adres webservera '$ip_web'"
    fi
    assert_svc_contains "Grafana: bez Basic Auth (konto admin/admin z obrazu)" \
        'GF_AUTH_BASIC_ENABLED: "false"' "$(svc_block grafana "$f")"
    assert_svc_contains "Grafana: bez formularza logowania" \
        'GF_AUTH_DISABLE_LOGIN_FORM: "true"' "$(svc_block grafana "$f")"
    # Staly adres musi lezec POZA pula dynamiczna, inaczej inny kontener
    # moglby go zajac przed webserverem.
    if [[ "$sieci" == *"ip_range: ${ip_web%.*}.128/25"* ]]; then
        pass "panele: pula dynamiczna .128/25, staly adres webservera poza nia"
    else
        fail "panele: brak ip_range ${ip_web%.*}.128/25"
    fi

    # Podsiec paneli konfigurowalna z .env (kolizja z siecia hosta).
    printf 'BPP_SIEC_PANELE=10.99.7\n' >> "$cfg/.env"
    out="$(cd "$REPO_DIR" && BPP_CONFIGS_DIR="$cfg" docker compose -p bpp-compose-test config 2>/dev/null)"
    if [[ "$out" == *"subnet: 10.99.7.0/24"* ]] \
            && [[ "$out" == *"GF_AUTH_PROXY_WHITELIST: 10.99.7.10"* ]] \
            && [[ "$out" == *"ipv4_address: 10.99.7.10"* ]]; then
        pass "BPP_SIEC_PANELE przestawia podsiec, adres webservera i whitelist razem"
    else
        fail "BPP_SIEC_PANELE nie przestawil wszystkich trzech miejsc"
    fi

    # Baza zewnetrzna: wartownik w `default` (wyjscie na zewnatrz), nie w `dane`.
    printf 'DJANGO_BPP_HOST_BACKUP_DIR=%s\nDJANGO_BPP_DB_HOST=baza.example\n' "$cfg" > "$cfg/.env"
    if (cd "$REPO_DIR" && BPP_CONFIGS_DIR="$cfg" BPP_DATABASE_COMPOSE=docker-compose.database.external.yml \
            docker compose -p bpp-compose-test config >"$f" 2>/dev/null); then
        jest="$(_svc_sieci dbserver "$f")"
        if [ "$jest" = "default" ]; then
            pass "external: wartownik w sieci default"
        else
            fail "external: wartownik w '$jest' (oczekiwane default — dane jest internal)"
        fi
    else
        fail "compose config (external) nie wyrenderowal sie"
    fi
    rm_rf_root "$cfg"
}

# ============================================================
# TEST 11f3: webserver bez sekretow z .env, jawna lista zmiennych
# ============================================================
# Webserver parsuje ruch z internetu — nie dostaje calego .env (SECRET_KEY,
# haslo bazy). Ale skrypty startowe (defaults/webserver/*.sh) czytaja
# zmienne z .env: kazda z nich MUSI byc na liscie `environment:` webservera,
# inaczej po cichu dziala wartosc domyslna (np. limity ruchu operatora
# przestaja dzialac po aktualizacji). Lista zmiennych brana z kodu skryptow.
test_webserver_env_explicit() {
    yellow "=== Test 11f3: webserver — jawna lista zmiennych zamiast env_file ==="
    local infra="$REPO_DIR/docker-compose.infrastructure.yml" blok v brak=0
    blok="$(svc_block webserver "$infra")"
    if printf '%s\n' "$blok" | grep -q 'env_file'; then
        fail "webserver znow ma env_file (caly .env z sekretami w kontenerze z internetu)"
    else
        pass "webserver bez env_file"
    fi
    for v in $( { grep -ohE '\$\{?(DJANGO_BPP|BPP|ZGLOS)_[A-Z0-9_]+' "$REPO_DIR"/defaults/webserver/*.sh \
                    | sed 's/^\${\{0,1\}//'
                  grep -ohE 'liczba_lub_domyslna [A-Z][A-Z0-9_]+' "$REPO_DIR"/defaults/webserver/*.sh \
                    | awk '{print $2}'; } \
                | grep -vxE 'BPP_LIMITS_OUT_DIR|BPP_NGINX_CONF_ROOT|BPP_CONFIGS_DIR|NAZWA|VAR' | sort -u); do
        if printf '%s\n' "$blok" | grep -qE "^      ${v}:"; then
            :
        else
            fail "webserver: $v czytana przez defaults/webserver/*.sh, a brak jej w environment"
            brak=$((brak + 1))
        fi
    done
    [ "$brak" -eq 0 ] && pass "webserver: wszystkie zmienne skryptow startowych sa w environment"

    # Inne serwisy, ktorym .env nie jest potrzebny.
    local app="$REPO_DIR/docker-compose.application.yml" wrk="$REPO_DIR/docker-compose.workers.yml" s
    for s in ofelia certbot; do
        if svc_block "$s" "$app" | grep -q 'env_file'; then
            fail "$s znow ma env_file"
        else
            pass "$s bez env_file"
        fi
    done
    if svc_block flower "$wrk" | grep -q 'env_file'; then
        fail "flower znow ma env_file"
    else
        pass "flower bez env_file"
    fi
}

# ============================================================
# TEST 11f4: haslo Redisa jako opt-in (DJANGO_BPP_REDIS_PASSWORD)
# ============================================================
# Puste = Redis bez hasla, Flower z URL-em bez hasla (stare instalacje po
# `git pull && make up` bez zmian w .env). Ustawione = redis-server dostaje
# requirepass przez STDIN (nie argv — `ps` na hoscie), Flower `redis://:H@`.
test_redis_password_optin() {
    yellow "=== Test 11f4: haslo Redisa (opt-in) ==="
    if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
        skip_or_fail "docker niedostepny — pomijam render compose config"
        return
    fi
    local cfg f url
    cfg=$(mktemp -d); f="$cfg/config.yml"
    printf 'DJANGO_BPP_HOST_BACKUP_DIR=%s\n' "$cfg" > "$cfg/.env"
    (cd "$REPO_DIR" && BPP_CONFIGS_DIR="$cfg" docker compose -p bpp-compose-test config >"$f" 2>/dev/null)
    url="$(svc_block flower "$f" | awk -F': ' '/CELERY_BROKER_URL:/ {print $2}')"
    if [ "$url" = "redis://redis:6379/1" ]; then
        pass "bez hasla: Flower redis://redis:6379/1"
    else
        fail "bez hasla: Flower '$url'"
    fi
    assert_svc_contains "bez hasla: REDISCLI_AUTH puste" 'REDISCLI_AUTH: ""' "$(svc_block redis "$f")"

    printf 'DJANGO_BPP_REDIS_PASSWORD=0123abcd\n' >> "$cfg/.env"
    (cd "$REPO_DIR" && BPP_CONFIGS_DIR="$cfg" docker compose -p bpp-compose-test config >"$f" 2>/dev/null)
    url="$(svc_block flower "$f" | awk -F': ' '/CELERY_BROKER_URL:/ {print $2}')"
    if [ "$url" = "redis://:0123abcd@redis:6379/1" ]; then
        pass "z haslem: Flower redis://:H@redis:6379/1"
    else
        fail "z haslem: Flower '$url'"
    fi
    local r
    r="$(svc_block redis "$f")"
    assert_svc_contains "z haslem: REDISCLI_AUTH w srodowisku redisa" 'REDISCLI_AUTH: 0123abcd' "$r"
    if printf '%s\n' "$r" | grep -q -- '--requirepass'; then
        fail "haslo Redisa w argv (--requirepass) — widoczne w ps na hoscie"
    else
        pass "haslo Redisa nie w argv (requirepass przez stdin)"
    fi
    # shellcheck disable=SC2016  # literal z compose config
    assert_svc_contains "redis-server czyta konfiguracje ze stdin" 'redis-server - --maxmemory' "$r"
    # Zrodlo, nie render: compose config zawija dluga linie YAML-a.
    assert_svc_contains "healthcheck sprawdza PONG (NOAUTH tez daje rc=0)" 'grep -q PONG' \
        "$(svc_block redis "$REPO_DIR/docker-compose.infrastructure.yml")"
    # Obraz redisa w compose musi zostac w formie, ktora parsuje restore-server.sh.
    if grep -qE '^    image: redis:[0-9.]+$' "$REPO_DIR/docker-compose.infrastructure.yml"; then
        pass "image: redis:X.Y.Z (restore-server.sh grepuje te linie)"
    else
        fail "linia image redisa zmienila forme — restore-server.sh jej nie znajdzie"
    fi
    if grep -q 'DJANGO_BPP_REDIS_PASSWORD=' "$REPO_DIR/scripts/lib-shadow.sh"; then
        pass "shadow-app zeruje haslo Redisa (shadow-redis jest bez hasla)"
    else
        fail "lib-shadow.sh nie zeruje DJANGO_BPP_REDIS_PASSWORD — shadow dostalby NOAUTH"
    fi
    rm_rf_root "$cfg"
}

# ============================================================
# TEST 11f5: mapa Upgrade i strazniki nginksa (render na hoscie)
# ============================================================
# Zwolnienie z limitu rownoleglosci tylko dla `Upgrade: websocket`
# (dawniej `~.` = kazdy naglowek Upgrade omijal limit). Zachowanie na zywym
# nginksie sprawdza scripts/test-nginx-limits.sh; tu szybki straznik tekstu.
test_nginx_upgrade_map_and_guards() {
    yellow "=== Test 11f5: mapa Upgrade, straznik .., limity ciala ==="
    local d out loc="$REPO_DIR/defaults/webserver/_bpp-locations.conf"
    d="$(mktemp -d)"
    BPP_LIMITS_OUT_DIR="$d" sh "$REPO_DIR/defaults/webserver/25-render-bpp-limits.sh" >/dev/null 2>&1
    out="$(cat "$d/05-bpp-global-limits.conf" 2>/dev/null)"
    if printf '%s\n' "$out" | grep -qE '^ +~\*\^websocket\$ +"";$'; then
        pass "mapa Upgrade: zwolnienie tylko dla websocket (bez wzgledu na wielkosc liter)"
    else
        fail "mapa Upgrade bez '~*^websocket\$ \"\"':\n$out"
    fi
    if printf '%s\n' "$out" | grep -qE '^ +~\. +"";$'; then
        fail "mapa Upgrade znow zwalnia KAZDY naglowek Upgrade (~.)"
    else
        pass "mapa Upgrade bez ogolnego ~."
    fi
    for f in bpp-body-default.inc bpp-body-duze.inc bpp-body-zgloszenia.inc; do
        if [ -f "$d/$f" ]; then
            pass "25-render tworzy $f"
        else
            fail "25-render nie stworzyl $f"
        fi
    done
    rm -rf "$d"

    # shellcheck disable=SC2016  # wzorzec, nie zmienna
    if grep -qE '^if \(\$request_uri ~\* ".*%2e.*"\) \{$' "$loc" \
            && grep -A1 -E '^if \(\$request_uri' "$loc" | grep -q 'return 400;'; then
        pass "_bpp-locations.conf: segment .. w surowym URI -> 400 (kontekst server)"
    else
        fail "_bpp-locations.conf: brak straznika segmentu .. (obejscie wyjatkow WAF)"
    fi
    if grep -qE '^include /etc/nginx/conf.d/bpp-body-default.inc;$' "$loc"; then
        pass "domyslny client_max_body_size dla calego serwera"
    else
        fail "brak include bpp-body-default.inc w kontekscie server"
    fi
    if grep -qE '^[[:space:]]*client_max_body_size' "$REPO_DIR/defaults/webserver/vhost.conf.template"; then
        fail "vhost.conf.template znow ma client_max_body_size dla calego serwisu"
    else
        pass "vhost.conf.template bez globalnego client_max_body_size"
    fi
    local blok_zgl
    blok_zgl="$(awk '/^location \/zglos_publikacje\/ \{/ {inb=1} inb && /^\}/ {exit} inb' "$loc")"
    if [[ "$blok_zgl" == *"bpp-body-zgloszenia.inc"* ]]; then
        pass "/zglos_publikacje/ (anonimy) z wlasnym limitem ciala"
    else
        fail "/zglos_publikacje/ bez bpp-body-zgloszenia.inc"
    fi
    # Wyjatki sciezkowe WAF nie moga wrocic na surowe REQUEST_URI (obejscie przez ..).
    local ms="$REPO_DIR/defaults/webserver/modsecurity-override.conf.template" id
    for id in 10002 10003 10004 10006 10007; do
        if grep -B1 "\"id:$id," "$ms" | grep -q '^SecRule REQUEST_FILENAME' \
                && grep -A6 "\"id:$id," "$ms" | grep -q 't:normalizePath'; then
            pass "WAF $id: REQUEST_FILENAME + t:normalizePath"
        else
            fail "WAF $id: wyjatek po sciezce bez REQUEST_FILENAME/t:normalizePath"
        fi
    done
}

# ============================================================
# TEST 11g: nocny restart Ofelii trafia w sygnal, ktory PID 1 obsluguje
# ============================================================
# PID 1 w kontenerze ignoruje sygnaly bez handlera. denorm-queue to goly
# `python manage.py denorm_queue` — handler ma tylko SIGINT, wiec `kill 1`
# (SIGTERM) byl no-opem: restart o 05:25 nigdy sie nie odbywal (StartedAt bez
# zmian). Pozostale (gunicorn, celery worker/beat, flower) SIGTERM lapia —
# zmierzone przez SigCgt w /proc/1/status i zywy `docker exec … kill 1`.
# Na RENDERZE compose config: liczy sie to, co Ofelia naprawde dostanie.
test_ofelia_restart_signals() {
    yellow "=== Test 11g: nocne restarty Ofelii — sygnal, ktory PID 1 obsluguje ==="

    if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
        skip_or_fail "docker niedostepny — pomijam render compose config"
        return
    fi

    local cfg out svc cmd
    cfg=$(mktemp -d)
    printf 'DJANGO_BPP_HOST_BACKUP_DIR=%s\n' "$cfg" > "$cfg/.env"
    if ! out="$(_render_compose "$cfg")"; then
        fail "compose config nie wyrenderowal sie ($(tail -1 "$cfg/stderr.txt"))"
        rm_rf_root "$cfg"; return
    fi

    cmd="$(svc_block denorm-queue <(printf '%s\n' "$out") \
        | sed -n 's/^ *ofelia\.job-exec\.restart_self\.command: *//p')"
    if [ "$cmd" = "kill -INT 1" ]; then
        pass "denorm-queue: nocny restart wysyla SIGINT (kill -INT 1)"
    else
        fail "denorm-queue: restart_self.command = '$cmd' (oczekiwane 'kill -INT 1'; goly 'kill 1' to no-op)"
    fi

    # Pozostale nocne restarty: PID 1 obsluguje SIGTERM, `kill 1` dziala.
    for svc in appserver workerserver celerybeat flower; do
        cmd="$(svc_block "$svc" <(printf '%s\n' "$out") \
            | sed -n 's/^ *ofelia\.job-exec\.restart_self\.command: *//p')"
        if [ -n "$cmd" ]; then
            pass "$svc: nocny restart skonfigurowany ($cmd)"
        else
            fail "$svc: brak ofelia.job-exec.restart_self.command"
        fi
    done

    rm_rf_root "$cfg"
}

# ============================================================
# TEST 11g2: sprzatanie /staticroot/CACHE
# ============================================================
test_staticroot_sprzatanie() {
    yellow "=== Test 11g2: kasowanie starych plikow django-compressora ==="

    local out
    if out="$(python3 "$REPO_DIR/tests/staticroot_sprzatanie.py" 2>&1)"; then
        pass "staticroot-sprzatanie.py: kasuje tylko nieuzywane, razem z wpisami cache"
    else
        fail "staticroot-sprzatanie.py: $out"
    fi
    assert_file_contains "appserver: skrypt sprzatania zamontowany" \
        'staticroot-sprzatanie.py:/usr/local/bin/staticroot-sprzatanie.py:ro' \
        "$REPO_DIR/docker-compose.application.yml"
    assert_file_contains "Ofelia: job staticroot_sprzatanie" \
        'staticroot_sprzatanie.command: "python /usr/local/bin/staticroot-sprzatanie.py"' \
        "$REPO_DIR/docker-compose.application.yml"
}

# ============================================================
# TEST 11h: grobid — rozgrzewka w healthchecku po KAZDYM starcie
# ============================================================
# Pierwszy PDF po starcie kontenera trwal 11-24 s (z preloadem modeli), bo JIT
# Javy, natywne biblioteki i pdfalto rozgrzewaja sie dopiero na nim. Healthcheck
# (grobid/healthcheck.sh) wysyla raz syntetyczny PDF i dopiero wtedy jest
# `healthy`. Pilnujemy: (1) healthcheck i oba mounty sa w RENDERZE z profilem
# grobid, (2) timeout healthchecku > --max-time curla rozgrzewki (inaczej
# Docker zabija curla w trakcie pierwszego pliku bez preloadu, ~40 s),
# (3) znacznik zalezy od startu PID 1 — goly plik w /tmp przezywa
# `docker restart`, wiec po restarcie rozgrzewka by sie nie wykonala,
# (4) brak labela autoheal — nieudana rozgrzewka nie moze krecic restartow.
test_grobid_rozgrzewka() {
    yellow "=== Test 11h: grobid — rozgrzewka w healthchecku ==="

    local hc="$REPO_DIR/grobid/healthcheck.sh"
    assert_file_exists "grobid/rozgrzewka.pdf w repo" "$REPO_DIR/grobid/rozgrzewka.pdf"
    assert_file_contains "rozgrzewka trafia w endpoint uzywany przez BPP" \
        '/api/processHeaderDocument' "$hc"
    assert_file_contains "znacznik rozgrzewki zwiazany ze startem PID 1" \
        '/proc/1/stat' "$hc"

    local max_time
    max_time="$(sed -n 's/.*--max-time \([0-9][0-9]*\) -o.*/\1/p' "$hc" | head -1)"

    if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
        skip_or_fail "docker niedostepny — pomijam render compose config"
        return
    fi

    local cfg out svc
    cfg=$(mktemp -d)
    printf 'DJANGO_BPP_HOST_BACKUP_DIR=%s\n' "$cfg" > "$cfg/.env"
    if ! out="$(cd "$REPO_DIR" && BPP_CONFIGS_DIR="$cfg" COMPOSE_PROFILES=grobid \
            docker compose -p bpp-compose-test config 2>"$cfg/stderr.txt")"; then
        fail "compose config (profil grobid) nie wyrenderowal sie ($(tail -1 "$cfg/stderr.txt"))"
        rm_rf_root "$cfg"; return
    fi

    svc="$(svc_block grobid <(printf '%s\n' "$out") || true)"
    if [ -z "$svc" ]; then
        fail "brak serwisu grobid w renderze z COMPOSE_PROFILES=grobid"
        rm_rf_root "$cfg"; return
    fi
    assert_svc_contains "grobid: healthcheck uruchamia skrypt rozgrzewki" \
        '/opt/bpp/healthcheck.sh' "$svc"
    # Separator w `source:` zalezy od hosta: na Windows Compose renderuje
    # `D:\...\grobid\healthcheck.sh` — wzorzec przyjmuje oba (jak ssl-fix-chain).
    local plik
    for plik in healthcheck.sh rozgrzewka.pdf; do
        if printf '%s\n' "$svc" | grep -Eq 'source: .*[/\\]grobid[/\\]'"${plik//./\\.}"'$'; then
            pass "grobid: mount $plik"
        else
            fail "grobid: mount $plik (brak 'source: .../grobid/$plik' w bloku serwisu)"
        fi
    done
    if printf '%s\n' "$svc" | grep -q 'autoheal'; then
        fail "grobid: ma label autoheal — nieudana rozgrzewka krecilaby restarty"
    else
        pass "grobid: bez autoheal"
    fi

    # compose config normalizuje czasy do Go-duration (np. 2m30s).
    local timeout_raw timeout_s
    timeout_raw="$(printf '%s\n' "$svc" | sed -n 's/^ *timeout: *//p' | head -1)"
    timeout_s="$(printf '%s\n' "$timeout_raw" \
        | awk '{t=0; s=$0; if (match(s,/[0-9]+m/)) t+=60*substr(s,RSTART,RLENGTH-1);
                if (match(s,/[0-9]+s/)) t+=substr(s,RSTART,RLENGTH-1); print t}')"
    if [ -n "$max_time" ] && [ "${timeout_s:-0}" -gt "$max_time" ]; then
        pass "grobid: timeout healthchecku (${timeout_raw}) > --max-time rozgrzewki (${max_time} s)"
    else
        fail "grobid: timeout healthchecku '${timeout_raw}' nie przekracza --max-time '${max_time}'"
    fi

    rm_rf_root "$cfg"
}

test_appserver_bez_pgbouncera() {
    yellow "=== Test 11e: appserver laczy sie wprost z baza (bez pgbouncera) ==="

    if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
        skip_or_fail "docker niedostepny — pomijam render compose config"
        return
    fi

    local cfg out app
    cfg=$(mktemp -d)
    # .env instalacji sprzed usuniecia pgbouncera: stare zmienne maja byc
    # ignorowane (BPP_APPSERVER_DB_HOST=pgbouncer kierowalby appserver w
    # nieistniejaca usluge).
    printf 'DJANGO_BPP_HOST_BACKUP_DIR=%s\nDJANGO_BPP_DB_HOST=baza-prawdziwa\nDJANGO_BPP_DB_PORT=5433\nBPP_APPSERVER_DB_HOST=pgbouncer\nBPP_APPSERVER_DB_PORT=6432\nPGBOUNCER_POOL_SIZE=50\n' \
        "$cfg" > "$cfg/.env"

    if ! out="$(_render_compose "$cfg")"; then
        fail "compose config nie wyrenderowal sie ($(tail -1 "$cfg/stderr.txt"))"
        rm_rf_root "$cfg"; return
    fi

    if printf '%s\n' "$out" | grep -qE '^  pgbouncer:$'; then
        fail "compose: usluga pgbouncer dalej istnieje"
    else
        pass "compose: brak uslugi pgbouncer"
    fi
    app="$(svc_block appserver <(printf '%s\n' "$out") || true)"
    assert_svc_contains "appserver: host bazy z DJANGO_BPP_DB_HOST" "DJANGO_BPP_DB_HOST: baza-prawdziwa" "$app"
    if printf '%s\n' "$app" | grep -Eq 'DJANGO_BPP_DB_PORT: "?5433"?$'; then
        pass "appserver: port bazy z DJANGO_BPP_DB_PORT"
    else
        fail "appserver: DJANGO_BPP_DB_PORT inny niz w .env"
    fi
    # env_file wnosi do bloku takze stare BPP_APPSERVER_DB_*; liczy sie,
    # dokad wskazuja zmienne, ktore czyta BPP.
    if printf '%s\n' "$app" | grep -qE 'DJANGO_BPP_DB_(HOST|PORT): "?(pgbouncer|6432)'; then
        fail "appserver dalej odwoluje sie do pgbouncera"
    else
        pass "appserver: bez pgbouncera (stare BPP_APPSERVER_DB_* zignorowane)"
    fi

    rm_rf_root "$cfg"
}

# Pula polaczen w procesie BPP (DJANGO_BPP_DB_POOL): tylko appserver, domyslnie
# wlaczona, wylaczana BPP_APPSERVER_DB_POOL; denorm-queue nigdy (LISTEN).
test_pula_polaczen_appserver() {
    yellow "=== Test 11p: pula polaczen BPP tylko w appserverze ==="

    if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
        skip_or_fail "docker niedostepny — pomijam render compose config"
        return
    fi

    local cfg out app dq
    cfg=$(mktemp -d)
    printf 'DJANGO_BPP_HOST_BACKUP_DIR=%s\nDJANGO_BPP_DB_HOST=dbserver\nDJANGO_BPP_DB_PORT=5432\n' \
        "$cfg" > "$cfg/.env"

    if ! out="$(_render_compose "$cfg")"; then
        fail "compose config nie wyrenderowal sie ($(tail -1 "$cfg/stderr.txt"))"
        rm_rf_root "$cfg"; return
    fi
    app="$(svc_block appserver <(printf '%s\n' "$out") || true)"
    assert_svc_contains "appserver: pula domyslnie wlaczona" \
        'DJANGO_BPP_DB_POOL: "true"' "$app"
    dq="$(svc_block denorm-queue <(printf '%s\n' "$out") || true)"
    assert_svc_contains "denorm-queue: bez puli przy domyslnych" \
        'DJANGO_BPP_DB_POOL: "false"' "$dq"

    # Instalacja, ktora wlaczyla pule recznie (BPP_APPSERVER_DB_POOL=1) — i
    # (blednie) wpisala tez DJANGO_BPP_DB_POOL do .env.
    printf 'BPP_APPSERVER_DB_POOL=1\nDJANGO_BPP_DB_POOL=1\n' >> "$cfg/.env"
    out="$(_render_compose "$cfg")"
    app="$(svc_block appserver <(printf '%s\n' "$out") || true)"
    assert_svc_contains "BPP_APPSERVER_DB_POOL=1 -> pula w appserverze" \
        'DJANGO_BPP_DB_POOL: "1"' "$app"
    dq="$(svc_block denorm-queue <(printf '%s\n' "$out") || true)"
    assert_svc_contains "denorm-queue: pula wylaczona mimo DJANGO_BPP_DB_POOL w .env" \
        'DJANGO_BPP_DB_POOL: "false"' "$dq"

    # Wylaczenie: BPP_APPSERVER_DB_POOL=0 (polaczenie na zadanie, CONN_MAX_AGE=0).
    printf 'DJANGO_BPP_HOST_BACKUP_DIR=%s\nDJANGO_BPP_DB_HOST=dbserver\nBPP_APPSERVER_DB_POOL=0\n' \
        "$cfg" > "$cfg/.env"
    out="$(_render_compose "$cfg")"
    app="$(svc_block appserver <(printf '%s\n' "$out") || true)"
    assert_svc_contains "BPP_APPSERVER_DB_POOL=0 -> pula wylaczona" \
        'DJANGO_BPP_DB_POOL: "0"' "$app"

    rm_rf_root "$cfg"
}

# ============================================================
# TEST 11c: WAF — klikalny cross-filtr (regula / atak / IP / sciezka)
# ============================================================
# Istnieje, bo wbudowane "Filter for value" Grafany na tym dashboardzie
# NIE DZIALA i dziala w najgorszy sposob: wywala wszystkie panele naraz.
# Grafana 12.4.2, datasource.ts:
#     addAdHocFilters() -> addLabelToQuery(acc, key, operator, value)
# — bez piatego argumentu `labelType`. A modifyQuery.ts bez niego zgaduje:
#     if (parserPositions.length === 0) return addFilterToStreamSelector(...)
# Nasze zapytania nie maja ani jednego parsera, wiec filtr LADUJE W SELEKTORZE
# STRUMIENIA: {job="docker", service="webserver", modsec_msg="..."}. A pola
# modsec_* to structured metadata (swiadomie — patrz config.alloy: modsec_uri
# x modsec_client jako labele wysadzilyby kardynalnosc indeksu), wiec zaden
# strumien nie pasuje i kazdy panel pokazuje "No data".
# Tego przycisku NIE DA SIE wylaczyc z JSON-a (setDashboardPanelContext.ts
# ustawia onAddAdHocFilter bezwarunkowo; `filterable: false` dotyczy filtra
# kolumny i nic tu nie zmienia). Jedyna obrona to dac operatorowi wlasna,
# dzialajaca sciezke — te zmienne i te data linki.
# ============================================================

test_waf_crossfilter() {
    yellow "=== Test 11c: WAF — klikalny cross-filtr ==="

    local waf="$REPO_DIR/defaults/grafana/provisioning/dashboards/waf.json"

    local v
    for v in rule attack client uri score; do
        assert_file_contains "waf.json: zmienna $v istnieje" "\"name\": \"$v\"" "$waf"
    done

    # `|| true` obowiazkowe pod `set -e` — grep -c przy zerze trafien konczy
    # sie kodem 1 i bez tego wywala CALY zestaw testow zamiast tej asercji.
    local zapytan
    zapytan="$(grep -c '"expr":' "$waf" || true)"

    # modsec_rule_id / _client / _uri / _score Alloy ustawia w OBU blokach
    # structured metadata (audit i nginx), wiec te filtry moga i musza byc
    # w KAZDYM zapytaniu — takze w panelu logow. Brak w jednym = filtr dziala
    # "prawie", co jest gorsze, niz gdyby nie dzialal wcale.
    local f n opis
    # shellcheck disable=SC2016  # to WZORCE grep-a: `$rule` itd. maja zostac literalne
    for f in 'modsec_rule_id =~ \"$rule\"' 'modsec_client =~ \"$client\"' \
             'modsec_uri =~ \"$uri\"' 'modsec_score =~ \"$score\"'; do
        opis="${f%% *}"
        n="$(grep -cF -- "$f" "$waf" || true)"
        if [ "$zapytan" -gt 0 ] && [ "$n" -eq "$zapytan" ]; then
            pass "waf.json: $opis filtrowany w $n z $zapytan zapytan"
        else
            fail "waf.json: $opis filtrowany w $n z $zapytan zapytan"
        fi
    done

    # modsec_attack to ASYMETRIA, nie przeoczenie: do error.log trafiaja
    # wylacznie reguly decyzyjne (949110/959100) z tagiem anomaly-evaluation,
    # wiec blok nginx w config.alloy tego pola NIE USTAWIA. Wpuszczenie
    # $attack do panelu logow oznaczaloby, ze wybor kategorii ataku czysci
    # "Ostatnie trafienia" — czyli dokladnie ten sam objaw, ktory naprawiamy.
    local audyt natt
    audyt="$(grep -cF 'modsec_src = \"audit\"' "$waf" || true)"
    # shellcheck disable=SC2016  # jw. — `$attack` to fragment wzorca, nie zmienna
    natt="$(grep -cF 'modsec_attack =~ \"$attack\"' "$waf" || true)"
    if [ "$audyt" -gt 0 ] && [ "$natt" -eq "$audyt" ]; then
        pass "waf.json: \$attack w $natt z $audyt zapytan audytowych"
    else
        fail "waf.json: \$attack w $natt z $audyt zapytan audytowych"
    fi
    # shellcheck disable=SC2016  # jw. — oba wzorce maja zostac literalne
    if grep -F 'modsec_src = \"nginx\"' "$waf" | grep -qF '$attack'; then
        fail "waf.json: \$attack wpuszczony do panelu logow (nginx nie ma tego pola)"
    else
        pass "waf.json: \$attack trzymany z dala od panelu logow"
    fi

    # PARSER-ZASLEPKA NA KONCU KAZDEGO POTOKU — bez niego wbudowane Grafany
    # "Filter for value" WYWALA CALY DASHBOARD.
    #
    # Grafana 12.4.2, modifyQuery.ts: addLabelToQuery() dostaje od
    # datasource.ts wywolanie BEZ argumentu `labelType`, wiec zgaduje miejsce
    # wstawienia filtra:
    #
    #     if (parserPositions.length === 0) return addFilterToStreamSelector(...)
    #
    # Bez parsera filtr laduje w SELEKTORZE STRUMIENIA:
    # {job="docker", service="webserver", modsec_client="1.2.3.4"} — a modsec_*
    # to structured metadata (swiadomie: modsec_uri x modsec_client jako labele
    # wysadzilyby kardynalnosc indeksu), wiec zaden strumien nie pasuje i KAZDY
    # panel pokazuje "No data". Z parserem trafia do potoku jako label filter
    # i po prostu DZIALA. Zmierzone na stendzie (loki 3.7.1 + grafana 12.4.2,
    # 60 wpisow audytowych): bez parsera 60 -> "No data" i 11 pustych paneli,
    # z parserem 60 -> 20, jeden panel pusty zgodnie z prawda.
    #
    # DLACZEGO AKURAT `logfmt` Z JAWNA ETYKIETA:
    #   - `| pattern "<_>"` Loki ODRZUCA ("at least one capture is required"),
    #   - `| json` wywala __error__ na liniach error.log (nie sa JSON-em),
    #   - gole `| logfmt` przechodzi bez bledu, ale WYCIAGA smieci: na
    #     prawdziwych liniach z tests/fixtures/alloy-loglines.txt byly to
    #     `level`, `msg`, `ts`, `duration`, `___export`, `___plik`. `level`
    #     jest szczegolnie szkodliwy — konkurowalby z `detected_level`, ktorego
    #     jedynym zrodlem ma byc config.alloy (zamkniety slownik 7 wartosci).
    # Jawna etykieta z nieistniejacego klucza nie wyciaga NICZEGO, a `drop`
    # sprzata pusta etykiete, zeby nie zasmiecala panelu logow.
    #
    # POZYCJA JEST ISTOTNA: parser musi byc OSTATNIM ogniwem potoku. Wtedy
    # miele wylacznie linie, ktore przeszly juz przez `modsec_src` i filtry
    # zmiennych — a nie caly strumien webservera.
    local nparser
    nparser="$(grep -cF 'logfmt bpp_noop=\"__bpp_noop__\" | drop bpp_noop' "$waf" || true)"
    if [ "$zapytan" -gt 0 ] && [ "$nparser" -eq "$zapytan" ]; then
        pass "waf.json: parser-zaslepka w $nparser z $zapytan zapytan"
    else
        fail "waf.json: parser-zaslepka w $nparser z $zapytan zapytan (bez niego 'Filter for value' zabija dashboard)"
    fi

    local zle_miejsce
    # shellcheck disable=SC2016  # to WZORZEC grep-a: `$__range`/`$__interval` maja zostac literalne
    zle_miejsce="$(grep '"expr":' "$waf" \
        | grep -cvE 'drop bpp_noop( \[\$__(range|interval)\])?[")]' || true)"
    if [ "$zle_miejsce" -eq 0 ]; then
        pass "waf.json: parser-zaslepka jest ostatnim ogniwem kazdego potoku"
    else
        fail "waf.json: w $zle_miejsce zapytaniach parser-zaslepka nie jest na koncu potoku"
    fi

    local linkow p
    linkow="$(grep -c '"url": "/d/' "$waf" || true)"
    if [ "$linkow" -eq 0 ]; then
        fail "waf.json: brak data linkow na tabelach"
    else
        pass "waf.json: $linkow data linkow na tabelach"
    fi

    # Kazdy data link musi niesc KOMPLET zmiennych, inaczej klik po cichu
    # zresetowalby pozostale filtry. Format :queryparam, NIE recznie sklejone
    # `var-x=${x}` — tylko on poprawnie rozwija zmienne multi-value (na
    # powtorzone `var-x=a&var-x=b`) i tylko on zachowuje stan `$__all`.
    for p in vhost action rule attack client uri score; do
        n="$(grep -oE "\\\$\{$p:queryparam\}|var-$p=" "$waf" | wc -l | tr -d ' ')"
        if [ "$linkow" -gt 0 ] && [ "$n" -eq "$linkow" ]; then
            pass "waf.json: zmienna $p w $n z $linkow linkow"
        else
            fail "waf.json: zmienna $p w $n z $linkow linkow"
        fi
    done

    # REGRESJA: link zaczynajacy sie od "?" GUBI SCIEZKE dashboardu. Wyglada
    # na URL wzgledny (RFC 3986 zachowalby sciezke), ale Grafana nie robi
    # resolucji — podaje string do locationService.push(), a router parsuje
    # "?var-x=1" jako pathname "" i laduje na stronie glownej. Tak wlasnie
    # przez dwa commity nie dzialal cross-filtr na Log Monitoring: asercje
    # sprawdzaly OBECNOSC fragmentu w JSON-ie, nie SKUTEK kliknięcia.
    if grep -q '"url": "?' "$waf"; then
        fail "waf.json: data link zaczyna sie od '?' — zgubi sciezke dashboardu"
    else
        pass "waf.json: data linki niosa sciezke dashboardu"
    fi

    # modsec_uri jest jedynym z tych pol, ktorego wartosc kontroluje ATAKUJACY,
    # a trafia do operatora `=~`. Sciezki skanerow sa pelne metaznakow regexa
    # (`?`, `+`, `.`), wiec link cytuje wartosc literalnie przez \Q...\E.
    # Backslash MUSI byc podwojony (%5C%5C): samo `\Q` LogQL odrzuca
    # ("parse error: invalid char escape"), dopiero `\\Q` przechodzi unquoting
    # i dociera do RE2 jako \Q. Zmierzone na loki 3.7.1: 40/40 linii dla
    # /wp-login.php. ZNANE OGRANICZENIE: sciezka z LITERALNYM backslashem
    # (np. sonda ThinkPHP /index.php?s=index/\think\app/...) wymagalaby
    # podwojenia takze backslashy w wartosci, czego data link Grafany nie
    # potrafi — taki klik wroci pusty. Sciezki z %5C (postac realnie logowana
    # przez ModSecurity) dzialaja normalnie. Reguly/ataki/IP/score sa
    # z zamknietych alfabetow ([0-9], attack-[a-z-], IP) i cytowania nie
    # potrzebuja — dostaja samo :percentencode.
    assert_file_contains "waf.json: link po sciezce cytuje wartosc przez \\\\Q...\\\\E" \
        'var-uri=%5C%5CQ' "$waf"
}

# ============================================================
# TEST: Log Monitoring — filtr ModSecurity we wszystkich panelach
# ============================================================

test_log_monitoring_waf_filter() {
    yellow "=== Test: Log Monitoring — filtr ModSecurity ==="

    local dash="$REPO_DIR/defaults/grafana/provisioning/dashboards/error-monitoring.json"

    # Fragment potoku musi byc w KAZDYM z trzech paneli. Eksport dashboardu
    # z UI Grafany po recznej edycji potrafi zgubic go z jednego — wtedy filtr
    # dziala "prawie", co jest gorsze, niz gdyby nie dzialal wcale.
    # `|| true` jest tu OBOWIAZKOWE: skrypt leci pod `set -e`, a `grep -c`
    # przy zerowej liczbie trafien konczy sie kodem 1 — bez tego przypisanie
    # wywala CALY zestaw testow zamiast pozwolic tej jednej asercji zawiesc.
    local n
    # shellcheck disable=SC2016  # to WZORZEC grep-a: `${waf:raw}` ma zostac literalne
    n="$(grep -cF '${waf:raw}' "$dash" || true)"
    if [ "$n" -eq 3 ]; then
        pass "error-monitoring.json: filtr WAF-a we wszystkich 3 panelach"
    else
        fail "error-monitoring.json: filtr WAF-a w $n z 3 paneli"
    fi

    # Interpolacja MUSI byc przez :raw. Samo $waf przy wlaczonym multi-value
    # zamieniloby `.*` na `\.\*` — zapytanie zostaje skladniowo poprawne,
    # tylko przestaje cokolwiek zwracac. Cicha awaria.
    # shellcheck disable=SC2016  # jw. — `\$waf` to fragment wzorca, nie zmienna
    if grep -q '\$waf[^:]' "$dash"; then
        fail "error-monitoring.json: goly \$waf zamiast \${waf:raw}"
    else
        pass "error-monitoring.json: zmienna waf interpolowana przez :raw"
    fi

    assert_file_contains "zmienna waf istnieje" \
        '"name": "waf"' "$dash"

    # Trzy opcje, bajt w bajt. Zadna nie moze byc pusta — Grafana nie sparsuje
    # opcji `custom` bez wartosci i wstawi do zapytania sam tekst opcji.
    assert_file_contains "opcja 'wszystko' = no-op" \
        'modsec_src=~\\"\.\*\\"' "$dash"
    assert_file_contains "opcja 'tylko WAF' = linia error.log" \
        'modsec_src=\\"nginx\\"' "$dash"
    assert_file_contains "opcja 'bez WAF' = brak klucza" \
        'modsec_src=\\"\\"' "$dash"

    # Ta sama regresja co w waf.json — patrz komentarz przy test_waf_crossfilter.
    # Tu byla realna: linki "?var-service=..." z 989bf83/ef6e8ad przez dwa
    # commity wyrzucaly operatora na strone glowna Grafany zamiast filtrowac.
    if grep -q '"url": "?' "$dash"; then
        fail "error-monitoring.json: data link zaczyna sie od '?' — zgubi sciezke dashboardu"
    else
        pass "error-monitoring.json: data linki niosa sciezke dashboardu"
    fi

    local linkow v n
    linkow="$(grep -c '"url": "/d/' "$dash" || true)"
    if [ "$linkow" -eq 2 ]; then
        pass "error-monitoring.json: $linkow data linki cross-filtra"
    else
        fail "error-monitoring.json: $linkow z 2 data linkow cross-filtra"
    fi
    for v in service container level waf; do
        n="$(grep -oE "\\\$\{$v:queryparam\}|var-$v=" "$dash" | wc -l | tr -d ' ')"
        if [ "$linkow" -gt 0 ] && [ "$n" -eq "$linkow" ]; then
            pass "error-monitoring.json: zmienna $v w $n z $linkow linkow"
        else
            fail "error-monitoring.json: zmienna $v w $n z $linkow linkow"
        fi
    done
}

# ============================================================
# TEST 12: .env.sample istnieje
# ============================================================

test_env_sample() {
    yellow "=== Test 12: .env.sample ==="
    assert_file_exists ".env.sample" "$REPO_DIR/.env.sample"
    assert_file_contains ".env.sample documented" "BPP_CONFIGS_DIR" "$REPO_DIR/.env.sample"
}

# ============================================================
# TEST 13: configs.mk nie zawiera SCP
# ============================================================

test_no_scp_in_configs() {
    yellow "=== Test 13: mk/configs.mk bez SCP ==="
    local f="$REPO_DIR/mk/configs.mk"
    assert_file_not_contains "configs.mk" "scp " "$f"
    assert_file_not_contains "configs.mk" "ssh.*rm" "$f"
    assert_file_not_contains "configs.mk" "alpine" "$f"
}

# ============================================================
# TEST 16: init-configs w trybie multi-host
# ============================================================
# Gdy DJANGO_BPP_HOSTNAMES jest ustawione w .env, init-configs powinien:
#   - NIE pytac o DJANGO_BPP_HOSTNAME (auto-fill z pierwszego hosta listy)
#   - auto-derive DJANGO_BPP_CSRF_EXTRA_ORIGINS z calej listy
# ============================================================

test_init_configs_multihost_skips_hostname() {
    yellow "=== Test 16: init-configs w trybie multi-host ==="

    setup_temp
    mkdir -p "$CONFIG_DIR"

    # Pierwszy run - generuje fresh .env z single-host (HOSTNAME)
    make -C "$REPO_COPY" init-configs BPP_CONFIGS_DIR="$CONFIG_DIR" >/dev/null 2>&1 \
        || { fail "init-configs (1st run)"; cleanup_temp; return; }

    # Symuluj user-edit: usun HOSTNAME i CSRF, dodaj HOSTNAMES (jak user
    # ktory przeszedl na multi-host i zapomnial/usunal HOSTNAME)
    awk '!/^DJANGO_BPP_HOSTNAME=/ && !/^DJANGO_BPP_CSRF_EXTRA_ORIGINS=/' \
        "$CONFIG_DIR/.env" > "$CONFIG_DIR/.env.tmp"
    mv "$CONFIG_DIR/.env.tmp" "$CONFIG_DIR/.env"
    echo "DJANGO_BPP_HOSTNAMES=alpha.pl,beta.pl,gamma.pl" >> "$CONFIG_DIR/.env"

    # Drugi run z odlaczonym stdin - jakikolwiek prompt by zawiesil albo dostal EOF.
    # Test kluczowy: czy init-configs odpala sie czysto (bez interakcji) i auto-fill.
    if make -C "$REPO_COPY" init-configs BPP_CONFIGS_DIR="$CONFIG_DIR" </dev/null >/dev/null 2>&1; then
        pass "init-configs runs cleanly w trybie multi-host"
    else
        fail "init-configs crashed w trybie multi-host"
        cleanup_temp
        return
    fi

    # HOSTNAME nie moze byc auto-filled w trybie multi-host (Django w bpp
    # czyta ALBO HOSTNAME ALBO HOSTNAMES, oba ustawione = konflikt).
    assert_file_not_contains "HOSTNAME nie auto-filled w multi-host" \
        "^DJANGO_BPP_HOSTNAME=" "$CONFIG_DIR/.env"

    # CSRF powinno byc derived z calej listy (czysto deploy-side default,
    # nie konfliktuje z Django).
    assert_file_contains "CSRF derived ze wszystkich hostow" \
        "^DJANGO_BPP_CSRF_EXTRA_ORIGINS=https://alpha.pl,https://beta.pl,https://gamma.pl$" \
        "$CONFIG_DIR/.env"

    cleanup_temp
}

# ============================================================
# TEST 14: nginx config (legacy single-host + multi-host)
# ============================================================
# Spina oficjalny obraz nginx:1.30.2, mountuje pelen stack templatow
# (default + vhost + locations + entrypoint script renderujacy vhosty),
# uruchamia caly entrypoint chain (10/15/20/30) i wywoluje nginx -t.
# Test sprawdza dwa tryby: legacy single-host (DJANGO_BPP_HOSTNAME +
# legacy ssl/cert.pem) oraz multi-host (DJANGO_BPP_HOSTNAMES + per-host
# certy w ssl/<host>/). Bez dockera SKIP.
# ============================================================

# Wewnetrzny helper: odpala nginx -t z pelnym entrypoint chain dla danego
# zestawu zmiennych srodowiskowych i layoutu ssl/. Drukuje stdout/stderr
# i ustawia $? = exit code nginx -t.
_run_nginx_t() {
    local ngx_dir="$1"
    shift
    docker run --rm \
        -v "$ngx_dir/templates/default.conf.template:/etc/nginx/templates/default.conf.template:ro" \
        -v "$ngx_dir/conf.d/00-log-format.conf:/etc/nginx/conf.d/00-log-format.conf:ro" \
        -v "$ngx_dir/conf.d/security-headers.conf:/etc/nginx/conf.d/security-headers.conf:ro" \
        -v "$ngx_dir/bpp-templates/_bpp-locations.conf:/etc/nginx/bpp-templates/_bpp-locations.conf:ro" \
        -v "$ngx_dir/bpp-templates/vhost.conf.template:/etc/nginx/bpp-templates/vhost.conf.template:ro" \
        -v "$ngx_dir/entrypoint/30-render-bpp-vhosts.sh:/docker-entrypoint.d/30-render-bpp-vhosts.sh:ro" \
        -v "$ngx_dir/entrypoint/25-render-bpp-limits.sh:/docker-entrypoint.d/25-render-bpp-limits.sh:ro" \
        -v "$ngx_dir/entrypoint/99-bpp-nginx2root-guard.sh:/docker-entrypoint.d/99-bpp-nginx2root-guard.sh:ro" \
        -v "$ngx_dir/ssl:/etc/ssl/private:ro" \
        -v "$ngx_dir/nginx-shared:/var/log/nginx-shared" \
        -v "$ngx_dir/html/maintenance.html:/usr/share/nginx/html/maintenance.html:ro" \
        -e NGINX_ENVSUBST_FILTER=DJANGO_BPP_ \
        "$@" \
        --entrypoint sh \
        nginx:1.30.2 \
        -c '
            for f in /docker-entrypoint.d/*.sh; do
                [ -x "$f" ] || continue
                "$f" >&2
            done
            # Skopiuj zrenderowane pliki na bind-mountowany /out aby host mogl je
            # zassertowac po wyjsciu z kontenera.
            cp /etc/nginx/conf.d/default.conf /out/rendered-default.conf 2>/dev/null || true
            for vh in /etc/nginx/conf.d/vhost-*.conf; do
                [ -f "$vh" ] && cp "$vh" /out/ 2>/dev/null || true
            done
            nginx -t
        ' 2>&1
}

test_nginx_config_valid() {
    yellow "=== Test 14: nginx -t (legacy single-host + multi-host) ==="

    if ! command -v docker >/dev/null 2>&1; then
        skip_or_fail "docker niedostepny — pomijam nginx -t"
        return
    fi

    local docker_os
    docker_os=$(docker info --format '{{.OSType}}' 2>/dev/null) || true
    if [ -z "$docker_os" ]; then
        skip_or_fail "docker daemon niedostepny — pomijam nginx -t"
        return
    fi
    if [ "$docker_os" != "linux" ]; then
        skip_or_fail "docker daemon w trybie '$docker_os' (nie linux) — pomijam nginx -t"
        return
    fi

    local ngx_dir
    ngx_dir=$(mktemp -d)
    mkdir -p "$ngx_dir/templates" "$ngx_dir/conf.d" \
             "$ngx_dir/bpp-templates" "$ngx_dir/entrypoint" \
             "$ngx_dir/ssl" "$ngx_dir/html" "$ngx_dir/nginx-shared"

    cp "$REPO_DIR/defaults/webserver/default.conf.template" "$ngx_dir/templates/"
    cp "$REPO_DIR/defaults/webserver/00-log-format.conf"    "$ngx_dir/conf.d/"
    cp "$REPO_DIR/defaults/webserver/security-headers.conf" "$ngx_dir/conf.d/"
    cp "$REPO_DIR/defaults/webserver/_bpp-locations.conf"   "$ngx_dir/bpp-templates/"
    cp "$REPO_DIR/defaults/webserver/vhost.conf.template"   "$ngx_dir/bpp-templates/"
    cp "$REPO_DIR/defaults/webserver/30-render-bpp-vhosts.sh" "$ngx_dir/entrypoint/"
    cp "$REPO_DIR/defaults/webserver/25-render-bpp-limits.sh"  "$ngx_dir/entrypoint/"
    cp "$REPO_DIR/defaults/webserver/99-bpp-nginx2root-guard.sh" "$ngx_dir/entrypoint/"
    cp "$REPO_DIR/defaults/webserver/maintenance.html"      "$ngx_dir/html/"
    chmod +x "$ngx_dir/entrypoint/30-render-bpp-vhosts.sh"
    chmod +x "$ngx_dir/entrypoint/25-render-bpp-limits.sh"
    chmod +x "$ngx_dir/entrypoint/99-bpp-nginx2root-guard.sh"

    # Dummy self-signed cert - nginx -t parsuje plik, wiec musi byc prawidlowy x509.
    # Generujemy w kontenerze, zeby nie wymagac openssl na hoscie (Windows CI).
    # Generujemy zarowno legacy ssl/{cert,key}.pem (test 14a) jak i
    # ssl/<host>/{cert,key}.pem dla 3 hostow (test 14b).
    docker run --rm \
        -v "$ngx_dir/ssl:/ssl" \
        --entrypoint sh \
        nginx:1.30.2 \
        -c "apt-get update >/dev/null 2>&1 && apt-get install -y openssl >/dev/null 2>&1 && \
            openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
                -keyout /ssl/key.pem -out /ssl/cert.pem \
                -subj '/CN=legacy.example.org' >/dev/null 2>&1 && \
            for h in bpp.federacja.pl bpp.wizja.pl bpp.ufam.pl; do
                mkdir -p /ssl/\$h
                openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
                    -keyout /ssl/\$h/key.pem -out /ssl/\$h/cert.pem \
                    -subj \"/CN=\$h\" >/dev/null 2>&1
            done" || {
        fail "dummy SSL cert generation"
        rm_rf_root "$ngx_dir"
        return
    }

    # Bind-mount dla wyrzucenia zrenderowanych plikow z kontenera.
    mkdir -p "$ngx_dir/out"

    # --- Test 14a: legacy single-host (DJANGO_BPP_HOSTNAME, brak HOSTNAMES) ---
    local out_a
    out_a=$(_run_nginx_t "$ngx_dir" \
        -e DJANGO_BPP_HOSTNAME=legacy.example.org \
        -v "$ngx_dir/out:/out" 2>&1 || true)
    if echo "$out_a" | grep -q "syntax is ok" && echo "$out_a" | grep -q "test is successful"; then
        pass "nginx -t (legacy single-host)"
        assert_file_exists "vhost-legacy.example.org.conf wygenerowany" \
            "$ngx_dir/out/vhost-legacy.example.org.conf"
    else
        fail "nginx -t (legacy single-host)"
        printf '    %s\n' "${out_a//$'\n'/$'\n    '}"
    fi

    # Wyczysc zrenderowane vhost-y miedzy testami.
    rm -f "$ngx_dir/out"/vhost-*.conf "$ngx_dir/out/rendered-default.conf"

    # --- Test 14b: multi-host (DJANGO_BPP_HOSTNAMES) ---
    local out_b
    out_b=$(_run_nginx_t "$ngx_dir" \
        -e DJANGO_BPP_HOSTNAMES="bpp.federacja.pl,bpp.wizja.pl,bpp.ufam.pl" \
        -v "$ngx_dir/out:/out" 2>&1 || true)
    if echo "$out_b" | grep -q "syntax is ok" && echo "$out_b" | grep -q "test is successful"; then
        pass "nginx -t (multi-host)"
        assert_file_exists "vhost-bpp.federacja.pl.conf"  "$ngx_dir/out/vhost-bpp.federacja.pl.conf"
        assert_file_exists "vhost-bpp.wizja.pl.conf"      "$ngx_dir/out/vhost-bpp.wizja.pl.conf"
        assert_file_exists "vhost-bpp.ufam.pl.conf"       "$ngx_dir/out/vhost-bpp.ufam.pl.conf"
    else
        fail "nginx -t (multi-host)"
        printf '    %s\n' "${out_b//$'\n'/$'\n    '}"
    fi

    # --- Asercje na strukture: kluczowe dyrektywy musza nadal istniec gdzies ---
    # Po refactorze gzip/proxy_buffers zyja w _bpp-locations.conf, http2/quic
    # w default.conf (catch-all) i w kazdym vhost-*.conf.
    local locations="$REPO_DIR/defaults/webserver/_bpp-locations.conf"
    local vhost_tpl="$REPO_DIR/defaults/webserver/vhost.conf.template"
    assert_file_contains "gzip on (locations)"          "gzip on"        "$locations"
    assert_file_contains "gzip_comp_level (locations)"  "gzip_comp_level" "$locations"
    assert_file_contains "gzip_vary on (locations)"     "gzip_vary on"   "$locations"
    assert_file_contains "proxy_buffers 16 (locations)" "proxy_buffers 16" "$locations"
    assert_file_contains "HTTP/2 on (vhost)"            "http2 on"       "$vhost_tpl"
    assert_file_contains "HTTP/3 QUIC (vhost)"          "listen 443 quic" "$vhost_tpl"

    # --- Asercje na ACME location (Let's Encrypt webroot) w port-80 bloku ---
    assert_file_contains "ACME location w vhost (port 80)" \
        "/.well-known/acme-challenge/" "$vhost_tpl"
    assert_file_contains "ACME root /var/www/certbot (vhost)" \
        "/var/www/certbot" "$vhost_tpl"

    # ============================================================
    # 14c-e: SSL_MODE=letsencrypt - resolver cert paths
    # ============================================================
    # Generujemy fejkowe certy LE w letsencrypt/live/<host>/{fullchain,privkey}.pem
    # i sprawdzamy czy 30-render-bpp-vhosts.sh wybiera wlasciwa sciezke
    # (per-host > canonical/SAN > manual fallback).

    # KAZDY scenariusz dostaje WLASNE drzewo katalogow, montowane pod ta sama
    # sciezka w kontenerze. NIE WOLNO tego uproscic do jednego katalogu
    # modyfikowanego miedzy przebiegami (`rm` + kolejny `docker run`) —
    # na macOS (Docker Desktop / OrbStack) cache atrybutow bind-mounta jest
    # WSPOLDZIELONY MIEDZY KONTENERAMI i po usunieciu pliku na hoscie kolejny
    # kontener dostaje NIESWIEZY, pozytywny `stat`:
    #     ls  (readdir) -> katalog pusty      (swieze)
    #     [ -f ] (stat) -> prawda             (z cache)
    #     fopen         -> ENOENT             (prawda o dysku)
    # 30-render-bpp-vhosts.sh wybiera sciezke certu wlasnie przez `[ -f ]`,
    # wiec renderowal LE-owy vhost dla nieistniejacego certu, a `nginx -t`
    # wywracal sie na [emerg] cannot load certificate. Test 14e byl przez to
    # czerwony na macOS i zielony w CI (Linux — bind-mount bez cache'u).
    # Sprawdzone eksperymentalnie 2026-08-05; `sleep` NIE pomaga (cache
    # unieważnia sie przy dostepie, nie po czasie).
    mkdir -p "$ngx_dir/le-per-host/live" "$ngx_dir/le-canonical/live" \
             "$ngx_dir/le-none/live"

    docker run --rm -v "$ngx_dir/le-per-host:/le" --entrypoint sh nginx:1.30.2 -c '
        apt-get update >/dev/null 2>&1 && apt-get install -y openssl >/dev/null 2>&1
        for h in bpp.federacja.pl bpp.wizja.pl bpp.ufam.pl; do
            mkdir -p "/le/live/$h"
            openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
                -keyout "/le/live/$h/privkey.pem" -out "/le/live/$h/fullchain.pem" \
                -subj "/CN=$h" >/dev/null 2>&1
        done
        # openssl leci tu jako ROOT, wiec privkey.pem powstaje z trybem 0600
        # root:root. Kopia host-side ponizej robiona jest jako zwykly user i na
        # LINUKSIE dostaje "cp: cannot open ... privkey.pem: Permission denied".
        # Na macOS (Docker Desktop / OrbStack) bind-mount pokazuje pliki jako
        # wlasnosc uzytkownika hosta, wiec tam przechodzi — ta sama asymetria
        # macOS/Linux, ktora CLAUDE.md opisuje przy uprawnieniach kluczy LE.
        # Certy sa jednorazowe i wyrzucane, wiec rozluznienie trybu jest tu
        # bezpieczne; identyczny zabieg (chmod -R a+rX) robi scripts/test-waf.sh.
        chmod -R a+rX /le
    ' || { fail "stub LE cert generation"; rm_rf_root "$ngx_dir"; return; }

    # Kopia host-side na NOWA sciezke — zaden kontener jej wczesniej nie
    # stat-owal, wiec nie ma czego serwowac z cache'u. `le-none` zostaje puste.
    cp -R "$ngx_dir/le-per-host/live/bpp.federacja.pl" \
          "$ngx_dir/le-canonical/live/bpp.federacja.pl"

    # --- Test 14c: per-host LE certy obecne dla wszystkich hostow ---
    rm -f "$ngx_dir/out"/vhost-*.conf "$ngx_dir/out/rendered-default.conf"
    local out_c
    out_c=$(_run_nginx_t "$ngx_dir" \
        -e DJANGO_BPP_HOSTNAMES="bpp.federacja.pl,bpp.wizja.pl,bpp.ufam.pl" \
        -e DJANGO_BPP_SSL_MODE=letsencrypt \
        -v "$ngx_dir/le-per-host:/etc/letsencrypt:ro" \
        -v "$ngx_dir/out:/out" 2>&1 || true)
    if echo "$out_c" | grep -q "syntax is ok" && echo "$out_c" | grep -q "test is successful"; then
        pass "nginx -t (LE per-host)"
        # Kazdy vhost powinien wskazywac na sciezke LE swojego hosta
        for h in bpp.federacja.pl bpp.wizja.pl bpp.ufam.pl; do
            local vh="$ngx_dir/out/vhost-$h.conf"
            assert_file_contains "vhost $h: ssl_certificate -> /etc/letsencrypt/live/$h/fullchain.pem" \
                "/etc/letsencrypt/live/$h/fullchain.pem" "$vh"
            assert_file_contains "vhost $h: ssl_certificate_key -> /etc/letsencrypt/live/$h/privkey.pem" \
                "/etc/letsencrypt/live/$h/privkey.pem" "$vh"
            assert_file_not_contains "vhost $h: nie uzywa manual cert" \
                "/etc/ssl/private" "$vh"
        done
    else
        fail "nginx -t (LE per-host)"
        printf '    %s\n' "${out_c//$'\n'/$'\n    '}"
    fi

    # --- Test 14d: SAN — tylko canonical (pierwszy host) ma LE cert ---
    # Drzewo `le-canonical` ma WYLACZNIE canonical (przygotowane wyzej, nie
    # przez kasowanie w locie — patrz komentarz o cache'u bind-mounta).
    # Wszystkie 3 vhosty powinny wskazywac na canonical fullchain.
    rm -f "$ngx_dir/out"/vhost-*.conf "$ngx_dir/out/rendered-default.conf"
    local out_d
    out_d=$(_run_nginx_t "$ngx_dir" \
        -e DJANGO_BPP_HOSTNAMES="bpp.federacja.pl,bpp.wizja.pl,bpp.ufam.pl" \
        -e DJANGO_BPP_SSL_MODE=letsencrypt \
        -v "$ngx_dir/le-canonical:/etc/letsencrypt:ro" \
        -v "$ngx_dir/out:/out" 2>&1 || true)
    if echo "$out_d" | grep -q "syntax is ok" && echo "$out_d" | grep -q "test is successful"; then
        pass "nginx -t (LE SAN — canonical only)"
        # Canonical powinien uzywac swojego LE; pozostale 2 fallbackuja na canonical
        assert_file_contains "vhost canonical: LE per-host" \
            "/etc/letsencrypt/live/bpp.federacja.pl/fullchain.pem" \
            "$ngx_dir/out/vhost-bpp.federacja.pl.conf"
        assert_file_contains "vhost wizja: SAN fallback na canonical LE" \
            "/etc/letsencrypt/live/bpp.federacja.pl/fullchain.pem" \
            "$ngx_dir/out/vhost-bpp.wizja.pl.conf"
        assert_file_contains "vhost ufam: SAN fallback na canonical LE" \
            "/etc/letsencrypt/live/bpp.federacja.pl/fullchain.pem" \
            "$ngx_dir/out/vhost-bpp.ufam.pl.conf"
    else
        fail "nginx -t (LE SAN)"
        printf '    %s\n' "${out_d//$'\n'/$'\n    '}"
    fi

    # --- Test 14e: SSL_MODE=letsencrypt ale BRAK LE certow -> fallback manual ---
    # Soft-fallback to manual paths zeby nginx wstal na snakeoil zanim user
    # wystawi LE cert (typowy first-deploy scenariusz).
    # Drzewo `le-none` jest puste OD POCZATKU — celowo, zamiast kasowac certy
    # z drzewa uzytego przez poprzedni kontener (patrz komentarz o cache'u).
    rm -f "$ngx_dir/out"/vhost-*.conf "$ngx_dir/out/rendered-default.conf"
    local out_e
    out_e=$(_run_nginx_t "$ngx_dir" \
        -e DJANGO_BPP_HOSTNAMES="bpp.federacja.pl,bpp.wizja.pl,bpp.ufam.pl" \
        -e DJANGO_BPP_SSL_MODE=letsencrypt \
        -v "$ngx_dir/le-none:/etc/letsencrypt:ro" \
        -v "$ngx_dir/out:/out" 2>&1 || true)
    if echo "$out_e" | grep -q "syntax is ok" && echo "$out_e" | grep -q "test is successful"; then
        pass "nginx -t (LE mode, brak certow -> fallback manual)"
        # Wszystkie vhosty powinny uzywac manual per-host certow ($ngx_dir/ssl/<h>/)
        for h in bpp.federacja.pl bpp.wizja.pl bpp.ufam.pl; do
            assert_file_contains "vhost $h: fallback na manual per-host (mode=letsencrypt, brak LE)" \
                "/etc/ssl/private/$h/cert.pem" "$ngx_dir/out/vhost-$h.conf"
            assert_file_not_contains "vhost $h: nie zostawil LE path" \
                "/etc/letsencrypt/" "$ngx_dir/out/vhost-$h.conf"
        done
    else
        fail "nginx -t (LE mode, fallback manual)"
        printf '    %s\n' "${out_e//$'\n'/$'\n    '}"
    fi

    rm_rf_root "$ngx_dir"
}

# ============================================================
# TEST 15: nginx runtime — startuje, nasluchuje, proxuje do appservera
# ============================================================
# Stawia siec docker, fake-appserver (Python http.server echoujacy Host header)
# i prawdziwego nginx-a z naszym configiem. Sprawdza dwa scenariusze:
#   15a) single-host legacy: DJANGO_BPP_HOSTNAME=legacy.example.org + ssl/cert.pem
#   15b) multi-host:        DJANGO_BPP_HOSTNAMES=3 hosty + ssl/<host>/cert.pem
# Curl-em weryfikuje:
#   - HTTP /healthz catch-all (200)
#   - HTTP znany host -> 301 redirect
#   - HTTP nieznany host -> 444 (drop)
#   - HTTPS znany SNI -> proxy do appservera (body zawiera Host header)
#   - HTTPS nieznany SNI -> ssl_reject_handshake
# ============================================================

test_nginx_runtime() {
    yellow "=== Test 15: nginx runtime — start, listen, proxy ==="

    if ! command -v docker >/dev/null 2>&1; then
        skip_or_fail "docker niedostepny — pomijam runtime"
        return
    fi
    local docker_os
    docker_os=$(docker info --format '{{.OSType}}' 2>/dev/null || true)
    if [ -z "$docker_os" ]; then
        skip_or_fail "docker daemon niedostepny — pomijam runtime"
        return
    fi
    if [ "$docker_os" != "linux" ]; then
        skip_or_fail "docker daemon w trybie '$docker_os' (nie linux) — pomijam runtime"
        return
    fi
    if ! command -v curl >/dev/null 2>&1; then
        skip_or_fail "curl niedostepny — pomijam runtime"
        return
    fi

    local ngx_dir net_name nginx_cid app_cid
    ngx_dir=$(mktemp -d)
    net_name="bpp-test-net-$$"
    nginx_cid=""
    app_cid=""

    _runtime_cleanup() {
        if [ -n "$nginx_cid" ]; then
            docker stop -t 1 "$nginx_cid" >/dev/null 2>&1 || true
        fi
        if [ -n "$app_cid" ]; then
            docker stop -t 1 "$app_cid" >/dev/null 2>&1 || true
        fi
        docker network rm "$net_name" >/dev/null 2>&1 || true
        rm_rf_root "$ngx_dir"
    }
    trap _runtime_cleanup RETURN

    # Setup mountow webservera
    mkdir -p "$ngx_dir/templates" "$ngx_dir/conf.d" "$ngx_dir/bpp-templates" \
             "$ngx_dir/entrypoint" "$ngx_dir/ssl" "$ngx_dir/html" "$ngx_dir/nginx-shared"
    cp "$REPO_DIR/defaults/webserver/default.conf.template"   "$ngx_dir/templates/"
    cp "$REPO_DIR/defaults/webserver/00-log-format.conf"      "$ngx_dir/conf.d/"
    cp "$REPO_DIR/defaults/webserver/security-headers.conf"   "$ngx_dir/conf.d/"
    cp "$REPO_DIR/defaults/webserver/_bpp-locations.conf"     "$ngx_dir/bpp-templates/"
    cp "$REPO_DIR/defaults/webserver/vhost.conf.template"     "$ngx_dir/bpp-templates/"
    cp "$REPO_DIR/defaults/webserver/30-render-bpp-vhosts.sh" "$ngx_dir/entrypoint/"
    cp "$REPO_DIR/defaults/webserver/25-render-bpp-limits.sh"  "$ngx_dir/entrypoint/"
    cp "$REPO_DIR/defaults/webserver/99-bpp-nginx2root-guard.sh" "$ngx_dir/entrypoint/"
    cp "$REPO_DIR/defaults/webserver/maintenance.html"        "$ngx_dir/html/"
    chmod +x "$ngx_dir/entrypoint/30-render-bpp-vhosts.sh"
    chmod +x "$ngx_dir/entrypoint/25-render-bpp-limits.sh"
    chmod +x "$ngx_dir/entrypoint/99-bpp-nginx2root-guard.sh"

    # Generuj certy: legacy ssl/{cert,key}.pem + per-host ssl/<h>/{cert,key}.pem
    docker run --rm -v "$ngx_dir/ssl:/ssl" --entrypoint sh nginx:1.30.2 -c '
        apt-get update >/dev/null 2>&1 && apt-get install -y openssl >/dev/null 2>&1
        openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
            -keyout /ssl/key.pem -out /ssl/cert.pem \
            -subj "/CN=legacy.example.org" >/dev/null 2>&1
        for h in bpp.federacja.pl bpp.wizja.pl bpp.ufam.pl; do
            mkdir -p /ssl/$h
            openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
                -keyout /ssl/$h/key.pem -out /ssl/$h/cert.pem \
                -subj "/CN=$h" >/dev/null 2>&1
        done
    ' || { fail "cert generation"; return; }

    docker network create "$net_name" >/dev/null

    # Fake appserver: Python http.server echo-ujacy Host/X-Forwarded-Host/Path.
    # network-alias=appserver pozwala nginx-owi dosiegnac kontener pod nazwa
    # zgodna z naszym configiem (set $upstream_appserver appserver;).
    local pyscript
    pyscript=$(cat <<'PYEOF'
from http.server import BaseHTTPRequestHandler, HTTPServer
class H(BaseHTTPRequestHandler):
    def do_GET(self):
        body = ("OK\n"
                + "Host: " + self.headers.get("Host","?") + "\n"
                + "XFH: " + self.headers.get("X-Forwarded-Host","?") + "\n"
                + "Path: " + self.path + "\n").encode()
        self.send_response(200)
        self.send_header("Content-Type","text/plain")
        self.send_header("Content-Length",str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *a, **k): pass
HTTPServer(("0.0.0.0",8000),H).serve_forever()
PYEOF
)
    app_cid=$(docker run -d --rm \
        --network "$net_name" --network-alias appserver \
        --name "fake-appserver-$$" \
        python:3-alpine python -c "$pyscript")
    sleep 2

    # Helper: startuje nginx-a, czeka na healthz, drukuje "cid port_80 port_443" na
    # stdout. Caller parsuje przez `read`. Konieczne bo `$(_runtime_start_nginx)`
    # uruchamia subshell — zmiana globalnej $nginx_cid w funkcji nie propagowalaby
    # sie do parenta. Explicit `-p` (a nie -P) bo nginx image EXPOSE-uje tylko 80.
    # Webroot dla ACME challenge - zawsze mountowany. Pusty dla 15a/15b
    # (curl-e nie probuja ACME). 15c pre-stage-uje plik przed startem nginx-a.
    mkdir -p "$ngx_dir/webroot/.well-known/acme-challenge"

    _runtime_start_nginx() {
        local hostnames="$1" single_host="$2"
        local cid p80 p443
        cid=$(docker run -d --rm --network "$net_name" \
            -p "127.0.0.1:0:80/tcp" \
            -p "127.0.0.1:0:443/tcp" \
            -v "$ngx_dir/templates/default.conf.template:/etc/nginx/templates/default.conf.template:ro" \
            -v "$ngx_dir/conf.d/00-log-format.conf:/etc/nginx/conf.d/00-log-format.conf:ro" \
            -v "$ngx_dir/conf.d/security-headers.conf:/etc/nginx/conf.d/security-headers.conf:ro" \
            -v "$ngx_dir/bpp-templates/_bpp-locations.conf:/etc/nginx/bpp-templates/_bpp-locations.conf:ro" \
            -v "$ngx_dir/bpp-templates/vhost.conf.template:/etc/nginx/bpp-templates/vhost.conf.template:ro" \
            -v "$ngx_dir/entrypoint/30-render-bpp-vhosts.sh:/docker-entrypoint.d/30-render-bpp-vhosts.sh:ro" \
            -v "$ngx_dir/entrypoint/25-render-bpp-limits.sh:/docker-entrypoint.d/25-render-bpp-limits.sh:ro" \
        -v "$ngx_dir/entrypoint/99-bpp-nginx2root-guard.sh:/docker-entrypoint.d/99-bpp-nginx2root-guard.sh:ro" \
            -v "$ngx_dir/ssl:/etc/ssl/private:ro" \
            -v "$ngx_dir/nginx-shared:/var/log/nginx-shared" \
            -v "$ngx_dir/webroot:/var/www/certbot:ro" \
            -v "$ngx_dir/html/maintenance.html:/usr/share/nginx/html/maintenance.html:ro" \
            -e NGINX_ENVSUBST_FILTER=DJANGO_BPP_ \
            -e DJANGO_BPP_HOSTNAMES="$hostnames" \
            -e DJANGO_BPP_HOSTNAME="$single_host" \
            nginx:1.30.2) || return 1
        if [ -z "$cid" ]; then return 1; fi
        for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
            p80=$(docker port "$cid" 80/tcp 2>/dev/null | head -1 | sed 's/.*://')
            if [ -n "$p80" ] && curl -sf "http://127.0.0.1:$p80/healthz" >/dev/null 2>&1; then
                p443=$(docker port "$cid" 443/tcp 2>/dev/null | head -1 | sed 's/.*://')
                echo "$cid $p80 $p443"
                return 0
            fi
            sleep 1
        done
        docker stop -t 1 "$cid" >/dev/null 2>&1 || true
        return 1
    }

    _runtime_stop_nginx() {
        if [ -n "$nginx_cid" ]; then
            docker stop -t 1 "$nginx_cid" >/dev/null 2>&1 || true
            nginx_cid=""
        fi
    }

    # ==== 15a: single-host legacy ====
    yellow "  -- 15a: single-host (DJANGO_BPP_HOSTNAME=legacy.example.org) --"
    local port_80 port_443 code body h start_out
    start_out=$(_runtime_start_nginx "" "legacy.example.org") || {
        fail "single-host nginx nie wstal w 15s"
        return
    }
    read -r nginx_cid port_80 port_443 <<< "$start_out"
    pass "single-host nginx wstal i odpowiada na /healthz"

    code=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$port_80/healthz" || true)
    if [ "$code" = "200" ]; then pass "HTTP /healthz catch-all -> 200"
    else fail "HTTP /healthz: got '$code'"; fi

    code=$(curl -s -o /dev/null -w '%{http_code}' -H "Host: legacy.example.org" "http://127.0.0.1:$port_80/" || true)
    if [ "$code" = "301" ]; then pass "HTTP legacy.example.org -> 301"
    else fail "HTTP legacy redirect: got '$code'"; fi

    # 444 zamyka polaczenie bez odpowiedzi → curl: http_code=000 + non-zero exit.
    # `|| true` chroni przed set -e; samo "000" w stdout wystarczy do detekcji.
    code=$(curl -s -o /dev/null -w '%{http_code}' -H "Host: unknown.example" "http://127.0.0.1:$port_80/" 2>/dev/null || true)
    if [ "$code" = "000" ]; then pass "HTTP unknown.example -> drop (444)"
    else fail "HTTP unknown.example: got '$code'"; fi

    body=$(curl -sk --resolve "legacy.example.org:$port_443:127.0.0.1" "https://legacy.example.org:$port_443/some/path" || true)
    if echo "$body" | grep -q "Host: legacy.example.org" && echo "$body" | grep -q "Path: /some/path"; then
        pass "HTTPS legacy.example.org -> proxy do appservera (Host + Path)"
    else
        fail "HTTPS legacy: nieoczekiwana odpowiedz: $(echo "$body" | head -c 200)"
    fi

    if curl -sk --resolve "unknown.example:$port_443:127.0.0.1" "https://unknown.example:$port_443/" >/dev/null 2>&1; then
        fail "HTTPS unknown.example: oczekiwany ssl_reject_handshake"
    else
        pass "HTTPS unknown.example -> ssl_reject_handshake"
    fi

    _runtime_stop_nginx

    # ==== 15b: multi-host (3 hosty) ====
    yellow "  -- 15b: multi-host (DJANGO_BPP_HOSTNAMES=federacja+wizja+ufam) --"
    start_out=$(_runtime_start_nginx "bpp.federacja.pl,bpp.wizja.pl,bpp.ufam.pl" "") || {
        fail "multi-host nginx nie wstal w 15s"
        return
    }
    read -r nginx_cid port_80 port_443 <<< "$start_out"
    pass "multi-host nginx wstal i odpowiada na /healthz"

    for h in bpp.federacja.pl bpp.wizja.pl bpp.ufam.pl; do
        body=$(curl -sk --resolve "$h:$port_443:127.0.0.1" "https://$h:$port_443/x" || true)
        if echo "$body" | grep -q "Host: $h"; then
            pass "HTTPS $h -> proxy z Host: $h"
        else
            fail "HTTPS $h: $(echo "$body" | head -c 200)"
        fi

        code=$(curl -s -o /dev/null -w '%{http_code}' -H "Host: $h" "http://127.0.0.1:$port_80/" || true)
        if [ "$code" = "301" ]; then pass "HTTP $h -> 301"
        else fail "HTTP $h: got '$code'"; fi
    done

    if curl -sk --resolve "intruder.example:$port_443:127.0.0.1" "https://intruder.example:$port_443/" >/dev/null 2>&1; then
        fail "HTTPS intruder.example w multi-host: oczekiwany reject"
    else
        pass "HTTPS intruder.example -> reject (multi-host)"
    fi

    _runtime_stop_nginx

    # ==== 15c: ACME challenge serwowany z webroot, redirect dla pozostalych ====
    # Krytyczna asercja: location /.well-known/acme-challenge/ jest umieszczony
    # PRZED redirectem na HTTPS (longest-prefix match) i serwuje pliki z
    # webroot zamiast zwracac 301. Bez tego LE-walidacja by nie zadzialala.
    yellow "  -- 15c: ACME challenge serwowany z webroot --"
    # Pre-stage challenge file (reuzywamy nginx_dir/webroot ktory jest mount-em).
    local token="bpp-test-token-$$"
    local content="bpp-test-challenge-content-$$"
    echo -n "$content" > "$ngx_dir/webroot/.well-known/acme-challenge/$token"

    start_out=$(_runtime_start_nginx "" "acme.example.org") || {
        fail "ACME-test nginx nie wstal w 15s"
        return
    }
    read -r nginx_cid port_80 port_443 <<< "$start_out"
    pass "ACME-test nginx wstal"

    # Trzeba podpisac cert dla acme.example.org pod 15a/15b uzywaja innych
    # hostow, wiec generujemy ad-hoc snakeoil w istniejacym ssl/ - ale dla
    # 15c interesuje nas tylko port 80 (HTTP), wiec pomijamy.

    # Krok 1: ACME challenge -> 200 + content
    local probe_url="http://127.0.0.1:$port_80/.well-known/acme-challenge/$token"
    code=$(curl -s -o /dev/null -w '%{http_code}' -H "Host: acme.example.org" "$probe_url" || true)
    if [ "$code" = "200" ]; then
        pass "GET /.well-known/acme-challenge/<token> -> 200 (zamiast 301)"
    else
        fail "ACME challenge: oczekiwane 200, otrzymano '$code'"
    fi
    body=$(curl -s -H "Host: acme.example.org" "$probe_url" || true)
    if [ "$body" = "$content" ]; then
        pass "GET ACME challenge: tresc pasuje do pliku w webroot"
    else
        fail "ACME challenge body: oczekiwano '$content', otrzymano '$body'"
    fi

    # Krok 2: nieistniejacy ACME token -> 404 (location matchuje, plik nie ma)
    code=$(curl -s -o /dev/null -w '%{http_code}' -H "Host: acme.example.org" \
        "http://127.0.0.1:$port_80/.well-known/acme-challenge/missing-$$" || true)
    if [ "$code" = "404" ]; then
        pass "GET /.well-known/acme-challenge/missing -> 404 (NIE 301)"
    else
        fail "ACME missing: oczekiwane 404, otrzymano '$code' (mogl byc 301 jesli location jest po redirecie)"
    fi

    # Krok 3: inne path-e dalej dostaja 301 - location bloku nie zaburzyl reszty
    code=$(curl -s -o /dev/null -w '%{http_code}' -H "Host: acme.example.org" \
        "http://127.0.0.1:$port_80/admin/" || true)
    if [ "$code" = "301" ]; then
        pass "GET /admin/ wciaz dostaje 301 (redirect na HTTPS dziala)"
    else
        fail "GET /admin/: oczekiwane 301, otrzymano '$code'"
    fi

    _runtime_stop_nginx

    # ==== 15d: /.well-known/ przechodzi na HTTPS, ukryte pliki dalej blokowane ====
    # Regresja, ktora juz raz wystapila na produkcji: `location ~ /\.` (blokada
    # plikow ukrytych) to REGEX, a regexy w nginksie maja pierwszenstwo przed
    # zwyklymi prefiksami — wiec przechwytywal /.well-known/ i zwracal 403.
    # Skutek: metadane serwera autoryzacji OAuth (RFC 8414) byly nieosiagalne i
    # discovery klienta MCP padalo przed logowaniem. Lekarstwo to modyfikator
    # `^~`, ktory stawia prefiks PONAD regexami.
    #
    # Ten test pilnuje OBU stron kontraktu naraz — samo "przepusc .well-known"
    # dalo by sie spelnic kasujac blokade plikow ukrytych, co byloby regresja
    # bezpieczenstwa. Dlatego .git/.env musza dalej dostawac 403.
    yellow "  -- 15d: /.well-known/ (OAuth discovery) vs blokada plikow ukrytych --"
    start_out=$(_runtime_start_nginx "" "legacy.example.org") || {
        fail "well-known-test nginx nie wstal w 15s"
        return
    }
    read -r nginx_cid port_80 port_443 <<< "$start_out"

    # Metadane AS MUSZA dojsc do Django (nie 403). Appserver echo-uje Path,
    # wiec sprawdzamy takze, ze sciezka dolecila w calosci — samo 200 moglo by
    # pochodzic z przypadkowego statycznego pliku.
    body=$(curl -sk --resolve "legacy.example.org:$port_443:127.0.0.1" \
        "https://legacy.example.org:$port_443/.well-known/oauth-authorization-server" || true)
    if echo "$body" | grep -q "Path: /.well-known/oauth-authorization-server"; then
        pass "HTTPS /.well-known/oauth-authorization-server -> proxy do appservera"
    else
        fail "well-known OAuth: oczekiwano proxy, otrzymano: $(echo "$body" | head -c 200)"
    fi

    # Blokada plikow ukrytych MUSI przetrwac wyjatek na .well-known.
    #
    # Akceptujemy DWA wyniki, bo `_bpp-locations.conf` ma
    # `error_page 403 = @odrzuc_bez_odpowiedzi` — kazde 403 (i to z `deny all`,
    # i to od ModSecurity) jest zamieniane na 444, czyli zamkniecie polaczenia
    # bez odpowiedzi. curl raportuje wtedy kod `000`. To NIE jest oslabienie
    # blokady, tylko jej wzmocnienie: skaner nie dostaje ani kodu, ani naglowkow.
    # Samo `403` zostaje na liscie na wypadek, gdyby ktos wylaczyl `error_page`.
    #
    # Istotne, ze test dopuszcza `000` DOPIERO tutaj: asercja wyzej sprawdzila,
    # ze ten sam nginx odpowiada 200 na legalna sciezke, wiec `000` nie moze
    # oznaczac "serwer nie wstal".
    for hidden in "/.git/config" "/.env"; do
        code=$(curl -sk -o /dev/null -w '%{http_code}' \
            --resolve "legacy.example.org:$port_443:127.0.0.1" \
            "https://legacy.example.org:$port_443$hidden" || true)
        if [ "$code" = "403" ] || [ "$code" = "000" ]; then
            pass "HTTPS $hidden -> zablokowane (kod '$code')"
        else
            fail "$hidden: oczekiwane 403 lub zerwane polaczenie, otrzymano '$code' (blokada oslabiona!)"
        fi
    done

    # cleanup via trap RETURN
}

# ============================================================
# TEST: configure-resources — staly cap + uslugi zmienne
# ============================================================
# Capy fixed sa niezalezne od RAM hosta, wiec asercja jest deterministyczna
# na kazdym runnerze (wyjatek: alloy i grafana, 320m ponizej 14 GB, wyzej 512m). Uslugi zmienne sprawdzamy tylko na obecnosc (wartosc
# zalezy od RAM hosta / sciezki overcommit przy <12 GB).
test_configure_resources() {
    echo "TEST: configure-resources — staly cap + uslugi zmienne"
    local cfg
    cfg=$(mktemp -d)
    printf 'BPP_CONFIGS_DIR=%s\n' "$cfg" > "$cfg/.env"

    # 4 zmienne MEM + 7 CPU = 11 promptow; karmimy nadmiarem pustych linii.
    if ! printf '\n%.0s' {1..20} \
        | BPP_CONFIGS_DIR="$cfg" bash "$REPO_DIR/scripts/configure-resources.sh" >/dev/null 2>&1; then
        fail "configure-resources zwrocil blad"
        rm -rf "$cfg"; return
    fi

    assert_file_contains "redis cap 1g"      "REDIS_MEM_LIMIT=1024m"  "$cfg/.env"
    assert_file_contains "alloy cap 320m/512m" "^ALLOY_MEM_LIMIT=\(320\|512\)m$"   "$cfg/.env"
    assert_file_contains "loki cap 512m"     "LOKI_MEM_LIMIT=512m"    "$cfg/.env"
    assert_file_contains "flower cap 128m"   "FLOWER_MEM_LIMIT=128m"  "$cfg/.env"
    assert_file_contains "netdata cap 768m"  "NETDATA_MEM_LIMIT=768m" "$cfg/.env"
    # CPU netdaty zalezy od liczby rdzeni runnera - sprawdzamy tylko minimum 1.0.
    local nd_cpu
    nd_cpu=$(grep '^NETDATA_CPU_LIMIT=' "$cfg/.env" | cut -d= -f2 || true)
    if [ -n "$nd_cpu" ] && LC_ALL=C awk -v v="$nd_cpu" 'BEGIN { exit (v >= 1.0) ? 0 : 1 }'; then
        pass "netdata CPU >= 1.0 ($nd_cpu)"
    else
        fail "netdata CPU >= 1.0 (jest: '${nd_cpu}')"
    fi
    local rd_cpu
    rd_cpu=$(grep '^REDIS_CPU_LIMIT=' "$cfg/.env" | cut -d= -f2 || true)
    if [ -n "$rd_cpu" ] && LC_ALL=C awk -v v="$rd_cpu" 'BEGIN { exit (v >= 1.0) ? 0 : 1 }'; then
        pass "redis CPU >= 1.0 ($rd_cpu)"
    else
        fail "redis CPU >= 1.0 (jest: '${rd_cpu}')"
    fi
    assert_file_contains "grafana cap 320m/512m" "^GRAFANA_MEM_LIMIT=\(320\|512\)m$" "$cfg/.env"
    assert_file_contains "umami cap 512m"    "UMAMI_MEM_LIMIT=512m"   "$cfg/.env"
    assert_file_contains "umami-db cap 192m" "UMAMI_DB_MEM_LIMIT=192m" "$cfg/.env"
    assert_file_contains "dozzle cap 64m"    "DOZZLE_MEM_LIMIT=64m"   "$cfg/.env"
    # pgbouncer usuniety z deploymentu — configure-resources nie moze go wskrzeszac.
    assert_file_not_contains "bez limitow pgbouncera" "PGBOUNCER_" "$cfg/.env"
    assert_file_not_contains "brak UNKNOWN_*"  "UNKNOWN_MEM_LIMIT="      "$cfg/.env"
    assert_file_contains "appserver obecny"  "APPSERVER_MEM_LIMIT="   "$cfg/.env"
    assert_file_contains "dbserver obecny"   "DBSERVER_MEM_LIMIT="    "$cfg/.env"
    # Po konsolidacji+renamie: jeden worker `workerserver` -> WORKER_MEM_LIMIT
    # (obie kolejki); stare WORKER_GENERAL_*/WORKER_DENORM_* znikaja.
    assert_file_contains "worker obecny"     "WORKER_MEM_LIMIT="      "$cfg/.env"
    assert_file_not_contains "brak worker-general" "WORKER_GENERAL_MEM_LIMIT=" "$cfg/.env"
    assert_file_not_contains "brak worker-denorm"  "WORKER_DENORM_MEM_LIMIT="  "$cfg/.env"
    assert_file_contains "redis maxmemory 819mb" "REDIS_MAXMEMORY=819mb" "$cfg/.env"
    # CPU pisany tylko dla 6 uslug zmiennych/wybranych; fixed-only nie dostaja CPU.
    assert_file_contains "dbserver CPU obecny"   "DBSERVER_CPU_LIMIT="   "$cfg/.env"
    assert_file_contains "worker CPU obecny"     "WORKER_CPU_LIMIT="     "$cfg/.env"
    assert_file_not_contains "flower bez CPU"    "FLOWER_CPU_LIMIT="     "$cfg/.env"

    rm -rf "$cfg"
}

# ============================================================
# TEST: configure-resources — konsolidacja+rename workerow
# ============================================================
# Stary .env (sprzed konsolidacji) ma WORKER_GENERAL_*/WORKER_DENORM_*. Re-run
# configure-resources zapisuje jeden WORKER_* i usuwa wszystkie stare nazwy.
test_configure_resources_worker_consolidation() {
    echo "TEST: configure-resources — konsolidacja+rename workerow (WORKER_*)"
    local cfg
    cfg=$(mktemp -d)
    {
        printf 'BPP_CONFIGS_DIR=%s\n' "$cfg"
        printf 'WORKER_GENERAL_MEM_LIMIT=1700m\n'
        printf 'WORKER_GENERAL_CPU_LIMIT=2.0\n'
        printf 'WORKER_DENORM_MEM_LIMIT=1500m\n'
        printf 'WORKER_DENORM_CPU_LIMIT=1.0\n'
    } > "$cfg/.env"

    if ! printf '\n%.0s' {1..20} \
        | BPP_CONFIGS_DIR="$cfg" bash "$REPO_DIR/scripts/configure-resources.sh" >/dev/null 2>&1; then
        fail "configure-resources zwrocil blad"
        rm -rf "$cfg"; return
    fi

    assert_file_contains     "nowy WORKER_MEM_LIMIT"     "WORKER_MEM_LIMIT="         "$cfg/.env"
    assert_file_not_contains "stary GENERAL usuniety"    "WORKER_GENERAL_MEM_LIMIT=" "$cfg/.env"
    assert_file_not_contains "stary GENERAL CPU usuniety" "WORKER_GENERAL_CPU_LIMIT=" "$cfg/.env"
    assert_file_not_contains "stary DENORM usuniety"     "WORKER_DENORM_MEM_LIMIT="  "$cfg/.env"
    assert_file_not_contains "stary DENORM CPU usuniety" "WORKER_DENORM_CPU_LIMIT="  "$cfg/.env"

    rm -rf "$cfg"
}

# ============================================================
# TEST: init-configs — ALTCHA (klucz HMAC + flaga captchy) w swiezym .env
# ============================================================
# Captcha zgloszen publikacji jest bezwartosciowa bez losowego klucza HMAC
# (znany klucz => wyzwanie da sie podrobic), wiec swiezy .env musi dostac oba.
test_init_configs_generates_altcha() {
    yellow "=== Test: init-configs generuje ALTCHA_HMAC_KEY + ZGLOS_CAPTCHA_ENABLED ==="

    setup_temp
    mkdir -p "$CONFIG_DIR"

    make -C "$REPO_COPY" init-configs BPP_CONFIGS_DIR="$CONFIG_DIR" >/dev/null 2>&1

    assert_file_contains "ZGLOS_CAPTCHA_ENABLED=1 w .env" \
        "ZGLOS_CAPTCHA_ENABLED=1" "$CONFIG_DIR/.env"

    # `|| true`: pod `set -e` puste grep (=1) ubiloby caly przebieg testow
    # zamiast zaraportowac FAIL ponizej.
    local key
    key=$(grep '^ALTCHA_HMAC_KEY=' "$CONFIG_DIR/.env" | cut -d= -f2 || true)
    # 32 bajty losowe = 64 znaki hex (openssl rand -hex 32).
    if printf '%s' "$key" | grep -qE '^[0-9a-f]{64}$'; then
        pass "ALTCHA_HMAC_KEY to 64 znaki hex"
    else
        fail "ALTCHA_HMAC_KEY to 64 znaki hex (jest: '${key}')"
    fi

    cleanup_temp
}

# ============================================================
# TEST: ensure-config-files — self-heal ALTCHA na starym .env
# ============================================================
# `git pull && make up` na .env sprzed captchy musi zapalic ja bez recznego kroku
# (regula kompatybilnosci wstecznej z CLAUDE.md). Jednoczesnie: klucz nie moze sie
# regenerowac przy kazdym `make up` (rotacja = uniewaznienie wyzwan w locie), a
# swiadome ZGLOS_CAPTCHA_ENABLED=0 musi przezyc upgrade.
# ============================================================
# TEST: retencja Loki — migracja do .env i render z force-syncem
# ============================================================
# local-config.yaml przeszedl z copy_if_missing na render+force-sync. Jedyne,
# co temu do tej pory stalo na przeszkodzie, to retencja per-stream, ktora
# docs/monitoring/logowanie.md wprost kazalo edytowac w tym pliku. Wartosci sa
# teraz w .env, a migracja MUSI je wyluskac ze STAREGO yamla — wpisanie stalej
# z repo po cichu przestawiloby operatorowi retencje przy `git pull && make up`.
# ============================================================

test_rclone_single_source_of_truth() {
    yellow "=== Test: uklad zdalnego backupu ma JEDNO zrodlo prawdy ==="

    # Zachowanie (copy-nie-sync, retencja) pokrywa scripts/test-rclone.sh,
    # ktory odpala prawdziwy backup-cycle.sh z atrapami. Tutaj pilnujemy
    # wylacznie tego, czego uruchomienie skryptu nie widzi: zeby sciezka
    # docelowa nie wrocila do Makefile'a. Do sierpnia 2026 ta sama sklejka
    # "$(date +%Y-%m)/$(date +%d)/" byla wpisana w dwoch miejscach naraz
    # (mk/rclone.mk i backup-cycle.sh) i nic nie pilnowalo ich zgodnosci.
    assert_file_not_contains "mk/rclone.mk nie sklada wlasnej sciezki dziennej" \
        'date +%d' "$REPO_DIR/mk/rclone.mk"
    assert_file_not_contains "mk/rclone.mk nie wola rclone sync" \
        'sync /backup' "$REPO_DIR/mk/rclone.mk"
    assert_file_contains "mk/rclone.mk deleguje do scripts/rclone-sync.sh" \
        'rclone-sync.sh' "$REPO_DIR/mk/rclone.mk"

    assert_file_exists "scripts/lib-rclone.sh istnieje" "$REPO_DIR/scripts/lib-rclone.sh"
    assert_file_exists "scripts/rclone-sync.sh istnieje" "$REPO_DIR/scripts/rclone-sync.sh"

    # Oba miejsca wysylajace na zdalny musza brac katalog z tej samej funkcji.
    local f
    for f in scripts/backup-cycle.sh scripts/rclone-sync.sh; do
        assert_file_contains "$f zrodluje lib-rclone.sh" \
            'lib-rclone.sh' "$REPO_DIR/$f"
        assert_file_contains "$f liczy katalog przez rclone_month_dir" \
            'rclone_month_dir' "$REPO_DIR/$f"
    done

    # scripts/test-rclone.sh musi byc w petli `make test` ORAZ w CI — inaczej
    # pokrycie rozjezdza sie po cichu (ostrzezenie nad targetem `test`).
    assert_file_contains "make test wola test-rclone.sh" \
        'test-rclone.sh' "$REPO_DIR/Makefile"
    assert_file_contains "CI wola test-rclone.sh" \
        'test-rclone.sh' "$REPO_DIR/.github/workflows/ci.yml"

    # `make rclone-config` musi isc przez skrypt, a nie wolac rclone wprost:
    # po kreatorze trzeba jeszcze wyrownac wlasciciela rclone.conf (kontener
    # jest rootem, a przenosiny serwera robi zwykly `rsync` z konta operatora).
    # Sama funkcja jest testowana naprawde w scripts/test-rclone.sh; tutaj
    # pilnujemy tylko, ze nikt nie "uproscil" targetu z powrotem do goleg
    # `docker compose exec ... rclone config`.
    assert_file_exists "scripts/rclone-config.sh istnieje" \
        "$REPO_DIR/scripts/rclone-config.sh"
    assert_file_contains "mk/rclone.mk deleguje do scripts/rclone-config.sh" \
        '/scripts/rclone-config.sh' "$REPO_DIR/mk/rclone.mk"
    assert_file_contains "rclone-config.sh wyrownuje wlasciciela configu" \
        'rclone_fix_config_owner' "$REPO_DIR/scripts/rclone-config.sh"
}

# Wycina blok JEDNEGO serwisu z pliku compose (od "  <svc>:" do nastepnego
# klucza na tym samym wcieciu) i zdejmuje linie komentarzy. Bez tego asercje
# na pliku compose nie umieja pasc: docker-compose.backup.yml jest gesto
# komentowany i te same stringi ('/var/run/docker.sock', 'pipefail') wystepuja
# w komentarzach nad asertowanymi liniami, a wzorce wspolne dla obu serwisow
# ('env_file: ...') trafiaja w sasiedni serwis. Udowodnione mutacyjnie:
# usuniecie mountu socketu, `(set -o pipefail)` z healthchecku i env_file
# z backup-runnera dawalo 0 FAIL na wersji grepujacej caly plik.
svc_block() {
    awk -v s="^  $1:" '$0 ~ s {inb=1; next} inb && /^  [a-z]/ {exit} inb' "$2" \
        | grep -v '^[[:space:]]*#'
}

# Asercja na tresci bloku serwisu (dopasowanie DOSLOWNE, grep -F).
assert_svc_contains() {
    local name="$1" needle="$2" block="$3"
    if printf '%s\n' "$block" | grep -qF -- "$needle"; then pass "$name"
    else fail "$name (brak '$needle' w bloku serwisu, bez komentarzy)"; fi
}

test_backup_runner_is_orchestrator() {
    yellow "=== Test: backup-runner jest orkiestratorem, nie kombajnem ==="

    local yml="$REPO_DIR/docker-compose.backup.yml"

    if grep -qE 'apt-get|apk add' "$yml"; then
        fail "backup-runner nadal doinstalowuje pakiety w runtime"
    else
        pass "backup-runner nie instaluje niczego w runtime"
    fi

    # Wszystkie asercje na bloku serwisu backup-runner BEZ komentarzy
    # (svc_block wyzej) - grep po calym pliku nie umial pasc.
    local runner
    runner="$(svc_block backup-runner "$yml")"
    if [ -z "$runner" ]; then
        fail "svc_block nie znalazl serwisu backup-runner w $yml"
        return
    fi
    pass "svc_block znalazl serwis backup-runner"
    assert_svc_contains "orkiestrator ma docker.sock" \
        '/var/run/docker.sock:/var/run/docker.sock' "$runner"
    assert_svc_contains "orkiestrator ma media do tarowania" \
        'media:/mediaroot:ro' "$runner"
    # Bez tego mountu `[ ! -f "$RCLONE_CONFIG" ]` w kroku 4 cyklu jest prawdziwe
    # ZAWSZE i cykl pada co noc na fail rclone-config-missing 3.
    assert_svc_contains "orkiestrator widzi config rclone (:ro)" \
        '/config/rclone:ro' "$runner"
    assert_svc_contains "orkiestrator dostaje COMPOSE_PROJECT_NAME" \
        'COMPOSE_PROJECT_NAME' "$runner"
    # Bez env_file cykl czyta same defaulty. Najgrozniejsze: operator
    # z DJANGO_BPP_RCLONE_KEEP_MONTHS= (udokumentowany wylacznik) dostaje
    # WLACZONE kasowanie zdalnych kopii. Serwis `rclone` ma wlasny env_file,
    # wiec asercja MUSI byc zakotwiczona w bloku backup-runnera.
    # shellcheck disable=SC2016  # to WZORZEC grep-a: ${...} ma zostac literalne
    assert_svc_contains "orkiestrator ma env_file" \
        'env_file: ${BPP_CONFIGS_DIR}/.env' "$runner"
    assert_svc_contains "healthcheck sonduje socket" 'docker version' "$runner"
    assert_svc_contains "healthcheck sonduje pipefail" '(set -o pipefail)' "$runner"
}

test_ofelia_timezone() {
    yellow "=== Test: Ofelia liczy harmonogramy w czasie polskim, nic w oknie DST ==="

    # Bez TZ kontener Ofelii chodzi w UTC: nocne restarty 05:00 wypadaly latem
    # o 7:00 czasu polskiego, a panel Healthchecks trzeba bylo ustawiac w UTC.
    # TZ ma byc TYLKO w serwisie ofelia (we wspolnym .env trafilby do Django
    # i Postgresa) i z fallbackiem, zeby stare .env dzialaly bez migracji.
    local block
    block="$(svc_block ofelia "$REPO_DIR/docker-compose.application.yml")"
    # shellcheck disable=SC2016  # literal ${...} z pliku compose
    assert_svc_contains "ofelia ma TZ z fallbackiem Europe/Warsaw" \
        'TZ: ${BPP_CRON_TZ:-Europe/Warsaw}' "$block"

    # W strefie z czasem letnim 02:00-03:00 raz w roku nie istnieje (marzec),
    # a raz wystepuje dwa razy (pazdziernik) -> job w tym oknie raz w roku
    # wypada albo idzie podwojnie. Format Ofelii: "s m h dom mon dow".
    local bad
    bad="$(grep -hE 'ofelia\.job-[a-z]+\.[A-Za-z0-9_-]+\.schedule:' "$REPO_DIR"/docker-compose*.yml \
        | sed -E 's/.*schedule:[[:space:]]*"?([^"]*)"?.*/\1/' \
        | awk '$3 ~ /^0?2$/' || true)"
    if [ -z "$bad" ]; then
        pass "zaden job Ofelii nie startuje miedzy 02:00 a 03:00"
    else
        fail "job Ofelii w oknie DST 02:00-03:00: $bad"
    fi
}

test_rclone_config_mount_writable() {
    yellow "=== Test: config rclone montowany read-write ==="

    # Katalog z rclone.conf NIE moze byc montowany :ro. rclone tego pliku nie
    # tylko czyta:
    #   1. `rclone config` (czyli `make rclone-config`) zapisuje go przez
    #      temp-plik + rename W TYM SAMYM katalogu — przy :ro konfiguracji nie
    #      da sie w ogole utworzyc: kazda odpowiedz w kreatorze konczy sie
    #      "Failed to save config after 10 tries: ... read-only file system",
    #      a kreator mimo to brnie dalej, wiec operator dochodzi do konca i
    #      dopiero potem odkrywa, ze nic nie powstalo.
    #   2. Po kazdym wygasnieciu access-tokenu OAuth rclone dopisuje tam nowy
    #      token — dokumentacja rclone (--config): "the configuration file must
    #      be writable, because rclone needs to update the tokens inside it".
    #      Gdzie refresh-token jest jednorazowy (Box), brak zapisu rozwala
    #      autoryzacje NA TRWALE.
    # Mount byl :ro od pierwszego commita (6514c1a, 2026-04-07), wiec
    # udokumentowany `make rclone-config` nie zadzialal ani razu.
    #
    # Od orkiestratora (Zadanie 3) sa DWA mounty tego samego katalogu w tym
    # pliku: `rclone` (serwis, ktory pisze token/config) ma go RW, a
    # `backup-runner` (orkiestrator, ktory tylko sprawdza `[ -f ... ]` przed
    # wysylka) ma go CELOWO :ro. Sprawdzenie nie moze wiec byc ani blankietowym
    # "nigdzie w pliku nie ma :ro" (legalny mount orkiestratora zapalalby
    # falszywy alarm), ani "gdziekolwiek w pliku jest mount bez :ro" — mutacja
    # ZAMIANY ROL (orkiestrator RW, serwis rclone :ro) przechodzila na zielono,
    # a to jest dokladnie regresja, dla ktorej ten test istnieje. Obie asercje
    # sa wiec kotwiczone w blokach serwisow przez svc_block.
    local yml="$REPO_DIR/docker-compose.backup.yml"

    # shellcheck disable=SC2016  # to WZORZEC grep-a: ${...} ma zostac literalne
    assert_file_contains "config rclone jest montowany" \
        '${BPP_CONFIGS_DIR}/rclone:/config/rclone' "$yml"

    local rclone_svc runner
    rclone_svc="$(svc_block rclone "$yml")"
    runner="$(svc_block backup-runner "$yml")"
    if [ -z "$rclone_svc" ] || [ -z "$runner" ]; then
        fail "svc_block nie znalazl serwisu rclone/backup-runner w $yml"
        return
    fi
    if printf '%s\n' "$rclone_svc" | grep -qE '/config/rclone$'; then
        pass "serwis rclone: config montowany read-write (bez sufiksu :ro)"
    else
        fail "serwis rclone: brak mountu /config/rclone bez :ro — make rclone-config nie zapisze pliku"
    fi
    if printf '%s\n' "$runner" | grep -qF '/config/rclone:ro'; then
        pass "backup-runner: config montowany :ro (zapis robi wylacznie serwis rclone)"
    else
        fail "backup-runner: mount /config/rclone musi miec :ro — orkiestrator tylko sprawdza [ -f ]"
    fi
}

# Polityka restartu: unless-stopped wszedzie, gdzie serwis ma dzialac stale (poza
# jednorazowym webserver-init: "no"). Z `restart: always` Docker podnosil przy kazdym
# starcie demona takze kontenery zatrzymane celowo (`docker compose stop` przed
# rebootem, prace serwisowe), wszystkie naraz i bez kolejnosci depends_on - patrz
# docs/rozwoj/pulapki-wdrozenia.md#restart-unless-stopped.
test_restart_policy_unless_stopped() {
    yellow "=== Test: polityka restartu unless-stopped ==="
    local f bad
    bad="$(grep -n '^[[:space:]]*restart:[[:space:]]*"\{0,1\}always' "$REPO_DIR"/docker-compose*.yml || true)"
    if [ -z "$bad" ]; then pass "zaden serwis nie ma restart: always"; else fail "restart: always w: $bad"; fi
    for f in "$REPO_DIR"/docker-compose*.yml; do
        # kazdy serwis z kluczem restart ma unless-stopped albo "no" (jednorazowy)
        bad="$(grep -n '^[[:space:]]*restart:' "$f" | grep -v 'unless-stopped' | grep -v '"no"' || true)"
        if [ -z "$bad" ]; then pass "$(basename "$f"): restart unless-stopped / \"no\""; else fail "$(basename "$f"): $bad"; fi
    done
}

test_rclone_service_declared() {
    yellow "=== Test: rclone jako zadeklarowany serwis compose ==="

    # Obraz uzyty wylacznie w `docker run` bylby (a) sciagany dopiero o 2:30,
    # bo compose ciagnie tylko obrazy zadeklarowanych serwisow, i (b) kasowany
    # przez `docker system prune -af` na koncu `make up`, ktory usuwa obrazy
    # "without at least one container associated to them". Dzialajacy serwis
    # rozwiazuje oba problemy naraz.
    local yml="$REPO_DIR/docker-compose.backup.yml"

    assert_file_contains "serwis rclone zadeklarowany" '^  rclone:' "$yml"
    assert_file_contains "rclone: obraz z domyslna wartoscia" \
        'BPP_RCLONE_IMAGE:-' "$yml"
    assert_file_contains "rclone: restart unless-stopped (Ofelia potrzebuje celu)" \
        'restart: unless-stopped' "$yml"
    assert_file_contains "rclone: logging anchor" 'logging: \*default-logging' "$yml"
    assert_file_contains "rclone: montuje skrypty" './scripts:/scripts:ro' "$yml"
    # Sonda CA zostaje mimo ze upstreamowy obraz ja ma: BPP_RCLONE_IMAGE pozwala
    # podstawic dowolny obraz, a CLAUDE.md zakazuje usuwania tego sprawdzenia.
    assert_file_contains "rclone: healthcheck sprawdza bundle CA" \
        'ca-certificates.crt' "$yml"

    assert_file_contains "mk/rclone.mk celuje w serwis rclone" \
        'exec rclone' "$REPO_DIR/mk/rclone.mk"

    # Recepta targetu: linie zaczynajace sie tabem, do pierwszej linii bez taba.
    recipe_of() {
        awk -v t="^$1:" '
            $0 ~ t { inr = 1; next }
            inr && /^\t/ { print; next }
            inr && !/^\t/ { exit }
        ' "$2"
    }

    local mk="$REPO_DIR/mk/rclone.mk"
    local t
    for t in rclone-sync rclone-config rclone-check; do
        if recipe_of "$t" "$mk" | grep -q 'backup-runner'; then
            fail "target $t nadal celuje w backup-runner"
        else
            pass "target $t celuje w serwis rclone"
        fi
    done
    # backup-cycle CELOWO exec-uje w backup-runnerze: to orkiestrator cyklu
    # (docker:cli), ktory pg_dump/rclone/notyfikacje deleguje przez `docker
    # exec`. Przeniesienie targetu do serwisu rclone albo dbservera rozbija
    # cykl (tam nie ma docker.sock ani shima `rclone()`).
    if recipe_of backup-cycle "$mk" | grep -q 'backup-runner'; then
        pass "backup-cycle exec-uje w backup-runnerze (orkiestratorze)"
    else
        fail "backup-cycle nie celuje w backup-runner (orkiestrator cyklu)"
    fi
    # Reczne `make backup-cycle` (tez `make doctor` pkt 5) ma dzialac mimo
    # DJANGO_BPP_BACKUP_ENABLED=0 - wylacznik dotyczy tylko nocnego cyklu
    # z Ofelii. Sama obsluga flagi jest testowana e2e w scripts/test-rclone.sh.
    if recipe_of backup-cycle "$mk" | grep -q -- '-e BPP_BACKUP_CYCLE_FORCE=1'; then
        pass "backup-cycle omija wylacznik nocnego backupu (BPP_BACKUP_CYCLE_FORCE=1)"
    else
        fail "backup-cycle nie ustawia BPP_BACKUP_CYCLE_FORCE=1 - reczny backup zablokuje wylacznik"
    fi
}

test_helper_image() {
    yellow "=== Test: jednorazowe kontenery jada na obrazie backup-runnera ==="

    # `docker system prune -af` z konca `make up` kasowal `alpine` po kazdym
    # deployu. Obraz orkiestratora trzyma dzialajacy kontener, wiec zostaje -
    # ale tylko dopoki default jest TEN SAM we wszystkich miejscach.
    local defaults
    defaults=$(grep -ohE 'docker:[0-9]+-cli(@sha256:[0-9a-f]+)?' \
        "$REPO_DIR/docker-compose.backup.yml" "$REPO_DIR/Makefile" \
        "$REPO_DIR/scripts/restore.sh" "$REPO_DIR/scripts/upgrade-postgres.sh" \
        "$REPO_DIR/scripts/restore-server.sh" \
        | sort -u | tr '\n' ' ')
    if [ "$(echo $defaults | wc -w)" -eq 1 ]; then
        pass "jeden default obrazu pomocniczego (compose/Makefile/skrypty): $defaults"
    else
        fail "rozjechane defaulty obrazu pomocniczego: $defaults"
    fi

    local f
    for f in mk/database.mk mk/docker.mk scripts/restore.sh scripts/upgrade-postgres.sh; do
        if grep -vE '^[[:space:]]*#' "$REPO_DIR/$f" | grep -qE '(^|[[:space:]])alpine(:latest)?([[:space:]]|$)'; then
            fail "$f nadal uruchamia goly obraz alpine (zniknie po prune -af)"
        else
            pass "$f nie uruchamia golego obrazu alpine"
        fi
    done
}

# Tag u wydawcy mozna podmienic, a autoupdate robi `compose pull` i wdraza kazda
# zmiane. Dlatego obrazy spoza iplweb maja `tag@sha256:...`. Wyjatki sa JAWNE:
#   postgres — wersja z .env (DJANGO_BPP_POSTGRESQL_VERSION), umami-db obok niej
#   redis    — restore-server.sh i test-upgrade.sh czytaja `redis:X.Y.Z` z compose
#   certbot  — ofelia (job-run) uruchamia go po samym tagu; suma w serwisie
#              rozjechalaby oba obrazy
test_obrazy_przypiete_suma() {
    yellow "=== Test: obrazy innych firm przypiete suma sha256 ==="
    local linia obraz zle="" n=0
    while IFS= read -r linia; do
        obraz="${linia#*image: }"
        case "$obraz" in
            iplweb/*|"&umami-image iplweb/"*|"*umami-image"|postgres:*|redis:*|certbot/certbot:*) continue ;;
        esac
        n=$((n + 1))
        printf '%s' "$obraz" | grep -qE '@sha256:[0-9a-f]{64}\}?$' || zle="$zle $obraz"
    done < <(grep -hE '^    image: ' "$REPO_DIR"/docker-compose*.yml)
    if [ "$n" -ge 13 ] && [ -z "$zle" ]; then
        pass "wszystkie obrazy innych firm ($n) maja @sha256"
    else
        fail "obrazy bez @sha256 (sprawdzonych: $n):$zle"
    fi
    if [ "$(grep -ohE 'rclone/rclone:[0-9.]+(@sha256:[0-9a-f]+)?' \
            "$REPO_DIR/docker-compose.backup.yml" "$REPO_DIR/scripts/restore-server.sh" | sort -u | wc -l)" -eq 1 ]; then
        pass "rclone: ten sam obraz w compose i restore-server.sh"
    else
        fail "rclone: rozjechane obrazy w compose i restore-server.sh"
    fi
    if [ "$(grep -hE '^    image: owasp/modsecurity-crs' "$REPO_DIR/docker-compose.infrastructure.yml" | sort -u | wc -l)" -eq 1 ]; then
        pass "CRS: ten sam obraz w webserver-init i webserver"
    else
        fail "CRS: rozne obrazy w webserver-init i webserver"
    fi
    if grep -qF 'staticfiles:/var/www/html/staticroot:ro' "$REPO_DIR/docker-compose.infrastructure.yml" \
            && grep -qF -- '- media:/mediaroot:ro' "$REPO_DIR/docker-compose.infrastructure.yml"; then
        pass "webserver: statyki i media tylko do odczytu"
    else
        fail "webserver moze pisac do statykow albo mediow"
    fi
}

test_backup_pg_image_retired() {
    yellow "=== Test: BPP_BACKUP_PG_IMAGE wygaszona ==="

    # Zmienna byla potrzebna, gdy backup-runner wspoldzielil obraz Postgresa
    # z dbserverem (tryb external: postgres:<major>-alpine). Orkiestrator na
    # docker:cli obrazu Postgresa nie potrzebuje - pg_dump wykonuje przez
    # `docker exec` w dbserverze. Wzorzec martwej flagi jak
    # DJANGO_BPP_ENABLE_HTML2DOCX_IMAGE: przestajemy zapisywac, ale NIE
    # usuwamy ze starych .env i nic sie na nia nie wywraca.
    for f in scripts/init-configs.sh scripts/ensure-config-files.sh; do
        if grep -qE '^[^#]*BPP_BACKUP_PG_IMAGE=' "$REPO_DIR/$f"; then
            fail "$f nadal zapisuje BPP_BACKUP_PG_IMAGE"
        else
            pass "$f nie zapisuje BPP_BACKUP_PG_IMAGE"
        fi
    done
    if grep -q 'BPP_BACKUP_PG_IMAGE' "$REPO_DIR/docker-compose.backup.yml"; then
        fail "compose nadal czyta BPP_BACKUP_PG_IMAGE"
    else
        pass "compose nie czyta BPP_BACKUP_PG_IMAGE"
    fi
}

# ============================================================
# TEST: diagnostyka bazy (db-connection-stats, request-stats, rate-limit-stats)
# ============================================================
# Fixture'y w tests/fixtures/diag to PRAWDZIWE wyjscie PostgreSQL (appserver:
# 3 wolne polaczenia puli, 1 aktywne, 1 "idle in transaction") i nginksa —
# odpalamy prawdziwe skrypty przez BPP_DIAG_FIXTURES zamiast grepowac zrodlo.
test_diag_db_commands() {
    yellow "=== Test: diagnostyka bazy (make db-connection-stats / request-stats) ==="
    local fx="$REPO_DIR/tests/fixtures/diag" out

    _diag_ma() {  # opis wzorzec-ERE tekst
        if printf '%s\n' "$3" | grep -qE -- "$2"; then pass "$1"; else fail "$1 (brak /$2/)"; fi
    }
    _diag_nie_ma() {
        if printf '%s\n' "$3" | grep -qE -- "$2"; then fail "$1 (jest /$2/)"; else pass "$1"; fi
    }

    out="$(BPP_DIAG_FIXTURES="$fx" bash "$REPO_DIR/scripts/show-db-connection-stats.sh" 2>&1)" \
        || fail "show-db-connection-stats.sh zakonczyl sie bledem"
    _diag_ma "db-connection-stats: limit i zajetosc" 'max_connections 100 .* zajete 5 ' "$out"
    _diag_ma "db-connection-stats: wiersz appservera" '^ +appserver +bpp +1 +3 +1 +0 +5 ' "$out"
    _diag_ma "db-connection-stats: podpowiedz o puli appservera" '^appserver trzyma 5 ' "$out"
    _diag_nie_ma "db-connection-stats: bez odeslania do pgbouncera" 'pgbouncer' "$out"
    _diag_ma "db-connection-stats: idle in transaction" 'appserver: transakcja otwarta od 4 min' "$out"

    out="$(BPP_DIAG_FIXTURES="$fx" bash "$REPO_DIR/scripts/show-request-stats.sh" 2>&1)" \
        || fail "show-request-stats.sh zakonczyl sie bledem"
    _diag_nie_ma "request-stats: bez linii startowych obrazu nginx" 'envsubst|docker-entrypoint|25-render|^ +[0-9]+ +[0-9]+ +[#-]$' "$out"
    _diag_ma "request-stats: IPv4 policzone" '^ +2 +2 +0 +0 +203\.0\.113\.7$' "$out"
    _diag_ma "request-stats: IPv6 policzone" '2001:db8::5' "$out"
    # 429/444 ze statusu za "$request"; tabela odmow niezalezna od peak/s
    _diag_ma "request-stats: 429 i 444 per IP" '^ +2 +3 +2 +1 +198\.51\.100\.9$' "$out"
    _diag_ma "request-stats: tabela odmow 429" '^ +2 +1 +4 +198\.51\.100\.9$' "$out"
    _diag_nie_ma "request-stats: IP bez 429 poza tabela odmow" '^ +0 +[0-9]+ +[0-9]+ +203\.0\.113\.7$' "$out"

    # rate-limit-stats: error log nginx-a. Fixture ma tez linie startowe,
    # [error] open() i linie ACCESSU z "limiting requests" w URL i UA —
    # zadna z nich nie moze wejsc do statystyk (7 prawdziwych odmow).
    out="$(BPP_DIAG_FIXTURES="$fx" bash "$REPO_DIR/scripts/show-rate-limit-stats.sh" 2>&1)" \
        || fail "show-rate-limit-stats.sh zakonczyl sie bledem"
    _diag_ma "rate-limit-stats: strefa globalna (odmowy, IP, udzial top IP)" '^ +5 +0 +2 +80\.0% +bpp_global +globalne tempo' "$out"
    _diag_ma "rate-limit-stats: limit_conn rozpoznany" '^ +1 +0 +1 +100\.0% +bpp_global_conn ' "$out"
    _diag_ma "rate-limit-stats: per-IP z odeslaniem do defaults/" '^ +1 +0 +1 +100\.0% +bpp_general +per-IP' "$out"
    _diag_ma "rate-limit-stats: IPv6 klienta" '^ +1 +bpp_global_conn +2001:db8::5$' "$out"
    _diag_ma "rate-limit-stats: rozbicie na vhosty" '^ +1 +drugi\.example\.org$' "$out"
    _diag_ma "rate-limit-stats: sciezka bez query stringu" '^ +4 +/api/v1/rekord/$' "$out"
    _diag_ma "rate-limit-stats: godzinowo z podzialem na grupy" '^ +3 +1 +1 +1 +2 +2026/10/17 22:00$' "$out"
    # opoznienia (kolejka per IP) to NIE odmowy: osobna kolumna i tabela,
    # a w tabelach odmow (IP, sciezki) ich nie ma
    _diag_ma "rate-limit-stats: opoznienia w strefie bpp_ip_slow" '^ +0 +2 +0 +- +bpp_ip_slow +spowalnianie per IP' "$out"
    _diag_ma "rate-limit-stats: tabela spowolnionych" '^ +2 +192\.0\.2\.10$' "$out"
    _diag_nie_ma "rate-limit-stats: opoznienia poza tabela sciezek" '/api/v1/autor/' "$out"
    _diag_ma "rate-limit-stats: ostrzezenie o kliencie zjadajacym pule" 'UWAGA: 80\.0% odmow w strefie bpp_global to jeden IP \(192\.0\.2\.10\)' "$out"
    _diag_nie_ma "rate-limit-stats: bez ostrzezenia dla strefy z jednym IP" 'strefie bpp_global_conn' "$out"
    # luzny filtr (sam napis "limiting") policzylby linie accessu jako strefe "-"
    _diag_nie_ma "rate-limit-stats: linia accessu poza statystyka" '% +- |/limiting' "$out"
    _diag_nie_ma "rate-limit-stats: [error] open() poza statystyka" '^ +[0-9]+ +/x$' "$out"
}

# ============================================================
# TEST: kreator limitow nginx-a (make configure-rate-limits)
# ============================================================
# Odpalamy PRAWDZIWY kreator na danych z BPP_RLC_FIXTURES (docker/host
# podmienione) i odpowiedziach ze stdin. Sprawdzamy szacunek RATE (z CPU
# w szczycie i z upstream_response_time przy malym ruchu), zapis TYLKO
# zmienionych zmiennych, nadpisanie istniejacej oraz wartosci domyslne
# brane z 25-render-bpp-limits.sh.
_rlc_access() {  # ile_linii status upstream_time [minuta]
    awk -v n="$1" -v s="$2" -v u="$3" -v m="${4:-17/Oct/2026:22:10}" 'BEGIN {
        for (i = 0; i < n; i++)
            printf "192.0.2.%d - - [%s:%02d +0000] \"GET /bpp/rekord/%d/ HTTP/1.1\" %s 512 300 %s %s \"-\" \"x\"\n", i % 50, m, i % 60, i, s, u, u
    }'
}

# Bez EMAIL_URL BPP wysyla na 127.0.0.1:25
# w kontenerze, gdzie nie ma SMTP — na jednej instalacji maile nie wychodzily miesiacami, bez
# widocznego bledu. config-check / doctor maja to zglaszac jako BLAD.
test_config_check_email_url() {
    yellow "=== Test: config-check — brak EMAIL_URL to blad ==="
    local cfg out sc="$REPO_DIR/scripts/configure.sh"
    cfg="$(mktemp -d)"

    printf 'DJANGO_BPP_ADMIN_EMAIL=a@b.pl\n' > "$cfg/.env"
    if out="$(BPP_CONFIGS_DIR="$cfg" bash "$sc" --check 2>&1)"; then
        fail "email: config-check przepuscil brak EMAIL_URL"
    else
        _diag_ma "email: brak EMAIL_URL nazwany wprost" 'EMAIL_URL: brak' "$out"
    fi

    printf 'EMAIL_URL=\n' >> "$cfg/.env"
    if BPP_CONFIGS_DIR="$cfg" bash "$sc" --check >/dev/null 2>&1; then
        fail "email: config-check przepuscil pusty EMAIL_URL"
    else
        pass "email: pusty EMAIL_URL to blad"
    fi

    sed -i.bak 's|^EMAIL_URL=.*|EMAIL_URL=smtp://127.0.0.1:25|' "$cfg/.env"
    if out="$(BPP_CONFIGS_DIR="$cfg" bash "$sc" --check 2>&1)"; then
        fail "email: config-check przepuscil EMAIL_URL na localhost"
    else
        _diag_ma "email: localhost wskazany" 'EMAIL_URL=.*localhost' "$out"
        _diag_nie_ma "email: haslo z EMAIL_URL nie wycieka na ekran" 'smtp://127' "$out"
    fi

    sed -i.bak 's|^EMAIL_URL=.*|EMAIL_URL=smtp+tls://smtp-relay.gmail.com:587|' "$cfg/.env"
    if out="$(BPP_CONFIGS_DIR="$cfg" bash "$sc" --check 2>&1)"; then
        pass "email: poprawny EMAIL_URL przechodzi"
    else
        fail "email: config-check odrzucil poprawny EMAIL_URL"
    fi
    _diag_nie_ma "email: smtp+tls bez ostrzezenia o szyfrowaniu" 'BEZ szyfrowania' "$out"

    # smtp:// bez TLS do zewnetrznego serwera: OSTRZEZENIE (relay w sieci
    # uczelni bywa swiadomym wyborem), nie blad — i bez hasla na ekranie.
    sed -i.bak 's|^EMAIL_URL=.*|EMAIL_URL=smtp://uzytkownik:tajne@smtp.example.pl:25|' "$cfg/.env"
    if out="$(BPP_CONFIGS_DIR="$cfg" bash "$sc" --check 2>&1)"; then
        pass "email: smtp:// bez TLS nie blokuje"
    else
        fail "email: smtp:// bez TLS potraktowany jak blad"
    fi
    _diag_ma "email: ostrzezenie o poczcie bez szyfrowania" 'BEZ szyfrowania' "$out"
    _diag_nie_ma "email: haslo SMTP nie wycieka w ostrzezeniu" 'tajne' "$out"

    sed -i.bak 's|^EMAIL_URL=.*|EMAIL_URL=smtp://mailpit:1025|' "$cfg/.env"
    if out="$(BPP_CONFIGS_DIR="$cfg" bash "$sc" --check 2>&1)"; then
        pass "email: Mailpit nie blokuje"
    else
        fail "email: Mailpit potraktowany jak blad"
    fi
    _diag_ma "email: Mailpit — maile nie docieraja" 'NIE docieraja' "$out"
    rm -rf "$cfg"
}

# Mailpit: serwer testowy nie moze wyslac maila do nikogo spoza listy wyjatkow.
# Mailpit z pustym MP_SMTP_RELAY_ALLOWED_RECIPIENTS wypuszcza reczne "Release"
# do KAZDEGO, wiec bez wyjatkow nie moze znac zadnego serwera SMTP.
test_mailpit() {
    yellow "=== Test: Mailpit — profil, wyjatki, brak drogi na zewnatrz ==="
    if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
        skip_or_fail "docker niedostepny — pomijam render compose config"
        return
    fi
    local cfg svc wzor
    cfg="$(mktemp -d)"
    _mailpit_render() {
        (cd "$REPO_DIR" && BPP_CONFIGS_DIR="$cfg" COMPOSE_PROFILES="$1" \
            docker compose -p bpp-compose-test config 2>/dev/null) > "$cfg/out.yml"
        svc_block mailpit "$cfg/out.yml" || true
    }
    printf 'DJANGO_BPP_HOST_BACKUP_DIR=%s\nBPP_MAILPIT_SMTP_HOST=smtp.example.pl\n' "$cfg" > "$cfg/.env"
    svc="$(_mailpit_render grobid)"
    if [ -z "$svc" ]; then
        pass "mailpit: bez profilu nie istnieje"
    else
        fail "mailpit: startuje bez profilu"
    fi

    svc="$(_mailpit_render mailpit)"
    assert_svc_contains "mailpit: bez wyjatkow nie zna serwera SMTP" 'MP_SMTP_RELAY_HOST: ""' "$svc"
    assert_svc_contains "mailpit: panel pod /mailpit/" 'MP_WEBROOT: /mailpit/' "$svc"

    printf 'BPP_MAILPIT_WYJATKI=jan@example.pl|ola@example.pl\n' >> "$cfg/.env"
    svc="$(_mailpit_render mailpit)"
    assert_svc_contains "mailpit: z wyjatkami zna serwer SMTP" 'MP_SMTP_RELAY_HOST: smtp.example.pl' "$svc"
    # `$$` to zapis `$` w wyniku `compose config`
    wzor='(?i)^(jan@example.pl|ola@example.pl)$$'
    assert_svc_contains "mailpit: auto-przekazanie tylko do wyjatkow" "MP_SMTP_RELAY_MATCHING: $wzor" "$svc"
    assert_svc_contains "mailpit: Release tylko do wyjatkow" "MP_SMTP_RELAY_ALLOWED_RECIPIENTS: $wzor" "$svc"
    rm_rf_root "$cfg"
}

# DJANGO_BPP_REDIS_PASSWORD (opt-in) trafia do URL-a brokera Flowera
# (redis://:HASLO@redis:6379/1) — znaki niebezpieczne w URL-u rozbilyby go.
test_config_check_redis_password() {
    yellow "=== Test: config-check — haslo Redisa bezpieczne w URL-u ==="
    local cfg out sc="$REPO_DIR/scripts/configure.sh"
    cfg="$(mktemp -d)"
    printf 'DJANGO_BPP_ADMIN_EMAIL=a@b.pl\nEMAIL_URL=smtp+tls://smtp.example.pl:587\n' > "$cfg/.env"
    if BPP_CONFIGS_DIR="$cfg" bash "$sc" --check >/dev/null 2>&1; then
        pass "redis: brak hasla (domyslnie) przechodzi"
    else
        fail "redis: brak hasla odrzucony"
    fi
    printf 'DJANGO_BPP_REDIS_PASSWORD=0123abcdef\n' >> "$cfg/.env"
    if BPP_CONFIGS_DIR="$cfg" bash "$sc" --check >/dev/null 2>&1; then
        pass "redis: haslo hex przechodzi"
    else
        fail "redis: haslo hex odrzucone"
    fi
    sed -i.bak 's|^DJANGO_BPP_REDIS_PASSWORD=.*|DJANGO_BPP_REDIS_PASSWORD=ab/cd@ef|' "$cfg/.env"
    if out="$(BPP_CONFIGS_DIR="$cfg" bash "$sc" --check 2>&1)"; then
        fail "redis: haslo z / i @ przepuszczone (rozbije redis://)"
    else
        _diag_ma "redis: zle znaki nazwane wprost" 'DJANGO_BPP_REDIS_PASSWORD: niedozwolone znaki' "$out"
        _diag_nie_ma "redis: haslo nie wycieka na ekran" 'ab/cd@ef' "$out"
    fi
    rm -rf "$cfg"
}

# BPP od 2026.10 (iplweb/bpp#892): haslo min. 15 znakow, bez cyklicznej
# zmiany. Stare ustawienia w .env instalacji (rotacja, krotsza dlugosc)
# po cichu by te polityke cofnely — config-check i make up maja ostrzec,
# ale nie blokowac deployu.
test_ostrzezenie_polityki_hasel() {
    yellow "=== Test: ostrzezenie o niezgodnej polityce hasel (config-check / make up) ==="
    local cfg out sc="$REPO_DIR/scripts/configure.sh"

    cfg="$(mktemp -d)"
    printf 'DJANGO_BPP_ADMIN_EMAIL=a@b.pl\nEMAIL_URL=smtp+tls://smtp.example.pl:587\n' > "$cfg/.env"
    out="$(BPP_CONFIGS_DIR="$cfg" bash "$sc" --check 2>&1)" || true
    _diag_nie_ma "hasla: brak ostrzezenia bez zmiennych hasel" 'polityka hasel' "$out"

    printf 'DJANGO_BPP_PASSWORD_DURATION_SECONDS=0\n' >> "$cfg/.env"
    out="$(BPP_CONFIGS_DIR="$cfg" bash "$sc" --check 2>&1)" || true
    _diag_nie_ma "hasla: DURATION=0 nie ostrzega" 'polityka hasel' "$out"

    sed -i.bak 's/^DJANGO_BPP_PASSWORD_DURATION_SECONDS=.*/DJANGO_BPP_PASSWORD_DURATION_SECONDS=2592000/' "$cfg/.env"
    printf 'DJANGO_BPP_PASSWORD_MIN_LENGTH=8\n' >> "$cfg/.env"
    if out="$(BPP_CONFIGS_DIR="$cfg" bash "$sc" --check 2>&1)"; then
        pass "hasla: ostrzezenie nie zmienia wyniku config-check"
    else
        fail "hasla: ostrzezenie o hasle zablokowalo config-check"
    fi
    _diag_ma "hasla: ostrzega o rotacji (dni)" 'UWAGA: niezgodna polityka hasel.*DJANGO_BPP_PASSWORD_DURATION_SECONDS=2592000 \(30 dni\)' "$out"
    _diag_ma "hasla: ostrzega o krotkim hasle" 'DJANGO_BPP_PASSWORD_MIN_LENGTH=8' "$out"

    out="$(BPP_CONFIGS_DIR="$cfg" bash "$sc" --missing 2>&1 </dev/null)" \
        || fail "hasla: configure.sh --missing zakonczyl sie bledem"
    _diag_ma "hasla: make up (--missing) tez ostrzega" 'UWAGA: niezgodna polityka hasel' "$out"
    rm -rf "$cfg"
}

# Pozostalosci po pgbouncerze w .env: ostrzezenie (make up / config-check),
# nie blad — instalacja po `git pull` ma dzialac bez recznej edycji .env.
test_ostrzezenie_po_pgbouncerze() {
    yellow "=== Test: ostrzezenie o zmiennych po pgbouncerze (config-check / make up) ==="
    local cfg out sc="$REPO_DIR/scripts/configure.sh"

    cfg="$(mktemp -d)"
    printf 'DJANGO_BPP_ADMIN_EMAIL=a@b.pl\nEMAIL_URL=smtp+tls://smtp.example.pl:587\nDJANGO_BPP_DB_HOST=dbserver\nBPP_APPSERVER_DB_POOL=1\n' > "$cfg/.env"
    out="$(BPP_CONFIGS_DIR="$cfg" bash "$sc" --check 2>&1)" || true
    _diag_nie_ma "pgbouncer: brak ostrzezenia bez starych zmiennych" 'pgbouncera' "$out"

    printf 'BPP_APPSERVER_DB_HOST=pgbouncer\nBPP_APPSERVER_DB_PORT=6432\nPGBOUNCER_POOL_SIZE=50\n' >> "$cfg/.env"
    if out="$(BPP_CONFIGS_DIR="$cfg" bash "$sc" --check 2>&1)"; then
        pass "pgbouncer: ostrzezenie nie zmienia wyniku config-check"
    else
        fail "pgbouncer: stare zmienne zablokowaly config-check"
    fi
    _diag_ma "pgbouncer: lista ignorowanych zmiennych" 'UWAGA: pgbouncera nie ma juz.*BPP_APPSERVER_DB_HOST BPP_APPSERVER_DB_PORT PGBOUNCER_POOL_SIZE sa ignorowane' "$out"
    _diag_nie_ma "pgbouncer: =pgbouncer to nie przekierowanie" 'BPP_APPSERVER_DB_HOST=pgbouncer nie dziala' "$out"

    sed -i.bak 's/^BPP_APPSERVER_DB_HOST=.*/BPP_APPSERVER_DB_HOST=inna-baza/' "$cfg/.env"
    out="$(BPP_CONFIGS_DIR="$cfg" bash "$sc" --missing 2>&1 </dev/null)" \
        || fail "pgbouncer: configure.sh --missing zakonczyl sie bledem"
    _diag_ma "pgbouncer: make up (--missing) mowi, dokad laczy sie appserver" 'BPP_APPSERVER_DB_HOST=inna-baza nie dziala .*DJANGO_BPP_DB_HOST=dbserver' "$out"
    rm -rf "$cfg"
}

test_configure_registry() {
    yellow "=== Test: rejestr zmiennych operatora (make configure / ask-missing-config / config-check) ==="
    local cfg out env sc="$REPO_DIR/scripts/configure.sh"
    local fd='DJANGO_BPP_FRESHDESK_WIDGET'

    # --- sam rejestr: 7 kolumn, znane typy, domyslne przechodza wlasna walidacje,
    #     ${VAR} w DOMYSLNA tylko do zmiennych WYZEJ (inaczej rozwinie sie pusto)
    out="$(bash -c '
        . "$1/scripts/lib-config-registry.sh"
        awk -F"\t" "!/^#/ && NF && NF != 7 { print \"zla liczba kolumn: \" \$1 }" "$REJ_PLIK"
        widziane=" BPP_DOMYSLNY_KATALOG_BACKUPOW "
        while IFS=$'"'"'\037'"'"' read -r n g t d p u o; do
            case "$p$u" in taktak|taknie|nietak|nienie) ;; *) echo "$n: PYTAJ/PUSTA to tak|nie";; esac
            for ref in $(printf "%s" "$d" | grep -oE "\\\$\\{[A-Z_0-9]+\\}" | tr -d "\${}"); do
                case "$widziane" in *" $ref "*) ;; *) echo "$n: DOMYSLNA siega do $ref spoza zmiennych wyzej";; esac
            done
            case "$d" in *"\${"*) ;; *) m="$(rej_waliduj "$t" "$u" "$d")" || echo "$n: domyslna \"$d\" niepoprawna: $m";; esac
            widziane="$widziane$n "
        done < <(rej_wiersze)
    ' _ "$REPO_DIR" 2>&1)"
    if [ -z "$out" ]; then pass "rejestr: spojny (kolumny, typy, domyslne, kolejnosc odwolan)"; else fail "rejestr: $out"; fi

    # --- typ `flaga`: kanonicznie 1/0 (jak ZGLOS_CAPTCHA_ENABLED), ale musi
    #     przyjac to samo, co czytelnik flagi w backup-cycle.sh — inaczej
    #     config-check/doctor krzyczalby na `tak`/`nie` wpisane przed zmiana.
    out="$(bash -c '
        . "$1/scripts/lib-config-registry.sh"
        for v in 1 0 true false TRUE False tak nie NIE yes no on off; do
            rej_waliduj flaga nie "$v" >/dev/null || echo "odrzucone: $v"
        done
        for v in 2 wylacz "1 " -1; do
            rej_waliduj flaga nie "$v" >/dev/null && echo "przepuszczone: [$v]"
        done
        awk -F"\t" "\$1 == \"DJANGO_BPP_BACKUP_ENABLED\" { print \"typ=\" \$3 \" dom=\" \$4 }" "$REJ_PLIK"
    ' _ "$REPO_DIR" 2>&1)"
    if [ "$out" = "typ=flaga dom=1" ]; then
        pass "rejestr: flaga 1/0 (+ true/false, tak/nie); DJANGO_BPP_BACKUP_ENABLED = flaga, domyslnie 1"
    else
        fail "rejestr: typ flaga / DJANGO_BPP_BACKUP_ENABLED: $out"
    fi

    # --- make up na starej instalacji: brakuje tylko Freshdeska, Enter x3 -> decyzja zapisana
    cfg="$(mktemp -d)"
    printf 'DJANGO_BPP_ADMIN_EMAIL=a@b.pl\nEMAIL_URL=smtp+tls://smtp.example.pl:587\nDJANGO_BPP_SLACK_WEBHOOK=\nROLLBAR_ACCESS_TOKEN=\nDJANGO_BPP_HEALTHCHECKS_PING_KEY=\nDJANGO_BPP_GOOGLE_ANALYTICS_PROPERTY_ID=\nDJANGO_BPP_GOOGLE_VERIFICATION_CODE=\nDJANGO_BPP_HOST_BACKUP_DIR=/srv/b' > "$cfg/.env"
    chmod 600 "$cfg/.env"
    # GNU najpierw: GNU `stat -f` NIE zawodzi (to statystyki systemu plikow),
    # wiec fallback na BSD musi isc w druga strone. Porownujemy tryb przed/po
    # (na Windows chmod 600 nie dziala, a i tak tryb nie moze sie zmienic).
    local tryb_przed
    tryb_przed="$(stat -c '%a' "$cfg/.env" 2>/dev/null || stat -f '%Lp' "$cfg/.env")"
    out="$(printf '\n\n\n' | BPP_CO_ASSUME_TTY=1 BPP_CONFIGS_DIR="$cfg" bash "$sc" --missing 2>&1)" \
        || fail "configure.sh --missing zakonczyl sie bledem"
    env="$(cat "$cfg/.env")"
    _diag_ma "rejestr: ostatnia linia bez \\n nie sklejona" '^DJANGO_BPP_HOST_BACKUP_DIR=/srv/b$' "$env"
    _diag_ma "rejestr: pyta tylko o brakujace (3)" 'Nowe ustawienia BPP \(3\)' "$out"
    _diag_ma "rejestr: Enter na ID zalogowanych = domyslne BPP" "^${fd}_ID=205000000433\$" "$env"
    _diag_ma "rejestr: Enter na ANON = pusta (decyzja)" "^${fd}_ID_ANON=\$" "$env"
    _diag_ma "rejestr: Enter na sekret = pusty (decyzja)" "^${fd}_JWT_SECRET=\$" "$env"
    _diag_nie_ma "rejestr: make up NIE dopisuje zmiennych PYTAJ=nie" '^DJANGO_BPP_(SSL_MODE|BACKUP_KEEP_LAST)=' "$env"
    if [ "$(stat -c '%a' "$cfg/.env" 2>/dev/null || stat -f '%Lp' "$cfg/.env")" = "$tryb_przed" ]; then
        pass "rejestr: zapis zachowuje tryb .env (hasla; tu ${tryb_przed})"
    else
        fail "rejestr: zapis zmienil tryb .env"
    fi

    # --- drugi make up: decyzja zapisana -> zero pytan, zero zmian
    out="$(printf 'NIE-CZYTAJ\n' | BPP_CO_ASSUME_TTY=1 BPP_CONFIGS_DIR="$cfg" bash "$sc" --missing 2>&1)" \
        || fail "configure.sh --missing (drugi raz) zakonczyl sie bledem"
    if [ -z "$out" ] && [ "$(cat "$cfg/.env")" = "$env" ]; then
        pass "rejestr: pusta wartosc = decyzja, make up juz nie pyta"
    else
        fail "rejestr: make up pyta ponownie mimo zapisanej decyzji: $out"
    fi

    # --- make configure: grupa Freshdesk (6): zle ID, '-', nowe ANON, sekret z '$' odrzucony; z = zapis
    # shellcheck disable=SC2016  # dosłowne '$' — to ono ma zostać odrzucone
    out="$(printf '6\nabc\n-\n205000000999\nab$c\nSeKr3t/x=\nz\n' | BPP_CO_ASSUME_TTY=1 BPP_CONFIGS_DIR="$cfg" bash "$sc" 2>&1)" \
        || fail "make configure zakonczyl sie bledem"
    env="$(cat "$cfg/.env")"
    _diag_ma "rejestr: menu pokazuje grupy" '6\) Freshdesk' "$out"
    _diag_ma "rejestr: zle ID -> pytanie ponownie" 'ID widgetu to liczba' "$out"
    _diag_ma "rejestr: '\$' odrzucony (Makefile/Compose)" 'niedozwolony znak' "$out"
    _diag_ma "rejestr: '-' czysci wartosc" "^${fd}_ID=\$" "$env"
    _diag_ma "rejestr: nowe ANON zapisane" "^${fd}_ID_ANON=205000000999\$" "$env"
    _diag_ma "rejestr: sekret zapisany" "^${fd}_JWT_SECRET=SeKr3t/x=\$" "$env"
    _diag_nie_ma "rejestr: sekret nie wypisany na ekran" 'SeKr3t' "$out"
    if [ "$(grep -c "^${fd}_" "$cfg/.env")" = 3 ]; then
        pass "rejestr: nadpisanie bez duplikatow"
    else
        fail "rejestr: zdublowane zmienne ${fd}_* w .env"
    fi
    # q porzuca zmiany
    printf '1\nq@q.pl\nq\n' | BPP_CO_ASSUME_TTY=1 BPP_CONFIGS_DIR="$cfg" bash "$sc" >/dev/null 2>&1 || true
    _diag_ma "rejestr: 'q' porzuca niezapisane zmiany" '^DJANGO_BPP_ADMIN_EMAIL=a@b.pl$' "$(cat "$cfg/.env")"

    # --- config-check: poprawne -> 0; zly e-mail -> 1 z nazwa zmiennej
    if BPP_CONFIGS_DIR="$cfg" bash "$sc" --check >/dev/null 2>&1; then
        pass "rejestr: config-check OK na poprawnym .env"
    else
        fail "rejestr: config-check zglasza bledy na poprawnym .env"
    fi
    sed -i.bak 's/^DJANGO_BPP_ADMIN_EMAIL=.*/DJANGO_BPP_ADMIN_EMAIL=nie-email/' "$cfg/.env"
    if out="$(BPP_CONFIGS_DIR="$cfg" bash "$sc" --check 2>&1)"; then
        fail "rejestr: config-check przepuscil zly e-mail"
    else
        _diag_ma "rejestr: config-check wskazuje zla zmienna" 'DJANGO_BPP_ADMIN_EMAIL=nie-email' "$out"
    fi
    rm -rf "$cfg"

    # --- przerwanie w polowie (EOF/timeout): nic nie zapisane, make up idzie dalej
    cfg="$(mktemp -d)"; : > "$cfg/.env"
    if printf 'x@y.pl\n' | BPP_CO_ASSUME_TTY=1 BPP_CONFIGS_DIR="$cfg" bash "$sc" --missing >/dev/null 2>&1 \
        && [ ! -s "$cfg/.env" ]; then
        pass "rejestr: brak odpowiedzi = nic nie zapisane, exit 0"
    else
        fail "rejestr: przerwany kreator zapisal czesc odpowiedzi albo wywrocil make up"
    fi
    if printf '' | BPP_CO_ASSUME_TTY=1 BPP_CONFIG_PROMPT_TIMEOUT=1 BPP_CONFIGS_DIR="$cfg" bash "$sc" --missing >/dev/null 2>&1; then
        pass "rejestr: timeout nie blokuje make up"
    else
        fail "rejestr: timeout wywraca make up"
    fi

    # --- bez terminala i pod autoupdate (BPP_SKIP_HEALTH_GATE): nie pyta
    out="$(BPP_CONFIGS_DIR="$cfg" bash "$sc" --missing </dev/null 2>&1)" || fail "rejestr: nie-TTY wywraca make up"
    _diag_ma "rejestr: nie-TTY tylko przypomina" 'make configure' "$out"
    out="$(printf '\n\n\n' | BPP_SKIP_HEALTH_GATE=1 BPP_CO_ASSUME_TTY=1 BPP_CONFIGS_DIR="$cfg" bash "$sc" --missing 2>&1)" \
        || fail "rejestr: BPP_SKIP_HEALTH_GATE wywraca make up"
    if [ -z "$out" ] && [ ! -s "$cfg/.env" ]; then
        pass "rejestr: BPP_SKIP_HEALTH_GATE (autoupdate pod screenem) = bez pytan"
    else
        fail "rejestr: kreator pyta mimo BPP_SKIP_HEALTH_GATE: $out"
    fi

    # --- init-configs (--init): EOF = domyslne, PYTAJ=nie dopisane, DOMYSLNA siega do odpowiedzi wyzej
    printf 'x@y.pl\n' | BPP_CONFIGS_DIR="$cfg" bash "$sc" --init >/dev/null 2>&1 || fail "configure.sh --init zakonczyl sie bledem"
    env="$(cat "$cfg/.env")"
    _diag_ma "rejestr: --init zapisuje odpowiedz" '^DJANGO_BPP_ADMIN_EMAIL=x@y.pl$' "$env"
    _diag_ma "rejestr: LETSENCRYPT_EMAIL = niezapisany jeszcze ADMIN_EMAIL" '^DJANGO_BPP_LETSENCRYPT_EMAIL=x@y.pl$' "$env"
    _diag_ma "rejestr: --init dopisuje PYTAJ=nie z domyslna" '^DJANGO_BPP_SSL_MODE=manual$' "$env"
    _diag_ma "rejestr: --init: swieza instalacja dostaje DJANGO_BPP_BACKUP_ENABLED=1" '^DJANGO_BPP_BACKUP_ENABLED=1$' "$env"
    # AI wysyla pytania do zewnetrznego dostawcy: wlaczenie to decyzja operatora.
    _diag_ma "rejestr: --init: wyszukiwanie AI domyslnie wylaczone" '^BPP_AI_SEARCH_ENABLED=0$' "$env"
    _diag_ma "rejestr: --init: bez klucza AI" '^BPP_AI_API_KEY=$' "$env"
    # Wartosc wpisana przed przejsciem na 1/0 (`nie`) nadal przechodzi config-check.
    sed -i.bak 's/^DJANGO_BPP_BACKUP_ENABLED=.*/DJANGO_BPP_BACKUP_ENABLED=nie/' "$cfg/.env"
    printf 'EMAIL_URL=smtp+tls://smtp.example.pl:587\n' >> "$cfg/.env"  # brak EMAIL_URL to osobny blad (test_config_check_email_url)
    if BPP_CONFIGS_DIR="$cfg" bash "$sc" --check >/dev/null 2>&1; then
        pass "rejestr: config-check akceptuje DJANGO_BPP_BACKUP_ENABLED=nie (stary zapis)"
    else
        fail "rejestr: config-check odrzuca DJANGO_BPP_BACKUP_ENABLED=nie"
    fi
    sed -i.bak 's/^DJANGO_BPP_BACKUP_ENABLED=.*/DJANGO_BPP_BACKUP_ENABLED=wylacz/' "$cfg/.env"
    if out="$(BPP_CONFIGS_DIR="$cfg" bash "$sc" --check 2>&1)"; then
        fail "rejestr: config-check przepuscil DJANGO_BPP_BACKUP_ENABLED=wylacz"
    else
        _diag_ma "rejestr: config-check wskazuje zla flage" 'DJANGO_BPP_BACKUP_ENABLED=wylacz' "$out"
    fi
    _diag_ma "rejestr: katalog backupow obok katalogu konfiguracyjnego" "^DJANGO_BPP_HOST_BACKUP_DIR=$(dirname "$cfg")/backups\$" "$env"
    rm -rf "$cfg"

    # --- tabela w docs zgodna z rejestrem
    if bash "$REPO_DIR/scripts/render-config-docs.sh" --check >/dev/null 2>&1; then
        pass "rejestr: tabela w docs/konfiguracja/zmienne.md aktualna"
    else
        fail "rejestr: tabela w docs nieaktualna — make docs-config-table"
    fi

    # --- podpiecie pod make up / up-quick / refresh
    local t
    for t in up up-quick refresh; do
        if grep -qE "^${t}:.* ask-missing-config( |$)" "$REPO_DIR/mk/deployment.mk"; then
            pass "rejestr: make $t pyta o brakujace zmienne"
        else
            fail "rejestr: make $t bez prerekwizytu ask-missing-config"
        fi
    done
}

test_configure_rate_limits() {
    yellow "=== Test: kreator limitow nginx-a (make configure-rate-limits) ==="
    local fx cfg out env

    # --- szczyt ruchu: CPU 58% hosta przy 21 r/s -> 1 r/s ~ 2.76% -> 80% / 2.76 = 28
    fx="$(mktemp -d)"; cfg="$(mktemp -d)"
    echo 8 > "$fx/ncpu.txt"; echo 4.60 > "$fx/loadavg.txt"
    printf 'x-appserver-1\t330.00%%\nx-dbserver-1\t96.00%%\nx-webserver-1\t20.00%%\nx-workerserver-1\t18.00%%\n' > "$fx/docker-stats.txt"
    { _rlc_access 1260 200 0.080; echo '198.51.100.1 - - [17/Oct/2026:22:10:00 +0000] "GET /static/a.js HTTP/1.1" 200 1 1 0.001 - "-" "x"'
      _rlc_access 40 429 -; } > "$fx/access-60s.log"
    cp "$fx/access-60s.log" "$fx/access-24h.log"
    cp "$REPO_DIR/tests/fixtures/diag/webserver-error.log" "$fx/error-24h.log"
    printf 'DJANGO_BPP_HOSTNAMES=bpp.example.org\nBPP_NGINX_GLOBAL_CONN=60\n' > "$cfg/.env"
    # cel CPU: "abc" (zle) -> "" (80); RATE/BURST/CONN Enter; IP_RATE 12; reszta Enter; zapis T; make up n
    out="$(printf 'abc\n\n\n\n\n12\n\n\nT\nn\n' | BPP_RLC_FIXTURES="$fx" BPP_CONFIGS_DIR="$cfg" \
        bash "$REPO_DIR/scripts/configure-rate-limits.sh" 2>&1)" || fail "configure-rate-limits (szczyt) zakonczyl sie bledem"
    env="$(cat "$cfg/.env")"
    _diag_ma "kreator: CPU kontenerow jako % hosta" 'CPU kontenerow BPP: 58% hosta \(load 4\.60 / 8 rdzeni\)' "$out"
    _diag_ma "kreator: ruch bez statykow i odmow" 'Ruch do appservera: 21\.0 r/s' "$out"
    _diag_ma "kreator: winowajca i wyrzuceni rykoszetem" 'wyrzuceni rykoszetem \(bez winowajcy\): 3 IP, 3 zadan' "$out"
    _diag_ma "kreator: spowolnieni osobno" 'Spowolnieni \(czekali w kolejce, bez bledu\): 2 zadan od 1 IP' "$out"
    _diag_ma "kreator: zla odpowiedz -> pytanie ponownie" 'podaj liczbe calkowita' "$out"
    _diag_ma "kreator: szacunek RATE z CPU" 'BPP_NGINX_GLOBAL_RATE ~ 28' "$out"
    _diag_ma "kreator: domyslna z 25-render (IP_QUEUE)" 'teraz: 100 \(domyslna\)' "$out"
    _diag_ma "kreator: zapisany RATE z propozycji" '^BPP_NGINX_GLOBAL_RATE=28$' "$env"
    _diag_ma "kreator: BURST nadaza za RATE (x10)" '^BPP_NGINX_GLOBAL_BURST=280$' "$env"
    _diag_ma "kreator: zapisany IP_RATE wpisany recznie" '^BPP_NGINX_IP_RATE=12$' "$env"
    _diag_nie_ma "kreator: niezmienione domyslne NIE trafiaja do .env" '^BPP_NGINX_IP_(BURST|QUEUE)=' "$env"
    if [ "$(grep -c '^BPP_NGINX_GLOBAL_CONN=' "$cfg/.env")" = 1 ]; then
        pass "kreator: istniejaca niezmieniona zmienna bez duplikatu"
    else
        fail "kreator: BPP_NGINX_GLOBAL_CONN zdublowane w .env"
    fi
    _diag_ma "kreator: bez make up-webserver po 'n'" 'Pozniej: make up-webserver' "$out"
    rm -rf "$fx" "$cfg"

    # --- maly ruch: szacunek z upstream_response_time (mediana 0.050 s, 4 CPU -> 80 r/s -> 56)
    fx="$(mktemp -d)"; cfg="$(mktemp -d)"
    echo 8 > "$fx/ncpu.txt"; echo 0.30 > "$fx/loadavg.txt"
    printf 'x-appserver-1\t4.00%%\n' > "$fx/docker-stats.txt"
    _rlc_access 5 200 0.050 > "$fx/access-60s.log"
    { _rlc_access 150 200 0.050; _rlc_access 20 200 9.000; _rlc_access 30 302 0.001; } > "$fx/access-24h.log"
    : > "$fx/error-24h.log"
    printf 'APPSERVER_CPU_LIMIT=4.0\nBPP_NGINX_GLOBAL_RATE=30\n' > "$cfg/.env"
    out="$(printf '\n\n\n\n\n\nT\nT\n' | BPP_RLC_FIXTURES="$fx" BPP_CONFIGS_DIR="$cfg" \
        bash "$REPO_DIR/scripts/configure-rate-limits.sh" 2>&1)" || fail "configure-rate-limits (maly ruch) zakonczyl sie bledem"
    env="$(cat "$cfg/.env")"
    _diag_ma "kreator: brak odmow w dobie" 'Brak odmow 429 i opoznien' "$out"
    _diag_ma "kreator: mediana tylko z odpowiedzi 200" 'mediana czasu obslugi przez appserver 0\.050 s \(170 odpowiedzi 200\)' "$out"
    _diag_ma "kreator: szacunek z APPSERVER_CPU_LIMIT" 'appserver \(4\.0 CPU\) wyciagnie ok\. 80 r/s => BPP_NGINX_GLOBAL_RATE ~ 56' "$out"
    _diag_ma "kreator: istniejaca wartosc pokazana" 'teraz: 30$' "$out"
    _diag_ma "kreator: nadpisanie istniejacej zmiennej" '^BPP_NGINX_GLOBAL_RATE=56$' "$env"
    if [ "$(grep -c '^BPP_NGINX_GLOBAL_RATE=' "$cfg/.env")" = 1 ]; then
        pass "kreator: nadpisanie bez duplikatu"
    else
        fail "kreator: BPP_NGINX_GLOBAL_RATE zdublowane"
    fi
    _diag_ma "kreator: make up-webserver po 'T'" '\(fixture\) make up-webserver' "$out"
    rm -rf "$fx" "$cfg"
}

# ============================================================
# TEST: go.d/docker.conf — interwal 30 s, render z force-syncem, migracja
# ============================================================
# Kolektor go.d `docker` przy KAZDYM zbiorze wola Info + ImageList +
# 4x ContainerList(all). Na magazynie obrazow containerd (Docker 29+,
# io.containerd.snapshotter.v1) ImageList kosztuje ~0,6 s CPU w dockerd
# I drugie tyle w containerd — przy update_every: 3 netdata trzymala oba
# demony na ~35% rdzenia non stop (zmierzone 2026-09-29: bez netdaty 3%).
# Plik byl copy_if_missing, wiec poprawka interwalu nigdy nie dotarlaby na
# istniejace wdrozenie — stad render+force-sync, a strojenie operatora
# (naglowek pliku zapraszal do edycji update_every) migruje do .env.
# ============================================================

test_netdata_docker_interval() {
    yellow "=== Test: go.d/docker.conf — interwal 30 s + force-sync + migracja ==="

    assert_file_not_exists "defaults: brak docker.conf (copy_if_missing zamrazalby go)" \
        "$REPO_DIR/defaults/netdata/go.d/docker.conf"
    assert_file_exists "defaults: jest docker.conf.tpl" \
        "$REPO_DIR/defaults/netdata/go.d/docker.conf.tpl"

    local cfg out
    # 1. Stara instalacja ze STOCKOWYM plikiem (update_every: 3 = blad) -> 30,
    #    a 3 NIE jest przenoszone do .env jako "strojenie operatora".
    cfg=$(mktemp -d)
    mkdir -p "$cfg/netdata/go.d"
    printf 'BPP_CONFIGS_DIR=%s\n' "$cfg" > "$cfg/.env"
    printf '# stary naglowek\nupdate_every: 3\n\njobs:\n  - name: local\n' \
        > "$cfg/netdata/go.d/docker.conf"
    if ! BPP_CONFIGS_DIR="$cfg" bash "$REPO_DIR/scripts/ensure-config-files.sh" >/dev/null 2>&1; then
        fail "ensure-config-files zwrocil blad (stary docker.conf)"
        rm -rf "$cfg"; return
    fi
    assert_file_contains "stary stock: render update_every: 30" \
        '^update_every: 30$' "$cfg/netdata/go.d/docker.conf"
    assert_file_not_contains "stary stock: 3 nie trafia do .env" \
        'NETDATA_DOCKER_UPDATE_EVERY' "$cfg/.env"
    assert_file_contains "render: socket dockera zostaje" \
        "unix:///var/run/docker.sock" "$cfg/netdata/go.d/docker.conf"
    assert_file_contains "render: rozmiar kontenerow dalej wylaczony" \
        'collect_container_size: no' "$cfg/netdata/go.d/docker.conf"
    assert_file_not_contains "render: brak nierozwinietych placeholderow" \
        '__DOCKER_' "$cfg/netdata/go.d/docker.conf"

    # Idempotencja: wyrenderowany plik (30) NIE moze byc wziety za strojenie
    # operatora przy nastepnym przebiegu i zamrozony w .env.
    BPP_CONFIGS_DIR="$cfg" bash "$REPO_DIR/scripts/ensure-config-files.sh" >/dev/null 2>&1
    assert_file_not_contains "drugi przebieg: wyrenderowane 30 nie trafia do .env" \
        'NETDATA_DOCKER_UPDATE_EVERY' "$cfg/.env"
    rm -rf "$cfg"

    # 2. Stara instalacja RECZNIE PRZESTROJONA (update_every: 10) -> migracja.
    cfg=$(mktemp -d)
    mkdir -p "$cfg/netdata/go.d"
    printf 'BPP_CONFIGS_DIR=%s\n' "$cfg" > "$cfg/.env"
    printf 'update_every: 10\n\njobs:\n  - name: local\n' > "$cfg/netdata/go.d/docker.conf"
    BPP_CONFIGS_DIR="$cfg" bash "$REPO_DIR/scripts/ensure-config-files.sh" >/dev/null 2>&1
    assert_file_contains "strojenie operatora: 10 zmigrowane do .env" \
        '^NETDATA_DOCKER_UPDATE_EVERY=10$' "$cfg/.env"
    assert_file_contains "strojenie operatora: render 10 przezyl force-sync" \
        '^update_every: 10$' "$cfg/netdata/go.d/docker.conf"
    BPP_CONFIGS_DIR="$cfg" bash "$REPO_DIR/scripts/ensure-config-files.sh" >/dev/null 2>&1
    if [ "$(grep -c '^NETDATA_DOCKER_UPDATE_EVERY=' "$cfg/.env")" = "1" ]; then
        pass "drugi przebieg: jedna linia NETDATA_DOCKER_UPDATE_EVERY"
    else
        fail "drugi przebieg: zdublowana NETDATA_DOCKER_UPDATE_EVERY w .env"
    fi
    rm -rf "$cfg"

    # 3. Smiec w .env -> default 30 + ostrzezenie, nigdy yaml, ktorego go.d nie sparsuje.
    cfg=$(mktemp -d)
    printf 'BPP_CONFIGS_DIR=%s\nNETDATA_DOCKER_UPDATE_EVERY=abc\n' "$cfg" > "$cfg/.env"
    out=$(BPP_CONFIGS_DIR="$cfg" bash "$REPO_DIR/scripts/ensure-config-files.sh" 2>&1)
    assert_file_contains "smiec w .env: render 30" \
        '^update_every: 30$' "$cfg/netdata/go.d/docker.conf"
    if printf '%s' "$out" | grep -q 'NETDATA_DOCKER_UPDATE_EVERY'; then
        pass "smiec w .env: ostrzezenie w logu"
    else
        fail "smiec w .env: brak ostrzezenia o NETDATA_DOCKER_UPDATE_EVERY"
    fi
    rm -rf "$cfg"

    # 4. Swieza instalacja bez .env (skrypt potrafi ruszyc przed jego powstaniem)
    #    -> plik i tak musi powstac, inaczej go.d wraca do stockowego interwalu 1 s.
    cfg=$(mktemp -d)
    BPP_CONFIGS_DIR="$cfg" bash "$REPO_DIR/scripts/ensure-config-files.sh" >/dev/null 2>&1
    assert_file_contains "swieza instalka bez .env: render 30" \
        '^update_every: 30$' "$cfg/netdata/go.d/docker.conf"
    rm -rf "$cfg"
}

test_loki_retention_migration() {
    yellow "=== Test: retencja Loki — migracja do .env + render ==="

    local cfg
    cfg=$(mktemp -d)
    mkdir -p "$cfg/loki"

    # Stara instalacja: .env bez LOKI_RETENTION_*, a yaml RECZNIE PRZESTROJONY
    # (mniejszy dysk: 168h zamiast 720h, appserver 999h zamiast 2160h).
    printf 'BPP_CONFIGS_DIR=%s\n' "$cfg" > "$cfg/.env"
    cat > "$cfg/loki/local-config.yaml" <<'YAML'
limits_config:
  retention_period: 168h  # 7 dni - maly dysk
  retention_stream:
    - selector: '{service="appserver"}'
      priority: 1
      period: 999h
    - selector: '{service="dbserver"}'
      priority: 1
      period: 2160h
    - selector: '{service="webserver"}'
      priority: 1
      period: 4320h
YAML

    if ! BPP_CONFIGS_DIR="$cfg" bash "$REPO_DIR/scripts/ensure-config-files.sh" >/dev/null 2>&1; then
        fail "ensure-config-files zwrocil blad (stara instalacja Loki)"
        rm -rf "$cfg"; return
    fi

    assert_file_contains "migracja: LOKI_RETENTION_DEFAULT z yamla (168h, nie 720h)" \
        '^LOKI_RETENTION_DEFAULT=168h$' "$cfg/.env"
    assert_file_contains "migracja: LOKI_RETENTION_APPSERVER z yamla (999h)" \
        '^LOKI_RETENTION_APPSERVER=999h$' "$cfg/.env"
    assert_file_contains "migracja: LOKI_RETENTION_WEBSERVER z yamla (4320h)" \
        '^LOKI_RETENTION_WEBSERVER=4320h$' "$cfg/.env"

    # Render musi ODTWORZYC strojenie operatora, a nie je skasowac.
    assert_file_contains "render: retencja operatora przezyla force-sync" \
        'retention_period: 168h' "$cfg/loki/local-config.yaml"
    assert_file_contains "render: per-stream operatora przezyl force-sync" \
        'period: 999h' "$cfg/loki/local-config.yaml"
    # Zaden placeholder nie moze przeciec do pliku, ktory czyta Loki.
    assert_file_not_contains "render: brak nierozwinietych placeholderow" \
        '__RETENTION_' "$cfg/loki/local-config.yaml"
    # Force-sync ma dowozic RESZTE pliku: klucz dodany w repo po instalacji
    # (tu: wylaczona wbudowana detekcja poziomow) musi sie pojawic.
    assert_file_contains "force-sync: reszta configu dociera na stara instalke" \
        'discover_log_levels: false' "$cfg/loki/local-config.yaml"

    rm -rf "$cfg"

    # Swieza instalacja: brak starego yamla -> wartosci domyslne z repo.
    cfg=$(mktemp -d)
    printf 'BPP_CONFIGS_DIR=%s\n' "$cfg" > "$cfg/.env"
    if ! BPP_CONFIGS_DIR="$cfg" bash "$REPO_DIR/scripts/ensure-config-files.sh" >/dev/null 2>&1; then
        fail "ensure-config-files zwrocil blad (swieza instalacja Loki)"
        rm -rf "$cfg"; return
    fi
    assert_file_contains "swieza instalka: LOKI_RETENTION_DEFAULT=720h" \
        '^LOKI_RETENTION_DEFAULT=720h$' "$cfg/.env"
    assert_file_contains "swieza instalka: render 720h" \
        'retention_period: 720h' "$cfg/loki/local-config.yaml"
    assert_file_contains "swieza instalka: render webserver 4320h" \
        'period: 4320h' "$cfg/loki/local-config.yaml"

    # Idempotencja: drugi przebieg nie przestawia wartosci.
    BPP_CONFIGS_DIR="$cfg" bash "$REPO_DIR/scripts/ensure-config-files.sh" >/dev/null 2>&1 || true
    local n
    n="$(grep -c '^LOKI_RETENTION_DEFAULT=' "$cfg/.env" || true)"
    if [ "$n" -eq 1 ]; then
        pass "LOKI_RETENTION_DEFAULT wystepuje raz po dwoch przebiegach"
    else
        fail "LOKI_RETENTION_DEFAULT wystepuje $n razy po dwoch przebiegach"
    fi

    rm -rf "$cfg"
}

# Redis dostaje minimum 1.0 CPU tym samym mechanizmem co netdata: wartosci
# 0.3-0.9 zapisal w .env dawny configure-resources, wiec sam default w compose
# by do tych serwerow nie dotarl.
test_ensure_config_files_redis_cpu_floor() {
    yellow "=== Test: ensure-config-files podnosi REDIS_CPU_LIMIT do 1.0 ==="
    local cfg para wejscie oczek
    for para in "0.3=1.0" "0.9=1.0" "1.0=1.0" "2.5=2.5"; do
        wejscie="${para%%=*}"; oczek="${para#*=}"
        cfg=$(mktemp -d)
        printf 'BPP_CONFIGS_DIR=%s\nREDIS_CPU_LIMIT=%s\n' "$cfg" "$wejscie" > "$cfg/.env"
        BPP_CONFIGS_DIR="$cfg" bash "$REPO_DIR/scripts/ensure-config-files.sh" >/dev/null 2>&1 \
            || fail "ensure-config-files zwrocil blad (REDIS_CPU_LIMIT=$wejscie)"
        assert_file_contains "redis CPU $wejscie -> $oczek" "^REDIS_CPU_LIMIT=$oczek\$" "$cfg/.env"
        rm -rf "$cfg"
    done
    cfg=$(mktemp -d)
    printf 'BPP_CONFIGS_DIR=%s\n' "$cfg" > "$cfg/.env"
    BPP_CONFIGS_DIR="$cfg" bash "$REPO_DIR/scripts/ensure-config-files.sh" >/dev/null 2>&1 \
        || fail "ensure-config-files zwrocil blad (brak REDIS_CPU_LIMIT)"
    assert_file_not_contains "brak REDIS_CPU_LIMIT nie jest dopisywany" "REDIS_CPU_LIMIT=" "$cfg/.env"
    rm -rf "$cfg"

    # Kolejki Celery nie maja terminu waznosci: volatile-lru ich nie wyrzuci,
    # allkeys-lru mogloby skasowac cala kolejke. Obie galezie (z haslem i bez).
    if [ "$(grep -c -- '--maxmemory-policy volatile-lru' "$REPO_DIR/docker-compose.infrastructure.yml")" = 2 ] \
            && ! grep -q -- '--maxmemory-policy allkeys' "$REPO_DIR/docker-compose.infrastructure.yml"; then
        pass "redis: volatile-lru w obu galeziach startu"
    else
        fail "redis: maxmemory-policy inna niz volatile-lru (kolejka Celery moze zostac wyrzucona)"
    fi
}

# Sonda workera: ping po sukcesie nie powtarza sie przez minute, ale znacznik
# nie moze ukryc awarii ani przezyc restartu PID 1. Uruchamiamy PRAWDZIWY skrypt
# z compose z atrapa `celery`; /proc/1/stat jest linuksowe.
test_worker_healthcheck_znacznik() {
    yellow "=== Test: sonda workerserver — znacznik udanego pingu ==="
    if [ ! -r /proc/1/stat ]; then skip "sonda workera: brak /proc/1/stat (nie Linux)"; return; fi
    local t sonda
    t=$(mktemp -d)
    sonda="$(awk '/^  workerserver:/ { u=1 } u && /- CMD-SHELL/ { c=1; next }
        c && /^        - \|/ { b=1; next } b && !/^          / { exit } b { print substr($0, 11) }' \
        "$REPO_DIR/docker-compose.workers.yml" | sed 's/\$\$/$/g')"
    # Znacznik do katalogu testu, zeby nie dotykac /tmp maszyny.
    printf '%s\n' "$sonda" | sed "s#/tmp/bpp-worker-zdrowy#$t/znacznik#" > "$t/sonda.sh"
    # shellcheck disable=SC2016  # $(cat ...) ma sie rozwinac w atrapie
    printf '#!/bin/sh\necho x >> "%s/pingi"\nexit "$(cat "%s/kod")"\n' "$t" "$t" > "$t/celery"
    chmod +x "$t/celery"
    _sonda() { PATH="$t:$PATH" HOSTNAME=h sh "$t/sonda.sh" >/dev/null 2>&1; }
    _pingi() { if [ -f "$t/pingi" ]; then wc -l < "$t/pingi" | tr -d ' '; else echo 0; fi; }

    echo 1 > "$t/kod"
    if ! _sonda && ! _sonda && [ "$(_pingi)" = 2 ]; then pass "nieudany ping: unhealthy i powtarzany za kazdym razem"; else fail "nieudany ping (pingow: $(_pingi))"; fi
    echo 0 > "$t/kod"
    if _sonda && _sonda && [ "$(_pingi)" = 3 ]; then pass "po sukcesie kolejna sonda nie pinguje"; else fail "sonda pinguje mimo swiezego znacznika (pingow: $(_pingi))"; fi
    echo 1 > "$t/kod"
    touch -d '-70 seconds' "$t/znacznik"
    if ! _sonda && [ "$(_pingi)" = 4 ]; then pass "znacznik starszy niz minuta: ping wraca i wykrywa awarie"; else fail "stary znacznik ukrywa awarie"; fi
    echo inny-start > "$t/znacznik"
    if ! _sonda && [ "$(_pingi)" = 5 ]; then pass "znacznik sprzed restartu PID 1 jest niewazny"; else fail "znacznik przezyl restart kontenera"; fi
    rm -rf "$t"
}

test_ensure_config_files_netdata_floor() {
    yellow "=== Test: ensure-config-files podnosi limity netdaty do minimum ==="

    local cfg
    # Stary .env po configure-resources: 320m / 0.2 -> podniesione do 768m / 1.0.
    cfg=$(mktemp -d)
    printf 'BPP_CONFIGS_DIR=%s\nNETDATA_MEM_LIMIT=320m\nNETDATA_CPU_LIMIT=0.2\n' "$cfg" > "$cfg/.env"
    if ! BPP_CONFIGS_DIR="$cfg" bash "$REPO_DIR/scripts/ensure-config-files.sh" >/dev/null 2>&1; then
        fail "ensure-config-files zwrocil blad (netdata ponizej minimum)"
        rm -rf "$cfg"; return
    fi
    assert_file_contains "netdata RAM 320m -> 768m" "^NETDATA_MEM_LIMIT=768m$" "$cfg/.env"
    assert_file_contains "netdata CPU 0.2 -> 1.0"   "^NETDATA_CPU_LIMIT=1.0$"  "$cfg/.env"
    if [ "$(grep -c '^NETDATA_MEM_LIMIT=' "$cfg/.env")" = "1" ]; then
        pass "NETDATA_MEM_LIMIT wystepuje raz"
    else
        fail "NETDATA_MEM_LIMIT wystepuje raz"
    fi
    rm -rf "$cfg"

    # Wartosci powyzej minimum (strojone przez operatora) zostaja nietkniete.
    cfg=$(mktemp -d)
    printf 'BPP_CONFIGS_DIR=%s\nNETDATA_MEM_LIMIT=1g\nNETDATA_CPU_LIMIT=2.5\n' "$cfg" > "$cfg/.env"
    BPP_CONFIGS_DIR="$cfg" bash "$REPO_DIR/scripts/ensure-config-files.sh" >/dev/null 2>&1 \
        || fail "ensure-config-files zwrocil blad (netdata powyzej minimum)"
    assert_file_contains "netdata RAM 1g bez zmian"  "^NETDATA_MEM_LIMIT=1g$"  "$cfg/.env"
    assert_file_contains "netdata CPU 2.5 bez zmian" "^NETDATA_CPU_LIMIT=2.5$" "$cfg/.env"
    rm -rf "$cfg"

    # Brak zmiennych -> nie dopisujemy (obowiazuje default z compose).
    cfg=$(mktemp -d)
    printf 'BPP_CONFIGS_DIR=%s\n' "$cfg" > "$cfg/.env"
    BPP_CONFIGS_DIR="$cfg" bash "$REPO_DIR/scripts/ensure-config-files.sh" >/dev/null 2>&1 \
        || fail "ensure-config-files zwrocil blad (brak zmiennych netdaty)"
    assert_file_not_contains "brak NETDATA_MEM_LIMIT nie jest dopisywany" "NETDATA_MEM_LIMIT=" "$cfg/.env"
    assert_file_not_contains "brak NETDATA_CPU_LIMIT nie jest dopisywany" "NETDATA_CPU_LIMIT=" "$cfg/.env"
    rm -rf "$cfg"
}

# ============================================================
# TEST: klucz szyfrowania pol BPP (DJANGO_BPP_FIELD_ENCRYPTION_KEY)
# ============================================================
# Swiezy .env i stary .env dostaja klucz Fernet (32 bajty base64 URL-safe);
# istniejacy klucz (i dawny DSPACE_CREDENTIALS_KEY) nigdy nie jest podmieniany.
_klucz_fernet_ok() {
    # 44 znaki base64 URL-safe z '=' na koncu => 32 bajty po zdekodowaniu.
    printf '%s' "$1" | grep -qE '^[A-Za-z0-9_-]{43}=$'
}

test_init_configs_generates_field_encryption_key() {
    yellow "=== Test: init-configs generuje DJANGO_BPP_FIELD_ENCRYPTION_KEY ==="

    setup_temp
    mkdir -p "$CONFIG_DIR"

    make -C "$REPO_COPY" init-configs BPP_CONFIGS_DIR="$CONFIG_DIR" >/dev/null 2>&1

    local key
    key=$(grep '^DJANGO_BPP_FIELD_ENCRYPTION_KEY=' "$CONFIG_DIR/.env" \
        | cut -d= -f2- || true)
    if _klucz_fernet_ok "$key"; then
        pass "DJANGO_BPP_FIELD_ENCRYPTION_KEY ma format klucza Fernet"
    else
        fail "DJANGO_BPP_FIELD_ENCRYPTION_KEY ma format klucza Fernet (jest: '${key}')"
    fi

    cleanup_temp
}

test_ensure_config_files_field_encryption_key_selfheal() {
    yellow "=== Test: ensure-config-files dosypuje klucz szyfrowania pol ==="

    local cfg
    cfg=$(mktemp -d)
    printf 'BPP_CONFIGS_DIR=%s\nDJANGO_BPP_SECRET_KEY=stary-sekret\n' "$cfg" > "$cfg/.env"

    if ! BPP_CONFIGS_DIR="$cfg" bash "$REPO_DIR/scripts/ensure-config-files.sh" >/dev/null 2>&1; then
        fail "ensure-config-files zwrocil blad (stary .env bez klucza)"
        rm -rf "$cfg"; return
    fi

    local key key2 lines
    key=$(grep '^DJANGO_BPP_FIELD_ENCRYPTION_KEY=' "$cfg/.env" | cut -d= -f2- || true)
    if _klucz_fernet_ok "$key"; then
        pass "self-heal: klucz szyfrowania pol ma format Fernet"
    else
        fail "self-heal: klucz szyfrowania pol ma format Fernet (jest: '${key}')"
    fi

    # Jesli jest python3 z cryptography - sprawdz, ze Fernet faktycznie go
    # przyjmuje (format sprawdzony wyzej i tak; to dodatkowa asercja).
    if command -v python3 >/dev/null 2>&1 \
        && python3 -c 'import cryptography' >/dev/null 2>&1; then
        if python3 -c 'import sys; from cryptography.fernet import Fernet; Fernet(sys.argv[1])' \
            "$key" >/dev/null 2>&1; then
            pass "klucz szyfrowania pol akceptowany przez Fernet"
        else
            fail "klucz szyfrowania pol akceptowany przez Fernet"
        fi
    else
        skip "brak python3+cryptography - pomijam walidacje przez Fernet"
    fi

    if ! BPP_CONFIGS_DIR="$cfg" bash "$REPO_DIR/scripts/ensure-config-files.sh" >/dev/null 2>&1; then
        fail "ensure-config-files zwrocil blad (drugi przebieg)"
        rm -rf "$cfg"; return
    fi
    key2=$(grep '^DJANGO_BPP_FIELD_ENCRYPTION_KEY=' "$cfg/.env" | cut -d= -f2- || true)
    if [ "$key" = "$key2" ]; then
        pass "klucz szyfrowania pol stabilny miedzy przebiegami"
    else
        fail "klucz szyfrowania pol stabilny miedzy przebiegami (zrotowal sie)"
    fi
    lines=$(grep -c '^DJANGO_BPP_FIELD_ENCRYPTION_KEY=' "$cfg/.env" || true)
    if [ "$lines" = "1" ]; then
        pass "klucz szyfrowania pol wystepuje raz"
    else
        fail "klucz szyfrowania pol wystepuje raz (jest: $lines)"
    fi
    rm -rf "$cfg"

    # Istniejacy klucz i dawny DSPACE_CREDENTIALS_KEY zostaja nietkniete.
    cfg=$(mktemp -d)
    local stary="beRCn4RUNneKiOizMZEEZDjeZVwdOJ6m2etsvwC3wfs="
    printf 'BPP_CONFIGS_DIR=%s\nDJANGO_BPP_FIELD_ENCRYPTION_KEY=%s\nDSPACE_CREDENTIALS_KEY=%s\n' \
        "$cfg" "$stary" "$stary" > "$cfg/.env"
    if ! BPP_CONFIGS_DIR="$cfg" bash "$REPO_DIR/scripts/ensure-config-files.sh" >/dev/null 2>&1; then
        fail "ensure-config-files zwrocil blad (.env z kluczem)"
        rm -rf "$cfg"; return
    fi
    assert_file_contains "istniejacy klucz szyfrowania pol NIE zostal podmieniony" \
        "^DJANGO_BPP_FIELD_ENCRYPTION_KEY=$stary\$" "$cfg/.env"
    assert_file_contains "DSPACE_CREDENTIALS_KEY zachowany" \
        "^DSPACE_CREDENTIALS_KEY=$stary\$" "$cfg/.env"
    rm -rf "$cfg"
}

test_ensure_config_files_altcha_selfheal() {
    yellow "=== Test: ensure-config-files dosypuje ALTCHA do starego .env ==="

    local cfg
    cfg=$(mktemp -d)

    # Stary .env: bez ALTCHA_HMAC_KEY i bez ZGLOS_CAPTCHA_ENABLED.
    printf 'BPP_CONFIGS_DIR=%s\nDJANGO_BPP_SECRET_KEY=stary-sekret\n' "$cfg" > "$cfg/.env"

    if ! BPP_CONFIGS_DIR="$cfg" bash "$REPO_DIR/scripts/ensure-config-files.sh" >/dev/null 2>&1; then
        fail "ensure-config-files zwrocil blad (stary .env)"
        rm -rf "$cfg"; return
    fi

    assert_file_contains "self-heal: ZGLOS_CAPTCHA_ENABLED=1" \
        "ZGLOS_CAPTCHA_ENABLED=1" "$cfg/.env"

    local key
    key=$(grep '^ALTCHA_HMAC_KEY=' "$cfg/.env" | cut -d= -f2 || true)
    if printf '%s' "$key" | grep -qE '^[0-9a-f]{64}$'; then
        pass "self-heal: ALTCHA_HMAC_KEY to 64 znaki hex"
    else
        fail "self-heal: ALTCHA_HMAC_KEY to 64 znaki hex (jest: '${key}')"
    fi

    # Idempotencja: drugi przebieg NIE rotuje klucza.
    if ! BPP_CONFIGS_DIR="$cfg" bash "$REPO_DIR/scripts/ensure-config-files.sh" >/dev/null 2>&1; then
        fail "ensure-config-files zwrocil blad (drugi przebieg)"
        rm -rf "$cfg"; return
    fi
    local key2
    key2=$(grep '^ALTCHA_HMAC_KEY=' "$cfg/.env" | cut -d= -f2 || true)
    if [ "$key" = "$key2" ]; then
        pass "ALTCHA_HMAC_KEY stabilny miedzy przebiegami"
    else
        fail "ALTCHA_HMAC_KEY stabilny miedzy przebiegami (zrotowal sie)"
    fi
    # Dokladnie jedna linia z kluczem (brak duplikatu klucza w .env).
    local key_lines
    key_lines=$(grep -c '^ALTCHA_HMAC_KEY=' "$cfg/.env" || true)
    if [ "$key_lines" = "1" ]; then
        pass "ALTCHA_HMAC_KEY wystepuje raz"
    else
        fail "ALTCHA_HMAC_KEY wystepuje raz (jest: $key_lines)"
    fi

    rm -rf "$cfg"

    # Instalacja ktora dostala sam klucz (bpp-deploy generuje go od PR #19), ale
    # nigdy flagi - to najliczniejszy przypadek w praktyce (m.in. staging).
    # Flaga MUSI sie dopisac mimo ze klucz juz istnieje, a klucz zostac nietkniety.
    cfg=$(mktemp -d)
    local stary_klucz="aaaaaaaabbbbbbbbccccccccddddddddeeeeeeeeffffffff0000000011111111"
    printf 'BPP_CONFIGS_DIR=%s\nALTCHA_HMAC_KEY=%s\n' "$cfg" "$stary_klucz" > "$cfg/.env"

    if ! BPP_CONFIGS_DIR="$cfg" bash "$REPO_DIR/scripts/ensure-config-files.sh" >/dev/null 2>&1; then
        fail "ensure-config-files zwrocil blad (.env z samym kluczem)"
        rm -rf "$cfg"; return
    fi

    assert_file_contains "istniejacy klucz + brak flagi => flaga dopisana" \
        "ZGLOS_CAPTCHA_ENABLED=1" "$cfg/.env"
    assert_file_contains "istniejacy klucz NIE zostal podmieniony" \
        "ALTCHA_HMAC_KEY=$stary_klucz" "$cfg/.env"

    rm -rf "$cfg"

    # Swiadome wylaczenie captchy przez operatora przezywa `make up`.
    cfg=$(mktemp -d)
    printf 'BPP_CONFIGS_DIR=%s\nZGLOS_CAPTCHA_ENABLED=0\n' "$cfg" > "$cfg/.env"

    if ! BPP_CONFIGS_DIR="$cfg" bash "$REPO_DIR/scripts/ensure-config-files.sh" >/dev/null 2>&1; then
        fail "ensure-config-files zwrocil blad (.env z captcha OFF)"
        rm -rf "$cfg"; return
    fi

    assert_file_contains "ZGLOS_CAPTCHA_ENABLED=0 nienaruszone" \
        "ZGLOS_CAPTCHA_ENABLED=0" "$cfg/.env"
    assert_file_not_contains "captcha OFF nie zostala wlaczona" \
        "ZGLOS_CAPTCHA_ENABLED=1" "$cfg/.env"

    rm -rf "$cfg"
}

# ============================================================
# TEST: walidacja sciezki katalogu konfiguracyjnego
#
# Trzy regresje z jednego miejsca (scripts/lib-config-path.sh):
#  1. katalog-rodzenstwo o wspolnym prefiksie nazwy byl odrzucany jako
#     "wewnatrz repozytorium" — wzorzec "$REPO_DIR"* bez ukosnika,
#  2. pod Windows KAZDA sciezka natywna (C:\dane\bpp) nie pasowala do wzorca
#     /*, byla wiec doklejana do $(pwd) — czyli do repozytorium — i odrzucana;
#     przechodzilo wylacznie ".." (istnieje, obsluguje je galaz `cd && pwd`),
#  3. kontrola: katalog naprawde wewnatrz repo ma byc NADAL odrzucany.
#
# Punkt 2 wykonuje sie realnie na runnerze Windows (job test-windows w CI);
# poza nim to samo pokrywa scripts/test-config-path.sh na atrapie cygpath.
# ============================================================

test_init_configs_path_validation() {
    yellow "=== Test: walidacja sciezki katalogu konfiguracyjnego ==="

    setup_temp

    # 1. Rodzenstwo o wspolnym prefiksie: <work>/bpp-deploy-configs lezy OBOK
    #    repozytorium <work>/bpp-deploy, nie w nim.
    #
    #    `pwd -P` jest konieczne, inaczej test jest PUSTY na macOS: init-configs
    #    liczy REPO_DIR z getcwd() (/private/var/...), a $WORK_DIR z mktemp to
    #    /var/... — prefiksy nie maja szans sie pokryc i nawet zepsuta walidacja
    #    przechodzi.
    local work_phys
    work_phys="$(cd "$WORK_DIR" && pwd -P)"
    local sibling="$work_phys/bpp-deploy-configs"
    local out="$WORK_DIR/sibling.log"
    if make -C "$REPO_COPY" init-configs BPP_CONFIGS_DIR="$sibling" >"$out" 2>&1 </dev/null; then
        assert_file_contains "katalog obok repo zapisany w .env" \
            "BPP_CONFIGS_DIR=$sibling" "$REPO_COPY/.env"
    else
        fail "katalog obok repo (wspolny prefiks nazwy) odrzucony: $(tail -3 "$out" | tr '\n' ' ')"
    fi

    # 2. Kontrola: katalog wewnatrz repozytorium nadal odrzucany. Bez tego
    #    asercja z punktu 1 przechodzilaby takze po skasowaniu calej walidacji.
    #
    #    Sciezka WZGLEDNA ("configs") swiadomie — to realna pomylka usera, a
    #    przy okazji jedyna postac odporna na symlinki w $TMPDIR: init-configs
    #    absolutyzuje ja wzgledem wlasnego CWD, wiec obie strony porownania
    #    powstaja tak samo (na macOS /var vs /private/var rozjechaloby sie).
    rm -f "$REPO_COPY/.env"
    out="$WORK_DIR/inside.log"
    if make -C "$REPO_COPY" init-configs BPP_CONFIGS_DIR=configs >"$out" 2>&1 </dev/null; then
        fail "katalog WEWNATRZ repozytorium zostal przyjety"
    else
        assert_file_contains "katalog wewnatrz repo odrzucony" "wewnatrz repozytorium" "$out"
        if [ -f "$REPO_COPY/.env" ]; then
            fail ".env nie powinien powstac po odrzuceniu sciezki"
        else
            pass ".env nie powstal po odrzuceniu sciezki"
        fi
    fi

    # 3. Sciezka w postaci natywnej Windows, podana na stdin jak przez usera.
    rm -f "$REPO_COPY/.env"
    if command -v cygpath >/dev/null 2>&1; then
        local win_cfg
        win_cfg="$(cygpath -w "$WORK_DIR")\\win-instance"
        out="$WORK_DIR/windows.log"
        printf '%s\n' "$win_cfg" | make -C "$REPO_COPY" init-configs >"$out" 2>&1 || true
        assert_file_not_contains "natywna sciezka Windows nie jest brana za wnetrze repo" \
            "wewnatrz repozytorium" "$out"
        assert_dir_exists "katalog z natywnej sciezki Windows utworzony" "$WORK_DIR/win-instance"
    else
        skip "natywna sciezka Windows (C:\\...) — wymaga Git Bash/MSYS2"
    fi

    cleanup_temp
}

# ============================================================
# TEST: install-docker pod Windows (Git Bash) idzie przez wingeta
# ============================================================
#
# Windows jest udawany stubem `cygpath` w PATH (ta sama konwencja co
# scripts/test-config-path.sh), dzieki czemu regresja jest lapana takze na
# Linuksie i macOS — a tam wlasnie chodzi CI.
#
# Sedno kontraktu: galaz windowsowa MUSI wykonac sie PRZED sprawdzeniem
# roota. Test biegnie jako zwykly user, wiec gdyby ktos ja przestawil nizej,
# skrypt skonczylby sie komunikatem o sudo i asercje pojda na czerwono.
# ============================================================
# Backup konfiguracji (.env z kluczem szyfrowania sekretow)
# ============================================================

perm_of() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }

# Git Bash na NTFS nie ma uniksowych praw (stat zawsze pokazuje 644), wiec tam
# asercje trybu 0600 sa pomijane. Produkcyjnie archiwa i tak powstaja w
# linuksowym kontenerze (backup-runner / alpine).
_no_posix_modes() {
    command -v cygpath >/dev/null 2>&1 && return 0
    case "$(uname -s 2>/dev/null || echo unknown)" in
        MINGW*|MSYS*|CYGWIN*) return 0 ;;
    esac
    return 1
}
assert_mode_600() {
    if _no_posix_modes; then skip "$1 (Windows/NTFS: brak praw POSIX)"; return; fi
    local p
    p="$(perm_of "$2" 2>/dev/null || echo brak)"
    if [ "$p" = "600" ]; then pass "$1"; else fail "$1 (oczekiwane 600, jest $p)"; fi
}

# Minimalny katalog konfiguracyjny z sekretami i logiem do wykluczenia.
_make_cfg_dir() {
    local cfg="$1"
    mkdir -p "$cfg/rclone" "$cfg/logs" "$cfg/ssl"
    chmod 755 "$cfg"
    printf 'DJANGO_BPP_SECRET_KEY=s3kret\nDJANGO_BPP_FIELD_ENCRYPTION_KEY=beRCn4RUNneKiOizMZEEZDjeZVwdOJ6m2etsvwC3wfs=\nDJANGO_BPP_DB_PASSWORD=haslo\n' > "$cfg/.env"
    chmod 600 "$cfg/.env"
    printf '[backup_enc]\ntype = crypt\npassword = xyz\n' > "$cfg/rclone/rclone.conf"
    echo "duzy log" > "$cfg/logs/autoupdate-cron.log"
}

test_config_backup_script() {
    yellow "=== Test: scripts/config-backup.sh — archiwum konfiguracji ==="

    local w cfg bk out rc
    w=$(mktemp -d); cfg="$w/cfg"; bk="$w/backup"
    mkdir -p "$bk"; _make_cfg_dir "$cfg"

    rc=0
    out="$(BPP_CONFIG_SRC_DIR="$cfg" BPP_BACKUP_DIR="$bk" \
        sh "$REPO_DIR/scripts/config-backup.sh" 20261024-023000 2>&1)" || rc=$?
    local arch="$bk/config-backup-20261024-023000.tar.gz"
    if [ "$rc" = 0 ] && [ "$(printf '%s\n' "$out" | tail -n 1)" = "$arch" ]; then
        pass "config-backup.sh: exit 0, ostatnia linia stdout = sciezka archiwum"
    else
        fail "config-backup.sh: exit 0 i sciezka na stdout (rc=$rc, out=$out)"
    fi
    assert_file_exists "archiwum konfiguracji powstalo obok zrzutow" "$arch"
    # MUTACYJNY: bez `umask 077` (albo chmod) archiwum z kluczem bylo by 0644.
    assert_mode_600 "MUTACYJNY: archiwum konfiguracji ma tryb 600" "$arch"
    local list
    list="$(tar tzf "$arch" 2>/dev/null || true)"
    if printf '%s\n' "$list" | grep -qx './.env'; then
        pass "archiwum zawiera .env"
    else
        fail "archiwum zawiera .env (lista: $list)"
    fi
    if printf '%s\n' "$list" | grep -qx './rclone/rclone.conf'; then
        pass "archiwum zawiera rclone/rclone.conf (haslo backup_enc:)"
    else
        fail "archiwum zawiera rclone/rclone.conf"
    fi
    if printf '%s\n' "$list" | grep -q 'logs/\|\.log$'; then
        fail "archiwum NIE zawiera logow (lista: $list)"
    else
        pass "archiwum NIE zawiera logow (logs/, *.log)"
    fi
    # Odtworzenie bajt-w-bajt.
    mkdir -p "$w/x"
    tar xzf "$arch" -C "$w/x"
    if cmp -s "$cfg/.env" "$w/x/.env"; then
        pass "rozpakowany .env identyczny z oryginalem"
    else
        fail "rozpakowany .env identyczny z oryginalem"
    fi
    if [ -n "$(find "$bk" -maxdepth 1 -name '*.tmp')" ]; then
        fail "po udanym backupie nie zostaje plik .tmp"
    else
        pass "po udanym backupie nie zostaje plik .tmp"
    fi

    # Brak mountu (kontener sprzed `make up`): exit 4, zadnego pliku.
    rm -rf "$bk"; mkdir -p "$bk"
    rc=0
    BPP_CONFIG_SRC_DIR="$w/nie-ma" BPP_BACKUP_DIR="$bk" \
        sh "$REPO_DIR/scripts/config-backup.sh" 20261024-023000 >/dev/null 2>&1 || rc=$?
    assert_eq_rc "brak katalogu konfiguracyjnego -> exit 4" "4" "$rc"
    if [ -z "$(ls -A "$bk")" ]; then
        pass "brak katalogu konfiguracyjnego -> zadnego pliku w katalogu backupow"
    else
        fail "brak katalogu konfiguracyjnego -> zadnego pliku (jest: $(ls -A "$bk"))"
    fi
    rm -rf "$w"
}

# Prosta asercja rownosci (test_makefile.sh nie ma assert_eq).
assert_eq_rc() {
    if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (oczekiwane '$2', jest '$3')"; fi
}

test_restore_config() {
    yellow "=== Test: scripts/restore-config.sh — odtwarzanie konfiguracji ==="

    local w cfg bk arch rc
    w=$(mktemp -d); cfg="$w/cfg"; bk="$w/backup"
    mkdir -p "$bk"; _make_cfg_dir "$cfg"
    BPP_CONFIG_SRC_DIR="$cfg" BPP_BACKUP_DIR="$bk" \
        sh "$REPO_DIR/scripts/config-backup.sh" 20261024-023000 >/dev/null
    arch="$bk/config-backup-20261024-023000.tar.gz"
    cp "$cfg/.env" "$w/env.oryginal"

    # Zmieniony .env (np. po awarii / pomylkowej edycji).
    printf 'DJANGO_BPP_SECRET_KEY=inny\nNOWA=1\n' > "$cfg/.env"
    cp "$cfg/.env" "$w/env.zmieniony"

    # 1. EOF na stdin (brak TTY, autoupdate, cron) -> NIE nadpisuje.
    rc=0
    FILE="$arch" BPP_CONFIGS_DIR="$cfg" BPP_REPO_ENV_FILE="$w/repo.env" \
        bash "$REPO_DIR/scripts/restore-config.sh" </dev/null >/dev/null 2>&1 || rc=$?
    if [ "$rc" != 0 ] && cmp -s "$cfg/.env" "$w/env.zmieniony"; then
        pass "MUTACYJNY: EOF zamiast potwierdzenia -> .env nietkniety, exit != 0"
    else
        fail "EOF zamiast potwierdzenia -> .env nietkniety (rc=$rc)"
    fi
    # 2. Odpowiedz inna niz "tak" -> NIE nadpisuje.
    rc=0
    echo "t" | FILE="$arch" BPP_CONFIGS_DIR="$cfg" BPP_REPO_ENV_FILE="$w/repo.env" \
        bash "$REPO_DIR/scripts/restore-config.sh" >/dev/null 2>&1 || rc=$?
    if [ "$rc" != 0 ] && cmp -s "$cfg/.env" "$w/env.zmieniony"; then
        pass "odpowiedz 't' (nie 'tak') -> .env nietkniety"
    else
        fail "odpowiedz 't' -> .env nietkniety (rc=$rc)"
    fi
    if ls "$cfg"/.env.przed-restore-* >/dev/null 2>&1; then
        fail "po odmowie nie powstaje kopia .env.przed-restore-*"
    else
        pass "po odmowie nie powstaje kopia .env.przed-restore-*"
    fi
    # Wartosci sekretow nie wyciekaja na ekran (tylko nazwy zmiennych).
    local screen
    screen="$(FILE="$arch" BPP_CONFIGS_DIR="$cfg" BPP_REPO_ENV_FILE="$w/repo.env" \
        bash "$REPO_DIR/scripts/restore-config.sh" </dev/null 2>&1 || true)"
    if printf '%s' "$screen" | grep -q 's3kret\|beRCn4RUN\|haslo'; then
        fail "lista roznic NIE pokazuje wartosci sekretow"
    else
        pass "lista roznic NIE pokazuje wartosci sekretow"
    fi
    if printf '%s' "$screen" | grep -q 'DJANGO_BPP_FIELD_ENCRYPTION_KEY'; then
        pass "lista roznic ostrzega o zmianie klucza szyfrowania"
    else
        fail "lista roznic ostrzega o zmianie klucza szyfrowania"
    fi

    # 3. "tak" -> .env identyczny z archiwizowanym, kopia poprzedniego 600,
    #    uprawnienia katalogu zachowane (kontenery nie-root czytaja bind-mounty).
    rc=0
    echo "tak" | FILE="$arch" BPP_CONFIGS_DIR="$cfg" BPP_REPO_ENV_FILE="$w/repo.env" \
        bash "$REPO_DIR/scripts/restore-config.sh" >/dev/null 2>&1 || rc=$?
    assert_eq_rc "potwierdzony restore -> exit 0" "0" "$rc"
    if cmp -s "$cfg/.env" "$w/env.oryginal"; then
        pass "odtworzony .env identyczny z archiwizowanym"
    else
        fail "odtworzony .env identyczny z archiwizowanym"
    fi
    local prev
    prev="$(find "$cfg" -maxdepth 1 -name '.env.przed-restore-*' | sed -n '1p')"
    if [ -n "$prev" ] && cmp -s "$prev" "$w/env.zmieniony"; then
        pass "kopia poprzedniego .env zachowana (.env.przed-restore-*)"
    else
        fail "kopia poprzedniego .env zachowana (.env.przed-restore-*)"
    fi
    assert_mode_600 "kopia poprzedniego .env ma tryb 600" "${prev:-/nie-ma}"
    assert_mode_600 "odtworzony .env ma tryb 600" "$cfg/.env"
    assert_eq_rc "MUTACYJNY: uprawnienia katalogu konfiguracyjnego zachowane (755)" \
        "755" "$(perm_of "$cfg")"
    if ls "$w"/config-przed-restore-cfg-*.tar.gz >/dev/null 2>&1; then
        pass "pelny restore archiwizuje poprzedni katalog konfiguracyjny"
    else
        fail "pelny restore archiwizuje poprzedni katalog konfiguracyjny"
    fi
    assert_file_exists "brak repo .env -> restore zapisuje wskaznik BPP_CONFIGS_DIR" "$w/repo.env"
    assert_file_contains "repo .env wskazuje odtworzony katalog" "^BPP_CONFIGS_DIR=$cfg\$" "$w/repo.env"
    assert_file_contains "repo .env: COMPOSE_PROJECT_NAME = basename (jak init-configs)" \
        "^COMPOSE_PROJECT_NAME=cfg\$" "$w/repo.env"

    # 4. Swiezy host: katalog nie istnieje -> bez pytania, pelne odtworzenie.
    rc=0
    FILE="$arch" BPP_CONFIGS_DIR="$w/nowy" BPP_REPO_ENV_FILE="$w/repo2.env" \
        bash "$REPO_DIR/scripts/restore-config.sh" </dev/null >/dev/null 2>&1 || rc=$?
    assert_eq_rc "swiezy host (brak katalogu) -> exit 0 bez pytania" "0" "$rc"
    if cmp -s "$w/nowy/.env" "$w/env.oryginal" && [ -f "$w/nowy/rclone/rclone.conf" ]; then
        pass "swiezy host: .env i rclone.conf odtworzone"
    else
        fail "swiezy host: .env i rclone.conf odtworzone"
    fi

    # 5. Archiwum z wpisem `..` -> odmowa, nic nie zapisane poza celem.
    # Budowane python3/tarfile: GNU tar przy tworzeniu zdejmuje wiodace `../`
    # ("Removing leading ../"), wiec archiwum z tar-a nie testowaloby niczego.
    if ! command -v python3 >/dev/null 2>&1; then
        skip "brak python3 - pomijam test archiwum z wpisem '..'"
        rm -rf "$w"; return
    fi
    python3 - "$w/evil.tar.gz" <<'PY'
import io, sys, tarfile
with tarfile.open(sys.argv[1], "w:gz") as t:
    for name, data in ((".env", b"X=1\n"), ("../pwned", b"zlo\n")):
        ti = tarfile.TarInfo(name); ti.size = len(data)
        t.addfile(ti, io.BytesIO(data))
PY
    rc=0
    FILE="$w/evil.tar.gz" BPP_CONFIGS_DIR="$w/cel" BPP_REPO_ENV_FILE="$w/repo3.env" \
        bash "$REPO_DIR/scripts/restore-config.sh" </dev/null >/dev/null 2>&1 || rc=$?
    if [ "$rc" != 0 ] && [ ! -e "$w/cel" ]; then
        pass "archiwum z wpisem '..' odrzucone przed rozpakowaniem"
    else
        fail "archiwum z wpisem '..' odrzucone (rc=$rc)"
    fi
    rm -rf "$w"
}

test_restore_config_first_run() {
    yellow "=== Test: make restore-config dostepny bez repo .env (swiezy host) ==="
    # Na swiezym hoscie Makefile w trybie FIRST_RUN definiuje tylko `setup`
    # (-> init-configs -> NOWY klucz szyfrowania). restore-config musi byc
    # zdefiniowany przed `ifdef FIRST_RUN`.
    local w out
    w=$(mktemp -d)
    cp "$REPO_DIR/Makefile" "$w/Makefile"
    cp -R "$REPO_DIR/mk" "$w/mk"
    out="$(make -n -C "$w" restore-config FILE=/x BPP_CONFIGS_DIR=/y 2>&1 || true)"
    if printf '%s' "$out" | grep -q 'scripts/restore-config.sh'; then
        pass "make restore-config dziala w trybie FIRST_RUN"
    else
        fail "make restore-config dziala w trybie FIRST_RUN ($out)"
    fi
    rm -rf "$w"
}

test_images_archive_wiring() {
    yellow "=== Test: archiwum obrazow - make images-load bez .env, mount repo, testy w CI ==="
    # images-load musi dzialac na swiezym hoscie (bez repo .env) - jak
    # restore-config: w trybie FIRST_RUN istnieje tylko `setup`.
    local w out runner
    w=$(mktemp -d)
    cp "$REPO_DIR/Makefile" "$w/Makefile"
    cp -R "$REPO_DIR/mk" "$w/mk"
    out="$(make -n -C "$w" images-load FILE=/x 2>&1 || true)"
    if printf '%s' "$out" | grep -q 'scripts/images-load.sh'; then
        pass "make images-load dziala w trybie FIRST_RUN"
    else
        fail "make images-load dziala w trybie FIRST_RUN ($out)"
    fi
    rm -rf "$w"
    # git bundle w kroku 2c potrzebuje repo w orkiestratorze. Bez mountu krok
    # jest pomijany (BRAK-MOUNTU), czyli DR bez GitHuba po cichu nie dziala.
    runner="$(svc_block backup-runner "$REPO_DIR/docker-compose.backup.yml")"
    assert_svc_contains "backup-runner montuje repo :ro (git bundle)" '.:/repo:ro' "$runner"
    assert_file_contains "make test wola test-images.sh" 'test-images.sh' "$REPO_DIR/Makefile"
    assert_file_contains "CI wola test-images.sh" 'test-images.sh' "$REPO_DIR/.github/workflows/ci.yml"
    assert_file_contains "make images-save idzie przez backup-runnera (ten sam kod co cykl)" \
        'backup-runner /scripts/images-archive.sh save' "$REPO_DIR/mk/rclone.mk"
}

test_restore_server_wiring() {
    yellow "=== Test: make restore-server bez .env (swiezy host), proba-odtworzenia, testy w CI ==="
    # Na swiezym hoscie FIRST_RUN definiuje tylko `setup` -> init-configs ->
    # NOWY klucz szyfrowania. restore-server musi byc przed `ifdef FIRST_RUN`.
    local w out
    w=$(mktemp -d)
    cp "$REPO_DIR/Makefile" "$w/Makefile"
    cp -R "$REPO_DIR/mk" "$w/mk"
    out="$(make -n -C "$w" restore-server DATA=20261124 2>&1 || true)"
    if printf '%s' "$out" | grep -q 'scripts/restore-server.sh' && printf '%s' "$out" | grep -q 'DATA="20261124"'; then
        pass "make restore-server dziala w trybie FIRST_RUN i przekazuje DATA"
    else
        fail "make restore-server dziala w trybie FIRST_RUN ($out)"
    fi
    if printf '%s' "$out" | grep -q 'init-configs'; then
        fail "make restore-server nie wola init-configs"
    else
        pass "make restore-server nie wola init-configs"
    fi
    rm -rf "$w"
    assert_file_contains "proba-odtworzenia wola restore-server.sh --proba" \
        'restore-server.sh --proba' "$REPO_DIR/mk/deployment.mk"
    assert_file_contains "test-upgrade korzysta ze wspolnej lib-shadow.sh" \
        'lib-shadow.sh' "$REPO_DIR/scripts/test-upgrade.sh"
    assert_file_contains "make test wola test-restore-server.sh" 'test-restore-server.sh' "$REPO_DIR/Makefile"
    assert_file_contains "CI wola test-restore-server.sh" 'test-restore-server.sh' "$REPO_DIR/.github/workflows/ci.yml"
}

test_backup_runner_mounts_configs() {
    yellow "=== Test: backup-runner montuje katalog konfiguracyjny :ro ==="
    local runner
    runner="$(svc_block backup-runner "$REPO_DIR/docker-compose.backup.yml")"
    # shellcheck disable=SC2016  # wzorzec doslowny
    assert_svc_contains "backup-runner: \${BPP_CONFIGS_DIR}:/configs:ro (zrodlo kroku 2b)" \
        '${BPP_CONFIGS_DIR}:/configs:ro' "$runner"
    assert_file_contains "make backup obejmuje config-backup" \
        '^backup: db-backup media-backup config-backup' "$REPO_DIR/mk/database.mk"
}

test_db_autotune_external() {
    yellow "=== Test: make db-autotune-external (gotowiec dla zewnetrznej bazy) ==="
    local out rc skrypt="$REPO_DIR/scripts/db-autotune-external.sh"
    _ma() { if grep -qF -- "$2" <<<"$out"; then pass "$1"; else fail "$1 (brak '$2')"; fi; }

    rc=0; out="$(BPP_AUTOTUNE_LIVE=0 bash "$skrypt" 16G 8 </dev/null 2>&1)" || rc=$?
    if [ "$rc" -eq 0 ]; then pass "16G/8: exit 0"; else fail "16G/8: exit $rc"; fi
    # Te same wzory co baza w Dockerze (dbserver/autotune.sh)
    _ma "shared_buffers = 25% RAM"               "shared_buffers = 4GB"
    _ma "max_connections z RAM (cap 250)"        "max_connections = 250"
    _ma "CPU podane, nie wykryte z hosta"        "max_worker_processes = 8"
    _ma "wersja ALTER SYSTEM"                    "ALTER SYSTEM SET shared_buffers = '4GB';"
    _ma "reload po ALTER SYSTEM"                 "SELECT pg_reload_conf();"
    _ma "JIT wylaczony (postgresql.conf)"        "jit = off"
    _ma "JIT wylaczony (ALTER SYSTEM)"           "ALTER SYSTEM SET jit = 'off';"
    _ma "lista parametrow wymagajacych restartu" "(reload nie wystarczy): max_connections"
    if grep -q "POSTGRESQL_RAM_THIS_MUCH" <<<"$out"; then
        fail "komentarze o zmiennych kontenera nie trafiaja do gotowca"
    else
        pass "komentarze o zmiennych kontenera nie trafiaja do gotowca"
    fi

    # 2 rdzenie maja dac 2, nawet gdy host testowy ma ich wiecej
    out="$(BPP_AUTOTUNE_LIVE=0 bash "$skrypt" 512M 2 </dev/null 2>&1)" || true
    _ma "512M: max_connections = 50"             "max_connections = 50"
    _ma "512M: max_worker_processes = 2"         "max_worker_processes = 2"
    _ma "512M: ostrzezenie o malej bazie"        "to malo dla BPP"

    local zle
    for zle in "3x 8" "16G 0" "16G abc" "100M 4"; do
        # shellcheck disable=SC2086  # celowo: dwa argumenty
        rc=0; BPP_AUTOTUNE_LIVE=0 bash "$skrypt" $zle </dev/null >/dev/null 2>&1 || rc=$?
        if [ "$rc" -eq 2 ]; then pass "odrzuca '$zle' (exit 2)"; else fail "odrzuca '$zle' (exit $rc)"; fi
    done
    rc=0; BPP_AUTOTUNE_LIVE=0 bash "$skrypt" </dev/null >/dev/null 2>&1 || rc=$?
    if [ "$rc" -eq 2 ]; then pass "bez parametrow i bez TTY: usage, nie wisi"; else fail "bez parametrow: exit $rc"; fi

    # Kontener: bez POSTGRESQL_NPROC autotune dalej wykrywa rdzenie sam
    out="$(POSTGRESQL_RAM_THIS_MUCH_GB=1024 sh "$REPO_DIR/dbserver/autotune.sh")"
    _ma "autotune w kontenerze: rdzenie wykryte" \
        "max_worker_processes = $(getconf _NPROCESSORS_ONLN 2>/dev/null || nproc)"
    # shellcheck disable=SC2016  # wzorzec doslowny
    assert_file_contains "make db-autotune-external przekazuje RAM i CPU" \
        'db-autotune-external.sh "$(or $(RAM),$(BPP_DB_RAM))" "$(or $(CPU),$(BPP_DB_CPUS))"' "$REPO_DIR/mk/database.mk"
}

# make db-autotune: strojenie liczone na hoscie -> $BPP_CONFIGS_DIR/postgresql/
# autotune.env (nadpisania: POSTGRESQL_CONF_* w .env), kontener tylko
# przepisuje (dbserver/conf-z-env.sh). Pomiar dysku zastepuje
# hook BPP_DB_AUTOTUNE_LAT_US (fio/dd nie biegna w CI), docker - NO_DOCKER/atrapa.
test_db_autotune() {
    yellow "=== Test: make db-autotune (postgresql/autotune.env) + conf-z-env.sh ==="
    local t out rc env plik skrypt="$REPO_DIR/scripts/db-autotune.sh" linux=0
    [ "$(uname -s)" = "Linux" ] && linux=1
    t=$(mktemp -d)
    env="$t/cfg/.env"
    plik="$t/cfg/postgresql/autotune.env"
    mkdir -p "$t/cfg" "$t/bin" "$t/dysk"
    _ma() { if grep -qF -- "$2" <<<"$out"; then pass "$1"; else fail "$1 (brak '$2' w: $(tr '\n' ';' <<<"$out" | cut -c1-400))"; fi; }
    _nie_ma() { if grep -qF -- "$2" <<<"$out"; then fail "$1 (jest '$2')"; else pass "$1"; fi; }
    _uruchom() {  # [--auto]  — wynik w $out/$rc
        rc=0
        out="$(BPP_CONFIGS_DIR="$t/cfg" BPP_REPO_ENV="$t/repo.env" BPP_DB_AUTOTUNE_NO_DOCKER="${NODOCKER-1}" \
            BPP_DB_AUTOTUNE_LAT_US="${LAT-100}" DIR="$t/dysk" PATH="$t/bin:$PATH" \
            bash "$skrypt" "$@" </dev/null 2>&1)" || rc=$?
    }
    : > "$t/repo.env"

    # --- conf-z-env.sh: przepisanie 1:1, apostrofy, puste pominiete, brak -> 3
    out="$(env -i PATH="$PATH" POSTGRESQL_CONF_shared_buffers=4GB "POSTGRESQL_CONF_x=a'b" \
        POSTGRESQL_CONF_puste= sh "$REPO_DIR/dbserver/conf-z-env.sh")"
    _ma "conf-z-env: wartosc w apostrofach" "shared_buffers = '4GB'"
    _ma "conf-z-env: apostrof podwojony"    "x = 'a''b'"
    _nie_ma "conf-z-env: pusta wartosc pominieta" "puste"
    rc=0; env -i PATH="$PATH" sh "$REPO_DIR/dbserver/conf-z-env.sh" >/dev/null 2>&1 || rc=$?
    if [ "$rc" -eq 3 ]; then pass "conf-z-env: bez zmiennych kod 3 (autotune w kontenerze)"; else fail "conf-z-env: bez zmiennych kod $rc"; fi
    # plik z make db-autotune + nadpisania z .env (env wygrywa, puste usuwa)
    printf '# komentarz\nPOSTGRESQL_CONF_shared_buffers=1GB\r\nPOSTGRESQL_CONF_work_mem=4MB\nPOSTGRESQL_CONF_random_page_cost=1.1\n' > "$t/at.env"
    out="$(env -i PATH="$PATH" CONF_PLIK="$t/at.env" POSTGRESQL_CONF_shared_buffers=2GB POSTGRESQL_CONF_work_mem= \
        sh "$REPO_DIR/dbserver/conf-z-env.sh")"
    _ma "conf-z-env: wartosc z pliku"             "random_page_cost = '1.1'"
    _ma "conf-z-env: .env wygrywa z plikiem"     "shared_buffers = '2GB'"
    _nie_ma "conf-z-env: CR z pliku obciety"     "$(printf '\r')"
    _nie_ma "conf-z-env: pusta w .env usuwa parametr z pliku" "work_mem"
    _nie_ma "conf-z-env: komentarz pliku pominiety" "komentarz"
    assert_file_contains "entrypoint: conf-z-env przed autotune.sh" 'CONF_Z_ENV' "$REPO_DIR/dbserver/docker-entrypoint-autotune.sh"
    assert_file_contains "entrypoint: jit = off na poczatku pliku (POSTGRESQL_CONF_jit nadpisuje)" \
        'echo "jit = off"' "$REPO_DIR/dbserver/docker-entrypoint-autotune.sh"
    assert_file_contains "compose: conf-z-env.sh zamontowany" 'dbserver/conf-z-env.sh:/conf-z-env.sh:ro' "$REPO_DIR/docker-compose.database.yml"
    # shellcheck disable=SC2016  # wzorzec doslowny
    assert_file_contains "compose: katalog postgresql/ zamontowany (nie env_file)" '${BPP_CONFIGS_DIR}/postgresql:/bpp-postgresql:ro' "$REPO_DIR/docker-compose.database.yml"
    # shellcheck disable=SC2016  # wzorzec doslowny
    assert_file_contains "ensure-config-files zaklada postgresql/ (nie root przez Dockera)" 'mkdir -p "$BPP_CONFIGS_DIR/postgresql"' "$REPO_DIR/scripts/ensure-config-files.sh"
    assert_file_contains "shadow-baza ignoruje POSTGRESQL_CONF_* (inny limit RAM)" 'BPP_AUTOTUNE_IGNORE_CONF=1' "$REPO_DIR/scripts/lib-shadow.sh"
    assert_file_contains "make up: krok db-autotune-auto" '^up: .*db-autotune-auto ensure-config-files' "$REPO_DIR/mk/deployment.mk"
    if sh "$REPO_DIR/dbserver/autotune.sh" --test 2>/dev/null; then pass "autotune.sh --test bez zmian"; else fail "autotune.sh --test"; fi

    # --- jawne make db-autotune: limity bazy z .env, nie RAM hosta; caly plik
    printf 'A=1\nDBSERVER_MEM_LIMIT=4g\nDBSERVER_CPU_LIMIT=1.5\nPOSTGRESQL_CONF_work_mem=8MB\nZ=2\n' > "$env"
    chmod 600 "$env"; cp "$env" "$t/przed"
    _uruchom
    if [ "$rc" -eq 0 ]; then pass "db-autotune: exit 0"; else fail "db-autotune: exit $rc: $out"; fi
    _ma "raport: nadpisania z .env wymienione" "Nadpisane w .env (wygrywaja z plikiem): work_mem"
    if cmp -s "$env" "$t/przed"; then pass ".env nietkniety (strojenie w osobnym pliku)"; else fail ".env zmieniony: $(diff "$t/przed" "$env" | tr '\n' ';')"; fi
    out="$(cat "$plik" 2>/dev/null)"
    # 4g x 0.95 = 3891 MB -> shared_buffers 25% = 996096 kB
    _ma "RAM z DBSERVER_MEM_LIMIT x 0.95"           "POSTGRESQL_CONF_shared_buffers=996096kB"
    _ma "rdzenie z DBSERVER_CPU_LIMIT (1.5 -> 2)"   "POSTGRESQL_CONF_max_worker_processes=2"
    _ma "wejscie zapisane w komentarzu"             "# wejscie: DBSERVER_MEM_LIMIT=4g POSTGRESQL_RAM_PERCENT=0.95 DBSERVER_CPU_LIMIT=1.5"
    if [ "$linux" -eq 1 ]; then
        _ma "dysk 0,1 ms -> random_page_cost 1.1"   "POSTGRESQL_CONF_random_page_cost=1.1"
        _ma "dysk 0,1 ms -> effective_io_concurrency 200" "POSTGRESQL_CONF_effective_io_concurrency=200"
    fi
    # shellcheck disable=SC2012  # ls celowo: stat nie jest przenosny
    if [ "$(ls -l "$plik" 2>/dev/null | cut -c1-10)" = "-rw-r--r--" ]; then
        pass "autotune.env w trybie 0644"
    else
        fail "tryb autotune.env: $(ls -l "$plik" 2>&1)"
    fi

    # ponowne uruchomienie pisze plik od nowa (reczna linia znika)
    echo 'POSTGRESQL_CONF_reczne=1' >> "$plik"
    LAT=5000 _uruchom
    out="$(cat "$plik")"
    if [ "$(grep -c '^POSTGRESQL_CONF_shared_buffers=' "$plik")" -eq 1 ] && ! grep -q reczne "$plik"; then
        pass "ponowne db-autotune: plik napisany od nowa"
    else
        fail "ponowne db-autotune: $out"
    fi
    if [ "$linux" -eq 1 ]; then
        _ma "dysk 5 ms (HDD) -> random_page_cost 4.0" "POSTGRESQL_CONF_random_page_cost=4.0"
    fi

    # --- --auto, plik jest: nic nie mierzy; zmiana limitu -> tylko ostrzezenie
    # -i.bak: przenośne na BSD sed (macOS), gdzie gołe -i bierze skrypt za sufiks.
    sed -i.bak 's/^DBSERVER_MEM_LIMIT=4g/DBSERVER_MEM_LIMIT=8g/' "$env" && rm -f "$env.bak"
    cp "$plik" "$t/plik.przed"
    _uruchom --auto
    if [ "$rc" -eq 0 ] && grep -q 'make db-autotune' <<<"$out" && cmp -s "$plik" "$t/plik.przed"; then
        pass "--auto: zmieniony DBSERVER_MEM_LIMIT -> ostrzezenie, plik bez zmian"
    else
        fail "--auto przy zmianie limitu: rc=$rc out=$out"
    fi
    # -i.bak: przenośne na BSD sed (macOS), gdzie gołe -i bierze skrypt za sufiks.
    sed -i.bak 's/^DBSERVER_MEM_LIMIT=8g/DBSERVER_MEM_LIMIT=4g/' "$env" && rm -f "$env.bak"
    _uruchom --auto
    if [ "$rc" -eq 0 ] && [ -z "$out" ]; then pass "--auto: limity bez zmian -> cisza"; else fail "--auto bez zmian: rc=$rc out=$out"; fi

    # --- migracja: blok z .env (wczesna wersja) -> autotune.env, usuniety z .env
    rm -f "$plik"
    printf 'A=1\nDBSERVER_MEM_LIMIT=4g\n\n# >>> make db-autotune (2026-12-01 10:00) — stary blok\n# wejscie: DBSERVER_MEM_LIMIT=4g POSTGRESQL_RAM_PERCENT=0.95 (domyslny) DBSERVER_CPU_LIMIT=2.0 (domyslny)\nPOSTGRESQL_CONF_shared_buffers=777MB\n# <<< make db-autotune\nZ=2\n' > "$env"
    _uruchom --auto
    if [ "$rc" -eq 0 ] && grep -q 'POSTGRESQL_CONF_shared_buffers=777MB' "$plik" 2>/dev/null \
        && ! grep -q 'make db-autotune\|POSTGRESQL_CONF_' "$env" && grep -q '^Z=2' "$env"; then
        pass "migracja: blok z .env przeniesiony do autotune.env"
    else
        fail "migracja: rc=$rc out=$out env=$(tr '\n' ';' < "$env") plik=$(tr '\n' ';' < "$plik" 2>/dev/null)"
    fi
    # shellcheck disable=SC2012  # ls celowo
    if _no_posix_modes; then
        skip "migracja: tryb .env (Windows/NTFS: brak praw POSIX)"
    elif [ "$(ls -l "$env" | cut -c1-10)" = "-rw-------" ]; then pass "migracja: tryb .env zachowany (0600)"; else fail "tryb .env po migracji: $(ls -l "$env")"; fi

    # --- --auto, brak pliku, dbserver DZIALA (atrapa dockera) -> bez pomiaru
    rm -f "$plik"
    printf 'A=1\nDBSERVER_MEM_LIMIT=2g\n' > "$env"
    printf '#!/bin/sh\necho abc123\n' > "$t/bin/docker"
    chmod +x "$t/bin/docker"
    if [ "$linux" -eq 1 ]; then
        NODOCKER=0 _uruchom --auto
        if [ "$rc" -eq 0 ] && grep -q 'dbserver dziala' <<<"$out" && [ ! -e "$plik" ]; then
            pass "--auto: dbserver dziala -> ostrzezenie, bez pomiaru"
        else
            fail "--auto przy dzialajacym dbserverze: rc=$rc out=$out"
        fi
    fi
    # jawne przy dzialajacym dbserverze: odmowa
    NODOCKER=0 _uruchom
    if [ "$rc" -eq 1 ] && [ ! -e "$plik" ]; then pass "jawne przy dzialajacym dbserverze: odmowa"; else fail "jawne przy dzialajacym: rc=$rc"; fi
    rm -f "$t/bin/docker"

    # --- --auto, brak pliku, stack zatrzymany -> pierwsze strojenie (Linux)
    if [ "$linux" -eq 1 ]; then
        _uruchom --auto
        if [ "$rc" -eq 0 ] && grep -q '^POSTGRESQL_CONF_shared_buffers=' "$plik" 2>/dev/null; then
            pass "--auto: stack zatrzymany, brak pliku -> strojenie zapisane"
        else
            fail "--auto przy zatrzymanym stacku: rc=$rc out=$out"
        fi
    fi

    # --- baza zewnetrzna: --auto cicho, jawne odsyla do db-autotune-external
    printf 'A=1\n' > "$env"; cp "$env" "$t/przed"
    echo 'BPP_DATABASE_COMPOSE=docker-compose.database.external.yml' > "$t/repo.env"
    _uruchom --auto
    if [ "$rc" -eq 0 ] && cmp -s "$env" "$t/przed"; then pass "--auto: baza zewnetrzna -> nic"; else fail "--auto external: rc=$rc"; fi
    _uruchom
    if [ "$rc" -eq 1 ] && grep -q 'db-autotune-external' <<<"$out"; then pass "jawne external: odsyla do db-autotune-external"; else fail "jawne external: rc=$rc out=$out"; fi

    # --- db-autotune-external DISK=
    out="$(BPP_AUTOTUNE_LIVE=0 bash "$REPO_DIR/scripts/db-autotune-external.sh" 16G 8 ssd </dev/null 2>&1)" || true
    _ma "external DISK=ssd -> random_page_cost 1.1" "random_page_cost = 1.1"
    _ma "external DISK=ssd -> ALTER SYSTEM" "ALTER SYSTEM SET effective_io_concurrency = '200';"
    rc=0; BPP_AUTOTUNE_LIVE=0 bash "$REPO_DIR/scripts/db-autotune-external.sh" 16G 8 dyskietka </dev/null >/dev/null 2>&1 || rc=$?
    if [ "$rc" -eq 2 ]; then pass "external: zly DISK -> exit 2"; else fail "external: zly DISK -> exit $rc"; fi

    # --- db-budget: max_connections z POSTGRESQL_CONF_max_connections
    # (docker = atrapa z bledem: baza milczy, liczy sie .env)
    mkdir -p "$t/bez-bazy"; printf '#!/bin/sh\nexit 1\n' > "$t/bez-bazy/docker"; chmod +x "$t/bez-bazy/docker"
    printf 'DBSERVER_MEM_LIMIT=8g\nPOSTGRESQL_CONF_max_connections=60\n' > "$env"
    out="$(PATH="$t/bez-bazy:$PATH" BPP_CONFIGS_DIR="$t/cfg" BPP_REPO_ENV=/dev/null BPP_BUDGET_NPROC=4 bash "$REPO_DIR/scripts/db-budget.sh" 2>&1)" || true
    _ma "db-budget: max_connections z POSTGRESQL_CONF_*" "max_connections            60  (z POSTGRESQL_CONF_max_connections"
    printf 'DBSERVER_MEM_LIMIT=8g\n' > "$env"
    mkdir -p "$t/cfg/postgresql"; printf 'POSTGRESQL_CONF_max_connections=70\n' > "$plik"
    out="$(PATH="$t/bez-bazy:$PATH" BPP_CONFIGS_DIR="$t/cfg" BPP_REPO_ENV=/dev/null BPP_BUDGET_NPROC=4 bash "$REPO_DIR/scripts/db-budget.sh" 2>&1)" || true
    _ma "db-budget: max_connections z postgresql/autotune.env" "max_connections            70  (z POSTGRESQL_CONF_max_connections"
    rm -rf "$t"
}

test_alert_limitu_globalnego() {
    yellow "=== Test: alert o odmowach z globalnego limitu nginksa (Alloy -> netdata -> ntfy) ==="
    # Trzy pliki musza mowic o tej samej metryce — rozjazd = alert, ktory nigdy
    # sie nie zapali, bez sladu w logach. Samo liczenie: scripts/test-alloy.sh.
    local n=bpp_nginx_global_limit_rejections_total nd="$REPO_DIR/defaults/netdata"
    assert_file_contains "Alloy liczy metryke" "\"$n\"" "$REPO_DIR/defaults/alloy/config.alloy"
    assert_file_contains "netdata zbiera metryke" "^ *- loki_process_custom_$n\$" "$nd/go.d/prometheus.conf"
    assert_file_contains "alert stoi na wykresie tego kolektora" \
        "on: prometheus.bpp_nginx_limits.loki_process_custom_$n\$" "$nd/health.d/bpp_global_limit.conf"
    assert_file_contains "nazwa joba = czlon kontekstu alertu" "name: bpp_nginx_limits\$" "$nd/go.d/prometheus.conf"
    # Istniejaca instalacja (ma swoj katalog netdata/) dostaje oba pliki.
    local cfg; cfg="$(mktemp -d)"
    mkdir -p "$cfg/netdata/go.d" "$cfg/netdata/health.d"
    printf 'DJANGO_BPP_HOSTNAME=bpp.example.org\n' > "$cfg/.env"
    BPP_CONFIGS_DIR="$cfg" bash "$REPO_DIR/scripts/ensure-config-files.sh" >/dev/null 2>&1 || true
    assert_file_exists "make up dokopiowuje go.d/prometheus.conf" "$cfg/netdata/go.d/prometheus.conf"
    assert_file_exists "make up dokopiowuje health.d/bpp_global_limit.conf" "$cfg/netdata/health.d/bpp_global_limit.conf"
    rm -rf "$cfg"
}

test_db_password_not_in_argv() {
    yellow "=== Test: haslo do bazy nie trafia do argv na hoscie (widoczne w ps) ==="
    # Symptom: w trakcie `make db-backup` kazdy lokalny uzytkownik widzial w `ps`
    # `docker compose exec -T -e PGPASSWORD=<haslo> ...`. Haslo ma byc czytane
    # WEWNATRZ kontenera (env_file dbservera) albo przekazywane przez srodowisko
    # procesu docker (`-e VAR` bez wartosci), nigdy jako wartosc w argv.
    local w sekret='SekretArgv-7Qz9' t out
    w=$(mktemp -d)
    cp "$REPO_DIR/Makefile" "$w/Makefile"
    cp -R "$REPO_DIR/mk" "$w/mk"
    mkdir -p "$w/cfg" "$w/backups"
    printf 'BPP_CONFIGS_DIR=%s\n' "$w/cfg" > "$w/.env"
    cat > "$w/cfg/.env" <<EOF
DJANGO_BPP_DB_HOST=dbserver
DJANGO_BPP_DB_PORT=5432
DJANGO_BPP_DB_USER=bpp
DJANGO_BPP_DB_NAME=bpp
DJANGO_BPP_DB_PASSWORD=$sekret
DJANGO_BPP_HOST_BACKUP_DIR=$w/backups
EOF
    # make -n drukuje receptury tak, jak poszlyby do /bin/sh -c (= argv na hoscie).
    # `timeout` to tylko bezpiecznik (make -n nic nie uruchamia); macOS go nie
    # ma (coreutils daje `gtimeout`), wiec bez niego idziemy golym make.
    # ${tmo[@]+...}: pusta tablica pod `set -u` w bashu 3.2 (macOS) to blad.
    local tmo=()
    if command -v timeout >/dev/null 2>&1; then tmo=(timeout 10)
    elif command -v gtimeout >/dev/null 2>&1; then tmo=(gtimeout 10); fi
    for t in db-backup dbshell-psql ps-dbserver denorm-count-forever \
             restore-db-remove-db-rebuild-db-rm-backup; do
        out="$(${tmo[@]+"${tmo[@]}"} make -n -C "$w" "$t" YES=1 2>&1 || true)"
        if ! grep -q 'dbserver' <<<"$out"; then
            fail "make $t: brak receptury do sprawdzenia ($out)"
        elif grep -qF -- "$sekret" <<<"$out"; then
            fail "make $t: haslo bazy w argv hosta"
        else
            pass "make $t: haslo bazy poza argv hosta"
        fi
    done
    rm -rf "$w"

    # Skrypty: statycznie, bo uruchomienie kazdego wymaga zywej bazy. Wzorzec
    # `-e PGPASSWORD=<wartosc>` / `-e "POSTGRES_PASSWORD=..."` = haslo w argv.
    # Dozwolone: `-e PGPASSWORD` bez wartosci (docker bierze je ze srodowiska).
    # scripts/test-*.sh to testy z atrapami haslami — poza test-upgrade.sh,
    # ktory dziala na produkcji z prawdziwym haslem bazy.
    local pliki=("$REPO_DIR"/Makefile "$REPO_DIR"/mk/*.mk "$REPO_DIR"/scripts/test-upgrade.sh) f
    for f in "$REPO_DIR"/scripts/*.sh; do
        case "$(basename "$f")" in test-*) ;; *) pliki+=("$f") ;; esac
    done
    out="$(grep -nE -- '-e +"?[A-Z_]*PASSWORD[A-Z_]*=[^ ]' "${pliki[@]}" || true)"
    if [ -z "$out" ]; then
        pass "Makefile/mk/scripts: brak hasla przekazywanego jako wartosc -e"
    else
        fail "Makefile/mk/scripts: haslo jako wartosc -e (widoczne w ps):
$out"
    fi
}

test_db_budget() {
    yellow "=== Test: budzet polaczen (scripts/db-budget.sh -> pula appservera, nginx) ==="
    local tmp out rc
    tmp="$(mktemp -d)"
    mkdir -p "$tmp/cfg" "$tmp/ngx"
    : > "$tmp/repo.env"
    # Atrapa dockera: baza milczy (exit 1), dopoki test nie ustawi BAZA_MOWI
    # ("baza=250" / "baza=189\nstart=189"). Bez niej test pytalby prawdziwa
    # baze, gdyby na tej maszynie stala instalacja BPP.
    mkdir -p "$tmp/bin"
    cat > "$tmp/bin/docker" <<'ATRAPA'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$ATRAPA_LOG"
[ -n "${BAZA_WISI:-}" ] && exec sleep "$BAZA_WISI"
[ -n "${BAZA_MOWI:-}" ] || { echo "psql: FATAL: password=$DJANGO_BPP_DB_PASSWORD" >&2; exit 1; }
printf '%b\n' "$BAZA_MOWI"
ATRAPA
    chmod +x "$tmp/bin/docker"
    _bud() { PATH="$tmp/bin:$PATH" ATRAPA_LOG="$tmp/docker.log" DJANGO_BPP_DB_PASSWORD=TajneHaslo9 \
        BPP_CONFIGS_DIR="$tmp/cfg" BPP_REPO_ENV="$tmp/repo.env" BPP_BUDGET_NPROC=8 \
        bash "$REPO_DIR/scripts/db-budget.sh" "$@" 2>&1 || true; }
    _wart() { grep -E "^$1=" "$tmp/cfg/.env" | tail -1 | cut -d= -f2-; }
    _jest() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (jest '$2', oczekiwano '$3')"; fi; }

    # Domyslne (2g, pula w procesie WLACZONA domyslnie, 2 x 15): sufitem nginksa
    # jest pula appservera, nie 60 (ponad pule PoolTimeout -> 500 po 10 s).
    # Pozostalosc po pgbouncerze (BPP_BUDGET_POOL) znika z .env.
    printf 'X=1\nBPP_BUDGET_POOL=80\n' > "$tmp/cfg/.env"
    _bud --zapisz >/dev/null
    _jest "domyslne: nginx = pula appservera 30" "$(_wart BPP_BUDGET_NGINX_CONN)" "30"
    _jest "BPP_BUDGET_POOL (pgbouncer) usuniety z .env" "$(grep -c '^BPP_BUDGET_POOL=' "$tmp/cfg/.env" || true)" "0"
    out="$(_bud --zapisz)"
    _jest "drugi --zapisz bez zmian: cisza"  "$out" ""

    # Pula wylaczona (2g): bez puli kazde zadanie to wlasne polaczenie —
    # sufitem max_connections - rezerwa (189 - 40), czyli domyslne 60.
    printf 'BPP_APPSERVER_DB_POOL=false\nWEB_CONCURRENCY=2\n' > "$tmp/cfg/.env"
    out="$(_bud --zapisz)"
    _jest "pula wylaczona: nginx 60" "$(_wart BPP_BUDGET_NGINX_CONN)" "60"
    if grep -q "pula appservera" <<<"$out"; then fail "pula wylaczona: zbedny komunikat o puli appservera"; else pass "pula wylaczona: brak komunikatu o puli appservera"; fi
    printf 'BPP_APPSERVER_DB_POOL=0\n' > "$tmp/cfg/.env"
    out="$(_bud)"
    if grep -q "pula w procesie appservera *wylaczona" <<<"$out"; then
        pass "BPP_APPSERVER_DB_POOL=0: make db-budget pokazuje pule wylaczona"
    else
        fail "BPP_APPSERVER_DB_POOL=0: $out"
    fi

    # Mala baza bez puli: autotune 47 - rezerwa 40 -> min. 10 dla appservera
    printf 'DBSERVER_MEM_LIMIT=512m\nBPP_APPSERVER_DB_POOL=no\n' > "$tmp/cfg/.env"
    _bud --zapisz >/dev/null
    _jest "512m bez puli: nginx 10" "$(_wart BPP_BUDGET_NGINX_CONN)" "10"
    echo "BPP_NGINX_GLOBAL_CONN=60" >> "$tmp/cfg/.env"
    out="$(_bud)"
    if grep -q "OSTRZEZENIE: nginx wpuszcza 60 zadan naraz, a dla appservera bez puli zostaje 10" <<<"$out"; then
        pass "bez puli: jawny nginx ponad max_connections - rezerwa: ostrzezenie"
    else
        fail "bez puli: jawny nginx ponad max_connections - rezerwa: brak ostrzezenia ($out)"
    fi

    # Pula WEB_CONCURRENCY x DJANGO_BPP_DB_POOL_MAX_SIZE (incydent 13.12.2026:
    # nginx 60 naraz, pula 2 x 10 = 20, ponad to PoolTimeout -> 500). Stare
    # BPP_APPSERVER_DB_HOST/_PORT z .env niczego nie zmieniaja.
    printf 'BPP_APPSERVER_DB_POOL=True\nWEB_CONCURRENCY=2\nDJANGO_BPP_DB_POOL_MAX_SIZE=10\nBPP_APPSERVER_DB_HOST=dbserver\nBPP_APPSERVER_DB_PORT=5432\n' > "$tmp/cfg/.env"
    _bud --zapisz >/dev/null
    _jest "pula appservera, WEB_CONCURRENCY=2: nginx 20" "$(_wart BPP_BUDGET_NGINX_CONN)" "20"
    out="$(_bud)"
    if grep -q "pula w procesie appservera *20 *(WEB_CONCURRENCY 2 x DJANGO_BPP_DB_POOL_MAX_SIZE 10" <<<"$out" \
        && grep -q "dla appservera *149 " <<<"$out"; then
        pass "make db-budget pokazuje max_connections -> dla appservera -> pula w procesie"
    else
        fail "make db-budget nie pokazuje puli appservera: $out"
    fi
    if grep -q "OSTRZEZENIE" <<<"$out"; then fail "pula 20 w budzecie: zbedne ostrzezenie"; else pass "pula 20 w budzecie: bez ostrzezen"; fi
    if grep -qi "pgbouncer" <<<"$out"; then fail "make db-budget dalej mowi o pgbouncerze"; else pass "make db-budget bez pgbouncera"; fi
    echo "BPP_NGINX_GLOBAL_CONN=60" >> "$tmp/cfg/.env"
    out="$(_bud)"
    if grep -q "OSTRZEZENIE: nginx wpuszcza 60 zadan naraz, a pula w procesie appservera ma 20" <<<"$out"; then
        pass "jawny BPP_NGINX_GLOBAL_CONN ponad pule appservera: ostrzezenie"
    else
        fail "jawny BPP_NGINX_GLOBAL_CONN ponad pule appservera: brak ostrzezenia ($out)"
    fi
    # Mala baza z pula: 47 max_connections - rezerwa 40 = 7 < pula 30
    printf 'DBSERVER_MEM_LIMIT=512m\n' > "$tmp/cfg/.env"
    out="$(_bud)"
    if grep -q "OSTRZEZENIE: pula w procesie appservera (30 polaczen) nie miesci sie w max_connections 47 minus rezerwa 40" <<<"$out"; then
        pass "pula appservera ponad max_connections - rezerwa: ostrzezenie"
    else
        fail "pula appservera ponad max_connections - rezerwa: brak ostrzezenia ($out)"
    fi
    _bud --zapisz >/dev/null

    # Tryb external bez BPP_DB_RAM: pula appservera dalej obniza nginx (jej
    # rozmiar znamy z .env)
    echo "BPP_DATABASE_COMPOSE=docker-compose.database.external.yml" > "$tmp/repo.env"
    printf 'DJANGO_BPP_DB_POOL_MAX_SIZE=6\nWEB_CONCURRENCY=2\n' > "$tmp/cfg/.env"
    _bud --zapisz >/dev/null
    _jest "external bez BPP_DB_RAM, pula 2 x 6: nginx 12" "$(_wart BPP_BUDGET_NGINX_CONN)" "12"
    # ...a bez puli i bez RAM-u budzetu nie ma (stare wartosci usuniete)
    printf 'BPP_APPSERVER_DB_POOL=off\n' > "$tmp/cfg/.env"
    printf 'BPP_BUDGET_NGINX_CONN=12\n' >> "$tmp/cfg/.env"
    _bud --zapisz >/dev/null
    _jest "external bez BPP_DB_RAM, bez puli: brak budzetu" "$(grep -c '^BPP_BUDGET_' "$tmp/cfg/.env" || true)" "0"
    # ...z BPP_DB_RAM=1G: autotune 100 - 40 -> 60 dla appservera, nginx 60
    printf 'BPP_APPSERVER_DB_POOL=off\nBPP_DB_RAM=1G\n' > "$tmp/cfg/.env"
    _bud --zapisz >/dev/null
    _jest "external 1G bez puli: nginx 60" "$(_wart BPP_BUDGET_NGINX_CONN)" "60"

    # max_connections WPROST z bazy (SHOW), nie z RAM-u. External bez BPP_DB_RAM
    # i bez puli: 90 - 40 -> 50; dawniej "RAM bazy nieznany" i brak budzetu.
    _max() { grep -E '^ *max_connections ' <<<"$1" | tr -s ' '; }
    printf 'BPP_APPSERVER_DB_POOL=off\n' > "$tmp/cfg/.env"
    BAZA_MOWI='baza=90' _bud --zapisz >/dev/null
    _jest "external: nginx z max_connections odczytanego z bazy" "$(_wart BPP_BUDGET_NGINX_CONN)" "50"
    out="$(BAZA_MOWI='baza=250' _bud)"
    _jest "make db-budget: zrodlo = baza" "$(_max "$out")" " max_connections 250 (odczytane z bazy: SHOW max_connections)"
    # Baza milczy -> dotychczasowe wyliczenie z RAM-u, z jawna informacja
    printf 'BPP_DB_RAM=1G\n' > "$tmp/cfg/.env"
    out="$(_bud)"
    _jest "baza milczy: wyliczenie z RAM-u" "$(_max "$out")" " max_connections 100 (wyliczone z RAM-u bazy — baza nie odpowiedziala)"
    if grep -q "TajneHaslo9" "$tmp/docker.log"; then fail "haslo bazy w argv dockera"; else pass "haslo bazy poza argv dockera"; fi
    if grep -q "TajneHaslo9" <<<"$out"; then fail "haslo bazy na wyjsciu db-budget"; else pass "haslo bazy poza wyjsciem db-budget"; fi

    # Baza w Dockerze (2g -> 189). Zmieniony RAM, dzialajaca baza ma jeszcze stare
    # 95, z ktorym wystartowala -> liczy sie nowa wartosc (make up ja wdrozy).
    : > "$tmp/repo.env"
    printf 'DBSERVER_MEM_LIMIT=2g\n' > "$tmp/cfg/.env"
    out="$(BAZA_MOWI='baza=95\nstart=95' _bud)"
    _jest "zmieniony RAM bazy: nowa wartosc" "$(_max "$out")" \
        " max_connections 189 (wyliczone z RAM-u bazy; dzialajaca baza ma jeszcze 95, zmiana wejdzie przy make up)"
    # ALTER SYSTEM: baza ma co innego, niz dostala na starcie -> wygrywa baza
    out="$(BAZA_MOWI='baza=133\nstart=189' _bud)"
    _jest "ALTER SYSTEM: wartosc z bazy" "$(_max "$out")" " max_connections 133 (odczytane z bazy: SHOW max_connections)"
    # Zaokraglenie (1g: 94 w skrypcie, 95 w kontenerze) to nie zmiana strojenia
    printf 'DBSERVER_MEM_LIMIT=1g\n' > "$tmp/cfg/.env"
    out="$(BAZA_MOWI='baza=95\nstart=95' _bud)"
    _jest "roznica z zaokraglenia: wartosc z bazy" "$(_max "$out")" " max_connections 95 (odczytane z bazy: SHOW max_connections)"

    # Ustawienia POSTGRESQL_CONF_*: liczy sie to, z czym baza NAPRAWDE wystartuje
    # (dbserver/conf-z-env.sh; zmierzone na postgres:16.13 i 18.4). Pusta wartosc
    # w .env kasuje parametr z autotune.env -> domyslne PostgreSQL, a nie 70 ani RAM.
    local _dom=" max_connections 100 (domyslne PostgreSQL:" _cisza="baza nie odpowiedziala)"
    local _pm='POSTGRESQL_CONF_max_connections' _sb='POSTGRESQL_CONF_shared_buffers=1GB\n'
    local _puste="$_dom puste $_pm w .env" _bez="$_dom sa POSTGRESQL_CONF_*, ale bez max_connections"
    _conf() { # .env, autotune.env ('' = brak pliku)
        printf '%b' "DBSERVER_MEM_LIMIT=2g\n$1" > "$tmp/cfg/.env"
        rm -rf "$tmp/cfg/postgresql"
        if [ -n "$2" ]; then mkdir "$tmp/cfg/postgresql"; printf '%b' "$2" > "$tmp/cfg/postgresql/autotune.env"; fi
        _max "$(_bud)"
    }
    _jest "pusta w .env + autotune.env: domyslne PostgreSQL" "$(_conf "$_pm=\n" "$_pm=70\n$_sb")" "$_puste — $_cisza"
    _jest "pusta w cudzyslowie: tak samo"                    "$(_conf "$_pm=\"\"\n" "$_pm=70\n$_sb")" "$_puste — $_cisza"
    _jest "pusta + inne ustawienie w .env, bez pliku"        "$(_conf "$_pm=\n$_sb" "")" "$_puste — $_cisza"
    _jest "inne ustawienia, max_connections nigdzie"         "$(_conf "$_sb" "")" "$_bez — $_cisza"
    _jest "pusta i nic innego: autotune z RAM-u"             "$(_conf "$_pm=\n" "")" " max_connections 189 (wyliczone z RAM-u bazy — $_cisza"
    _jest "pusta + plik z samym max_connections: z RAM-u"    "$(_conf "$_pm=\n" "$_pm=70\n")" " max_connections 189 (wyliczone z RAM-u bazy — $_cisza"
    _jest "wartosc z .env wygrywa z plikiem"                 "$(_conf "$_pm=\"80\" # recznie\n" "$_pm=70\n$_sb")" " max_connections 80 (z $_pm — $_cisza"
    _jest "wartosc z komentarzem bez cudzyslowu"             "$(_conf "$_pm=80 # recznie\n" "$_pm=70\n$_sb")" " max_connections 80 (z $_pm — $_cisza"
    # Dzialajaca baza ma jeszcze 70 z pliku, .env juz ja kasuje -> liczy sie 100...
    printf '%b' "$_pm=\n" > "$tmp/cfg/.env"; printf '%b' "$_pm=70\n$_sb" > "$tmp/cfg/postgresql/autotune.env"
    out="$(BAZA_MOWI='baza=70\nstart=70' _bud)"
    _jest "wykasowany parametr: nowa wartosc" "$(_max "$out")" "$_puste; dzialajaca baza ma jeszcze 70, zmiana wejdzie przy make up)"
    # ...i odwrotnie: wystartowala z domyslnym 100, a .env juz go nie kasuje
    : > "$tmp/cfg/.env"
    out="$(BAZA_MOWI='baza=100\nstart=domyslne' _bud)"
    _jest "parametr przywrocony: nowa wartosc" "$(_max "$out")" " max_connections 70 (z $_pm; dzialajaca baza ma jeszcze 100, zmiana wejdzie przy make up)"
    # ALTER SYSTEM przy domyslnym starcie: dalej wygrywa baza
    out="$(BAZA_MOWI='baza=133\nstart=domyslne' _bud)"
    _jest "ALTER SYSTEM przy domyslnym starcie: wartosc z bazy" "$(_max "$out")" " max_connections 133 (odczytane z bazy: SHOW max_connections)"
    rm -rf "$tmp/cfg/postgresql"; : > "$tmp/cfg/.env"

    # Baza/docker wisi: limit czasu, exit 0, budzet z RAM-u
    if command -v timeout >/dev/null 2>&1; then
        local t0=$SECONDS
        BAZA_WISI=60 _bud --zapisz >/dev/null
        if [ $((SECONDS - t0)) -lt 25 ]; then pass "wiszacy docker: --zapisz konczy sie po limicie czasu"; else fail "wiszacy docker: $((SECONDS - t0)) s"; fi
        _jest "wiszacy docker: budzet z RAM-u" "$(_wart BPP_BUDGET_NGINX_CONN)" "30"
    fi

    # Kolejka appservera na proces: max(25, 2 x pula + 10)
    _kol() { printf '%b' "$1" > "$tmp/cfg/.env"; _bud --zapisz >/dev/null; _wart BPP_BUDGET_GUNICORN_LIMIT || true; }
    _jest "kolejka: pula 15 (domyslna) -> 40" "$(_kol 'X=1\n')" "40"
    _jest "kolejka: pula 6 -> 25" "$(_kol 'DJANGO_BPP_DB_POOL_MAX_SIZE=6\n')" "25"
    _jest "kolejka: bez puli nie ruszamy (stara wartosc znika)" \
        "$(_kol 'BPP_APPSERVER_DB_POOL=0\nBPP_BUDGET_GUNICORN_LIMIT=40\n')" ""
    _kpok() { printf '%b' "$1" > "$tmp/cfg/.env"; _bud | grep '^ *kolejka appservera' | tr -s ' '; }
    _jest "make db-budget: kolejka z budzetu" "$(_kpok 'X=1\n')" " kolejka appservera 40 na proces (z budzetu: max(25, 2 x 15 + 10)) — ponad to 503"
    _jest "make db-budget: kolejka jawna" "$(_kpok 'GUNICORN_LIMIT_CONCURRENCY=60\n')" " kolejka appservera 60 na proces (jawnie w .env) — ponad to 503"
    _jest "make db-budget: kolejka 0" "$(_kpok 'GUNICORN_LIMIT_CONCURRENCY=0\n')" " kolejka appservera bez limitu (GUNICORN_LIMIT_CONCURRENCY=0)"

    # Compose: jawna (takze 0) > budzet > pusta; a przez `make` kontenery maja
    # dostac budzet zapisany W TYM przebiegu, nie wyeksportowany stary.
    if docker compose version >/dev/null 2>&1; then
        _gun() { printf "DJANGO_BPP_HOST_BACKUP_DIR=$tmp\n%b" "$1" > "$tmp/cfg/.env"
            (cd "$REPO_DIR" && env -u GUNICORN_LIMIT_CONCURRENCY -u BPP_BUDGET_GUNICORN_LIMIT BPP_CONFIGS_DIR="$tmp/cfg" \
                docker compose config appserver 2>/dev/null) | grep -E '^ *GUNICORN_LIMIT_CONCURRENCY:' | head -1 | tr -d ' "'; }
        _jest "compose: kolejka z budzetu" "$(_gun 'BPP_BUDGET_GUNICORN_LIMIT=25\n')" "GUNICORN_LIMIT_CONCURRENCY:25"
        _jest "compose: jawne 0 wygrywa z budzetem" "$(_gun 'BPP_BUDGET_GUNICORN_LIMIT=25\nGUNICORN_LIMIT_CONCURRENCY=0\n')" "GUNICORN_LIMIT_CONCURRENCY:0"
        _jest "compose: bez budzetu pusta (domyslna obrazu)" "$(_gun 'X=1\n')" "GUNICORN_LIMIT_CONCURRENCY:"
    else
        skip_or_fail "docker compose niedostepny — pomijam GUNICORN_LIMIT_CONCURRENCY w compose"
    fi
    printf 'BPP_BUDGET_NGINX_CONN=11\nBPP_BUDGET_GUNICORN_LIMIT=77\nBPP_INFRA_FILES_HASH=111\n' > "$tmp/cfg/.env"
    printf 'include %s/Makefile\nproba-budzetu:\n\t@env | grep -cE "^BPP_(BUDGET_|INFRA_FILES_HASH)" || true\n' "$REPO_DIR" > "$tmp/proba.mk"
    printf 'BPP_CONFIGS_DIR=%s\n' "$tmp/cfg" > "$tmp/.env"
    cp -R "$REPO_DIR/mk" "$tmp/mk"
    _jest "make nie eksportuje starego budzetu ani sumy plikow bazy do compose" \
        "$(make -s --no-print-directory -C "$tmp" -f proba.mk proba-budzetu 2>/dev/null | tail -1)" "0"

    # Fail-open: brak .env nie wywraca make up
    rc=0; BPP_CONFIGS_DIR="$tmp/brak" bash "$REPO_DIR/scripts/db-budget.sh" --zapisz >/dev/null 2>&1 || rc=$?
    _jest "--zapisz bez .env: exit 0 (fail-open)" "$rc" "0"

    # nginx: budzet obniza tylko bez jawnej wartosci; 0 = wylaczone zostaje
    _ngx() { env -i PATH="$PATH" BPP_LIMITS_OUT_DIR="$tmp/ngx" "$@" \
        sh "$REPO_DIR/defaults/webserver/25-render-bpp-limits.sh" >/dev/null 2>&1 || true
        grep -E '^limit_conn bpp_global_conn' "$tmp/ngx/bpp-global-limits.inc" | awk '{print $3}' | tr -d ';'; }
    _jest "nginx: bez budzetu 60"               "$(_ngx)"                                                   "60"
    _jest "nginx: budzet 10 -> 10"              "$(_ngx BPP_BUDGET_NGINX_CONN=10)"                          "10"
    _jest "nginx: jawne 60 wygrywa z budzetem"  "$(_ngx BPP_BUDGET_NGINX_CONN=10 BPP_NGINX_GLOBAL_CONN=60)" "60"
    _jest "nginx: budzet nie podnosi ponad 60"  "$(_ngx BPP_BUDGET_NGINX_CONN=100)"                         "60"
    _jest "nginx: jawne 0 = wylaczone"          "$(_ngx BPP_BUDGET_NGINX_CONN=10 BPP_NGINX_GLOBAL_CONN=0)"  ""

    assert_file_contains "make up przelicza budzet (ensure-config-files)" \
        'scripts/db-budget.sh --zapisz' "$REPO_DIR/mk/configs.mk"
    rm -rf "$tmp"
}

test_install_docker_windows() {
    yellow "=== Test: install-docker pod Windows (winget) ==="

    setup_temp

    local stub_bin="$WORK_DIR/stub-bin"
    mkdir -p "$stub_bin"

    cat > "$stub_bin/cygpath" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${@: -1}"
EOF

    # Stub wingeta loguje argumenty, zeby dalo sie zweryfikowac cala komende
    # (w tym --source winget, bez ktorego winget pyta o wybor zrodla).
    cat > "$stub_bin/winget" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$WORK_DIR/winget-args.log"
exit 0
EOF
    # Stub sudo to bezpiecznik, nie asercja: gdyby ktos przestawil galaz
    # windowsowa PO sprawdzeniu roota, skrypt poszedlby w `exec sudo` i na
    # runnerze CI (passwordless sudo) NAPRAWDE zainstalowalby dockera z apt.
    cat > "$stub_bin/sudo" <<'EOF'
#!/usr/bin/env bash
echo "STUB-SUDO: galaz linuksowa nie powinna sie tu wykonac" >&2
exit 1
EOF
    chmod +x "$stub_bin/cygpath" "$stub_bin/winget" "$stub_bin/sudo"

    # PATH bez katalogow systemu operacyjnego poza /usr/bin i /bin — na
    # prawdziwym runnerze Windows odcina to PRAWDZIWEGO wingeta z
    # %LOCALAPPDATA%\Microsoft\WindowsApps, wiec przypadek "brak wingeta"
    # nizej testuje to, co ma testowac, a nie lokalna instalacje.
    local win_path="$stub_bin:/usr/bin:/bin"
    local out="$WORK_DIR/install-docker-win.log"

    if PATH="$win_path" bash "$REPO_COPY/scripts/install-docker.sh" >"$out" 2>&1 </dev/null; then
        pass "install-docker konczy sie sukcesem pod Windows bez roota"
    else
        fail "install-docker pod Windows zwrocil blad: $(tail -3 "$out" | tr '\n' ' ')"
    fi

    assert_file_exists "winget zostal wywolany" "$WORK_DIR/winget-args.log"
    assert_file_contains "winget instaluje Docker.DockerDesktop z -e --source winget" \
        "^install -e --id Docker.DockerDesktop --source winget$" "$WORK_DIR/winget-args.log"

    # Kontrola: galaz linuksowa nie mogla sie zaczac. Gdyby windowsowa stala
    # PO sprawdzeniu roota, dostalibysmy komunikat o sudo zamiast instalacji.
    assert_file_not_contains "pod Windows nie ma proby podbicia uprawnien" "STUB-SUDO" "$out"
    assert_file_not_contains "pod Windows nie rusza apt" "Instaluje Docker dla" "$out"

    # --- Brak wingeta: odsylamy do Instalatora aplikacji w Sklepie ---
    rm -f "$stub_bin/winget"
    out="$WORK_DIR/install-docker-no-winget.log"

    if PATH="$win_path" bash "$REPO_COPY/scripts/install-docker.sh" >"$out" 2>&1 </dev/null; then
        fail "brak wingeta powinien konczyc sie bledem, a skrypt zwrocil sukces"
    else
        pass "brak wingeta konczy sie bledem"
    fi
    assert_file_contains "brak wingeta odsyla do Instalatora aplikacji" \
        "apps.microsoft.com/detail/9nblggh4nns1" "$out"

    cleanup_temp
}

# ============================================================
# TEST: install-docker na Fedorze i openSUSE (wszystko na atrapach)
# ============================================================
#
# Zadne polecenie zmieniajace system nie moze sie tu naprawde wykonac: `id`
# udaje roota (skrypt nie wola sudo), a dnf/zypper/rpm/systemctl/docker/apt
# to atrapy logujace argumenty.
test_install_docker_rpm() {
    yellow "=== Test: install-docker na Fedorze i openSUSE (atrapy) ==="

    case "$(uname -s)" in
        MINGW* | MSYS* | CYGWIN*)
            skip "install-docker Fedora/openSUSE: pod Windows dziala galaz wingeta"
            return ;;
    esac

    local w bin log out rc cmd
    w=$(mktemp -d); bin="$w/bin"; log="$w/log"; out="$w/out"
    mkdir -p "$bin"
    for cmd in dnf zypper systemctl docker sudo apt rpm; do
        cat > "$bin/$cmd" <<'EOF'
#!/usr/bin/env bash
cmd="${0##*/}"
if [ "$cmd" = rpm ]; then    # rpm -q PAKIET: zainstalowane sa tylko MOCK_RPMS
    case " ${MOCK_RPMS:-} " in *" $2 "*) exit 0 ;; esac
    exit 1
fi
printf '%s\n' "$cmd${*:+ $*}" >> "$MOCK_LOG"
[ "$cmd" = zypper ] && exit "${MOCK_ZYPPER_RC:-0}"
[ "$cmd" = sudo ] && exit 1
[ "$cmd $1 ${2:-}" = "docker info --format" ] && echo "${MOCK_SECOPTS:-[name=seccomp]}"
exit 0
EOF
        chmod +x "$bin/$cmd"
    done
    printf '#!/bin/sh\necho 0\n' > "$bin/id"; chmod +x "$bin/id"

    # _instaluj "<tresc os-release>" [ZMIENNA=wartosc...] -> $rc, $log, $out
    _instaluj() {
        printf '%b' "$1" > "$w/os-release"; shift
        : > "$log"; rc=0
        env PATH="$bin:/usr/bin:/bin" MOCK_LOG="$log" BPP_OS_RELEASE_FILE="$w/os-release" "$@" \
            bash "$REPO_DIR/scripts/install-docker.sh" >"$out" 2>&1 </dev/null || rc=$?
    }
    _log_rowny() {
        if [ "$rc" = 0 ] && [ "$(cat "$log")" = "$2" ]; then pass "$1"
        else fail "$1 (rc=$rc, log: $(tr '\n' ';' < "$log"), out: $(tail -3 "$out" | tr '\n' ' '))"; fi
    }

    local fedora='ID=fedora\nVERSION_ID=45\n'
    local dnf_inst='dnf install -y dnf5-plugins
dnf config-manager addrepo --overwrite --from-repofile=https://download.docker.com/linux/fedora/docker-ce.repo
dnf install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
systemctl enable --now docker
docker info
docker compose version'
    _instaluj "$fedora"
    _log_rowny "Fedora: repozytorium Dockera, pakiety, usluga" "$dnf_inst"
    _instaluj "$fedora" MOCK_RPMS="moby-engine runc docker-ce"
    _log_rowny "Fedora: usuwa tylko konfliktowe pakiety, nie docker-ce" "dnf remove -y moby-engine runc
$dnf_inst"
    _instaluj "${fedora}VARIANT_ID=silverblue\n"
    if [ "$rc" != 0 ] && [ ! -s "$log" ]; then pass "Fedora Silverblue: blad, nic nie uruchomiono"
    else fail "Fedora Silverblue: rc=$rc, log: $(cat "$log")"; fi

    local zyp_inst='zypper --non-interactive refresh
zypper --non-interactive install docker docker-compose docker-buildx
systemctl enable --now docker
docker info
docker compose version
docker info --format {{.SecurityOptions}}'
    local id
    for id in opensuse-leap opensuse-tumbleweed; do
        _instaluj "ID=$id\nID_LIKE=\"suse opensuse\"\n"
        _log_rowny "$id: pakiety dystrybucji, usluga" "$zyp_inst"
        assert_file_not_contains "$id: bez SELinuksa nie ma ostrzezenia" "selinux-enabled" "$out"
    done
    _instaluj 'ID=opensuse-leap\n' MOCK_RPMS="docker-stable podman-docker"
    _log_rowny "openSUSE: usuwa konfliktowe pakiety" "zypper --non-interactive remove docker-stable podman-docker
$zyp_inst"
    _instaluj 'ID=opensuse-tumbleweed\n' MOCK_SECOPTS="[name=seccomp name=selinux]"
    _log_rowny "openSUSE z SELinuksem: instalacja sie udaje" "$zyp_inst"
    assert_file_contains "openSUSE z SELinuksem: ostrzezenie" "selinux-enabled" "$out"
    _instaluj 'ID=opensuse-tumbleweed\n' MOCK_ZYPPER_RC=102
    _log_rowny "zypper 102 (zalecany restart) to nie blad" "$zyp_inst"
    _instaluj 'ID=opensuse-tumbleweed\n' MOCK_ZYPPER_RC=104
    if [ "$rc" = 104 ] && ! grep -q systemctl "$log"; then pass "zypper 104 (brak pakietu) przerywa instalacje"
    else fail "zypper 104: rc=$rc, log: $(cat "$log")"; fi

    # ID_LIKE nie wystarcza: pochodne dostaja czytelny blad i zero polecen.
    local os
    for os in 'ID=rocky\nID_LIKE="rhel centos fedora"\n' 'ID=rhel\nID_LIKE=fedora\n' \
        'ID=arch\n' 'ID=opensuse-microos\nID_LIKE="suse opensuse"\n' 'ID=sles\nID_LIKE=suse\n'; do
        _instaluj "$os"
        if [ "$rc" = 1 ] && [ ! -s "$log" ] && grep -q "Nieobslugiwana dystrybucja: .*Fedora i openSUSE" "$out"; then
            pass "nieobslugiwana dystrybucja: ${os%%\\n*}"
        else
            fail "nieobslugiwana dystrybucja ${os%%\\n*}: rc=$rc, log: $(cat "$log"), out: $(cat "$out")"
        fi
    done

    rm -rf "$w"
}


# ============================================================
# Run
# ============================================================

echo ""
echo "========================================"
echo "  BPP Deploy — Makefile Tests"
echo "========================================"
echo "  Repo: $REPO_DIR"
echo ""

# ============================================================
# Kolejnosc restartu: konsumenci bazy/redisa zatrzymani PRZED `up --force-recreate`
# ============================================================

# Atrapa dockera: loguje kazde wywolanie (jedna linia = argumenty), odpowiada
# na `compose ps -q` i `inspect` danymi z MOCK_IDS / MOCK_GRAPH.
_stop_consumers_mock_docker() {
    local dir="$1"
    mkdir -p "$dir"
    cat > "$dir/docker" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$MOCK_LOG"
case "$1 ${2:-}" in
    "compose ps")
        [ -n "${MOCK_PS_RC:-}" ] && exit "$MOCK_PS_RC"
        [ "${3:-}" = "-q" ] && [ -n "${MOCK_IDS:-}" ] && printf '%s\n' $MOCK_IDS
        exit 0 ;;
    "compose stop") exit "${MOCK_STOP_RC:-0}" ;;
    "compose config")
        [ -n "${MOCK_CONFIG_RC:-}" ] && exit "$MOCK_CONFIG_RC"
        [ "${3:-}" = "--services" ] && printf '%s\n' ${MOCK_SERVICES:-}
        exit 0 ;;
esac
if [ "$1" = "inspect" ]; then
    [ -n "${MOCK_INSPECT_RC:-}" ] && exit "$MOCK_INSPECT_RC"
    printf '%b' "$MOCK_GRAPH"
fi
exit 0
MOCK
    chmod +x "$dir/docker"
}

# Windows: natywny GNU make (choco) uruchamia proste linie recepty BEZ powloki
# (CreateProcess), a Windows szuka programu najpierw w C:\Windows\system32 —
# na runnerze lezy tam prawdziwy docker.exe, wiec atrapa w PATH jest dla takiej
# linii niewidoczna (CI: `CreateFile ...\.env: The system cannot find the path
# specified`). Tam podstawiamy DOCKER_COMPOSE z mk/deployment.mk; `sh` nie ma
# w system32, wiec znajduje sie przez PATH. Linux/macOS testuja recepte doslownie.
_make_compose_override() {
    case "$(uname -s)" in
        MINGW* | MSYS* | CYGWIN*)
            printf 'DOCKER_COMPOSE=sh %s compose' "$(cygpath -m "$1/docker")" ;;
    esac
}

# Graf jak na produkcji (etykiety com.docker.compose.depends_on, format Compose).
# ofelia i denorm-queue celowo PRZED swoimi zaleznosciami: jednoprzebiegowe
# domkniecie (bez petli do punktu stalego) by je zgubilo.
STOP_CONSUMERS_GRAPH='ofelia|appserver:service_started:false\ndenorm-queue|workerserver:service_healthy:false\ndbserver|\nredis|\nappserver|redis:service_healthy:false,dbserver:service_healthy:false\nauthserver|dbserver:service_healthy:false,redis:service_healthy:false\nworkerserver|appserver:service_healthy:false,redis:service_healthy:false\ncelerybeat|redis:service_healthy:false,appserver:service_started:false\nflower|redis:service_healthy:false\nwebserver|webserver-init:service_completed_successfully:false\ngrafana|loki:service_started:false\nloki|\nbackup-runner|\nrclone|\nmotyw-kompilator|\nhtml2docx|\n'
# Stan sprzed usuniecia pgbouncera: dziala jeszcze jego kontener (sierota —
# uslugi nie ma juz w compose), a etykieta appservera wskazuje na pgbouncer.
STOP_CONSUMERS_GRAPH_SIEROTA='ofelia|appserver:service_started:false\ndenorm-queue|workerserver:service_healthy:false\ndbserver|\npgbouncer|dbserver:service_healthy:false\nredis|\nappserver|redis:service_healthy:false,dbserver:service_healthy:false,pgbouncer:service_healthy:false\nauthserver|dbserver:service_healthy:false,redis:service_healthy:false\nworkerserver|appserver:service_healthy:false,redis:service_healthy:false\ncelerybeat|redis:service_healthy:false,appserver:service_started:false\nflower|redis:service_healthy:false\nwebserver|webserver-init:service_completed_successfully:false\ngrafana|loki:service_started:false\nloki|\nbackup-runner|\nrclone|\nmotyw-kompilator|\nhtml2docx|\n'

test_stop_db_consumers() {
    yellow "=== Test: stop-db-consumers.sh — kogo zatrzymuje przed odtworzeniem ==="
    local t out stopline
    t=$(mktemp -d)
    _stop_consumers_mock_docker "$t/bin"
    export MOCK_LOG="$t/log"

    # 1. Pelny stack: zatrzymani dokladnie konsumenci (przechodnio), nic wiecej.
    : > "$MOCK_LOG"
    out="$(PATH="$t/bin:$PATH" MOCK_IDS="a b c" MOCK_GRAPH="$STOP_CONSUMERS_GRAPH" \
        bash "$REPO_DIR/scripts/stop-db-consumers.sh" 2>&1)" ; local rc=$?
    stopline="$(grep '^compose stop' "$MOCK_LOG" || true)"
    if [ "$stopline" = "compose stop -t 30 appserver authserver celerybeat denorm-queue flower ofelia workerserver" ]; then
        pass "zatrzymuje konsumentow (przechodnio), bez infrastruktury/nginksa/monitoringu"
    else
        fail "lista zatrzymywanych uslug: '$stopline' ($out)"
    fi
    if [ "$rc" -eq 0 ]; then pass "pelny stack: exit 0"; else fail "pelny stack: exit $rc"; fi

    # 1b. Pierwszy deploy po usunieciu pgbouncera: jego kontener-sierota tez
    # zalezy od dbserver; starszy Compose moglby na `compose stop pgbouncer`
    # odpowiedziec "no such service" i zgubic cala liste. Filtr po
    # `compose config --services`.
    : > "$MOCK_LOG"
    PATH="$t/bin:$PATH" MOCK_IDS="a b c" MOCK_GRAPH="$STOP_CONSUMERS_GRAPH_SIEROTA" \
        MOCK_SERVICES="ofelia denorm-queue dbserver redis appserver authserver workerserver celerybeat flower webserver" \
        bash "$REPO_DIR/scripts/stop-db-consumers.sh" >/dev/null 2>&1
    stopline="$(grep '^compose stop' "$MOCK_LOG" || true)"
    if [ "$stopline" = "compose stop -t 30 appserver authserver celerybeat denorm-queue flower ofelia workerserver" ]; then
        pass "sierota pgbouncer: pominieta, konsumenci dalej zatrzymani"
    else
        fail "sierota pgbouncer: lista zatrzymywanych '$stopline'"
    fi

    # 2. Swieza instalacja: brak kontenerow -> exit 0, zadnego stop.
    : > "$MOCK_LOG"
    PATH="$t/bin:$PATH" MOCK_IDS="" bash "$REPO_DIR/scripts/stop-db-consumers.sh" >/dev/null 2>&1; rc=$?
    if [ "$rc" -eq 0 ] && ! grep -q '^compose stop' "$MOCK_LOG"; then
        pass "brak kontenerow: exit 0, bez 'compose stop'"
    else
        fail "brak kontenerow: rc=$rc, log: $(cat "$MOCK_LOG")"
    fi

    # 3. Fail-open: blad ps / inspect / stop nie wywraca deployu.
    local v
    for v in MOCK_PS_RC=3 MOCK_INSPECT_RC=4 MOCK_STOP_RC=5; do
        : > "$MOCK_LOG"
        env PATH="$t/bin:$PATH" MOCK_IDS="a" MOCK_GRAPH="$STOP_CONSUMERS_GRAPH" "$v" \
            bash "$REPO_DIR/scripts/stop-db-consumers.sh" >/dev/null 2>&1; rc=$?
        if [ "$rc" -eq 0 ]; then pass "fail-open przy $v"; else fail "fail-open przy $v (exit $rc)"; fi
    done

    # 4. Timeout z env; smieci -> domyslne 30.
    : > "$MOCK_LOG"
    PATH="$t/bin:$PATH" MOCK_IDS="a" MOCK_GRAPH="$STOP_CONSUMERS_GRAPH" BPP_DEPLOY_STOP_TIMEOUT=45 \
        bash "$REPO_DIR/scripts/stop-db-consumers.sh" >/dev/null 2>&1
    assert_file_contains "BPP_DEPLOY_STOP_TIMEOUT=45 trafia do compose stop" '^compose stop -t 45 ' "$MOCK_LOG"
    : > "$MOCK_LOG"
    PATH="$t/bin:$PATH" MOCK_IDS="a" MOCK_GRAPH="$STOP_CONSUMERS_GRAPH" BPP_DEPLOY_STOP_TIMEOUT='10; rm' \
        bash "$REPO_DIR/scripts/stop-db-consumers.sh" >/dev/null 2>&1
    assert_file_contains "nieliczbowy timeout -> 30" '^compose stop -t 30 ' "$MOCK_LOG"

    unset MOCK_LOG
    rm -rf "$t"

    # denorm-queue: PID 1 to python bez handlera SIGTERM -> `docker stop` czekal
    # caly timeout, blokujac workerserver/appserver za nim.
    assert_svc_contains "denorm-queue: stop_signal SIGINT (szybkie zatrzymanie)" \
        'stop_signal: SIGINT' "$(svc_block denorm-queue "$REPO_DIR/docker-compose.workers.yml")"
}

# Prawdziwa recepta `make up` na atrapie dockera: stop konsumentow MUSI
# poprzedzac `compose up --force-recreate`. Grep zrodla nie wystarcza — liczy
# sie kolejnosc wywolan, ktora widac dopiero po wykonaniu recepty.
test_up_stops_consumers_first() {
    yellow "=== Test: make up — najpierw stop konsumentow, potem up --force-recreate ==="
    setup_temp
    mkdir -p "$CONFIG_DIR"
    make -C "$REPO_COPY" init-configs BPP_CONFIGS_DIR="$CONFIG_DIR" >/dev/null 2>&1
    echo "BPP_CONFIGS_DIR=$CONFIG_DIR" > "$REPO_COPY/.env"

    local up_rc=0 override
    _stop_consumers_mock_docker "$WORK_DIR/bin"
    override="$(_make_compose_override "$WORK_DIR/bin")"
    export MOCK_LOG="$WORK_DIR/docker.log"
    : > "$MOCK_LOG"
    # Prerekwizyty (walidacja .env, pytania, rendering configow) maja wlasne testy;
    # tu liczy sie sama recepta `up`.
    PATH="$WORK_DIR/bin:$PATH" MOCK_IDS="a b" MOCK_GRAPH="$STOP_CONSUMERS_GRAPH" \
        MOCK_SERVICES="dbserver redis appserver webserver workerserver" \
        BPP_SKIP_HEALTH_GATE=1 BPP_NO_CONFIG_PROMPT=1 \
        make -C "$REPO_COPY" -o validate-env-quotes -o ask-missing-config \
            -o ensure-config-files -o db-autotune-auto -o update-configs ${override:+"$override"} up > "$WORK_DIR/up.out" 2>&1 || up_rc=$?

    local stop_ln up_ln
    stop_ln="$(grep -n "^compose stop " "$MOCK_LOG" | head -1 | cut -d: -f1 || true)"
    up_ln="$(grep -n "^compose up " "$MOCK_LOG" | head -1 | cut -d: -f1 || true)"
    if [ -n "$stop_ln" ] && [ -n "$up_ln" ] && [ "$stop_ln" -lt "$up_ln" ]; then
        pass "make up: 'compose stop' (linia $stop_ln) przed pierwszym 'compose up' (linia $up_ln)"
    else
        fail "make up: brak stopu konsumentow przed up (stop='$stop_ln', up='$up_ln'): $(tr '\n' ';' < "$MOCK_LOG") | make rc=$up_rc: $(tr '\n' ';' < "$WORK_DIR/up.out")"
    fi
    if grep -q '^compose stop .*appserver' "$MOCK_LOG" && ! grep -qE '^compose stop .*(dbserver|redis|webserver)' "$MOCK_LOG"; then
        pass "make up: zatrzymuje appserver, nie rusza dbserver/redis/webserver"
    else
        fail "make up: zla lista zatrzymywanych: $(grep '^compose stop' "$MOCK_LOG" || true)"
    fi

    # Stanowa infrastruktura BEZ --force-recreate (Compose odtwarza ja sam przy
    # zmianie obrazu/konfiguracji/sumy plikow startowych), reszta NA SILE.
    local infra_up rest_up
    infra_up="$(grep -E '^compose up .*dbserver' "$MOCK_LOG" | head -1 || true)"
    rest_up="$(grep -E '^compose up .*--force-recreate' "$MOCK_LOG" | head -1 || true)"
    if [ -n "$infra_up" ] && ! printf '%s' "$infra_up" | grep -q -- '--force-recreate' \
        && printf '%s' "$infra_up" | grep -q redis && ! printf '%s' "$infra_up" | grep -q pgbouncer; then
        pass "make up: dbserver/redis bez --force-recreate ($infra_up)"
    else
        fail "make up: infrastruktura odtwarzana na sile albo pominieta ('$infra_up')"
    fi
    if printf '%s' "$rest_up" | grep -qE ' appserver( |$)' && printf '%s' "$rest_up" | grep -qE ' webserver( |$)' \
        && ! printf '%s' "$rest_up" | grep -qE ' (dbserver|redis)( |$)'; then
        pass "make up: --force-recreate dla reszty, bez dbserver/redis"
    else
        fail "make up: zla lista --force-recreate ('$rest_up')"
    fi

    # Blad `docker compose config` -> pusta lista -> stare zachowanie: recreate WSZYSTKIEGO.
    : > "$MOCK_LOG"
    PATH="$WORK_DIR/bin:$PATH" MOCK_IDS="" MOCK_CONFIG_RC=1 \
        BPP_SKIP_HEALTH_GATE=1 BPP_NO_CONFIG_PROMPT=1 \
        make -C "$REPO_COPY" -o validate-env-quotes -o ask-missing-config \
            -o ensure-config-files -o db-autotune-auto -o update-configs ${override:+"$override"} up > "$WORK_DIR/up2.out" 2>&1 || true
    if grep -qxE 'compose up -d --wait --force-recreate --remove-orphans *' "$MOCK_LOG"; then
        pass "make up: blad 'compose config' -> recreate calego stacka (stare zachowanie)"
    else
        fail "make up: fallback przy bledzie 'compose config': $(grep '^compose up' "$MOCK_LOG" | tr '\n' ';')"
    fi

    unset MOCK_LOG
    cleanup_temp
}

# Umami (statystyki odwiedzin) nie moze zatrzymac wdrozenia BPP: glowne `up --wait`
# go nie widzi (profil), a osobny krok konczy sie zerem takze przy bledzie dockera.
test_umami_miekki() {
    yellow "=== Test: Umami — poza glownym up, miekki krok, wylacznik ==="
    local t rc svc para
    t="$(mktemp -d)"
    mkdir -p "$t/cfg"
    for svc in umami-db umami umami-init; do
        assert_svc_contains "$svc: za profilem statystyki" 'profiles: [statystyki]' \
            "$(svc_block "$svc" "$REPO_DIR/docker-compose.statystyki.yml")"
    done
    cat > "$t/docker" <<'MOCK'
#!/usr/bin/env bash
echo "$*" >> "$MOCK_LOG"
case "$*" in "compose ps"*) echo cid ;; *) exit "${MOCK_RC:-0}" ;; esac
MOCK
    chmod +x "$t/docker"

    : > "$t/log"; rc=0
    MOCK_LOG="$t/log" MOCK_RC=1 DOCKER="$t/docker" BPP_CONFIGS_DIR="$t/cfg" \
        bash "$REPO_DIR/scripts/umami-up.sh" >"$t/out" 2>&1 || rc=$?
    if [ "$rc" = 0 ] && grep -q OSTRZEZENIE "$t/out"; then
        pass "umami-up.sh: blad dockera -> ostrzezenie i exit 0"
    else
        fail "umami-up.sh: blad dockera -> rc=$rc"
    fi
    if grep -q '^compose up -d umami-db umami umami-init$' "$t/log"; then
        pass "umami-up.sh: brak zmiennej = wlaczone, bez --wait i --force-recreate"
    else
        fail "umami-up.sh: zle wywolanie: $(tr '\n' ';' < "$t/log")"
    fi

    echo 'DJANGO_BPP_UMAMI_ENABLED=0' > "$t/cfg/.env"; : > "$t/log"
    MOCK_LOG="$t/log" DOCKER="$t/docker" BPP_CONFIGS_DIR="$t/cfg" \
        bash "$REPO_DIR/scripts/umami-up.sh" >/dev/null 2>&1 || true
    if grep -q '^compose rm -sf umami' "$t/log" && ! grep -q ' up \| -v' "$t/log"; then
        pass "UMAMI_ENABLED=0: zdejmuje kontenery, nie rusza wolumenu"
    else
        fail "UMAMI_ENABLED=0: $(tr '\n' ';' < "$t/log")"
    fi

    # Sekrety Umami: haslo do panelu zna authserver, reszty nikt poza Umami.
    local plik blok zm zle_sekrety=""
    for para in application:authserver application:appserver backup:backup-runner \
                backup:rclone database:dbserver database.external:dbserver \
                workers:workerserver workers:denorm-queue workers:workerserver-status \
                workers:celerybeat; do
        plik="$REPO_DIR/docker-compose.${para%%:*}.yml"; svc="${para#*:}"
        blok="$(svc_block "$svc" "$plik")"
        for zm in UMAMI_ADMIN_PASSWORD UMAMI_APP_SECRET UMAMI_DB_PASSWORD; do
            [ "$svc:$zm" = authserver:UMAMI_ADMIN_PASSWORD ] && continue
            grep -qE "^ +(- $zm=|$zm: \"\")$" <<<"$blok" || zle_sekrety="$zle_sekrety $svc:$zm"
        done
    done
    if [ "$(grep -lE '^ +env_file: ..BPP_CONFIGS_DIR' "$REPO_DIR"/docker-compose.*.yml | xargs grep -hcE '^ +env_file: ..BPP_CONFIGS_DIR' | paste -sd+ | bc)" != 10 ]; then
        zle_sekrety="$zle_sekrety nowa-usluga-z-env_file"
    fi
    if [ -z "$zle_sekrety" ]; then
        pass "sekrety Umami wyzerowane we wszystkich uslugach z env_file"
    else
        fail "sekrety Umami widoczne w:$zle_sekrety"
    fi

    if svc_block umami "$REPO_DIR/docker-compose.statystyki.yml" | grep -q 'FAVICON_URL: /umami/'; then
        pass "panel Umami nie pobiera ikon z zewnatrz"
    else
        fail "panel Umami pobiera ikony z DuckDuckGo (brak FAVICON_URL)"
    fi

    # make umami-panel: adres z .env, bez hasla.
    printf '#!/bin/sh\necho abc\n' > "$t/docker-ok"; chmod +x "$t/docker-ok"
    printf 'DJANGO_BPP_HOSTNAMES=a.example.org,b.example.org\nUMAMI_ADMIN_PASSWORD=sekret\n' > "$t/cfg/.env"
    DOCKER="$t/docker-ok" BPP_CONFIGS_DIR="$t/cfg" bash "$REPO_DIR/scripts/umami-up.sh" panel >"$t/out" 2>&1 || true
    if grep -q 'https://a.example.org/umami/$' "$t/out" && ! grep -q sekret "$t/out"; then
        pass "umami-up.sh panel: adres panelu, bez hasla"
    else
        fail "umami-up.sh panel: $(tr '\n' ';' < "$t/out")"
    fi

    # .env: wartosci powstaja raz i przezywaja kolejne make up.
    echo 'DJANGO_BPP_HOSTNAME=a.example.org' > "$t/cfg/.env"
    BPP_CONFIGS_DIR="$t/cfg" bash "$REPO_DIR/scripts/ensure-config-files.sh" >/dev/null 2>&1 || true
    local pierwsze
    pierwsze="$(grep UMAMI "$t/cfg/.env")"
    if grep -qE '^DJANGO_BPP_UMAMI_WEBSITE_ID=[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-a[0-9a-f]{3}-[0-9a-f]{12}$' "$t/cfg/.env" \
        && grep -qx 'DJANGO_BPP_UMAMI_ENABLED=1' "$t/cfg/.env"; then
        pass "ensure-config-files: UUID v4 i wlaczone domyslnie"
    else
        fail "ensure-config-files: $pierwsze"
    fi
    BPP_CONFIGS_DIR="$t/cfg" bash "$REPO_DIR/scripts/ensure-config-files.sh" >/dev/null 2>&1 || true
    if [ "$pierwsze" = "$(grep UMAMI "$t/cfg/.env")" ]; then
        pass "ensure-config-files: drugi przebieg nie zmienia wartosci Umami"
    else
        fail "ensure-config-files: drugi przebieg zmienil wartosci Umami"
    fi
    rm -rf "$t"
}

# scripts/infra-files-hash.sh: suma plikow startowych dbservera w .env
# + label w compose. Bez niej zmiana autotune po `git pull`
# nie dotarlaby do kontenera (make up nie odtwarza ich na sile).
test_env_perms() {
    yellow "=== Test: ensure-config-files — .env i kopie .env.* bez praw grupy/innych ==="
    # Prawdziwy skrypt na tymczasowym katalogu konfiguracyjnym. Tryb czytamy
    # przez `ls -l` (kolumna praw), bo stat nie jest przenosny Linux/macOS.
    local cfg out rc tryb
    # shellcheck disable=SC2012  # ls celowo: stat nie jest przenosny
    _env_perms_tryb() { ls -ld "$1" | cut -c1-10; }
    cfg=$(mktemp -d)
    printf 'BPP_CONFIGS_DIR=%s\nDJANGO_BPP_DB_PASSWORD=tajne\n' "$cfg" > "$cfg/.env"
    printf 'X=1\n' > "$cfg/.env.przed-restore-20260101"
    printf 'X=2\n' > "$cfg/.env.bak.123"
    printf 'nie-sekret\n' > "$cfg/inny.conf"
    chmod 664 "$cfg/.env" "$cfg/.env.bak.123" "$cfg/inny.conf"
    chmod 644 "$cfg/.env.przed-restore-20260101"

    rc=0
    out=$(BPP_CONFIGS_DIR="$cfg" bash "$REPO_DIR/scripts/ensure-config-files.sh" 2>&1) || rc=$?
    if [ "$rc" -eq 0 ]; then pass "ensure-config-files konczy sie zerem"; else fail "ensure-config-files exit $rc: $out"; fi

    # System plikow bez trybow POSIX (Windows / Git Bash: chmod to no-op) -
    # sprawdzamy na zywo, ze pilnowanie jest fail-open: exit 0 powyzej i zadnego
    # falszywego "ograniczono prawa". Asercji trybow nie da sie tam spelnic.
    printf 'x\n' > "$cfg/.probe"; chmod 600 "$cfg/.probe"
    if [ "$(_env_perms_tryb "$cfg/.probe")" != "-rw-------" ]; then
        if printf '%s\n' "$out" | grep -q 'ograniczono prawa'; then
            fail "brak trybow POSIX, a skrypt raportuje zmiane praw"
        else
            pass "brak trybow POSIX (Windows): bez komunikatu, exit 0"
        fi
        skip "asercje trybow 0600 - system plikow bez trybow POSIX"
        rm -rf "$cfg"; return
    fi
    rm -f "$cfg/.probe"
    tryb="$(_env_perms_tryb "$cfg/.env")"
    if [ "$tryb" = "-rw-------" ]; then pass ".env 0664 -> 0600"; else fail ".env ma tryb $tryb (oczekiwano -rw-------)"; fi
    for f in .env.przed-restore-20260101 .env.bak.123; do
        tryb="$(_env_perms_tryb "$cfg/$f")"
        if [ "$tryb" = "-rw-------" ]; then pass "$f -> 0600"; else fail "$f ma tryb $tryb"; fi
    done
    tryb="$(_env_perms_tryb "$cfg/inny.conf")"
    if [ "$tryb" = "-rw-rw-r--" ]; then pass "inne pliki nietkniete"; else fail "inny.conf zmieniony na $tryb"; fi
    if [ "$(printf '%s\n' "$out" | grep -c 'ograniczono prawa')" -eq 3 ]; then
        pass "po jednej linii informacji na zmieniony plik"
    else
        fail "oczekiwano 3 linii 'ograniczono prawa', jest: $(printf '%s\n' "$out" | grep 'ograniczono prawa' | tr '\n' ';')"
    fi

    # Drugi przebieg: wszystko juz 0600 -> zero komunikatow.
    out=$(BPP_CONFIGS_DIR="$cfg" bash "$REPO_DIR/scripts/ensure-config-files.sh" 2>&1) || true
    if printf '%s\n' "$out" | grep -q 'ograniczono prawa'; then
        fail "plik juz 0600, a skrypt dalej raportuje zmiane"
    else
        pass "plik juz 0600 -> bez komunikatu"
    fi

    # Self-heal _ensure_var (tmp + mv) nie moze przywrocic szerokiego trybu:
    # pusta zmienna wymusza sciezke z mv.
    chmod 664 "$cfg/.env"
    printf 'NTFY_TOPIC=\n' >> "$cfg/.env"
    (umask 002; BPP_CONFIGS_DIR="$cfg" bash "$REPO_DIR/scripts/ensure-config-files.sh" >/dev/null 2>&1) || true
    tryb="$(_env_perms_tryb "$cfg/.env")"
    if [ "$tryb" = "-rw-------" ] && grep -qE '^NTFY_TOPIC=.+' "$cfg/.env"; then
        pass "po self-healu przez mv .env dalej 0600"
    else
        fail "po self-healu .env ma tryb $tryb"
    fi

    # Fail-open: chmod, ktory nic nie zmienia (jak na Windows/Git Bash), nie
    # moze dac bledu ani komunikatu o zmianie.
    local bin="$cfg/fakebin"
    mkdir -p "$bin"
    printf '#!/bin/sh\nexit 0\n' > "$bin/chmod"; chmod +x "$bin/chmod"
    chmod 664 "$cfg/.env"
    rc=0
    out=$(PATH="$bin:$PATH" BPP_CONFIGS_DIR="$cfg" bash -c '. "$1/scripts/lib-env-perms.sh"; set -euo pipefail; env_perms_harden "$2"' _ "$REPO_DIR" "$cfg" 2>&1) || rc=$?
    if [ "$rc" -eq 0 ] && ! printf '%s\n' "$out" | grep -q 'ograniczono prawa'; then
        pass "chmod no-op (Windows) -> exit 0, bez komunikatu"
    else
        fail "chmod no-op: exit $rc, wyjscie: $out"
    fi
    # Nieudany chmod -> ostrzezenie, ale exit 0.
    printf '#!/bin/sh\nexit 1\n' > "$bin/chmod"
    rc=0
    out=$(PATH="$bin:$PATH" bash -c '. "$1/scripts/lib-env-perms.sh"; set -euo pipefail; env_perms_harden "$2"' _ "$REPO_DIR" "$cfg" 2>&1) || rc=$?
    if [ "$rc" -eq 0 ] && printf '%s\n' "$out" | grep -q 'OSTRZEZENIE'; then
        pass "chmod pada -> ostrzezenie, exit 0"
    else
        fail "chmod pada: exit $rc, wyjscie: $out"
    fi

    # Swiezy .env z init-configs: tworzony od razu przez umask 077, nie chmod
    # po fakcie (asercja na zrodle - pelny init-configs jest interaktywny).
    # shellcheck disable=SC2016  # doslowny tekst ze zrodla, bez rozwijania
    if grep -q '( umask 077; : > "$ENV_FILE" )' "$REPO_DIR/scripts/init-configs.sh"; then
        pass "init-configs zaklada .env z umask 077"
    else
        fail "init-configs tworzy .env bez umask 077"
    fi
    rm -rf "$cfg"
}

test_infra_files_hash() {
    yellow "=== Test: infra-files-hash.sh — suma plikow startowych dbservera ==="
    local t r env h1 h2
    t=$(mktemp -d)
    r="$t/repo"
    mkdir -p "$r/scripts" "$r/dbserver" "$t/cfg"
    cp "$REPO_DIR/scripts/infra-files-hash.sh" "$r/scripts/"
    cp "$REPO_DIR/dbserver/"*.sh "$r/dbserver/"
    env="$t/cfg/.env"
    printf 'A=1\nB=2' > "$env"   # bez konca linii: wpis nie moze sie skleic

    BPP_CONFIGS_DIR="$t/cfg" bash "$r/scripts/infra-files-hash.sh" --zapisz >/dev/null 2>&1
    h1="$(grep -E '^BPP_INFRA_FILES_HASH=[0-9]+$' "$env" | cut -d= -f2 || true)"
    if [ -n "$h1" ] && grep -qx 'B=2' "$env"; then
        pass "zapisuje BPP_INFRA_FILES_HASH (cyfry), nie skleja z ostatnia linia"
    else
        fail "brak/zla suma w .env: $(cat "$env")"
    fi

    BPP_CONFIGS_DIR="$t/cfg" bash "$r/scripts/infra-files-hash.sh" --zapisz >/dev/null 2>&1
    if [ "$(grep -c '^BPP_INFRA_FILES_HASH=' "$env")" -eq 1 ]; then
        pass "idempotentny (jedna linia po dwoch wywolaniach)"
    else
        fail "zduplikowany wpis: $(grep '^BPP_INFRA_FILES_HASH=' "$env" | tr '\n' ';')"
    fi

    local f
    for f in dbserver/autotune.sh dbserver/docker-entrypoint-autotune.sh dbserver/conf-z-env.sh; do
        echo "# zmiana" >> "$r/$f"
        BPP_CONFIGS_DIR="$t/cfg" bash "$r/scripts/infra-files-hash.sh" --zapisz >/dev/null 2>&1
        h2="$(grep '^BPP_INFRA_FILES_HASH=' "$env" | cut -d= -f2)"
        if [ "$h2" != "$h1" ] && [ "$(grep -c '^BPP_INFRA_FILES_HASH=' "$env")" -eq 1 ]; then
            pass "zmiana $f zmienia sume"
        else
            fail "zmiana $f NIE zmienia sumy ($h1)"
        fi
        h1="$h2"
    done
    mkdir -p "$t/cfg/postgresql"
    echo 'POSTGRESQL_CONF_shared_buffers=1GB' > "$t/cfg/postgresql/autotune.env"
    BPP_CONFIGS_DIR="$t/cfg" bash "$r/scripts/infra-files-hash.sh" --zapisz >/dev/null 2>&1
    h2="$(grep '^BPP_INFRA_FILES_HASH=' "$env" | cut -d= -f2)"
    if [ "$h2" != "$h1" ]; then pass "postgresql/autotune.env (make db-autotune) zmienia sume"; else fail "autotune.env NIE zmienia sumy"; fi

    local rc
    BPP_CONFIGS_DIR="$t/brak" bash "$r/scripts/infra-files-hash.sh" --zapisz >/dev/null 2>&1; rc=$?
    if [ "$rc" -eq 0 ]; then pass "fail-open bez .env"; else fail "fail-open bez .env (exit $rc)"; fi
    rm -f "$r/dbserver/conf-z-env.sh"
    cp "$env" "$t/env.przed"
    BPP_CONFIGS_DIR="$t/cfg" bash "$r/scripts/infra-files-hash.sh" --zapisz >/dev/null 2>&1; rc=$?
    if [ "$rc" -eq 0 ] && cmp -s "$env" "$t/env.przed"; then
        pass "fail-open przy brakujacym pliku, .env nietkniety"
    else
        fail "brakujacy plik: exit $rc albo zmieniony .env"
    fi
    rm -rf "$t"

    # Label w usludze (to on, nie env, jest kontraktem wymuszajacym recreate).
    # shellcheck disable=SC2016  # wzorzec doslowny
    assert_svc_contains "dbserver: label z BPP_INFRA_FILES_HASH" \
        'pl.iplweb.bpp.pliki-startowe: "${BPP_INFRA_FILES_HASH:-}"' \
        "$(svc_block dbserver "$REPO_DIR/docker-compose.database.yml")"
    assert_file_contains "ensure-config-files liczy sume (prerekwizyt make up)" \
        'scripts/infra-files-hash.sh --zapisz' "$REPO_DIR/mk/configs.mk"
}

test_first_run_setup
test_first_run_empty_env
test_init_configs_creates_structure
test_init_configs_copies_templates
test_init_configs_generates_env
test_init_configs_generates_backup_dir
test_init_configs_no_overwrite
test_passwords_are_random
test_normal_path_help
test_normal_path_targets
test_site_down_warning_contract
test_compose_bind_mounts
test_compose_shell_vars_escaped
test_waf_audit_only_rules
test_nginx_global_limits_wired
test_nginx2root_guard
test_waf_whoami_zakres
test_appserver_bez_pgbouncera
test_pula_polaczen_appserver
test_external_sentinel_logs_in
test_ofelia_restart_signals
test_staticroot_sprzatanie
test_grobid_rozgrzewka
test_waf_crossfilter
test_log_monitoring_waf_filter
test_env_sample
test_no_scp_in_configs
test_init_configs_multihost_skips_hostname
test_nginx_config_valid
test_nginx_runtime
test_configure_resources
test_configure_resources_worker_consolidation
test_init_configs_generates_altcha
test_loki_retention_migration
test_netdata_docker_interval
test_ensure_config_files_altcha_selfheal
test_init_configs_generates_field_encryption_key
test_ensure_config_files_field_encryption_key_selfheal
test_ensure_config_files_netdata_floor
test_ensure_config_files_redis_cpu_floor
test_worker_healthcheck_znacznik
test_init_configs_path_validation
test_install_docker_windows
test_install_docker_rpm
test_rclone_single_source_of_truth
test_backup_runner_is_orchestrator
test_rclone_config_mount_writable
test_ofelia_timezone
test_rclone_service_declared
test_restart_policy_unless_stopped
test_backup_pg_image_retired
test_helper_image
test_obrazy_przypiete_suma
test_diag_db_commands
test_configure_rate_limits
test_configure_registry
test_config_check_email_url
test_config_check_redis_password
test_compose_network_segmentation
test_webserver_env_explicit
test_redis_password_optin
test_nginx_upgrade_map_and_guards
test_ostrzezenie_polityki_hasel
test_ostrzezenie_po_pgbouncerze
test_config_backup_script
test_restore_config
test_restore_config_first_run
test_backup_runner_mounts_configs
test_images_archive_wiring
test_restore_server_wiring
test_db_autotune_external
test_db_autotune
test_db_budget
test_alert_limitu_globalnego
test_db_password_not_in_argv
test_stop_db_consumers
test_up_stops_consumers_first
test_umami_miekki
test_mailpit
test_infra_files_hash
test_env_perms

echo ""
echo "========================================"
if [ "$FAIL" -gt 0 ]; then
    red "  RESULTS: $PASS passed, $FAIL failed, $SKIP skipped"
    echo -e "  Failures:$ERRORS"
    exit 1
else
    green "  RESULTS: $PASS passed, 0 failed, $SKIP skipped"
    if [ "$SKIP" -gt 0 ]; then
        yellow "  (uruchom z BPP_REQUIRE_DOCKER=1, by skipy srodowiskowe traktowac jako FAIL)"
    fi
fi
echo "========================================"
