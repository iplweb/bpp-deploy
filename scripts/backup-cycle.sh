#!/bin/sh
#
# Codzienny cykl backupu: pg_dump -> tar media -> tar konfiguracji -> lokalna
# rotacja -> archiwum obrazow -> rclone copy -> retencja zdalna -> Rollbar/GlitchTip notify + heartbeat
# Healthchecks.io. Wywolywane przez Ofelie (label na kontenerze
# backup-runner) lub recznie: `make backup-cycle`.
#
# Wymagane zmienne srodowiskowe (z env_file w docker-compose.backup.yml):
#   DJANGO_BPP_DB_HOST, DJANGO_BPP_DB_PORT, DJANGO_BPP_DB_USER,
#   DJANGO_BPP_DB_PASSWORD, DJANGO_BPP_DB_NAME, DJANGO_BPP_HOSTNAME
#
# Opcjonalne:
#   ROLLBAR_ACCESS_TOKEN         - gdy pusty, notify jest no-opem
#   SENTRY_DSN                   - DSN GlitchTip/Sentry; gdy pusty, notify jest no-opem
#   DJANGO_BPP_HEALTHCHECKS_PING_KEY - ping key projektu Healthchecks.io;
#                                   gdy pusty, heartbeat jest no-opem
#   DJANGO_BPP_HEALTHCHECKS_URL   - baza adresow pingu (wlasna instancja
#                                   Healthchecks), default https://hc-ping.com
#   DJANGO_BPP_RCLONE_REMOTE      - target rclone, default "backup_enc:"
#   DJANGO_BPP_BACKUP_KEEP_LAST   - ile kopii lokalnie, default 7
#   DJANGO_BPP_RCLONE_KEEP_MONTHS - retencja ZDALNA: ile katalogow
#                                   miesiecznych zachowac, default 12.
#                                   Dowolna wartosc niebedaca dodatnia liczba
#                                   calkowita (0, puste, smieci) = wylaczone.
#   PARALLEL_JOBS                 - pg_dump -j, default 4
#   DJANGO_BPP_BACKUP_ENABLED     - wylacznik NOCNEGO cyklu (krok 0 nizej):
#                                   0 (tez false/nie/no/off) = pomin cykl (exit 0,
#                                   zero notyfikacji); brak/pusta/inna = wlaczony
#   BPP_BACKUP_CYCLE_FORCE        - 1 = omin wylacznik (`make backup-cycle`)
#   DJANGO_BPP_BACKUP_IMAGES_ENABLED - archiwum obrazow Dockera + git bundle
#                                   (krok 2c): 0 (tez false/nie/no/off) = pomin;
#                                   brak/pusta/inna = wlaczone. Rezerwa dysku
#                                   (MIN_FREE_GB, MAX_USED_PCT) w images-archive.sh
#   DJANGO_BPP_BACKUP_IMAGES_KEEP_LAST - ile zestawow obrazow lokalnie i na
#                                   zdalnym, default 2
#   DJANGO_BPP_BACKUP_IMAGES_MONITORING - 1 = archiwum obejmuje tez monitoring
#
# Exit codes:
#   0 - pelny sukces
#   1 - pg_dump lub tar bazy failed; takze nieoczekiwany blad dowolnej
#       innej komendy (trap EXIT -> on_exit "unexpected-error")
#   2 - tar media failed
#   3 - rclone copy failed (lokalne backupy zostaly utworzone)
#
# Backup konfiguracji (krok 2b), archiwum obrazow (krok 2c, wysylka 4b)
# i retencja zdalna (krok 5) NIGDY nie zmieniaja exit code'u. Konfiguracja: brak mountu /configs (kontener sprzed `make up`)
# albo blad tar to ostrzezenie w logu i `config=...` w komunikacie do
# Rollbara - inaczej sam `git pull` (scripts/ to bind-mount) wywracalby kazdy
# nocny backup bazy az do najblizszego `make up`.
# Retencja zdalna (krok 5) NIGDY nie zmienia exit code'u: sprzatanie nie ma
# prawa zamienic udanego backupu w alert. Nieudany purge to ostrzezenie w logu
# i adnotacja w komunikacie do Rollbara.

# shellcheck shell=sh
# shellcheck disable=SC3040,SC3001,SC3043
#   SC3040 `set -o pipefail`: swiadome odstepstwo od POSIX. Busybox ash i bash
#     je maja, dash nie - stad preflight nizej. Kontrakty o SIGPIPE (patrz
#     lib-rclone.sh) bez pipefail przestaja obowiazywac.
#   SC3001 `exec > >(tee ...)` i SC3043 `local`: resztkowa zaleznosc od
#     bash-compat busyboksa (CONFIG_ASH_BASH_COMPAT), zweryfikowana empirycznie
#     w docker:cli i rclone/rclone. Zamienniki (mkfifo+tee, zmienne globalne)
#     sa gorsze - patrz specs/2026-09-01-backup-orchestrator-design.md §4.
#   UWAGA: ta dyrektywa musi stac PRZED wszelkim kodem (rowniez przed
#   preflightem), inaczej jest lokalna dla jednej linii i nie gasi drugiego
#   wystapienia `set -o pipefail` ponizej - zweryfikowane realnym shellcheckiem.

# Docelowe obrazy (docker:cli, rclone/rclone) nie maja basha, wiec shebang musi byc
# /bin/sh. Ale na Debianie /bin/sh to dash, ktory NIE zna `pipefail` - a na nim stoja
# kontrakty o SIGPIPE w tym repo. Wiec: jesli powloka nie ma pipefail, przeskakujemy
# na basha; jesli basha tez nie ma, giniemy z czytelnym komunikatem zamiast dziwnie.
if ! (set -o pipefail) 2>/dev/null; then
    if command -v bash >/dev/null 2>&1; then
        exec bash "$0" "$@"
    fi
    echo "BLAD: ten skrypt wymaga powloki z pipefail (busybox ash albo bash)." >&2
    echo "      dash jej nie ma - uruchom przez bash albo wewnatrz kontenera." >&2
    exit 1
fi

set -eu
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=scripts/lib-rclone.sh
. "$SCRIPT_DIR/lib-rclone.sh"
# shellcheck source=scripts/lib-container.sh
. "$SCRIPT_DIR/lib-container.sh"

