#!/usr/bin/env bash
# ============================================================================
# db-budget.sh — budzet polaczen z PostgreSQL: baza -> pula -> nginx
# ============================================================================
#   make db-budget            -> wypisuje caly lancuch (read-only)
#   (make up / refresh / up-quick przez ensure-config-files)
#   bash scripts/db-budget.sh --zapisz
#                             -> wpisuje BPP_BUDGET_* do $BPP_CONFIGS_DIR/.env
#
# PO CO: limit nginksa (60 zadan naraz) byl niezalezny od tego, ile polaczen
# z baza appserver faktycznie ma. Zadanie ponad pule czeka na wolne polaczenie
# DJANGO_BPP_DB_POOL_TIMEOUT (10 s) i dostaje 500 (PoolTimeout) zamiast
# szybkiego 429 — incydent na instalacji produkcyjnej 13.12.2026: nginx
# wpuszczal 60 naraz, pula miala 20 (2 x 10), kilkadziesiat bledow PoolTimeout.
# Budzet liczy wszystkie ogniwa z jednego zrodla:
#
#   max_connections = odpowiedz bazy (SHOW max_connections); gdy baza milczy
#                     (pierwszy start, awaria): autotune(RAM bazy)
#                     (dbserver/autotune.sh); baza w Dockerze z ustawieniami
#                     POSTGRESQL_CONF_* (.env, postgresql/autotune.env): to, co
#                     z nich zlozy dbserver/conf-z-env.sh, a bez max_connections
#                     wsrod nich — domyslne PostgreSQL (100)
#   rezerwa         = max(40, 20 + 3/4 x rdzenie)   (Celery, denorm, beat,
#                     authserver, monitoring, superuser — lacza sie bez puli)
#   dla appservera  = max(10, max_connections - rezerwa)
#   pula appservera = WEB_CONCURRENCY|2 x DJANGO_BPP_DB_POOL_MAX_SIZE|15
#                     (domyslne z docker-compose.application.yml)
#                     (pula w procesie, domyslnie wlaczona: BPP_APPSERVER_DB_POOL)
#   nginx naraz     = min(BPP_NGINX_GLOBAL_CONN|60, dla appservera, pula appservera)
#   kolejka appservera (na proces) = max(25, 2 x DJANGO_BPP_DB_POOL_MAX_SIZE + 10)
#                     (GUNICORN_LIMIT_CONCURRENCY; ponad to 503 od reki)
#
# Bez puli (BPP_APPSERVER_DB_POOL=0) kazde zadanie otwiera wlasne polaczenie,
# wiec sufitem jest samo "dla appservera", a kolejki nie ruszamy (80 z obrazu).
#
# KOLEJKA: appserver liczy polaczenia razem z WebSocketami i zadaniami, ktorych
# klient juz nie czeka (nginx oddal ich miejsce nastepnym). Stale 80 na proces
# przy puli 6 dalo po restarcie kilkuminutowy zator i PoolTimeout.
#
# PYTANIE BAZY idzie przez `docker compose exec dbserver` (tryb external: przez
# wartownika), haslo czyta psql W KONTENERZE. Limit czasu: 4 s na polaczenie,
# 8 s na calosc w kontenerze, 15 s na hoscie. Kazdy blad = wyliczenie z RAM-u.
# Baza w Dockerze: gdy odpowiada dokladnie tym, z czym wystartowala
# (/postgresql_optimized.conf), a z .env wychodzi juz co innego, to zmieniono
# RAM/strojenie i ten sam `make up` odtworzy kontener — liczy sie NOWA wartosc.
# Roznica do 2 to zaokraglenie RAM-u do MB w tym skrypcie (1 GB: 94 tu, 95
# w kontenerze), nie zmiana strojenia.
#
# RAM bazy (zapas): tryb lokalny — DBSERVER_MEM_LIMIT x POSTGRESQL_RAM_PERCENT (jak
# autotune w kontenerze; POSTGRESQL_RAM_THIS_MUCH_GB wygrywa), tryb external —
# BPP_DB_RAM (opcjonalna).
#
# Budzet tylko OBNIZA domyslne — nigdy nie podnosi limitu nginx. Jawne
# BPP_NGINX_GLOBAL_CONN w .env WYGRYWA (budzet tylko ostrzega, gdy je
# przekracza). Rozmiaru puli appservera budzet nie zmienia — ostrzega, gdy nie
# miesci sie w max_connections.
#
# BPP_BUDGET_POOL (pula pgbouncera) to pozostalosc po pgbouncerze: --zapisz
# usuwa ja z .env.
#
# --zapisz jest fail-open: zaden blad nie zatrzymuje `make up` (exit 0).
#
# Hooki testowe: BPP_BUDGET_NPROC (rdzenie), BPP_REPO_ENV (repo-lokalny .env).
# ============================================================================
set -uo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
AUTOTUNE="$REPO_DIR/dbserver/autotune.sh"
ENV_FILE="${BPP_CONFIGS_DIR:-}/.env"
REPO_ENV="${BPP_REPO_ENV:-$REPO_DIR/.env}"