# Shim: lib-rclone.sh wola `rclone` z PATH i jest sourcowana TAKZE przez
# rclone-sync.sh dzialajacy WEWNATRZ kontenera rclone (gdzie nie ma dockera).
# Dlatego biblioteka zostaje czysta, a przekierowanie na docker exec robimy
# tutaj, tylko dla backup-cycle.sh.
#
# NIE wolno tu wolac `fail`: rclone_list_month_dirs wola `rclone lsf ...`
# WEWNATRZ `$( )` (raw="$(rclone lsf ...)"), a `fail` w podpowloce konczy
# TYLKO podpowloke - `exit` nie wraca do rodzica, guard BPP_INTENDED_EXIT nie
# jest ustawiany w wywolujacym procesie i on_exit odpalilby sie DRUGI raz
# (podwojna notyfikacja). Zamiast tego logujemy i zwracamy 3 - obsluge
# zostawiamy guardom wywolujacym (`if ! rclone copy ...; then fail ...; fi`
# na top-levelu w tym skrypcie, `|| return 1` w rclone_list_month_dirs).
#
# KRYTYCZNE: `log` tutaj musi isc na stderr (`>&2`), nie na domyslne stdout.
# Kiedy ten shim jest wolany WEWNATRZ `$( )` (przypadek `rclone lsf` powyzej),
# stdout calej funkcji ladowalby sie do zmiennej wywolujacego (np. `raw`) i
# przepadal bez sladu w logu - w logu zostawalby tylko ogolnikowy komunikat
# wywolujacego ("nie moge wylistowac..."). Top-levelowe
# `exec > >(tee -a "$LOG") 2>&1` i tak kieruje stderr do tego samego pliku
# logu (i na terminal), wiec przekierowanie na `>&2` niczego nie gubi - tylko
# omija przechwycenie przez `$( )`.
rclone() {
    _rc_cid="$(bpp_container rclone)" || {
        log "BLAD: brak dzialajacego kontenera serwisu rclone" >&2
        return 3
    }
    docker exec "$_rc_cid" rclone "$@"
}

# Sciezki kontenerowe. Nadpisywalne WYLACZNIE po to, by scripts/test-rclone.sh
# mogl uruchomic ten skrypt na hoscie z atrapami w PATH - produkcja nie ustawia
# zadnej z nich. Asercja "copy, nie sync" musi odpalac prawdziwy skrypt, bo
# grep po zrodle nie widzi tego, co naprawde poleci do rclone.
BACKUP_DIR="${BPP_BACKUP_DIR:-/backup}"
MEDIA_DIR="${BPP_MEDIA_DIR:-/mediaroot}"
CONFIG_SRC_DIR="${BPP_CONFIG_SRC_DIR:-/configs}"
RCLONE_CONFIG="${BPP_RCLONE_CONFIG:-/config/rclone/rclone.conf}"
LOG="${BPP_BACKUP_LOG:-/tmp/backup-cycle.log}"

# --- 0. Wylacznik nocnego backupu (DJANGO_BPP_BACKUP_ENABLED) ---
#
# Instalacja, na ktorej backup nie jest potrzebny (np. testowa bez
# rclone.conf), inaczej co noc konczylaby cykl FAIL-em i zgloszeniem do
# Rollbara/GlitchTipa. Kontrakt:
#   - sprawdzenie stoi PRZED wszystkim: trapem EXIT, logiem, /start do
#     Healthchecks i jakimkolwiek krokiem - wylaczony cykl konczy sie
#     `exit 0` BEZ zadnej notyfikacji ani pingu;
#   - brak zmiennej / pusta / 1/true/tak/yes/on = wlaczony (backwards-compat:
#     stare .env dzialaja jak dotad); 0/false/nie/no/off (dowolna wielkosc
#     liter) = wylaczony; inna wartosc = ostrzezenie + WLACZONY (literowka nie
#     moze po cichu wylaczyc backupu);
#   - BPP_BACKUP_CYCLE_FORCE=1 (ustawia `make backup-cycle`) omija wylacznik:
#     reczne wywolanie to swiadoma prosba operatora.
#
# Zrodlo wartosci: najpierw ${CONFIG_SRC_DIR}/.env (ten sam plik, ktory jest
# env_file orkiestratora, zamontowany :ro do kroku 2b), dopiero bez niego
# srodowisko kontenera. Kolejnosc jest celowa: env_file czyta sie przy
# TWORZENIU kontenera, wiec srodowisko to migawka z ostatniego `make up` -
# bez odczytu pliku wylaczenie (i, co gorsze, ponowne WLACZENIE) backupu
# wymagaloby `make up`, a cykl po cichu robilby to, co bylo w .env wtedy.
# config_var_raw <ZMIENNA> - ta sama regula dla wszystkich przelacznikow
# czytanych co noc (wylacznik backupu, archiwum obrazow): plik, potem env.
config_var_raw() {
    _be_env="$CONFIG_SRC_DIR/.env"
    if [ -r "$_be_env" ]; then
        # `|| true`: brak dopasowania w grep pod pipefail to nie blad.
        _be_line="$(grep -E "^[[:space:]]*(export[[:space:]]+)?$1=" "$_be_env" | tail -n 1 || true)"
        _be_val="${_be_line#*=}"
        # CR (plik z Windows), cudzyslowy i spacje - jak dotenv Compose.
        printf '%s' "$_be_val" | tr -d '\r"'"'"' '
        return 0
    fi
    eval "printf '%s' \"\${$1:-}\""
}
backup_enabled_raw() { config_var_raw DJANGO_BPP_BACKUP_ENABLED; }
BACKUP_ENABLED_RAW="$(backup_enabled_raw)"
BACKUP_ENABLED_WARN=""
case "$(printf '%s' "$BACKUP_ENABLED_RAW" | tr '[:upper:]' '[:lower:]')" in
    ""|1|tak|true|yes|on) ;;
    0|nie|false|no|off)
        if [ "${BPP_BACKUP_CYCLE_FORCE:-0}" = 1 ]; then
            BACKUP_ENABLED_WARN="backup wylaczony przez DJANGO_BPP_BACKUP_ENABLED=$BACKUP_ENABLED_RAW, ale wywolanie reczne (BPP_BACKUP_CYCLE_FORCE=1) - wykonuje cykl"
        else
            _be_msg="[$(date -u +%H:%M:%SZ)] backup wylaczony przez DJANGO_BPP_BACKUP_ENABLED=$BACKUP_ENABLED_RAW - pomijam cykl"
            printf '%s\n' "$_be_msg"
            # Nadpisujemy log poprzedniego cyklu, zeby nie udawal dzisiejszego.
            printf '%s\n' "$_be_msg" > "$LOG" 2>/dev/null || true
            exit 0
        fi
        ;;
    *)
        BACKUP_ENABLED_WARN="UWAGA: nieznana wartosc DJANGO_BPP_BACKUP_ENABLED=$BACKUP_ENABLED_RAW (dozwolone: 1/0) - traktuje jako WLACZONY"
        ;;