TRYB="pokaz"
[ "${1:-}" = "--zapisz" ] && TRYB="zapisz"

DOMYSLNY_NGINX_CONN=60    # defaults/webserver/25-render-bpp-limits.sh
DOMYSLNE_MAXC=100         # initdb wpisuje tyle do postgresql.conf (zmierzone: PG 16, 18)

koniec_bledem() {
    if [ "$TRYB" = "zapisz" ]; then
        echo "  budzet polaczen: pominiety ($1)" >&2
        exit 0
    fi
    echo "BLAD: $1" >&2
    exit 1
}

if [ -z "${BPP_CONFIGS_DIR:-}" ] || [ ! -f "$ENV_FILE" ]; then
    koniec_bledem "brak $ENV_FILE (BPP_CONFIGS_DIR)"
fi

# get VAR [PLIK] — ostatnia wartosc z .env, bez \r i bialych znakow z brzegow
get() {
    grep -E "^$1=" "${2:-$ENV_FILE}" 2>/dev/null | tail -1 | cut -d= -f2- \
        | tr -d '\r' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' || true
}

# liczba nieujemna albo pusto (jak liczba_lub_domyslna w kontenerach)
liczba() {
    case "$1" in ''|*[!0-9]*) return 0 ;; esac
    echo $((10#$1))
}

# Docker-owy zapis pamieci (2g, 1536m, 512M, 4GB; gola liczba = bajty) -> MB
mem_to_mb() {
    printf '%s' "$1" | LC_ALL=C awk '
        match(tolower($0), /^[0-9]+(\.[0-9]+)?(b|k|kb|m|mb|g|gb)?$/) {
            v = $0 + 0; u = tolower($0); sub(/^[0-9.]+/, "", u)
            if (u == "" || u == "b") v = v / 1048576
            else if (u ~ /^k/) v = v / 1024
            else if (u ~ /^g/) v = v * 1024
            printf "%d", v; ok = 1
        }
        END { exit ok ? 0 : 1 }'
}

# BPP_DB_RAM jak w make db-autotune-external: 16G, 16 (= GB), 512M
ram_to_mb() {
    local v
    v="$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')"; v="${v%B}"
    case "$v" in
        *[!0-9GMT]*|'') return 1 ;;
    esac
    local num="${v%[GMT]}" unit="${v##*[0-9]}"
    case "$num" in ''|*[!0-9]*) return 1 ;; esac
    num=$((10#$num))
    case "$unit" in
        ''|G) echo $((num * 1024)) ;;
        M)    echo "$num" ;;
        T)    echo $((num * 1024 * 1024)) ;;
        *)    return 1 ;;
    esac
}

# max_connections z autotune'a dla RAM (MB) — te same wzory co baza w Dockerze
maxc_z_ram() {
    POSTGRESQL_RAM_THIS_MUCH_GB="$1" POSTGRESQL_NPROC=1 POSTGRESQL_UNSAFE_BUT_FAST='' \
        sh "$AUTOTUNE" 2>/dev/null | sed -n 's/^max_connections = //p'
}