esac

TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
START_TS=$(date +%s)
DB_DIR="${BACKUP_DIR}/db-backup-${TIMESTAMP}"
DB_TAR="${BACKUP_DIR}/db-backup-${TIMESTAMP}.tar.gz"
MEDIA_TAR="${BACKUP_DIR}/media-backup-${TIMESTAMP}.tar.gz"
REMOTE="${DJANGO_BPP_RCLONE_REMOTE:-backup_enc:}"
CURRENT_YM="$(date +%Y-%m)"
REMOTE_DIR="$(rclone_month_dir "$REMOTE" "$CURRENT_YM")"
KEEP_LAST="${DJANGO_BPP_BACKUP_KEEP_LAST:-7}"
# `-`, NIE `:-`. Dokumentacja obiecuje, ze pusta wartosc wylacza retencje;
# przy `:-` pusty string jest traktowany jak brak zmiennej i wpadalby na 12,
# czyli operator wpisujacy `DJANGO_BPP_RCLONE_KEEP_MONTHS=` w .env dostawalby
# WLACZONE kasowanie zdalnych kopii. Bez dwukropka pusta wartosc idzie do
# rclone_keep_months_valid i zostaje odrzucona jako "off".
KEEP_MONTHS="${DJANGO_BPP_RCLONE_KEEP_MONTHS-12}"
PARALLEL_JOBS="${PARALLEL_JOBS:-4}"
RETENCJA_MSG="off"
CONFIG_MSG="brak"
UMAMI_MSG="wylaczone"
IMAGES_MSG="off"
IMAGES_ON=0
REPO_SRC_DIR="${BPP_REPO_DIR:-/repo}"
HC_PING_KEY="${DJANGO_BPP_HEALTHCHECKS_PING_KEY:-}"
HC_URL="${DJANGO_BPP_HEALTHCHECKS_URL:-https://hc-ping.com}"
HC_URL="${HC_URL%/}"
# Slug kontroli: <hostname>-backup, malymi literami, wszystko spoza [a-z0-9_-]
# zamienione na `-` (Healthchecks przyjmuje w slugu tylko te znaki). Kropki
# z nazwy hosta tez - `bpp.example.org` -> `bpp-example-org-backup`.
# Nazwa instalacji w Rollbarze i Healthchecks. Instalacje multi-host maja
# tylko DJANGO_BPP_HOSTNAMES (lista po przecinku) - bierzemy pierwsza domene,
# inaczej wszystkie takie hosty zlewalyby sie w jedna kontrole `unknown-backup`.
BPP_HOST_ID="${DJANGO_BPP_HOSTNAME:-}"
if [ -z "$BPP_HOST_ID" ]; then
    BPP_HOST_ID="$(printf '%s' "${DJANGO_BPP_HOSTNAMES:-}" | cut -d, -f1 | tr -d ' ')"
fi
BPP_HOST_ID="${BPP_HOST_ID:-unknown}"
HC_SLUG="$(printf '%s-backup' "$BPP_HOST_ID" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9_-' '-')"

: > "$LOG"
exec > >(tee -a "$LOG") 2>&1

log() { printf '[%s] %s\n' "$(date -u +%H:%M:%SZ)" "$*"; }

fmt_size() {
    # numfmt nie istnieje ani w docker:cli, ani w rclone/rclone - bez tego kazdy
    # komunikat do Rollbara mialby surowe bajty.
    awk -v b="$1" 'BEGIN {
        split("B KiB MiB GiB TiB", u, " ")
        i = 1
        while (b >= 1024 && i < 5) { b /= 1024; i++ }
        printf (i == 1 ? "%d%s\n" : "%.1f%s\n"), b, u[i]
    }'
}

notify_rollbar() {
    _level="$1"; _message="$2"
    if [ -z "${ROLLBAR_ACCESS_TOKEN:-}" ]; then
        log "rollbar: skip (ROLLBAR_ACCESS_TOKEN not set)"
        return 0
    fi
    # Orkiestrator nie ma curl ani jq. Python w appserverze escapuje JSON sam
    # i czyta token z wlasnego env_file, wiec sekret nie przechodzi przez -e.
    #
    # KRYTYCZNE: cala funkcja konczy sie sukcesem ZAWSZE. Jest wolana z on_exit,
    # a blad w trapie urywa go przed `exit "$rc"` i klobruje kod wyjscia na 1 -
    # i to dokladnie wtedy, gdy appserver lezy, czyli w scenariuszu, o ktorym
    # raportujemy.
    _app="$(bpp_container appserver)" || {
        log "rollbar: brak dzialajacego appservera - notyfikacja pominieta"
        return 0
    }
    docker exec \
        -e "BPP_RB_LEVEL=$_level" \
        -e "BPP_RB_MSG=$_message" \
        -e "BPP_RB_TS=$TIMESTAMP" \
        -e "BPP_RB_ENV=${BPP_HOST_ID:-unknown}" \
        "$_app" python -c '
import json, os, urllib.request
payload = {
    "access_token": os.environ["ROLLBAR_ACCESS_TOKEN"],
    "data": {
        "environment": os.environ["BPP_RB_ENV"],
        "level": os.environ["BPP_RB_LEVEL"],
        "body": {"message": {"body": os.environ["BPP_RB_MSG"]}},
        "custom": {"component": "backup-cycle", "timestamp": os.environ["BPP_RB_TS"]},
    },
}
req = urllib.request.Request(
    "https://api.rollbar.com/api/1/item/",
    data=json.dumps(payload).encode(),
    headers={"Content-Type": "application/json"},
)
with urllib.request.urlopen(req, timeout=10) as r:
    print("rollbar http=%s" % r.status)
' 2>&1 | while IFS= read -r _line; do log "rollbar: $_line"; done || true
    return 0
}