# Ustawienia, z ktorymi wystartuje baza w Dockerze: ten sam conf-z-env.sh co
# w kontenerze (pusta wartosc w .env kasuje parametr z autotune.env). Kod != 0 =
# zadne zrodlo nic nie ustawia i kontener liczy autotune z RAM-u.
# Wartosci z .env jak w env_file Compose: bez cudzyslowow i komentarza " #...".
# Nazwy z kropka pomijamy, bo gubi je takze `sh` (dash) w kontenerze.
conf_bazy() {
    local l v zm=()
    while IFS= read -r l; do
        v="${l#*=}"
        v="${v#"${v%%[![:space:]]*}"}"
        case "$v" in
            \"*) v="${v#?}"; v="${v%%\"*}" ;;
            \'*) v="${v#?}"; v="${v%%\'*}" ;;
            *)   v="$(sed 's/^#.*//; s/[[:space:]][[:space:]]*#.*//; s/[[:space:]]*$//' <<<"$v")" ;;
        esac
        zm+=("${l%%=*}=$v")
    done < <(tr -d '\r' < "$ENV_FILE" | grep -E '^POSTGRESQL_CONF_[A-Za-z0-9_]+=')
    env -i PATH="$PATH" CONF_PLIK="$BPP_CONFIGS_DIR/postgresql/autotune.env" \
        ${zm[@]+"${zm[@]}"} sh "$REPO_DIR/dbserver/conf-z-env.sh" 2>/dev/null
}

# --- RAM bazy ------------------------------------------------------------------
EXTERNAL=0
[ "$(get BPP_DATABASE_COMPOSE "$REPO_ENV")" = "docker-compose.database.external.yml" ] && EXTERNAL=1

RAM_MB=""
RAM_ZRODLO=""
if [ "$EXTERNAL" -eq 1 ]; then
    _r="$(get BPP_DB_RAM)"
    if [ -n "$_r" ]; then
        if RAM_MB="$(ram_to_mb "$_r")"; then
            RAM_ZRODLO="BPP_DB_RAM=$_r"
        else
            RAM_MB=""
            echo "OSTRZEZENIE: BPP_DB_RAM='$_r' — podaj np. 16G albo 512M; budzet pominiety." >&2
        fi
    fi
else
    _force="$(liczba "$(get POSTGRESQL_RAM_THIS_MUCH_GB)")"
    if [ -n "$_force" ] && [ "$_force" -gt 0 ]; then
        RAM_MB="$_force"   # sic: autotune traktuje te wartosc jako MB
        RAM_ZRODLO="POSTGRESQL_RAM_THIS_MUCH_GB=$_force (MB)"
    else
        _lim="$(get DBSERVER_MEM_LIMIT)"; _lim="${_lim:-2g}"   # compose: ${DBSERVER_MEM_LIMIT:-2g}
        _pct="$(get POSTGRESQL_RAM_PERCENT)"; _pct="${_pct:-0.95}"
        if _lim_mb="$(mem_to_mb "$_lim")"; then
            RAM_MB="$(LC_ALL=C awk -v m="$_lim_mb" -v p="$_pct" 'BEGIN { printf "%d", m * p }')"
            RAM_ZRODLO="DBSERVER_MEM_LIMIT=$_lim x $_pct"
        fi
    fi
fi

MAXC=""
MAXC_ZRODLO="wyliczone z RAM-u bazy"
[ -n "$RAM_MB" ] && [ "$RAM_MB" -gt 0 ] && MAXC="$(maxc_z_ram "$RAM_MB")"
# Baza w Dockerze z ustawieniami POSTGRESQL_CONF_* (make db-autotune, .env):
# kontener nie liczy autotune'a, wiec bez max_connections wsrod nich zostaje
# wartosc domyslna PostgreSQL, a nie ta z RAM-u.
if [ "$EXTERNAL" -eq 0 ] && _conf="$(conf_bazy)"; then
    if ! grep -q '^max_connections = ' <<<"$_conf"; then
        MAXC=$DOMYSLNE_MAXC
        if grep -q '^POSTGRESQL_CONF_max_connections=' "$ENV_FILE"; then
            MAXC_ZRODLO="domyslne PostgreSQL: puste POSTGRESQL_CONF_max_connections w .env"
        else
            MAXC_ZRODLO="domyslne PostgreSQL: sa POSTGRESQL_CONF_*, ale bez max_connections"
        fi
    else
        _jawne="$(sed -n 's/^max_connections = //p' <<<"$_conf" | tr -d "'")"
        _jawne="$(liczba "$_jawne")"
        if [ -n "$_jawne" ] && [ "$_jawne" -gt 0 ]; then
            MAXC="$_jawne"
            MAXC_ZRODLO="z POSTGRESQL_CONF_max_connections"
        fi
    fi
fi

# --- max_connections wprost z bazy ---------------------------------------------
# Wypisuje dwie linie: "baza=<SHOW max_connections>" i "start=<wartosc, z ktora
# wystartowal dbserver>" (tylko baza w Dockerze; "domyslne" = konfiguracja startowa
# nie ustawia max_connections). Haslo zostaje w kontenerze: nie ma go ani w argv
# na hoscie, ani na wyjsciu.
# </dev/null: `make up` moze miec na stdin odpowiedzi operatora.
zapytaj_baze() {
    command -v docker >/dev/null 2>&1 || return 1
    local limit=()
    if command -v timeout >/dev/null 2>&1; then limit=(timeout -k 2 15)
    elif command -v gtimeout >/dev/null 2>&1; then limit=(gtimeout -k 2 15); fi   # macOS
    # shellcheck disable=SC2016  # zmienne rozwija sh W KONTENERZE
    (cd "$REPO_DIR" && ${limit[@]+"${limit[@]}"} docker compose exec -T dbserver sh -c '
        v="$(PGPASSWORD="$DJANGO_BPP_DB_PASSWORD" PGCONNECT_TIMEOUT=4 timeout 8 \
            psql -XAtq -w -h "$DJANGO_BPP_DB_HOST" -p "${DJANGO_BPP_DB_PORT:-5432}" \
                 -U "$DJANGO_BPP_DB_USER" -d "$DJANGO_BPP_DB_NAME" \
                 -c "SHOW max_connections")" || exit 1
        echo "baza=$v"
        [ -r /postgresql_optimized.conf ] || exit 0
        s="$(sed -n "s/^max_connections *= *[^0-9]*\([0-9][0-9]*\).*/\1/p" \
            /postgresql_optimized.conf | tail -1)"
        echo "start=${s:-domyslne}"
    ' </dev/null 2>/dev/null)
}
_odp="$(zapytaj_baze | tr -d '\r' || true)"
MAXC_BAZY="$(liczba "$(sed -n 's/^baza=//p' <<<"$_odp")")"
MAXC_STARTU="$(sed -n 's/^start=//p' <<<"$_odp")"
[ "$MAXC_STARTU" != "domyslne" ] || MAXC_STARTU=$DOMYSLNE_MAXC
MAXC_STARTU="$(liczba "$MAXC_STARTU")"
if [ -z "$MAXC_BAZY" ] || [ "$MAXC_BAZY" -eq 0 ]; then
    MAXC_ZRODLO="$MAXC_ZRODLO — baza nie odpowiedziala"
elif [ "$EXTERNAL" -eq 0 ] && [ -n "$MAXC" ] \
    && { [ $((MAXC - MAXC_BAZY)) -gt 2 ] || [ $((MAXC_BAZY - MAXC)) -gt 2 ]; } \
    && [ "$MAXC_BAZY" = "$MAXC_STARTU" ]; then
    MAXC_ZRODLO="$MAXC_ZRODLO; dzialajaca baza ma jeszcze $MAXC_BAZY, zmiana wejdzie przy make up"
else
    MAXC="$MAXC_BAZY"
    MAXC_ZRODLO="odczytane z bazy: SHOW max_connections"
fi

# --- rezerwa, pula, nginx --------------------------------------------------------
RDZENIE="$(liczba "${BPP_BUDGET_NPROC:-}")"
[ -n "$RDZENIE" ] || RDZENIE="$(nproc 2>/dev/null || echo 4)"
REZERWA=$(( 20 + (3 * RDZENIE + 3) / 4 ))
[ "$REZERWA" -ge 40 ] || REZERWA=40

JAWNY_CONN="$(liczba "$(get BPP_NGINX_GLOBAL_CONN)")"

# Pula w procesie appservera (docker-compose.application.yml:
# DJANGO_BPP_DB_POOL=${BPP_APPSERVER_DB_POOL:-true}). Pusta/brak = wlaczona
# (jak `:-` w Compose); ustawiona — prawda jak env.bool w BPP:
# true/on/ok/y/yes/1, bez wzgledu na wielkosc liter, reszta = wylaczona.
PULA_APP_WL=1
_wl="$(get BPP_APPSERVER_DB_POOL | tr '[:upper:]' '[:lower:]')"
if [ -n "$_wl" ]; then
    case "$_wl" in
        true|on|ok|y|yes|1) PULA_APP_WL=1 ;;
        *) PULA_APP_WL=0 ;;
    esac