# Ta sama notyfikacja do GlitchTip/Sentry (SENTRY_DSN). Okres przejsciowy:
# oba kanaly dzialaja niezaleznie, wylaczenie Rollbara = usuniecie jego tokenu.
# Wysylka jak w notify_rollbar: python W APPSERVERZE (orkiestrator nie ma
# curl/jq), DSN czytany z env appservera, program podawany na stdin ze
# scripts/sentry-store.py (wspolny z `make test-sentry`).
# KRYTYCZNE (jak notify_rollbar): funkcja konczy sie sukcesem ZAWSZE.
#
# $3 - fingerprint (lista po przecinku): STALY klucz grupowania w GlitchTipie.
# Bez niego GlitchTip grupuje po tresci, a tresc niesie rozmiary, czas
# i koncowke logu - kazda noc i kazdy host zakladaly NOWE zgloszenie.
# Z kluczem `backup-cycle,<rodzaj>,<host>[,<krok>]` kolejne zdarzenia
# dopisuja sie do jednego zgloszenia per host i rodzaj problemu.
notify_sentry() {
    _level="$1"; _message="$2"; _fingerprint="${3:-}"
    if [ -z "${SENTRY_DSN:-}" ]; then
        log "sentry: skip (SENTRY_DSN not set)"
        return 0
    fi
    _app="$(bpp_container appserver)" || {
        log "sentry: brak dzialajacego appservera - notyfikacja pominieta"
        return 0
    }
    docker exec -i \
        -e "BPP_SENTRY_LEVEL=$_level" \
        -e "BPP_SENTRY_MSG=$_message" \
        -e "BPP_SENTRY_TS=$TIMESTAMP" \
        -e "BPP_SENTRY_ENV=${BPP_HOST_ID:-unknown}" \
        -e "BPP_SENTRY_LOGGER=backup-cycle" \
        -e "BPP_SENTRY_FINGERPRINT=$_fingerprint" \
        "$_app" python - < "$SCRIPT_DIR/sentry-store.py" \
        2>&1 | while IFS= read -r _line; do log "sentry: $_line"; done || true
    return 0
}

# Heartbeat do Healthchecks.io (dead man's switch). Rollbar mowi tylko o cyklach,
# ktore sie WYKONALY; Healthchecks alarmuje takze wtedy, gdy cykl w ogole nie
# ruszyl (Ofelia, backup-runner, wylaczony serwer) albo zawisl po /start.
#
# Wysylka busyboxowym `wget` z SAMEGO orkiestratora (docker:cli ma wget
# i ssl_client), a NIE przez appservera jak Rollbar: heartbeat ma dojsc
# dokladnie wtedy, gdy aplikacja lezy. `?create=1` zaklada kontrole przy
# pierwszym pingu - nowa instalacja nie wymaga klikania w panelu.
#
# KRYTYCZNE (jak notify_rollbar): funkcja konczy sie sukcesem ZAWSZE - jest
# wolana z fail()/on_exit, a nieudany ping (brak sieci, timeout) nie ma prawa
# zmienic wyniku ani kodu wyjscia backupu. Adresu nie logujemy - zawiera ping key.
#   $1 - "" (sukces), "/start" albo "/fail"
#   $2 - tresc (podsumowanie albo koncowka logu; Healthchecks pokazuje ja w historii)
notify_healthchecks() {
    _hc_suffix="$1"; _hc_body="${2:-}"
    if [ -z "$HC_PING_KEY" ]; then
        log "healthchecks: skip (DJANGO_BPP_HEALTHCHECKS_PING_KEY not set)"
        return 0
    fi
    _hc_try=1
    while [ "$_hc_try" -le 3 ]; do
        if wget -q -T 10 -O /dev/null --post-data "$_hc_body" \
                "$HC_URL/$HC_PING_KEY/$HC_SLUG$_hc_suffix?create=1" 2>/dev/null; then
            log "healthchecks: ping ${_hc_suffix:-/ok} ($HC_SLUG)"
            return 0
        fi
        _hc_try=$((_hc_try + 1))
        if [ "$_hc_try" -le 3 ]; then sleep 2; fi
    done
    log "UWAGA: healthchecks: ping ${_hc_suffix:-/ok} nieudany po 3 probach - wynik backupu bez zmian"
    return 0
}

# KRYTYCZNE: kazda komenda w tej sciezce ma `|| true` (ten sam kontrakt co
# w on_exit nizej, spec §4). Bez tego `set -e` urywa funkcje na pierwszym
# bledzie: realny wyzwalacz to pelny dysk - `tar` pada z braku miejsca, rusza
# fail "db-tar" 1, `log` pada z TEGO SAMEGO powodu i notyfikacja w ogole nie
# wychodzi (a kanal `docker exec appserver` -> HTTPS dysku nie potrzebuje
# i jest sprawny), zas `exit "$code"` nie zostaje osiagniety - kod wyjscia
# klobrowany na 1. Przypina to test "fail() przy zepsutym logu"
# w scripts/test-rclone.sh.
fail() {
    BPP_INTENDED_EXIT=1
    local step="$1" code="$2"
    log "FAIL: $step (exit=$code)" || true
    local tail_log
    tail_log="$(tail -c 2000 "$LOG" 2>/dev/null || true)"
    notify_rollbar error "Backup FAIL on ${BPP_HOST_ID:-unknown}: step=$step exit=$code
Log tail:
$tail_log" || true
    notify_sentry error "Backup FAIL on ${BPP_HOST_ID:-unknown}: step=$step exit=$code
Log tail:
$tail_log" "backup-cycle,fail,${BPP_HOST_ID:-unknown},$step" || true
    notify_healthchecks /fail "step=$step exit=$code
Log tail:
$tail_log" || true
    exit "$code"
}

# set -e zamienialby ciche kontynuowanie w cicha smierc BEZ notyfikacji
# Rollbar - dlatego nieoczekiwane bledy (komendy poza jawnym `if !`/`|| fail`)
# kierujemy przez trap EXIT do on_exit(). Kroki krytyczne (pg_dump, tar, rclone)
# maja wlasne guardy z dokladna nazwa kroku i exit code'em - warunki if/||
# nie odpalaja trapu.
#
# Zamiennik `trap ERR` (bashizm). trap EXIT lapie takze abort z `set -e`, w tym
# w funkcjach - czyli pokrywa wiecej niz ERR bez `-E`.
#
# KRYTYCZNE: kazda komenda w tej sciezce ma `|| true`. Blad wewnatrz trapa urywa go
# w polowie, `exit "$rc"` nie zostaje osiagniety i kod wyjscia zostaje sklobrowany
# na 1 - a notyfikacja idzie przez `docker exec appserver`, ktory pada dokladnie
# wtedy, gdy appserver lezy, czyli w scenariuszu, o ktorym raportujemy.
BPP_INTENDED_EXIT=0