fi
APP_PROCESY="$(liczba "$(get WEB_CONCURRENCY)")"
[ -n "$APP_PROCESY" ] && [ "$APP_PROCESY" -ge 1 ] || APP_PROCESY=2        # domyslne z docker-compose.application.yml
APP_MAX="$(liczba "$(get DJANGO_BPP_DB_POOL_MAX_SIZE)")"
[ -n "$APP_MAX" ] && [ "$APP_MAX" -ge 1 ] || APP_MAX=15                    # domyslne z docker-compose.application.yml
APP_TIMEOUT="$(liczba "$(get DJANGO_BPP_DB_POOL_TIMEOUT)")"; APP_TIMEOUT="${APP_TIMEOUT:-10}"
PULA_APP=""
[ "$PULA_APP_WL" -eq 1 ] && PULA_APP=$(( APP_PROCESY * APP_MAX ))

# Kolejka appservera (na proces) z rozmiaru puli; bez puli nie ruszamy.
KOLEJKA=""
if [ "$PULA_APP_WL" -eq 1 ]; then
    KOLEJKA=$(( 2 * APP_MAX + 10 )); [ "$KOLEJKA" -ge 25 ] || KOLEJKA=25
fi
JAWNA_KOLEJKA="$(get GUNICORN_LIMIT_CONCURRENCY)"

# Ile polaczen zostaje dla appservera po rezerwie dla uslug bez puli.
DLA_APP=""
if [ -n "$MAXC" ]; then
    DLA_APP=$(( MAXC - REZERWA )); [ "$DLA_APP" -ge 10 ] || DLA_APP=10
fi

BUDZET_CONN=""
if [ -n "$DLA_APP" ]; then
    BUDZET_CONN=$DOMYSLNY_NGINX_CONN
    [ "$DLA_APP" -lt "$BUDZET_CONN" ] && BUDZET_CONN=$DLA_APP
fi
# Pula appservera obniza nginx takze bez znanego max_connections (baza milczy,
# a RAM-u nie znamy) — jej rozmiar znamy z .env.
if [ -n "$PULA_APP" ]; then
    BUDZET_CONN="${BUDZET_CONN:-$DOMYSLNY_NGINX_CONN}"
    [ "$PULA_APP" -lt "$BUDZET_CONN" ] && BUDZET_CONN=$PULA_APP
fi

# Co faktycznie zadziala (kolejnosc jak w kontenerze: jawna > budzet > domyslna)
EF_CONN="${JAWNY_CONN:-${BUDZET_CONN:-$DOMYSLNY_NGINX_CONN}}"

OSTRZEZENIA=()
if [ -n "$PULA_APP" ] && [ "$EF_CONN" -gt 0 ] && [ "$EF_CONN" -gt "$PULA_APP" ]; then
    OSTRZEZENIA+=("nginx wpuszcza $EF_CONN zadan naraz, a pula w procesie appservera ma $PULA_APP polaczen (WEB_CONCURRENCY $APP_PROCESY x DJANGO_BPP_DB_POOL_MAX_SIZE $APP_MAX) — nadmiar czeka do $APP_TIMEOUT s (DJANGO_BPP_DB_POOL_TIMEOUT) i dostaje 500 (PoolTimeout) zamiast 429. Usun BPP_NGINX_GLOBAL_CONN z .env albo ustaw <= $PULA_APP.")
fi
if [ -n "$PULA_APP" ] && [ -n "$MAXC" ] && [ "$PULA_APP" -gt $(( MAXC - REZERWA )) ]; then
    OSTRZEZENIA+=("pula w procesie appservera ($PULA_APP polaczen) nie miesci sie w max_connections $MAXC minus rezerwa $REZERWA — przy pelnym obciazeniu baza odpowie 'too many clients'. Obniz WEB_CONCURRENCY albo DJANGO_BPP_DB_POOL_MAX_SIZE, albo podnies RAM bazy.")
fi
if [ -z "$PULA_APP" ] && [ -n "$DLA_APP" ] && [ "$EF_CONN" -gt 0 ] && [ "$EF_CONN" -gt "$DLA_APP" ]; then
    OSTRZEZENIA+=("nginx wpuszcza $EF_CONN zadan naraz, a dla appservera bez puli zostaje $DLA_APP polaczen (max_connections $MAXC minus rezerwa $REZERWA) — nadmiar dostanie od bazy 'too many clients' (500) zamiast 429. Usun BPP_NGINX_GLOBAL_CONN z .env albo ustaw <= $DLA_APP.")
fi

# --- --zapisz ------------------------------------------------------------------------
if [ "$TRYB" = "zapisz" ]; then
    # Zapis przez `cat >` (nie mv): zostaje tryb i wlasciciel .env.
    _ustaw() {  # VAR WARTOSC — pusta WARTOSC = usun linie
        local tmp="$ENV_FILE.budzet.$$"
        if [ -z "$2" ]; then
            grep -q "^$1=" "$ENV_FILE" || return 0
            awk -v k="$1" 'BEGIN { FS="=" } $1 != k { print }' "$ENV_FILE" > "$tmp" \
                && cat "$tmp" > "$ENV_FILE"; rm -f "$tmp"; ZMIENIONO=1; return 0
        fi
        [ "$(get "$1")" = "$2" ] && return 0
        if grep -q "^$1=" "$ENV_FILE"; then
            awk -v k="$1" -v v="$2" 'BEGIN { FS=OFS="=" } $1 == k { print k "=" v; next } { print }' \
                "$ENV_FILE" > "$tmp" && cat "$tmp" > "$ENV_FILE"; rm -f "$tmp"
        else
            if ! grep -q "^# === Budzet polaczen" "$ENV_FILE"; then
                {
                    echo ""
                    echo "# === Budzet polaczen (make up liczy sam — NIE EDYTUJ; make db-budget) ==="
                    echo "# Nadpisanie: BPP_NGINX_GLOBAL_CONN, GUNICORN_LIMIT_CONCURRENCY."
                } >> "$ENV_FILE"
            fi
            echo "$1=$2" >> "$ENV_FILE"
        fi
        ZMIENIONO=1
    }
    ZMIENIONO=0
    _ustaw BPP_BUDGET_POOL "" || true   # pozostalosc po pgbouncerze
    _ustaw BPP_BUDGET_NGINX_CONN "$BUDZET_CONN" || true
    _ustaw BPP_BUDGET_GUNICORN_LIMIT "$KOLEJKA" || true
    if [ "$ZMIENIONO" -eq 1 ]; then
        _app=""
        [ -n "$PULA_APP" ] && _app=", pula appservera $PULA_APP, kolejka $KOLEJKA na proces"
        if [ -n "$DLA_APP" ]; then
            echo "  budzet polaczen: max_connections $MAXC -> dla appservera $DLA_APP$_app, nginx $BUDZET_CONN naraz (make db-budget)"
        elif [ -n "$BUDZET_CONN" ]; then
            echo "  budzet polaczen: max_connections nieznane$_app -> nginx $BUDZET_CONN naraz (make db-budget)"
        else
            echo "  budzet polaczen: wylaczony (max_connections nieznane, pula appservera wylaczona) — domyslnie nginx $DOMYSLNY_NGINX_CONN"
        fi
    fi
    for o in "${OSTRZEZENIA[@]+"${OSTRZEZENIA[@]}"}"; do echo "  OSTRZEZENIE: $o" >&2; done
    exit 0