# shellcheck disable=SC2317  # wywolywane przez trap
on_exit() {
    rc=$?
    if [ "$BPP_INTENDED_EXIT" = 1 ]; then exit "$rc"; fi
    BPP_INTENDED_EXIT=1
    log "FAIL: unexpected-error (exit=$rc)" || true
    notify_rollbar error "Backup FAIL on ${BPP_HOST_ID:-unknown}: step=unexpected-error exit=$rc" || true
    notify_sentry error "Backup FAIL on ${BPP_HOST_ID:-unknown}: step=unexpected-error exit=$rc" \
        "backup-cycle,fail,${BPP_HOST_ID:-unknown},unexpected-error" || true
    notify_healthchecks /fail "step=unexpected-error exit=$rc" || true
    exit "$rc"
}
trap on_exit EXIT

# Smierc `tee` z przekierowania logu dawalaby SIGPIPE, rc=141, BEZ trapa EXIT
# i bez notyfikacji. Zignorowanie sygnalu zamienia to w zwykly blad zapisu,
# ktory `set -e` skieruje do on_exit.
trap '' PIPE

if [ -n "$BACKUP_ENABLED_WARN" ]; then log "$BACKUP_ENABLED_WARN"; fi

# Start cyklu: Healthchecks mierzy czas trwania i alarmuje, gdy po /start nie
# przyjdzie sukces ani /fail (cykl zawieszony albo zabity w polowie).
notify_healthchecks /start "" || true

# --- 1. pg_dump bazy - WEWNATRZ dbservera (docker exec), nie lokalnie ---
#
# Ten orkiestrator (docker:cli) nie ma pg_dump. Haslo tez celowo NIE
# przechodzi przez `-e`/`docker exec -e`: lokalny dbserver ma wylacznie
# POSTGRES_PASSWORD (PGPASSWORD to sentinel wylacznie w trybie external),
# wiec czytamy je WEWNATRZ kontenera z DJANGO_BPP_DB_PASSWORD. `$DB_DIR`
# rozwiazuje sie w obu kontenerach do tego samego bind-mountu hosta
# (${DJANGO_BPP_HOST_BACKUP_DIR}:/backup w obu compose plikach).
log "pg_dump $DJANGO_BPP_DB_NAME from $DJANGO_BPP_DB_HOST:$DJANGO_BPP_DB_PORT..."
DB_CID="$(bpp_container dbserver)" || fail "dbserver-container-missing" 1
if ! docker exec "$DB_CID" sh -c '
        PGPASSWORD="$DJANGO_BPP_DB_PASSWORD" exec pg_dump -Fd -j "$1" \
            -h "$DJANGO_BPP_DB_HOST" -p "$DJANGO_BPP_DB_PORT" \
            -U "$DJANGO_BPP_DB_USER" "$DJANGO_BPP_DB_NAME" -f "$2"
    ' _ "$PARALLEL_JOBS" "$DB_DIR"; then
    fail "pg_dump" 1
fi
log "tar db dump..."
tar czf "$DB_TAR" -C "$BACKUP_DIR" "db-backup-${TIMESTAMP}" || fail "db-tar" 1
rm -rf "$DB_DIR"
DB_SIZE=$(stat -c%s "$DB_TAR" 2>/dev/null || stat -f%z "$DB_TAR" 2>/dev/null || echo 0)
log "db-backup ok: $DB_TAR ($(fmt_size "$DB_SIZE"))"

# --- 2. tar media volume ---
log "tar media from $MEDIA_DIR..."
if ! tar czf "$MEDIA_TAR" -C "$MEDIA_DIR" .; then
    fail "media-tar" 2
fi
MEDIA_SIZE=$(stat -c%s "$MEDIA_TAR" 2>/dev/null || stat -f%z "$MEDIA_TAR" 2>/dev/null || echo 0)
log "media-backup ok: $MEDIA_TAR ($(fmt_size "$MEDIA_SIZE"))"

# --- 2b. tar katalogu konfiguracyjnego (.env, rclone.conf, ssl, ...) ---
#
# Osobny plik config-backup-<TS>.tar.gz obok dumpu (nie wewnatrz niego), ten
# sam timestamp, ta sama rotacja (krok 3) i ta sama wysylka (krok 4 - `copy`
# calego $BACKUP_DIR). Logika w scripts/config-backup.sh (wspolna z
# `make config-backup`). Archiwum zawiera klucz szyfrowania sekretow
# (DJANGO_BPP_FIELD_ENCRYPTION_KEY) - plik 0600.
#
# Blad tego kroku NIE wywraca cyklu (patrz naglowek): ostrzezenie + adnotacja.
log "tar config from $CONFIG_SRC_DIR..."
if CONFIG_OUT="$(BPP_CONFIG_SRC_DIR="$CONFIG_SRC_DIR" BPP_BACKUP_DIR="$BACKUP_DIR" \
        sh "$SCRIPT_DIR/config-backup.sh" "$TIMESTAMP")"; then
    CONFIG_SIZE=$(stat -c%s "$CONFIG_OUT" 2>/dev/null || stat -f%z "$CONFIG_OUT" 2>/dev/null || echo 0)
    CONFIG_MSG="$(fmt_size "$CONFIG_SIZE")"
    log "config-backup ok: $CONFIG_OUT ($CONFIG_MSG)"
else
    config_rc=$?
    if [ "$config_rc" = 4 ]; then
        CONFIG_MSG="BRAK-MOUNTU(make up)"
        log "UWAGA: brak $CONFIG_SRC_DIR/.env - konfiguracja NIE zostala zarchiwizowana; wykonaj make up"
    else
        CONFIG_MSG="BLAD(exit=$config_rc)"
        log "UWAGA: backup konfiguracji nieudany (exit=$config_rc) - kontynuuje cykl"
    fi
fi

# --- 2b'. Zrzut bazy statystyk odwiedzin (Umami) ---
#
# Zwykly SQL + gzip (umami-backup-<TS>.sql.gz), pg_dump WEWNATRZ umami-db - jak
# krok 1. Polaczenie po lokalnym sockecie, bez hasla. Blad to adnotacja, nie
# `fail`: statystyki nie moga zabrac backupu BPP.
umami_backup() {
    case "$(config_var_raw DJANGO_BPP_UMAMI_ENABLED | tr '[:upper:]' '[:lower:]')" in
        0|nie|false|no|off) return 0 ;;
    esac
    local cid plik
    cid="$(bpp_container umami-db)" || {
        UMAMI_MSG="BRAK-KONTENERA"
        log "UWAGA: umami-db nie dziala - statystyki odwiedzin bez backupu"
        return 0
    }
    plik="$BACKUP_DIR/umami-backup-${TIMESTAMP}.sql.gz"
    # Najpierw nazwa tymczasowa: urwany zrzut nie moze udawac dobrej kopii.
    if ( umask 077
         docker exec "$cid" pg_dump -U umami --clean --if-exists umami | gzip > "$plik.tmp" ) \
            && mv "$plik.tmp" "$plik"; then
        UMAMI_MSG="$(fmt_size "$(stat -c%s "$plik" 2>/dev/null || stat -f%z "$plik" 2>/dev/null || echo 0)")"
        log "umami-backup ok: $plik ($UMAMI_MSG)"
    else
        rm -f "$plik.tmp" || true
        UMAMI_MSG="BLAD"
        log "UWAGA: backup statystyk odwiedzin nieudany - kontynuuje cykl"
    fi
    return 0
}
umami_backup

# --- 3. Lokalna rotacja - zachowaj N najnowszych kopii kazdego typu ---
#
# Stoi PRZED archiwum obrazow (2c), choc numer ma pozniejszy: rezerwa dysku
# w images-archive.sh mierzy wolne miejsce, a przed rotacja na dysku lezy
# o jeden komplet db/media/config za duzo (dzisiejszy + KEEP_LAST starych).
# Na hostach z ciasnym dyskiem to wlasnie ten komplet przewazal o
# `obrazy=ZA-MALO-MIEJSCA`. Bezpieczne: tu dochodzimy WYLACZNIE po udanym
# pg_dump i tar mediow (kazdy ich blad konczy cykl w fail()), a dzisiejsza
# kopia jest najnowsza, wiec rotacja nigdy nie kasuje jedynej swiezej kopii.
# Nie przenos rotacji przed krok 1/2 - wtedy nieudany backup kasowalby
# najstarsza dobra kopie bez nastepczyni.
prune_type() {
    local prefix="$1" ext="${2:-tar.gz}"
    # Nazwy plikow maja format ${prefix}-YYYYMMDD-HHMMSS.tar.gz, wiec
    # sort leksykograficzny = sort chronologiczny. find+sort zamiast ls -1t
    # bo shellcheck (SC2012) preferuje find, a busybox find w alpine nie
    # ma -printf.
    find "$BACKUP_DIR" -maxdepth 1 -type f -name "${prefix}-*.${ext}" 2>/dev/null \
        | sort -r \
        | tail -n +$((KEEP_LAST + 1)) \
        | while IFS= read -r f; do
            [ -n "$f" ] || continue
            log "prune: removing $f"
            # Nieudane prune to ostrzezenie, nie powod by przerwac backup
            # przed wysylka na zdalny.
            rm -f "$f" || log "WARN: nie udalo sie usunac $f"
        done
}
log "local rotation: keep last $KEEP_LAST per type"
prune_type db-backup
prune_type media-backup
prune_type config-backup
prune_type umami-backup sql.gz

# --- 2c. Archiwum obrazow Dockera + git bundle repo (praca bez Huba/GitHuba) ---
#
# Logika w scripts/images-archive.sh (wspolna z `make images-save`). Nowy
# zestaw (~0,7-1,5 GB) powstaje TYLKO, gdy zmienily sie obrazy dzialajacych
# kontenerow - w zwykla noc to porownanie manifestu i nic wiecej. Zestawy
# leza w $BACKUP_DIR/obrazy/<TS>/ i jada na zdalny do WLASNEGO katalogu
# REMOTE:obrazy/ (krok 4b), nie do miesiecznego - uzasadnienie przy kroku 4b.
#
# BPP_IMAGES_ARCHIVE_SCRIPT: wylacznie dla test-rclone.sh (atrapa exit 8).
#
# Jak krok 2b: blad NIE wywraca cyklu, tylko adnotacja `obrazy=...`. Brak
# mountu /repo (kontener sprzed `make up`) = krok pominiety z adnotacja - bez
# tego pierwszy zestaw powstalby bez bundla i nie zostal odtworzony az do
# nastepnej zmiany obrazow.
# Domyslnie wlaczone; przed zapelnieniem dysku chroni rezerwa w
# images-archive.sh (exit 8 = REZERWA), nie wylacznik.
case "$(config_var_raw DJANGO_BPP_BACKUP_IMAGES_ENABLED | tr '[:upper:]' '[:lower:]')" in
    0|nie|false|no|off) IMAGES_MSG="wylaczone" ;;
    *) IMAGES_ON=1 ;;