fi

# --- pokaz ------------------------------------------------------------------------------
if [ "$EXTERNAL" -eq 1 ]; then TRYB_BAZY="zewnetrzna"; else TRYB_BAZY="w Dockerze"; fi
echo "Budzet polaczen z PostgreSQL (baza $TRYB_BAZY)"
echo
[ -n "$RAM_ZRODLO" ] && printf '  %-26s %s\n' "RAM bazy" "$RAM_MB MB  ($RAM_ZRODLO)"
if [ -n "$MAXC" ]; then
    printf '  %-26s %s\n' "max_connections" "$MAXC  ($MAXC_ZRODLO)"
else
    printf '  %-26s %s\n' "max_connections" "nieznane  (baza nie odpowiedziala, RAM bazy nieznany)"
    if [ "$EXTERNAL" -eq 1 ]; then
        echo
        echo "  Sprawdz polaczenie z baza (make db-connection-stats). Zapas na czas, gdy"
        echo "  baza milczy: RAM jej serwera w $ENV_FILE, np. BPP_DB_RAM=16G."
        echo "  Do tego czasu limit nginksa liczy sie tylko z puli appservera."
        echo
    fi
fi
printf '  %-26s %s\n' "rezerwa (bez puli)" "$REZERWA  (Celery, denorm, beat, authserver, monitoring, superuser; $RDZENIE rdzeni)"
[ -n "$DLA_APP" ] && printf '  %-26s %s\n' "dla appservera" "$DLA_APP  (max_connections - rezerwa)"
_opis() {  # jawna budzet
    if [ -n "$1" ]; then echo "jawnie w .env"; elif [ -n "$2" ]; then echo "z budzetu"; else echo "domyslna"; fi
}
if [ -n "$PULA_APP" ]; then
    printf '  %-26s %s\n' "pula w procesie appservera" "$PULA_APP  (WEB_CONCURRENCY $APP_PROCESY x DJANGO_BPP_DB_POOL_MAX_SIZE $APP_MAX; ponad to czeka $APP_TIMEOUT s -> 500)"
else
    printf '  %-26s %s\n' "pula w procesie appservera" "wylaczona (BPP_APPSERVER_DB_POOL) — polaczenie na zadanie"
fi
case "$JAWNA_KOLEJKA" in
    '')
        if [ -n "$KOLEJKA" ]; then _k="$KOLEJKA na proces  (z budzetu: max(25, 2 x $APP_MAX + 10)) — ponad to 503"
        else _k="80 na proces  (domyslna obrazu BPP) — ponad to 503"; fi ;;
    *[!0-9]*) _k="80 na proces  (GUNICORN_LIMIT_CONCURRENCY='$JAWNA_KOLEJKA' to nie liczba)" ;;
    *) if [ "$(liczba "$JAWNA_KOLEJKA")" -eq 0 ]; then _k="bez limitu  (GUNICORN_LIMIT_CONCURRENCY=0)"
       else _k="$JAWNA_KOLEJKA na proces  (jawnie w .env) — ponad to 503"; fi ;;
esac
printf '  %-26s %s\n' "kolejka appservera" "$_k"
if [ "$EF_CONN" -eq 0 ]; then
    printf '  %-26s %s\n' "nginx: zadan naraz" "wylaczone (BPP_NGINX_GLOBAL_CONN=0)"
else
    printf '  %-26s %s\n' "nginx: zadan naraz" "$EF_CONN  ($(_opis "$JAWNY_CONN" "$BUDZET_CONN")) — ponad to 429"
fi
echo
echo "  Wartosci z budzetu wchodza przy make up (webserver i appserver sa odtwarzane)."
echo "  Stan na zywo: make db-connection-stats."
for o in "${OSTRZEZENIA[@]+"${OSTRZEZENIA[@]}"}"; do echo; echo "  OSTRZEZENIE: $o"; done
exit 0