esac
IMAGES_KEEP="$(config_var_raw DJANGO_BPP_BACKUP_IMAGES_KEEP_LAST)"
case "$IMAGES_KEEP" in ''|*[!0-9]*|0) IMAGES_KEEP=2 ;; esac
if [ "$IMAGES_ON" = 1 ]; then
    if [ ! -d "$REPO_SRC_DIR" ]; then
        IMAGES_MSG="BRAK-MOUNTU(make up)"
        log "UWAGA: brak $REPO_SRC_DIR - archiwum obrazow pominiete; wykonaj make up"
    else
        log "archiwum obrazow (krok 2c)..."
        if IMAGES_OUT="$(BPP_BACKUP_DIR="$BACKUP_DIR" BPP_REPO_DIR="$REPO_SRC_DIR" \
                DJANGO_BPP_BACKUP_IMAGES_KEEP_LAST="$IMAGES_KEEP" \
                DJANGO_BPP_BACKUP_IMAGES_MONITORING="$(config_var_raw DJANGO_BPP_BACKUP_IMAGES_MONITORING)" \
                DJANGO_BPP_BACKUP_IMAGES_MIN_FREE_GB="$(config_var_raw DJANGO_BPP_BACKUP_IMAGES_MIN_FREE_GB)" \
                DJANGO_BPP_BACKUP_IMAGES_MAX_USED_PCT="$(config_var_raw DJANGO_BPP_BACKUP_IMAGES_MAX_USED_PCT)" \
                sh "${BPP_IMAGES_ARCHIVE_SCRIPT:-$SCRIPT_DIR/images-archive.sh}" save | tail -n 1)"; then
            case "$IMAGES_OUT" in
                NOWE*) IMAGES_MSG="nowe($(fmt_size "${IMAGES_OUT##* }"))" ;;
                BEZ-ZMIAN*) IMAGES_MSG="bez-zmian" ;;
                *) IMAGES_MSG="?" ;;
            esac
            log "obrazy: $IMAGES_OUT"
        else
            images_rc=$?
            case "$images_rc" in
                6) IMAGES_MSG="BRAK-MIEJSCA" ;;
                8) r="${IMAGES_OUT#REZERWA }"
                   IMAGES_MSG="ZA-MALO-MIEJSCA($(printf '%s' "$r" | sed 's/=/ /g; s/ zajete/, zajete/'))"
                   log "obrazy: pominiete - rezerwa dysku ($r); ruszy samo, gdy przybedzie miejsca" ;;
                *) IMAGES_MSG="BLAD(exit=$images_rc)" ;;
            esac
            log "UWAGA: archiwum obrazow nieudane (exit=$images_rc) - kontynuuje cykl"
        fi
    fi
fi

# --- 4. rclone copy do katalogu MIESIECZNEGO ---
#
# CRITICAL: `copy`, nigdy `sync`. Pelne uzasadnienie w scripts/lib-rclone.sh;
# w skrocie: cel jest teraz STALY przez caly miesiac, wiec `sync` skasowalby
# z niego wszystko poza biezacym oknem 7 lokalnych kopii - zjadlby archiwum
# i zaraportowal sukces. Broni tego asercja mutacyjna w scripts/test-rclone.sh.
#
# Wysylamy caly $BACKUP_DIR, nie tylko dwa dzisiejsze pliki: `copy` i tak
# pominie to, co juz jest na zdalnym (nazwy niosa timestamp), a przy okazji
# dzien, w ktorym rclone padl, uzupelnia sie sam nastepnej nocy.
log "rclone copy $BACKUP_DIR/ -> $REMOTE_DIR"
if [ ! -f "$RCLONE_CONFIG" ]; then
    fail "rclone-config-missing" 3
fi
# `--exclude /obrazy/**`: zestawy obrazow maja wlasny katalog zdalny (4b).
if ! rclone copy "$BACKUP_DIR/" "$REMOTE_DIR" --config "$RCLONE_CONFIG" \
        --exclude "/obrazy/**"; then
    fail "rclone-copy" 3
fi
log "rclone copy ok"

# --- 4b. Zestawy obrazow -> REMOTE:obrazy/ (osobny katalog, NIE miesieczny) ---
#
# Dlaczego nie katalog miesieczny: (1) `copy` co miesiac wysylalby te same
# lokalne zestawy do NOWEGO katalogu miesiaca - 1,5-3 GB duplikatow miesiecznie,
# 12x przy domyslnej retencji; (2) retencja miesieczna kasowalaby jedyny zestaw,
# jesli obrazy nie zmienialy sie dluzej niz DJANGO_BPP_RCLONE_KEEP_MONTHS.
# Nazwa `obrazy` nie pasuje do ^YYYY-MM$, wiec retencja z kroku 5 jej nie widzi.
#
# Tu tez wylacznie `copy` (nigdy `sync`): pusty lokalny katalog (nowy serwer
# po awarii, zanim powstal pierwszy zestaw) skasowalby ze zdalnego jedyne
# archiwum potrzebne do odtworzenia. Zdalna rotacja nizej: N najnowszych,
# maksymalnie jeden zestaw na cykl, tylko po udanej wysylce.
# Blad tego kroku to adnotacja, nie `fail`.
upload_images() {
    local base dest sets nadmiar najstarszy
    [ "$IMAGES_ON" = 1 ] || return 0
    [ -d "$BACKUP_DIR/obrazy" ] || return 0
    base="$(rclone_base "$REMOTE")"
    dest="${base}obrazy/"
    log "rclone copy $BACKUP_DIR/obrazy/ -> $dest"
    if ! rclone copy "$BACKUP_DIR/obrazy/" "$dest" --config "$RCLONE_CONFIG" \
            --exclude ".*/**" --exclude ".*"; then
        log "UWAGA: wysylka zestawow obrazow nieudana - sprobuje w kolejnym cyklu"
        IMAGES_MSG="$IMAGES_MSG,wysylka=BLAD"
        return 0
    fi
    if ! sets="$(rclone_list_image_sets "$dest" --config "$RCLONE_CONFIG")"; then
        log "UWAGA: nie moge wylistowac $dest - pomijam rotacje zdalna obrazow"
        return 0
    fi
    nadmiar="$(printf '%s\n' "$sets" | rclone_image_sets_to_purge "$IMAGES_KEEP")"
    [ -n "$nadmiar" ] || return 0
    najstarszy="$(printf '%s\n' "$nadmiar" | sed -n '1p')"
    [ -n "$najstarszy" ] || return 0
    log "rotacja zdalna obrazow: usuwam $dest$najstarszy (zostaje $IMAGES_KEEP)"
    if rclone purge "$dest$najstarszy" --config "$RCLONE_CONFIG"; then
        IMAGES_MSG="$IMAGES_MSG,usunieto-zdalnie=$najstarszy"
    else
        log "UWAGA: nie udalo sie usunac $dest$najstarszy - sprobuje w kolejnym cyklu"
    fi
    return 0
}
upload_images

# --- 5. Retencja zdalna (domyslnie WLACZONA: 12 miesiecy) ---
#
# Uwaga na kontrakt backwards-compat: to JEST zmiana zachowania dostarczana
# przez `git pull` - swiadoma decyzja wlasciciela repo. Stad ponizsze
# bezpieczniki, kazdy celowy:
#   * ruszamy WYLACZNIE katalogi pasujace dokladnie do YYYY-MM (filtr w
#     rclone_list_month_dirs), wiec cokolwiek innego w remote jest nietykalne;
#   * biezacy miesiac nie zostanie usuniety NIGDY;
#   * maksymalnie JEDEN katalog miesieczny na cykl - patrz nizej;
#   * kazdy blad tego kroku to ostrzezenie, nie `fail`.
prune_remote_months() {
    if ! rclone_keep_months_valid "$KEEP_MONTHS"; then
        log "retencja zdalna: off (DJANGO_BPP_RCLONE_KEEP_MONTHS='$KEEP_MONTHS')"
        return 0
    fi
    log "retencja zdalna: keep_months=$KEEP_MONTHS, biezacy $CURRENT_YM"

    local base months to_purge oldest
    base="$(rclone_base "$REMOTE")"
    if ! months="$(rclone_list_month_dirs "$base" --config "$RCLONE_CONFIG")"; then
        log "UWAGA: nie moge wylistowac $base - pomijam retencje w tym cyklu"
        RETENCJA_MSG="blad listowania"
        return 0
    fi
    if [ -z "$months" ]; then
        log "retencja zdalna: brak katalogow YYYY-MM - nic do zrobienia"
        RETENCJA_MSG="brak katalogow"
        return 0
    fi

    to_purge="$(printf '%s\n' "$months" | rclone_months_to_purge "$CURRENT_YM" "$KEEP_MONTHS")"
    if [ -z "$to_purge" ]; then
        log "retencja zdalna: nic starszego niz $KEEP_MONTHS mies. - nic do usuniecia"
        RETENCJA_MSG="nic do usuniecia"
        return 0
    fi

    # Bezpiecznik: JEDEN katalog na cykl, najstarszy. W normalnej pracy i tak
    # co miesiac wypada dokladnie jeden, wiec roznicy nie widac - ale
    # instalacja z wieloletnia historia nie traci kilkudziesieciu miesiecy
    # jednej nocy, tylko po jednym na dobe, kazdy z osobnym wpisem w logu i w
    # komunikacie Rollbara. To daje doba na reakcje zamiast pojedynczego
    # nieodwracalnego zdarzenia.
    #
    # NIE uzywac tu `| head -1`: pod `set -o pipefail` producent dostaje
    # SIGPIPE, pipeline zwraca blad, trap EXIT wywraca caly backup. Ta sama
    # pulapka co z `grep -q` w probce wsparcia (patrz CLAUDE.md).
    # `sed -n 1p`, a nie `head -1`: head zamyka wejscie po pierwszej linii, producent
    # dostaje SIGPIPE i pod pipefail wywraca caly backup.
    oldest="$(printf '%s\n' "$to_purge" | sed -n '1p')"
    # Nieosiagalne przy obecnych filtrach, ale promien razenia to CALY zdalny:
    # `rclone purge backup_enc:` skasowaloby wszystkie backupy. Jedna linia za
    # odciecie tej mozliwosci na zawsze jest tania.
    if [ -z "$oldest" ]; then
        log "UWAGA: pusta nazwa katalogu do usuniecia - pomijam retencje"
        RETENCJA_MSG="pusta nazwa katalogu"
        return 0
    fi
    local pozostale
    pozostale="$(printf '%s\n' "$to_purge" | grep -c . || true)"

    log "retencja zdalna: usuwam $base$oldest (do usuniecia lacznie: $pozostale, po jednym na cykl)"
    if rclone purge "$base$oldest" --config "$RCLONE_CONFIG"; then
        log "retencja zdalna: usunieto $oldest"
        RETENCJA_MSG="usunieto $oldest (zostalo do usuniecia: $((pozostale - 1)))"
    else
        log "UWAGA: nie udalo sie usunac $base$oldest - zostaje, sprobuje w kolejnym cyklu"
        RETENCJA_MSG="BLAD usuwania $oldest"
    fi
    return 0
}
prune_remote_months

# --- 6. Sukces - notify ---
# uwagi_cyklu - adnotacje, przy ktorych cykl skonczyl sie sukcesem, ale cos
# wymaga uwagi operatora. Pusta = czysty sukces. Lista jawna: nowa adnotacja
# problemu w kroku 2b/2c/4b/5 musi tu trafic, inaczej zniknie z GlitchTipa.
uwagi_cyklu() {
    _u=""
    case "$CONFIG_MSG" in BRAK-*|BLAD*) _u="$_u config=$CONFIG_MSG" ;; esac
    case "$UMAMI_MSG" in BRAK-*|BLAD*) _u="$_u statystyki=$UMAMI_MSG" ;; esac
    case "$IMAGES_MSG" in
        *BRAK-*|*BLAD*|*ZA-MALO-MIEJSCA*|'?'*) _u="$_u obrazy=$IMAGES_MSG" ;;
    esac
    case "$RETENCJA_MSG" in
        *BLAD*|blad*|pusta*) _u="$_u retencja_zdalna=$RETENCJA_MSG" ;;
    esac
    printf '%s' "${_u# }"
}
END_TS=$(date +%s)
DURATION=$(( END_TS - START_TS ))
MSG="Backup OK on ${BPP_HOST_ID:-unknown}: db=$(fmt_size "$DB_SIZE") media=$(fmt_size "$MEDIA_SIZE") config=$CONFIG_MSG statystyki=$UMAMI_MSG obrazy=$IMAGES_MSG remote=$REMOTE_DIR duration=${DURATION}s keep_last=$KEEP_LAST retencja_zdalna=$RETENCJA_MSG"
log "$MSG"
notify_rollbar info "$MSG"
# GlitchTip to tracker PROBLEMOW: kazde zdarzenie to zgloszenie do obejrzenia.
# Czysty sukces tam nie idzie - "backup przeszedl" potwierdza heartbeat
# Healthchecks (alarmuje tez, gdy cykl w ogole nie ruszyl) i Rollbar. Idzie
# natomiast udany cykl Z UWAGAMI (`obrazy=ZA-MALO-MIEJSCA`, `config=BLAD`...)
# - jako warning ze stalym fingerprintem, czyli jedno zgloszenie na host,
# a nie nowe co noc. Bledy (fail/on_exit) ida zawsze, jako error.
UWAGI="$(uwagi_cyklu)"
if [ -n "$UWAGI" ]; then
    notify_sentry warning "$MSG" "backup-cycle,uwagi,${BPP_HOST_ID:-unknown}" || true
elif [ -n "${SENTRY_DSN:-}" ]; then
    log "sentry: sukces bez uwag - bez zgloszenia (sukces potwierdza Healthchecks)"
fi
notify_healthchecks "" "$MSG" || true

BPP_INTENDED_EXIT=1
exit 0
