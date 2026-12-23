#!/usr/bin/env bash
#
# Testy scripts/lib-rclone.sh oraz kroku 4 (wysylka) i 5 (retencja zdalna)
# w scripts/backup-cycle.sh.
#
# Najwazniejsza asercja jest mutacyjna: `rclone copy` do katalogu MIESIECZNEGO
# musi zostac `copy`. Zamiana na `sync` (albo powrot podkatalogu dziennego
# /DD/) to cicha utrata archiwum — sync skasowalby z katalogu miesiaca
# wszystko poza biezacym oknem 7 lokalnych kopii, a backup-cycle zaraportowalby
# sukces. Zadna z tych asercji nie moze byc grepem po zrodle: testy uruchamiaja
# PRAWDZIWY backup-cycle.sh z atrapami w PATH i sprawdzaja, co naprawde
# zawolal.
#
# Bez sieci, Dockera i .env. Uruchomienie: `make test-rclone`
# lub `bash scripts/test-rclone.sh`

set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
LIB="$REPO_DIR/scripts/lib-rclone.sh"
CYCLE="$REPO_DIR/scripts/backup-cycle.sh"

TEST_ROOT="$(mktemp -d -t bpp-rclone-test-XXXXXX)"
# shellcheck disable=SC2317  # wywolywane przez trap
cleanup() { rm -rf "$TEST_ROOT"; }
trap cleanup EXIT

green() { printf "\033[32m%s\033[0m\n" "$*"; }
red()   { printf "\033[31m%s\033[0m\n" "$*"; }
PASS=0; FAIL=0
pass() { green "  PASS: $1"; PASS=$((PASS + 1)); }
fail() { red   "  FAIL: $1"; FAIL=$((FAIL + 1)); }

assert_eq() {
    local expected="$1" actual="$2" name="$3"
    if [ "$expected" = "$actual" ]; then pass "$name"; else
        fail "$name (oczekiwane '$expected', otrzymano '$actual')"; fi
}
assert_contains() {
    local hay="$1" needle="$2" name="$3"
    if printf '%s' "$hay" | grep -qF -- "$needle"; then pass "$name"; else
        fail "$name (brak '$needle' w: $hay)"; fi
}
assert_not_contains() {
    local hay="$1" needle="$2" name="$3"
    if printf '%s' "$hay" | grep -qF -- "$needle"; then
        fail "$name ('$needle' NIE powinno wystapic w: $hay)"; else pass "$name"; fi
}

# ==========================================================================
# 1. Funkcje czyste z lib-rclone.sh
# ==========================================================================
echo
echo "1. lib-rclone.sh — funkcje czyste"

if [ ! -f "$LIB" ]; then
    red "  BRAK $LIB"; exit 1
fi
# shellcheck source=/dev/null
. "$LIB"

assert_eq "backup_enc:"       "$(rclone_base 'backup_enc:')"       "rclone_base: goly remote zostaje bez zmian"
assert_eq "backup_enc:kat/"   "$(rclone_base 'backup_enc:kat')"    "rclone_base: remote z podkatalogiem dostaje /"
assert_eq "backup_enc:kat/"   "$(rclone_base 'backup_enc:kat/')"   "rclone_base: koncowy / nie dubluje sie"
assert_eq "/local/backup/"    "$(rclone_base '/local/backup')"     "rclone_base: sciezka lokalna"

assert_eq "backup_enc:2026-08/" "$(rclone_month_dir 'backup_enc:' '2026-08')" \
    "rclone_month_dir: katalog miesieczny, BEZ podkatalogu dziennego"
assert_not_contains "$(rclone_month_dir 'backup_enc:' '2026-08')" "/31" \
    "rclone_month_dir: nie doklada dnia"

# --- walidator KEEP_MONTHS ---
for good in 1 12 120; do
    if rclone_keep_months_valid "$good"; then pass "keep_months '$good' uznane za poprawne"
    else fail "keep_months '$good' powinno byc poprawne"; fi
done
# Wzorzec *[!0-9]* w walidatorze jest nosny wlasnie tutaj: bez niego
# `[ abc -gt 0 ]` tez zwroci blad, ale wypisze komunikat na stderr.
err_out="$(rclone_keep_months_valid abc 2>&1 >/dev/null || true)"
assert_eq "" "$err_out" "keep_months 'abc' odrzucone po cichu (czyste stderr)"

for bad in "" 0 -1 abc 12x 1.5 off; do
    if rclone_keep_months_valid "$bad"; then fail "keep_months '$bad' NIE powinno byc poprawne"
    else pass "keep_months '$bad' odrzucone (retencja off)"; fi
done

# --- matematyka retencji ---
MONTHS_IN='2025-06
2025-07
2025-08
2025-09
2026-08'
out="$(printf '%s\n' "$MONTHS_IN" | rclone_months_to_purge '2026-08' 12)"
assert_eq "2025-06
2025-07
2025-08" "$out" "months_to_purge: keep=12 zostawia 12 miesiecy liczac z biezacym"

out="$(printf '%s\n' "$MONTHS_IN" | rclone_months_to_purge '2026-08' 1)"
assert_contains "$out" "2025-09" "months_to_purge: keep=1 kasuje wszystko poza biezacym"
assert_not_contains "$out" "2026-08" "months_to_purge: keep=1 NIE kasuje biezacego miesiaca"

out="$(printf '%s\n' "$MONTHS_IN" | rclone_months_to_purge '2026-08' 999)"
assert_eq "" "$out" "months_to_purge: ogromny keep nie kasuje niczego"

# biezacy miesiac nie moze wyjsc NIGDY, nawet gdy jest najstarszy na liscie
out="$(printf '2026-08\n' | rclone_months_to_purge '2026-08' 1)"
assert_eq "" "$out" "months_to_purge: sam biezacy miesiac -> nic do kasowania"

# Guard "nigdy biezacy miesiac" jest przy keep>=1 redundantny wobec samej
# arytmetyki progu — nosny staje sie dopiero wtedy, gdy ktos ominie walidator
# i przepusci keep=0. Testujemy dokladnie ten przypadek, inaczej guard bylby
# martwym kodem, ktory mozna usunac bez zapalenia sie testu.
out="$(printf '2026-07\n2026-08\n' | rclone_months_to_purge '2026-08' 0)"
assert_eq "2026-07" "$out" "months_to_purge: keep=0 z pominietym walidatorem NADAL nie tyka biezacego"

# przelom roku
out="$(printf '2025-12\n2026-01\n' | rclone_months_to_purge '2026-01' 1)"
assert_eq "2025-12" "$out" "months_to_purge: poprawnie liczy przez przelom roku"

# ==========================================================================
# 2. Atrapy dla e2e backup-cycle.sh
# ==========================================================================
BIN="$TEST_ROOT/bin"
mkdir -p "$BIN"
RECORD="$TEST_ROOT/rclone-calls.log"

cat > "$BIN/rclone" <<'MOCK'
#!/usr/bin/env bash
{ printf '%s' "$*" | tr '\n' '~'; printf '\n'; } >> "$MOCK_RECORD"
sub="$1"
case "$sub" in
    lsf)
        if [ -n "${MOCK_LSF_DIRS:-}" ]; then printf '%s\n' "$MOCK_LSF_DIRS"; fi
        ;;
esac
case "${MOCK_FAIL_ON:-}" in
    "$sub") exit 7 ;;
esac
# MOCK_FAIL_COPY_DEST=<cel> -> pada tylko `copy` do tego celu (wysylka zestawow
# obrazow pada, a wysylka do katalogu miesiaca nie).
if [ "$sub" = copy ] && [ -n "${MOCK_FAIL_COPY_DEST:-}" ] && [ "${3:-}" = "$MOCK_FAIL_COPY_DEST" ]; then
    exit 7
fi
exit 0
MOCK

cat > "$BIN/pg_dump" <<'MOCK'
#!/usr/bin/env bash
# MOCK_FAIL_ON_STEP=pg_dump - do wymuszenia fail("pg_dump", 1) w sekcji 8
# (notyfikacja przy padlym appserverze). Domyslnie zawsze sukces.
if [ "${MOCK_FAIL_ON_STEP:-}" = "pg_dump" ]; then exit 1; fi
out=""
while [ $# -gt 0 ]; do
    case "$1" in -f) out="$2"; shift 2 ;; *) shift ;; esac
done
# Bez -f: zrzut bazy Umami na stdout (krok 2b').
[ -n "$out" ] || { printf 'zrzut-umami\n'; exit 0; }
mkdir -p "$out"; printf 'dump' > "$out/toc.dat"
exit 0
MOCK

cat > "$BIN/python" <<'MOCK'
#!/usr/bin/env bash
# notify_rollbar odpala ten program WEWNATRZ appservera (docker exec). Testy
# nie maja isc do prawdziwego Rollbara - potwierdzamy tylko, ze atrapa dockera
# faktycznie doszla do wywolania pythona, bez zadnego zadania sieciowego.
# notify_sentry podaje program na stdin (`python -`, scripts/sentry-store.py).
if [ "${1:-}" = "-" ]; then
    echo "python - <sentry-store>" >> "$MOCK_RECORD"
    echo "http=200"
    exit 0
fi
echo "python -c <rollbar-payload>" >> "$MOCK_RECORD"
echo "rollbar http=200"
exit 0
MOCK

cat > "$BIN/tar" <<'MOCK'
#!/usr/bin/env bash
out=""
prev=""
for a in "$@"; do
    case "$prev" in czf|-czf) out="$a"; break ;; esac
    prev="$a"
done
# Archiwum konfiguracji (krok 2b, scripts/config-backup.sh) idzie przez
# PRAWDZIWY tar: test sprawdza jego zawartosc (.env), wykluczenia i realny
# blad odczytu. Zrzut bazy i media zostaja atrapa (pg_dump i tak jest atrapa).
case "$(basename "${out:-x}")" in
    .config-backup-*)
        for t in /usr/bin/tar /bin/tar; do [ -x "$t" ] && exec "$t" "$@"; done
        exit 127 ;;
esac
# `tar tzf` (asercje w tescie) - tez prawdziwy.
case "${1:-}" in
    t*|-t*) for t in /usr/bin/tar /bin/tar; do [ -x "$t" ] && exec "$t" "$@"; done; exit 127 ;;
esac
[ -n "$out" ] && printf 'archiwum-atrapa' > "$out"
exit 0
MOCK

# wget: heartbeat Healthchecks.io (notify_healthchecks) idzie busyboxowym wget
# z orkiestratora. Atrapa zapisuje adres i tresc POST do MOCK_RECORD (bez sieci).
# MOCK_FAIL_ON=wget -> kazda proba pada (brak sieci / timeout).
cat > "$BIN/wget" <<'MOCK'
#!/usr/bin/env bash
url=""; body=""
while [ $# -gt 0 ]; do
    case "$1" in
        --post-data) body="$2"; shift 2 ;;
        -T|-O) shift 2 ;;
        -*) shift ;;
        *) url="$1"; shift ;;
    esac
done
{ printf 'wget %s body=' "$url"; printf '%s' "$body" | tr '\n' '~'; printf '\n'; } >> "$MOCK_RECORD"
[ "${MOCK_FAIL_ON:-}" = "wget" ] && exit 4
exit 0
MOCK

# sleep: retry pingu (3 proby co 2 s) nie moze wydluzac testow.
cat > "$BIN/sleep" <<'MOCK'
#!/usr/bin/env bash
exit 0
MOCK

# Nadpisujemy WYLACZNIE format "+%Y-%m" — reszta idzie do prawdziwego date,
# zeby timestampy i pomiar czasu w backup-cycle dzialaly normalnie.
cat > "$BIN/date" <<'MOCK'
#!/usr/bin/env bash
if [ "$*" = "+%Y-%m" ] && [ -n "${MOCK_YM:-}" ]; then printf '%s\n' "$MOCK_YM"; exit 0; fi
for d in /bin/date /usr/bin/date; do [ -x "$d" ] && exec "$d" "$@"; done
exit 127
MOCK

# docker: backup-cycle.sh nie wola juz pg_dump/rclone lokalnie - adresuje
# kontenery po labelach (bpp_container -> `docker ps --filter label=...`) i
# wykonuje ciezkie kroki przez `docker exec`. Ta atrapa odgrywa role samego
# dockera: `ps` zwraca fikcyjne ID wyliczone z filtra usługi, `exec` zdejmuje
# "exec", flagi (-e VAR, -i/-t/-it) i ID kontenera, po czym `exec`-uje reszte
# LOKALNIE - dzieki temu istniejace atrapy pg_dump/rclone wyzej w PATH nadal
# dostaja wywolanie i dotychczasowe asercje ("copy, nie sync" itp.) dzialaja
# na tej samej sciezce bez zmian.
cat > "$BIN/docker" <<'MOCK'
#!/usr/bin/env bash
echo "docker $*" >> "$MOCK_RECORD"
case "$1" in
    ps) printf 'cid-%s\n' "$(echo "$*" | sed -n 's/.*service=\([a-z-]*\).*/\1/p')"; exit 0 ;;
    exec)
        shift
        target=""
        while [ $# -gt 0 ]; do
            case "$1" in
                -e) shift 2 ;;
                -i|-t|-it) shift ;;
                cid-*) target="$1"; shift; break ;;
                *) shift ;;
            esac
        done
        # MOCK_FAIL_ON="exec-<usluga>" -> symulacja padlego kontenera podczas
        # `docker exec` (np. appserver widoczny w `docker ps`, ale exec pada).
        # Zwracamy 42 (NIE 1/2/3 - kody prawdziwych krokow), zeby asercja w
        # sekcji 8 faktycznie odroznila "notify_rollbar polkniete" (kod
        # zostaje 1, kod fail("pg_dump",1)) od "notify_rollbar sklobrowalo
        # trap" (kod zmienilby sie na 42) - kod 1 bylby niediagnostyczny,
        # bo pokrywa sie z intencjonalnym kodem pg_dump.
        case "${MOCK_FAIL_ON:-}" in
            "exec-${target#cid-}") exit 42 ;;
        esac
        if [ $# -gt 0 ]; then exec "$@"; fi
        exit 0
        ;;
    *) exit 1 ;;
esac
MOCK

chmod +x "$BIN"/*

# Uruchamia prawdziwy backup-cycle.sh z atrapami. Zwraca exit code w $CYCLE_RC,
# log w $CYCLE_LOG, liste wywolan rclone w $RECORD.
# KEEP_MONTHS_ENV=__unset__  -> zmienna NIE trafia do srodowiska (fresh install)
# KEEP_MONTHS_ENV=""          -> zmienna ustawiona na PUSTO (operator wylaczyl)
# To sa dwa ROZNE przypadki i wczesniej test myslil je ze soba: "default"
# testowany byl pusta wartoscia, wiec sprzecznosc `${VAR:-12}` z dokumentacja
# ("puste = off") byla dla testow niewidoczna.
run_cycle() {
    : > "$RECORD"
    local KEEP_MONTHS_KV=""
    local unset_opt=()
    if [ "${KEEP_MONTHS_ENV:-__unset__}" = "__unset__" ] && [ "${KEEP_MONTHS_ENV+set}" != "set" ]; then
        unset_opt=(-u DJANGO_BPP_RCLONE_KEEP_MONTHS)
    elif [ "$KEEP_MONTHS_ENV" = "__unset__" ]; then
        unset_opt=(-u DJANGO_BPP_RCLONE_KEEP_MONTHS)
    else
        KEEP_MONTHS_KV="DJANGO_BPP_RCLONE_KEEP_MONTHS=$KEEP_MONTHS_ENV"
    fi
    # ROLLBAR_TOKEN_ENV=1 -> notify_rollbar dostaje token i NIE konczy sie na
    # wczesnym "skip", wiec faktycznie dochodzi do bpp_container/docker exec.
    # Domyslnie (nieustawione) token pusty - jak dotad, notify jest no-opem.
    local rollbar_token=""
    if [ "${ROLLBAR_TOKEN_ENV:-0}" = "1" ]; then
        rollbar_token="test-rollbar-token"
    fi
    local work="$TEST_ROOT/work"
    rm -rf "$work"; mkdir -p "$work/backup" "$work/mediaroot" "$work/config"
    printf '[backup_enc]\ntype = local\n' > "$work/config/rclone.conf"
    # Katalog konfiguracyjny instancji (krok 2b). CONFIG_SRC_MODE:
    #   ok (domyslnie) - .env + rclone.conf,
    #   missing        - brak katalogu (kontener sprzed `make up`, bez mountu),
    #   unreadable     - plik bez prawa odczytu -> tar pada (tylko nie-root).
    case "${CONFIG_SRC_MODE:-ok}" in
        missing) ;;
        *)
            mkdir -p "$work/cfgsrc/rclone"
            printf 'DJANGO_BPP_FIELD_ENCRYPTION_KEY=klucz\n' > "$work/cfgsrc/.env"
            # BACKUP_ENABLED_FILE: linia dopisywana do .env (wylacznik nocnego
            # cyklu czytany z pliku). Nieustawione = brak zmiennej w .env.
            if [ -n "${BACKUP_ENABLED_FILE+x}" ]; then
                printf '%s\n' "$BACKUP_ENABLED_FILE" >> "$work/cfgsrc/.env"
            fi
            # IMAGES_FILE: linie dopisywane do .env (archiwum obrazow, krok 2c).
            if [ -n "${IMAGES_FILE+x}" ]; then
                printf '%s\n' "$IMAGES_FILE" >> "$work/cfgsrc/.env"
            fi
            printf '[backup_enc]\n' > "$work/cfgsrc/rclone/rclone.conf"
            if [ "${CONFIG_SRC_MODE:-ok}" = unreadable ]; then
                printf 'x\n' > "$work/cfgsrc/zablokowany"
                chmod 000 "$work/cfgsrc/zablokowany"
            fi
            ;;
    esac
    # Stare kopie do rotacji (KEEP_LAST=7): PRE_CONFIG_BACKUPS sztuk.
    # Petla while, nie `seq`: BSD seq (macOS) dla `seq 1 0` liczy W DOL (1, 0).
    local i=1
    while [ "$i" -le "${PRE_CONFIG_BACKUPS:-0}" ]; do
        : > "$work/backup/config-backup-2020010$i-000000.tar.gz"
        i=$((i + 1))
    done
    # Gotowe zestawy archiwum obrazow (krok 4b): PRE_IMAGE_SETS="TS1 TS2 ...".
    local s
    for s in ${PRE_IMAGE_SETS:-}; do
        mkdir -p "$work/backup/obrazy/$s"
        : > "$work/backup/obrazy/$s/manifest.txt"
    done
    CYCLE_WORK="$work"
    CYCLE_LOG="$work/cycle.log"
    # Wylacznik nocnego cyklu w SRODOWISKU (migawka env_file z `make up`)
    # i flaga recznego wywolania. Domyslnie obie zdjete - nawet gdyby
    # wolajaca powloka je miala, test ma byc deterministyczny.
    unset_opt+=(-u DJANGO_BPP_BACKUP_ENABLED -u BPP_BACKUP_CYCLE_FORCE)
    local extra_env=()
    if [ -n "${BACKUP_ENABLED_ENV+x}" ]; then
        extra_env+=("DJANGO_BPP_BACKUP_ENABLED=$BACKUP_ENABLED_ENV")
    fi
    if [ -n "${FORCE_ENV+x}" ]; then
        extra_env+=("BPP_BACKUP_CYCLE_FORCE=$FORCE_ENV")
    fi
    set +e
    env ${unset_opt[@]+"${unset_opt[@]}"} PATH="$BIN:$PATH" \
        ${extra_env[@]+"${extra_env[@]}"} \
        MOCK_RECORD="$RECORD" \
        MOCK_YM="${MOCK_YM:-2026-08}" \
        MOCK_LSF_DIRS="${MOCK_LSF_DIRS:-}" \
        MOCK_FAIL_ON="${MOCK_FAIL_ON:-}" \
        MOCK_FAIL_ON_STEP="${MOCK_FAIL_ON_STEP:-}" \
        MOCK_FAIL_COPY_DEST="${MOCK_FAIL_COPY_DEST:-}" \
        BPP_REPO_DIR="${REPO_DIR_ENV:-$TEST_ROOT/brak-repo}" \
        ${IMAGES_SCRIPT_ENV:+BPP_IMAGES_ARCHIVE_SCRIPT="$IMAGES_SCRIPT_ENV"} \
        BPP_BACKUP_DIR="$work/backup" \
        BPP_MEDIA_DIR="$work/mediaroot" \
        BPP_CONFIG_SRC_DIR="$work/cfgsrc" \
        BPP_RCLONE_CONFIG="$work/config/rclone.conf" \
        BPP_BACKUP_LOG="$work/backup-cycle.log" \
        DJANGO_BPP_DB_HOST=db DJANGO_BPP_DB_PORT=5432 \
        DJANGO_BPP_DB_USER=u DJANGO_BPP_DB_NAME=n \
        DJANGO_BPP_DB_PASSWORD=p \
        COMPOSE_PROJECT_NAME=testproj \
        DJANGO_BPP_HOSTNAME="${HOSTNAME_ENV-test.example}" \
        DJANGO_BPP_HOSTNAMES="${HOSTNAMES_ENV:-}" \
        DJANGO_BPP_RCLONE_REMOTE="backup_enc:" \
        ROLLBAR_ACCESS_TOKEN="$rollbar_token" \
        SENTRY_DSN="${SENTRY_DSN_ENV:-}" \
        DJANGO_BPP_HEALTHCHECKS_PING_KEY="${HC_KEY_ENV:-}" \
        ${KEEP_MONTHS_KV:+"$KEEP_MONTHS_KV"} \
        bash "$CYCLE" > "$CYCLE_LOG" 2>&1
    CYCLE_RC=$?
    set -e
}

# ==========================================================================
# 2b. Kazda z dwoch warstw filtrowania osobno
# ==========================================================================
# Sa dwie niezalezne warstwy odsiewajace katalogi, ktore nie sa miesiacami:
# wzorzec w rclone_list_month_dirs i wzorzec w rclone_months_to_purge. Skoro
# obie chronia przed tym samym, zaden test e2e nie zapali sie po usunieciu
# JEDNEJ z nich - dlatego kazda dostaje wlasny test jednostkowy. Inaczej
# redundancja po cichu zgnije w martwy kod.
echo
echo "2b. warstwy filtrowania katalogow"

GARBAGE='-

99
2026-08-01
dane-wazne
2024-01'
out="$(printf '%s\n' "$GARBAGE" | rclone_months_to_purge '2026-08' 12 2>&1)"
assert_eq "2024-01" "$out" \
    "months_to_purge: przepuszcza WYLACZNIE YYYY-MM (goly '-' wywracal _ym_index)"

out="$(MOCK_RECORD=/dev/null MOCK_LSF_DIRS='2024-01/
99/
2026-08-01/
dane-wazne/' PATH="$BIN:$PATH" bash -c '. "$1"; rclone_list_month_dirs "backup_enc:"' _ "$LIB")"
assert_eq "2024-01" "$out" \
    "list_month_dirs: przepuszcza WYLACZNIE YYYY-MM"

# ==========================================================================
# 3. Krok 4 — wysylka do katalogu miesiecznego (asercje mutacyjne)
# ==========================================================================
echo
echo "3. backup-cycle krok 4 — wysylka"

MOCK_YM=2026-08 MOCK_LSF_DIRS="" KEEP_MONTHS_ENV=__unset__ run_cycle
UPLOAD="$(grep -E '^(copy|sync) ' "$RECORD" || true)"

assert_eq "0" "$CYCLE_RC" "backup-cycle konczy sie sukcesem"
assert_contains "$UPLOAD" "copy " \
    "MUTACYJNY: wysylka uzywa 'copy' (sync skasowalby archiwum miesiaca)"
assert_not_contains "$UPLOAD" "sync " \
    "MUTACYJNY: wysylka NIE uzywa 'sync'"
# Porownanie CALEGO argumentu docelowego, nie fragmentu: wczesniejsza wersja
# szukala "backup_enc:2026-08/0", wiec lapala dni 01-09 i przepuszczala mutacje
# 31 dnia miesiaca.
UPLOAD_DEST="$(awk '{ print $3 }' <<< "$UPLOAD")"
assert_eq "backup_enc:2026-08/" "$UPLOAD_DEST" \
    "MUTACYJNY: cel to DOKLADNIE backup_enc:2026-08/ (zaden podkatalog dzienny)"

# Orkiestrator (docker:cli) nie ma juz lokalnie pg_dump ani rclone - oba kroki
# MUSZA isc przez `docker exec` w kontenerach, ktore te narzedzia maja.
# UWAGA: `docker exec cid-dbserver`, NIE golo "docker exec" - sam shim
# rclone() tez generuje "docker exec", wiec luzniejsza asercja przechodzilaby
# nawet po regresji cofajacej krok 1 do lokalnego pg_dump (shim i tak zawolalby
# "docker exec" dla rclone copy). Podobnie "service=dbserver" samo w sobie NIE
# wystarczy - ten string wystepuje juz w linii `docker ps --filter
# label=...service=dbserver`, ktora leci ZAWSZE (nawet gdy krok 1 zostal
# lokalny), wiec dopiero POLACZENIE "docker exec" + "cid-dbserver" pina
# faktyczne wykonanie pg_dump przez `docker exec` w dbserverze.
RECORD_CONTENT="$(cat "$RECORD")"
assert_contains "$RECORD_CONTENT" "docker exec cid-dbserver" \
    "krok pg_dump idzie przez docker exec w dbserverze"
assert_not_contains "$RECORD_CONTENT" "docker run" \
    "cykl nie uzywa docker run (sciezki hosta!)"
assert_contains "$RECORD_CONTENT" "service=rclone" \
    "wysylka celuje w serwis rclone"

MOCK_YM=2026-08 MOCK_LSF_DIRS="" KEEP_MONTHS_ENV=__unset__ MOCK_FAIL_ON=copy run_cycle
assert_eq "3" "$CYCLE_RC" "nieudany copy -> exit 3 (jak dotad przy sync)"

# ==========================================================================
# 3b. Krok 2b — backup katalogu konfiguracyjnego
# ==========================================================================
echo
echo "3b. backup-cycle krok 2b — konfiguracja (.env z kluczem szyfrowania)"

perm_of_cfg() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }

MOCK_YM=2026-08 KEEP_MONTHS_ENV=0 PRE_CONFIG_BACKUPS=9 run_cycle
assert_eq "0" "$CYCLE_RC" "cykl z konfiguracja konczy sie sukcesem"
CFG_NEW="$(find "$CYCLE_WORK/backup" -maxdepth 1 -name 'config-backup-*.tar.gz' \
    ! -name 'config-backup-2020*' | sed -n '1p')"
if [ -n "$CFG_NEW" ] && tar tzf "$CFG_NEW" | grep -qx './.env'; then
    pass "cykl tworzy config-backup-<TS>.tar.gz z .env obok zrzutow"
else
    fail "cykl tworzy config-backup-<TS>.tar.gz z .env (jest: '$CFG_NEW')"
fi
DB_TS="$(find "$CYCLE_WORK/backup" -maxdepth 1 -name 'db-backup-*.tar.gz' | sed -n 's|.*/db-backup-||; s|\.tar\.gz$||p')"
assert_eq "config-backup-$DB_TS.tar.gz" "$(basename "${CFG_NEW:-brak}")" \
    "archiwum konfiguracji ma ten sam timestamp co zrzut bazy"
if [ -n "$CFG_NEW" ]; then
    assert_eq "600" "$(perm_of_cfg "$CFG_NEW")" "archiwum konfiguracji ma tryb 600"
fi
assert_eq "7" "$(find "$CYCLE_WORK/backup" -maxdepth 1 -name 'config-backup-*.tar.gz' | wc -l | tr -d ' ')" \
    "MUTACYJNY: rotacja lokalna obejmuje config-backup (KEEP_LAST=7)"
CFG_LOG="$(cat "$CYCLE_LOG")"
assert_contains "$CFG_LOG" "config-backup ok" "log potwierdza backup konfiguracji"
assert_contains "$CFG_LOG" "Backup OK on test.example: db=" "komunikat sukcesu jest"
assert_not_contains "$CFG_LOG" "config=brak" "komunikat sukcesu podaje rozmiar konfiguracji"

# Kontener sprzed `make up` (brak mountu /configs): backup bazy idzie dalej.
MOCK_YM=2026-08 KEEP_MONTHS_ENV=0 CONFIG_SRC_MODE=missing run_cycle
assert_eq "0" "$CYCLE_RC" \
    "MUTACYJNY: brak mountu konfiguracji NIE wywraca cyklu (exit 0)"
CFG_LOG="$(cat "$CYCLE_LOG")"
assert_contains "$CFG_LOG" "config=BRAK-MOUNTU(make up)" \
    "brak mountu -> adnotacja w komunikacie do Rollbara"
assert_contains "$(cat "$RECORD")" "copy " "brak mountu -> wysylka i tak sie odbywa"

# Blad tar (np. plik bez prawa odczytu) - tylko jako nie-root.
if [ "$(id -u)" != 0 ]; then
    MOCK_YM=2026-08 KEEP_MONTHS_ENV=0 CONFIG_SRC_MODE=unreadable run_cycle
    chmod 600 "$CYCLE_WORK/cfgsrc/zablokowany" 2>/dev/null || true
    assert_eq "0" "$CYCLE_RC" "blad tar konfiguracji NIE wywraca cyklu (exit 0)"
    assert_contains "$(cat "$CYCLE_LOG")" "config=BLAD(exit=1)" \
        "blad tar konfiguracji -> adnotacja w komunikacie"
    if find "$CYCLE_WORK/backup" -maxdepth 1 -name '*config-backup-*' | grep -q .; then
        fail "blad tar konfiguracji -> zadnego (czesciowego) archiwum"
    else
        pass "blad tar konfiguracji -> zadnego (czesciowego) archiwum"
    fi
fi

# ==========================================================================
# 4. Krok 5 — retencja zdalna
# ==========================================================================
echo
echo "3c. backup-cycle krok 2b' — statystyki odwiedzin (Umami)"
MOCK_YM=2026-08 KEEP_MONTHS_ENV=0 run_cycle
assert_eq "0" "$CYCLE_RC" "cykl ze statystykami konczy sie sukcesem"
UM_NEW="$(find "$CYCLE_WORK/backup" -maxdepth 1 -name 'umami-backup-*.sql.gz' | sed -n '1p')"
assert_eq "zrzut-umami" "$(gzip -dc "${UM_NEW:-/dev/null}" 2>/dev/null)" "umami-backup-<TS>.sql.gz zawiera zrzut"

MOCK_YM=2026-08 KEEP_MONTHS_ENV=0 MOCK_FAIL_ON=exec-umami-db run_cycle
assert_eq "0" "$CYCLE_RC" "MUTACYJNY: blad zrzutu statystyk NIE wywraca cyklu"
assert_contains "$(cat "$CYCLE_LOG")" "statystyki=BLAD" "blad zrzutu statystyk: adnotacja"
assert_eq "" "$(find "$CYCLE_WORK/backup" -maxdepth 1 -name 'umami-backup-*')" \
    "blad zrzutu statystyk: zadnego urwanego pliku"

MOCK_YM=2026-08 KEEP_MONTHS_ENV=0 IMAGES_FILE="DJANGO_BPP_UMAMI_ENABLED=0" run_cycle
assert_contains "$(cat "$CYCLE_LOG")" "statystyki=wylaczone" "UMAMI_ENABLED=0: bez zrzutu"
assert_not_contains "$(cat "$RECORD")" "service=umami-db" "UMAMI_ENABLED=0: kontener nie szukany"

echo
echo "4. backup-cycle krok 5 — retencja zdalna"

# "2026-08-01" i "99" to celowe pulapki: same cyfry i myslniki, wiec przechodza
# przez filtr w rclone_months_to_purge — zatrzymac je moze WYLACZNIE wzorzec
# ^YYYY-MM$ w rclone_list_month_dirs. Bez nich usuniecie tego wzorca przechodzi
# testy, a w produkcji `10#08-01` policzyloby sie jako 7 i katalog poszedlby
# do skasowania.
DIRS='2024-01/
2025-06/
2025-08/
2026-08/
2026-08-01/
99/
dane-wazne/'

# domyslnie WLACZONA (12 miesiecy) przy zmiennej NIEUSTAWIONEJ w .env
MOCK_YM=2026-08 MOCK_LSF_DIRS="$DIRS" KEEP_MONTHS_ENV=__unset__ run_cycle
PURGE="$(grep -E '^purge ' "$RECORD" || true)"
assert_eq "0" "$CYCLE_RC" "retencja domyslna: cykl konczy sie sukcesem"
# Porownanie calego argumentu, nie fragmentu: gdyby ktos usunal limit
# "1 na cykl", do rclone poleciałaby CALA lista jako jeden wielolinijkowy
# argument - liczenie linii by tego nie zauwazylo, porownanie tresci owszem
# (atrapa splaszcza nowe linie do "~").
PURGE_TARGET="$(awk '{ print $2 }' <<< "$PURGE")"
assert_eq "backup_enc:2024-01" "$PURGE_TARGET" \
    "MUTACYJNY: usuwany jest DOKLADNIE jeden, najstarszy katalog miesieczny"
assert_eq "1" "$(printf '%s' "$PURGE" | grep -c . || true)" \
    "bezpiecznik: maksymalnie JEDNO wywolanie purge na cykl"
assert_not_contains "$PURGE" "2026-08" "retencja NIGDY nie kasuje biezacego miesiaca"
assert_not_contains "$PURGE" "dane-wazne" "retencja NIGDY nie rusza katalogu spoza wzorca YYYY-MM"
assert_not_contains "$PURGE" "2026-08-01" "retencja NIGDY nie rusza katalogu 'YYYY-MM-DD' (same cyfry, a nie miesiac)"
assert_not_contains "$PURGE" "backup_enc:99" "retencja NIGDY nie rusza katalogu '99' (same cyfry, a nie miesiac)"

# purge musi isc PO udanym copy, nigdy przed
# NIE `| head -2`: pod `set -o pipefail` head zamyka potok, grep ginie od
# SIGPIPE, pipeline zwraca blad i `set -e` przerywa CALY zestaw bez zadnej
# asercji. Dokladnie ta pulapka, przed ktora ostrzega ten PR - czytamy wiec
# calosc, a dopiero potem bierzemy dwie pierwsze linie.
ORDER_ALL="$(grep -E '^(copy|purge) ' "$RECORD" | cut -d' ' -f1 || true)"
ORDER="$(printf '%s\n' "$ORDER_ALL" | sed -n '1,2p' | tr '\n' ' ')"
assert_eq "copy purge " "$ORDER" "kolejnosc: najpierw copy, potem purge"

# jawne wylaczenie
# Pusta wartosc jest UDOKUMENTOWANYM wylacznikiem ("DJANGO_BPP_RCLONE_KEEP_MONTHS="
# w .env). Musi byc na tej liscie - bez niej `${VAR:-12}` zamiast `${VAR-12}`
# przechodzi testy, a operator wylaczajacy retencje dostaje ja WLACZONA.
for offval in "" 0 abc -1; do
    MOCK_YM=2026-08 MOCK_LSF_DIRS="$DIRS" KEEP_MONTHS_ENV="$offval" run_cycle
    P="$(grep -cE '^purge ' "$RECORD" || true)"
    assert_eq "0" "$P" "KEEP_MONTHS='$offval' -> zero purge"
    assert_eq "0" "$CYCLE_RC" "KEEP_MONTHS='$offval' -> cykl nadal sukces"
    # Bez wzorca *[!0-9]* w walidatorze `[ abc -gt 0 ]` tez odrzuci wartosc,
    # ale wsypie blad basha do logu backupu, ktory przy awarii leci do
    # Rollbara. NIE dopasowujemy tresci komunikatu - bash go tlumaczy
    # (po polsku: "oczekiwano liczby calkowitej"), wiec asercja na angielski
    # tekst przechodzilaby zawsze i niczego nie pilnowala. Prefiks "bash:"
    # jest nietlumaczony.
    assert_not_contains "$(cat "$CYCLE_LOG")" "bash:" \
        "KEEP_MONTHS='$offval' -> brak komunikatu basha w logu"
done

# Wzorzec ^YYYY-MM$ w rclone_list_month_dirs jest nosny tylko wtedy, gdy
# smieciowy katalog jest JEDYNYM kandydatem - inaczej limit "1 na cykl"
# przepuszcza pod noz starszy, prawdziwy miesiac i smiec sie nie ujawnia.
# "99" -> _ym_index policzyloby 99*12+99-1 = 1286, czyli rok 99 n.e.
MOCK_YM=2026-08 MOCK_LSF_DIRS='2026-08/
99/' KEEP_MONTHS_ENV="12" run_cycle
assert_eq "0" "$(grep -cE '^purge ' "$RECORD" || true)" \
    "MUTACYJNY: katalog '99' jako jedyny kandydat NIE zostaje usuniety"

# "2026-08-01" (stary katalog dzienny wyniesiony na poziom remote) -
# _ym_index wzialoby ostatnie pole po myslniku jako miesiac i wyszedlby
# 2026-01, czyli cos "starego".
MOCK_YM=2026-08 MOCK_LSF_DIRS='2026-08/
2026-08-01/' KEEP_MONTHS_ENV="1" run_cycle
assert_eq "0" "$(grep -cE '^purge ' "$RECORD" || true)" \
    "MUTACYJNY: katalog '2026-08-01' jako jedyny kandydat NIE zostaje usuniety"

# nic nie jest wystarczajaco stare
MOCK_YM=2026-08 MOCK_LSF_DIRS='2026-07/
2026-08/' KEEP_MONTHS_ENV="12" run_cycle
assert_eq "0" "$(grep -cE '^purge ' "$RECORD" || true)" "swieze archiwum -> zero purge"

# nieudany purge to OSTRZEZENIE, nie porazka backupu
MOCK_YM=2026-08 MOCK_LSF_DIRS="$DIRS" KEEP_MONTHS_ENV="12" MOCK_FAIL_ON=purge run_cycle
assert_eq "0" "$CYCLE_RC" "nieudany purge NIE wywraca backupu (sprzatanie != backup)"
assert_contains "$(cat "$CYCLE_LOG")" "UWAGA" "nieudany purge zostawia ostrzezenie w logu"

# nieudane listowanie remote tez nie moze wywrocic backupu
MOCK_YM=2026-08 MOCK_LSF_DIRS="$DIRS" KEEP_MONTHS_ENV="12" MOCK_FAIL_ON=lsf run_cycle
assert_eq "0" "$CYCLE_RC" "nieudane lsf NIE wywraca backupu"
assert_eq "0" "$(grep -cE '^purge ' "$RECORD" || true)" "nieudane lsf -> zero purge (nie zgadujemy)"

# ==========================================================================
# 5. rclone_fix_config_owner — wlasciciel i prawa rclone.conf
# ==========================================================================
echo
echo "5. rclone_fix_config_owner — wlasciciel i prawa rclone.conf"

# `rclone config` dziala w kontenerze jako root, wiec rclone.conf powstaje na
# hoscie jako root:root. docs/eksploatacja/przenosiny-serwera.md kaze przenosic
# $BPP_CONFIGS_DIR zwyklym `rsync -avzP` — ten takiego pliku NIE przeczyta
# i zostawi nowy serwer bez konfiguracji backupu zdalnego, a operator dowie sie
# o tym dopiero, gdy zabraknie kopii na zdalnym. Stad wyrownanie wlasciciela do
# wlasciciela KATALOGU (czyli tego, kto zrobil init-configs na hoscie).
#
# chown jest atrapa w PATH: prawdziwej zmiany wlasciciela nie da sie zrobic bez
# roota, a asercja ma sprawdzic, ze wolanie w ogole leci i z jakimi arguemntami.

OWNER_DIR="$TEST_ROOT/owner/rclone"
OWNER_BIN="$TEST_ROOT/owner-bin"
mkdir -p "$OWNER_DIR" "$OWNER_BIN"
CONF="$OWNER_DIR/rclone.conf"
export CHOWN_LOG="$TEST_ROOT/chown.log"

cat > "$OWNER_BIN/chown" <<'SH'
#!/bin/sh
echo "chown $*" >> "$CHOWN_LOG"
if [ "${MOCK_CHOWN_FAIL:-0}" = "1" ]; then exit 1; fi
exit 0
SH
chmod +x "$OWNER_BIN/chown"

# Prawa pliku przenosnie: GNU (Linux/CI) i BSD (macOS dewelopera).
perm_of() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }
EXPECTED_OWNER="$(stat -c '%u:%g' "$OWNER_DIR" 2>/dev/null || stat -f '%u:%g' "$OWNER_DIR")"

OLD_PATH="$PATH"
PATH="$OWNER_BIN:$PATH"

# --- brak pliku: kreator przerwany albo zapis padl -------------------------
: > "$CHOWN_LOG"
rm -f "$CONF"
FIX_RC=0; rclone_fix_config_owner "$CONF" || FIX_RC=$?
assert_eq "1" "$FIX_RC" "brak pliku -> rc=1 (caller ma o czym poinformowac)"
assert_eq "0" "$(grep -c . "$CHOWN_LOG" || true)" "brak pliku -> zaden chown nie leci"

# --- plik jest: wlasciciel katalogu + zwezenie praw ------------------------
: > "$CHOWN_LOG"
printf '[backup_enc]\ntype = local\n' > "$CONF"
chmod 0644 "$CONF"
FIX_RC=0; rclone_fix_config_owner "$CONF" || FIX_RC=$?
assert_eq "0" "$FIX_RC" "plik jest -> rc=0"
assert_contains "$(cat "$CHOWN_LOG")" "chown $EXPECTED_OWNER $CONF" \
    "chown celuje we wlasciciela KATALOGU, nie w zgadywany uid"
assert_eq "600" "$(perm_of "$CONF")" "rclone.conf zwezony do 0600 (sa w nim poswiadczenia)"

# --- chown padl: funkcja nie moze udawac sukcesu ---------------------------
: > "$CHOWN_LOG"
FIX_RC=0; MOCK_CHOWN_FAIL=1 rclone_fix_config_owner "$CONF" || FIX_RC=$?
assert_eq "3" "$FIX_RC" "nieudany chown -> rc=3, nie cichy sukces"

PATH="$OLD_PATH"
unset MOCK_CHOWN_FAIL

# ==========================================================================
# 5b. scripts/rclone-config.sh — cale wolanie, nie sama funkcja
# ==========================================================================
echo
echo "5b. scripts/rclone-config.sh — e2e z atrapa kreatora"

# Sekcja 5 testuje funkcje; tutaj leci PRAWDZIWY skrypt, ktory `make
# rclone-config` odpala w kontenerze. Bez tego regresja w samym okablowaniu
# (wywalony `. lib-rclone.sh`, zla sciezka configu) przeszlaby niezauwazona:
# funkcja dalej byla zielona, a target nic by nie poprawial.

CFG_BIN="$TEST_ROOT/cfg-bin"
CFG_DIR="$TEST_ROOT/cfg/rclone"
mkdir -p "$CFG_BIN" "$CFG_DIR"
CFG_CONF="$CFG_DIR/rclone.conf"

# Atrapa kreatora: prawdziwy `rclone config` zapisuje plik pod --config.
cat > "$CFG_BIN/rclone" <<'SH'
#!/bin/sh
conf=""
while [ $# -gt 0 ]; do
    case "$1" in --config) conf="$2"; shift 2 ;; *) shift ;; esac
done
if [ "${MOCK_WIZARD_SAVES:-1}" = "1" ]; then
    printf '[backup_enc]\ntype = local\n' > "$conf"
fi
exit 0
SH
chmod +x "$CFG_BIN/rclone"

OLD_PATH="$PATH"
PATH="$CFG_BIN:$PATH"

# --- kreator zapisal konfiguracje -----------------------------------------
rm -f "$CFG_CONF"
CFG_RC=0
BPP_RCLONE_CONFIG="$CFG_CONF" bash "$REPO_DIR/scripts/rclone-config.sh" >/dev/null 2>&1 || CFG_RC=$?
assert_eq "0" "$CFG_RC" "rclone-config.sh konczy sie zerem, gdy kreator zapisal config"
assert_eq "600" "$(perm_of "$CFG_CONF")" "rclone-config.sh zweza prawa swiezego configu do 0600"

# --- kreator nic nie zapisal: ostrzezenie, nie cisza ------------------------
rm -f "$CFG_CONF"
CFG_OUT="$(MOCK_WIZARD_SAVES=0 BPP_RCLONE_CONFIG="$CFG_CONF" \
    bash "$REPO_DIR/scripts/rclone-config.sh" 2>&1 || true)"
assert_contains "$CFG_OUT" "UWAGA" "brak configu po kreatorze -> ostrzezenie na wyjsciu"
assert_contains "$CFG_OUT" "read-only file system" \
    "ostrzezenie nazywa najczestsza przyczyne (mount :ro)"

PATH="$OLD_PATH"

# ==========================================================================
# 6. Skrypty uruchamiaja sie pod busybox ash (docelowe obrazy nie maja basha)
# ==========================================================================
echo
echo "6. Uruchomienie pod busybox ash"

# Shebang sprawdzamy na hoscie (head+grep na widocznym pliku) - nie trzeba do
# tego dockera, w przeciwienstwie do e2e nizej. Dziala niezaleznie od tego,
# czy docker jest dostepny.
# Takze obie biblioteki: shebang jest tam informacyjny (sa sourcowane), ale
# powrot do `#!/usr/bin/env bash` szedlby w parze z wyjeciem dyrektywy
# `shellcheck shell=sh` - a ona jest JEDYNYM egzekutorem POSIX-owosci
# (e2e pod busyboksem bashizmow nie wykryje, bash-compat).
for s in backup-cycle.sh rclone-sync.sh rclone-config.sh lib-rclone.sh lib-container.sh; do
    head_rc=0
    head -1 "$REPO_DIR/scripts/$s" | grep -q '^#!/bin/sh$' || head_rc=$?
    assert_eq "0" "$head_rc" "$s ma shebang #!/bin/sh"
    head_rc=0
    grep -q '^# shellcheck shell=sh$' "$REPO_DIR/scripts/$s" || head_rc=$?
    assert_eq "0" "$head_rc" "$s deklaruje shellcheck shell=sh (jedyny egzekutor POSIX)"
done

# Przy definitywnej porazce e2e nizej zostawal tylko kod wyjscia, bez
# stdout/stderr procesu - cicha awaria bez sladu. Wypisujemy przechwycone
# wyjscie WYLACZNIE wtedy, gdy wywolanie faktycznie zawiodlo.
show_ash_output_on_fail() {
    local rc="$1" out="$2" label="$3"
    if [ "$rc" != "0" ]; then
        echo "  --- wyjscie $label pod ash (rc=$rc) ---"
        printf '%s\n' "$out"
    fi
}

if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
    echo "  SKIP: brak dzialajacego dockera (e2e pod busybox ash)"
else
    # Default DOKLADNIE taki jak pin w docker-compose.backup.yml
    # (${BPP_ORCHESTRATOR_IMAGE:-docker:28-cli}) - z golym `docker:cli`
    # testowalismy domyslnie inny obraz, niz jedzie na produkcje.
    ASH_IMAGE="${BPP_ASH_TEST_IMAGE:-docker:28-cli@sha256:625d9431a9f54c5a2bc90f24f0e1c3d55b1349fd857dd85035f98c2c9acbdd4d}"
    ash_bin="$TEST_ROOT/ash-bin"
    mkdir -p "$ash_bin"
    # Atrapy: skrypty maja dojsc do konca bez prawdziwej bazy i bez sieci.
    # WAZNE: shebang #!/bin/sh, nie #!/usr/bin/env bash - w obrazie testowym
    # (docker:cli) nie ma basha, wiec atrapa z bashowym shebangiem w ogole by
    # sie nie uruchomila (rc=127).
    #
    # pg_dump NIE moze byc gola atrapa "exit 0": backup-cycle.sh po pg_dump
    # robi `tar czf "$DB_TAR" -C "$BACKUP_DIR" "db-backup-TS"`, a bez
    # katalogu dumpu tar pada i caly cykl konczy sie fail("db-tar", 1).
    # Atrapa odwzorowuje MOCK z sekcji 2 (pg_dump tworzy katalog z -f i
    # wrzuca do niego plik), tylko przepisana na #!/bin/sh.
    cat > "$ash_bin/pg_dump" <<'MOCK'
#!/bin/sh
out=""
while [ $# -gt 0 ]; do
    case "$1" in -f) out="$2"; shift 2 ;; *) shift ;; esac
done
mkdir -p "$out"; printf 'dump' > "$out/toc.dat"
exit 0
MOCK
    # rclone dzieli sie miedzy backup-cycle.sh/rclone-sync.sh (`copy`) i
    # rclone-config.sh (`config`): zawsze zapisuje plik pod --config, jesli
    # taki argument dostanie. Dla `copy` to no-op (plik juz istnieje z
    # ponizszego printf), a dla rclone-config.sh to WARUNEK KONIECZNY, zeby
    # doszlo do rclone_fix_config_owner (chown/chmod dzialaja tylko na
    # istniejacym pliku).
    #
    # `lsf` zwraca jeden starozytny miesiac i biezacy: z pustym lsf (albo
    # z KEEP_MONTHS=0, jak do tej pory) retencja zdalna NIGDY nie wykonywala
    # sie pod busyboksem, a to wlasnie w niej siedzi _ym_index - jedyna
    # funkcja przepisana specjalnie pod ash. Kazde wywolanie laduje w
    # /work/rclone-calls.log, zeby asercje mogly potwierdzic purge.
    cat > "$ash_bin/rclone" <<'MOCK'
#!/bin/sh
echo "rclone $*" >> /work/rclone-calls.log
sub="$1"
conf=""
while [ $# -gt 0 ]; do
    case "$1" in --config) conf="$2"; shift 2 ;; *) shift ;; esac
done
[ -n "$conf" ] && printf '[backup_enc]\ntype = local\n' > "$conf"
case "$sub" in
    lsf) printf '2020-01/\n%s/\n' "$(date +%Y-%m)" ;;
esac
exit 0
MOCK
    # Celowo BEZ atrap curl/jq: cykl ich juz nie potrzebuje (notyfikacja
    # idzie przez `docker exec appserver python`), a martwa atrapa maskowalaby
    # powrot notyfikacji do curla - e2e byloby zielone mimo regresji.
    # docker: backup-cycle.sh adresuje dbserver/rclone po labelach compose
    # (bpp_container -> `docker ps --filter label=...`) i wykonuje pg_dump
    # oraz rclone przez `docker exec` - w tym kontenerze testowym nie ma
    # dockera-w-dockerze, wiec atrapa udaje oba wywolania: `ps` zwraca
    # fikcyjne ID z filtra usługi, `exec` zdejmuje "exec"/flagi/ID kontenera
    # i uruchamia reszte LOKALNIE (trafiajac w atrapy pg_dump/rclone wyzej).
    # UWAGA: domyslna galaz (nierozpoznany subcommand) MUSI dac `exit 1`, nie
    # `exit 0`. Entrypoint obrazu docker:cli (docker-entrypoint.sh) robi
    # `if docker help "$1" >/dev/null 2>&1; then set -- docker "$@"; fi` -
    # przy atrapie zwracajacej wszedzie 0 ten test zawsze wychodzi prawdziwy,
    # entrypoint doklada "docker" przed CMD (`docker sh -c ...` zamiast
    # `sh -c ...`), a to trafia z powrotem w ta sama atrape z $1=sh, ktora
    # znow cicho konczy sie exit 0 - kontener wychodzi natychmiast, BEZ
    # jakiegokolwiek stdout, i asercje nizej dostaja pusty log przy rc=0.
    # Zweryfikowane bezposrednio na tym hoscie (docker inspect pokazywal
    # exited/exit=0/brak logow).
    cat > "$ash_bin/docker" <<'MOCK'
#!/bin/sh
case "$1" in
    ps) printf 'cid-%s\n' "$(echo "$*" | sed -n 's/.*service=\([a-z-]*\).*/\1/p')"; exit 0 ;;
    exec)
        shift
        while [ $# -gt 0 ]; do
            case "$1" in
                -e) shift 2 ;;
                -i|-t|-it) shift ;;
                cid-*) shift; break ;;
                *) shift ;;
            esac
        done
        if [ $# -gt 0 ]; then exec "$@"; fi
        exit 0
        ;;
    *) exit 1 ;;
esac
MOCK
    chmod +x "$ash_bin"/*
    # tar i date NIE dostaja atrap: prawdziwy busybox 1.37 w docker:cli ma
    # oba applety i obsluguje tu potrzebne opcje (tar czf -C, date +%Y-%m,
    # stat -c%s) - zweryfikowane bezposrednio w tym obrazie. Atrapa dublowalaby
    # tylko prawdziwe narzedzie bez zadnej korzysci dla testu.
    ash_work="$TEST_ROOT/ash-work"
    mkdir -p "$ash_work/backup" "$ash_work/media" "$ash_work/config"
    printf '[backup_enc]\ntype = local\n' > "$ash_work/config/rclone.conf"
    mkdir -p "$ash_work/cfgsrc/logs"
    printf 'DJANGO_BPP_FIELD_ENCRYPTION_KEY=klucz\n' > "$ash_work/cfgsrc/.env"
    printf 'log\n' > "$ash_work/cfgsrc/logs/a.log"
    ash_log="$ash_work/backup-cycle.log"
    : > "$ash_work/rclone-calls.log"

    # NIE dodawac tu retry na `docker run`. Wczesniejsza wersja tej sekcji
    # miala retry "na wypadek" wyscigu bind-mountu - zweryfikowane empirycznie
    # (65 kontrolnych startow na tym samym hoscie, 0 porazek), ze taki wyscig
    # nie istnieje w obecnym ksztalcie testu. Obserwowany wtedy blad
    # ("can't create .../nonexistent directory") byl artefaktem iterowania
    # nad tym testem (katalog docelowy jeszcze nie istnial w danym miejscu
    # skryptu w trakcie edycji), nie awaria dockera - retry go maskowal
    # tylko dlatego, ze nieudana pierwsza proba zostawiala po sobie katalog
    # dla drugiej. Zamiast retry: przechwytujemy pelne wyjscie i pokazujemy
    # je przy definitywnej porazce (`show_ash_output_on_fail` wyzej), zeby
    # realny blad byl widoczny od razu, a nie diagnozowany na slepo.
    ash_out="$(docker run --rm \
        -v "$REPO_DIR/scripts:/scripts:ro" \
        -v "$ash_bin:/stub:ro" \
        -v "$ash_work:/work" \
        -e "PATH=/stub:/usr/local/bin:/usr/bin:/bin" \
        -e BPP_BACKUP_DIR=/work/backup \
        -e BPP_MEDIA_DIR=/work/media \
        -e BPP_CONFIG_SRC_DIR=/work/cfgsrc \
        -e BPP_RCLONE_CONFIG=/work/config/rclone.conf \
        -e BPP_BACKUP_LOG=/work/backup-cycle.log \
        -e DJANGO_BPP_DB_HOST=db -e DJANGO_BPP_DB_PORT=5432 \
        -e DJANGO_BPP_DB_USER=u -e DJANGO_BPP_DB_NAME=n \
        -e DJANGO_BPP_DB_PASSWORD=p \
        -e COMPOSE_PROJECT_NAME=testash \
        -e DJANGO_BPP_RCLONE_KEEP_MONTHS=1 \
        "$ASH_IMAGE" /scripts/backup-cycle.sh 2>&1)" && ash_rc=0 || ash_rc=$?
    assert_eq "0" "$ash_rc" "backup-cycle.sh dochodzi do konca pod busybox ash"
    show_ash_output_on_fail "$ash_rc" "$ash_out" "backup-cycle.sh"

    # Samo rc=0 NIE przypina poprawki BPP_INTENDED_EXIT=1 przed koncowym
    # `exit 0`: bledna wersja (bez tej linii) TEZ konczy sie rc=0, bo trap
    # EXIT->on_exit wywoluje `exit "$rc"` z rc=0 niezaleznie od tego, ktora
    # galaz go ustawila. Zmyslona regresja (linia usunieta recznie, zbadana
    # w tej samej sesji) dawala DOKLADNIE to: rc=0 i dodatkowa linie
    # "FAIL: unexpected-error (exit=0)" plus drugie "rollbar: skip" w logu -
    # wiec pina to tresc loga, nie kod wyjscia.
    ASH_LOG="$(cat "$ash_log" 2>/dev/null || true)"
    assert_not_contains "$ASH_LOG" "unexpected-error" \
        "MUTACYJNY: udany cykl NIE zglasza sie przez on_exit jako unexpected-error"
    assert_contains "$ASH_LOG" "Backup OK on" \
        "udany cykl zostawia w logu komunikat sukcesu"
    # Krok 2b pod busybox tar (--exclude, umask, stat -c, chown jako root).
    assert_contains "$ASH_LOG" "config-backup ok" \
        "pod ash: backup konfiguracji (busybox tar) sie udaje"
    ash_cfg="$(find "$ash_work/backup" -maxdepth 1 -name 'config-backup-*.tar.gz' | sed -n '1p')"
    if [ -n "$ash_cfg" ] && tar tzf "$ash_cfg" | grep -qx './.env' \
            && ! tar tzf "$ash_cfg" | grep -q 'logs/'; then
        pass "pod ash: archiwum konfiguracji ma .env i nie ma logs/"
    else
        fail "pod ash: archiwum konfiguracji ma .env i nie ma logs/ ($ash_cfg)"
    fi

    # Retencja zdalna musi FAKTYCZNIE wykonac sie pod busyboksem: to w niej
    # siedzi _ym_index - jedyna funkcja przepisana specjalnie pod ash - a
    # poprzednia wersja tego przebiegu (KEEP_MONTHS=0, puste lsf) nigdy jej
    # tam nie uruchamiala. KEEP_MONTHS=1 + zamockowane `rclone lsf` (2020-01
    # i biezacy miesiac) oznaczaja dokladnie jedno purge najstarszego.
    ASH_CALLS="$(cat "$ash_work/rclone-calls.log" 2>/dev/null || true)"
    assert_contains "$ASH_CALLS" "purge backup_enc:2020-01" \
        "retencja zdalna wykonuje sie pod ash: purge najstarszego miesiaca"
    assert_eq "1" "$(printf '%s\n' "$ASH_CALLS" | grep -c '^rclone purge ' || true)" \
        "pod ash: dokladnie jedno purge (biezacy miesiac nietkniety)"
    assert_contains "$ASH_LOG" "retencja zdalna: usunieto 2020-01" \
        "log cyklu pod ash potwierdza usuniecie 2020-01"

    # --- rclone-sync.sh - realne uruchomienie pod ash, nie tylko shebang ---
    sync_out="$(docker run --rm \
        -v "$REPO_DIR/scripts:/scripts:ro" \
        -v "$ash_bin:/stub:ro" \
        -v "$ash_work:/work" \
        -e "PATH=/stub:/usr/local/bin:/usr/bin:/bin" \
        -e BPP_BACKUP_DIR=/work/backup \
        -e BPP_RCLONE_CONFIG=/work/config/rclone.conf \
        -e DJANGO_BPP_RCLONE_REMOTE="backup_enc:" \
        "$ASH_IMAGE" /scripts/rclone-sync.sh 2>&1)" && sync_rc=0 || sync_rc=$?
    assert_eq "0" "$sync_rc" "rclone-sync.sh dochodzi do konca pod busybox ash"
    show_ash_output_on_fail "$sync_rc" "$sync_out" "rclone-sync.sh"

    # --- rclone-config.sh - realne uruchomienie pod ash, z atrapa kreatora,
    # ktora faktycznie zapisuje plik (patrz atrapa "rclone" wyzej), zeby
    # doszlo do rclone_fix_config_owner (chown/chmod na prawdziwym pliku). ---
    mkdir -p "$ash_work/rcfg"
    rm -f "$ash_work/rcfg/rclone.conf"
    cfg_out="$(docker run --rm \
        -v "$REPO_DIR/scripts:/scripts:ro" \
        -v "$ash_bin:/stub:ro" \
        -v "$ash_work:/work" \
        -e "PATH=/stub:/usr/local/bin:/usr/bin:/bin" \
        -e BPP_RCLONE_CONFIG=/work/rcfg/rclone.conf \
        "$ASH_IMAGE" /scripts/rclone-config.sh 2>&1)" && cfg_rc=0 || cfg_rc=$?
    assert_eq "0" "$cfg_rc" "rclone-config.sh dochodzi do konca pod busybox ash"
    show_ash_output_on_fail "$cfg_rc" "$cfg_out" "rclone-config.sh"
fi

# ==========================================================================
# 7. bpp_container - adresowanie kontenerow po labelach compose
# ==========================================================================
echo
echo "7. bpp_container"

# Kontenery adresujemy po labelach, NIE po nazwie: compose generuje nazwy
# (`<projekt>-<usluga>-1`), a `container_name:` w tym repo nie jest ustawiany,
# wiec `docker exec dbserver` po prostu nie zadziala.
. "$REPO_DIR/scripts/lib-container.sh"

cont_bin="$TEST_ROOT/cont-bin"
mkdir -p "$cont_bin"
export DOCKER_LOG="$TEST_ROOT/docker-calls.log"
cat > "$cont_bin/docker" <<'SH'
#!/bin/sh
echo "docker $*" >> "$DOCKER_LOG"
case "$1" in
    ps) [ "${MOCK_NO_CONTAINER:-0}" = "1" ] || printf 'abc123\n' ;;
esac
exit 0
SH
chmod +x "$cont_bin/docker"

OLD_PATH="$PATH"; PATH="$cont_bin:$PATH"
export COMPOSE_PROJECT_NAME=testproj

: > "$DOCKER_LOG"
got="$(bpp_container dbserver)"
assert_eq "abc123" "$got" "bpp_container zwraca ID kontenera"
assert_contains "$(cat "$DOCKER_LOG")" \
    "label=com.docker.compose.project=testproj" "filtruje po projekcie"
assert_contains "$(cat "$DOCKER_LOG")" \
    "label=com.docker.compose.service=dbserver" "filtruje po usludze"
# `head` bylby konsumentem POTOKU (docker ps | head -1), nigdy argumentem
# samego `docker` - wiec zadna implementacja nie zostawilaby "head -1" w tym
# logu wywolan, a poprzednia wersja tej asercji nie mogla NIGDY pasc. Pilnujemy
# wiec kontraktu tam, gdzie faktycznie zyje: w zrodle lib-container.sh - kodzie,
# nie komentarzach (plik CELOWO tlumaczy "head -1" slowem w komentarzu, wiec
# surowy grep po calej tresci zapaliby sie na wlasnym uzasadnieniu).
LIBC_CODE="$(grep -v '^[[:space:]]*#' "$REPO_DIR/scripts/lib-container.sh")"
assert_not_contains "$LIBC_CODE" "head -" \
    "lib-container.sh nie uzywa head w potoku (SIGPIPE pod pipefail)"
assert_contains "$LIBC_CODE" "sed -n '1p'" \
    "lib-container.sh uzywa sed -n '1p' zamiast head"

: > "$DOCKER_LOG"
rc=0; MOCK_NO_CONTAINER=1 bpp_container dbserver >/dev/null || rc=$?
assert_eq "1" "$rc" "brak kontenera -> status 1, nie cichy sukces"

PATH="$OLD_PATH"; unset MOCK_NO_CONTAINER COMPOSE_PROJECT_NAME

# ==========================================================================
# 8. notify_rollbar przez appservera
# ==========================================================================
echo
echo "8. notify_rollbar przez appservera"

# Orkiestrator (docker:cli) nie ma curl ani jq - notyfikacja idzie przez
# `docker exec` w appserverze (python z jego wlasnego env_file czyta token).
: > "$RECORD"
MOCK_YM=2026-08 ROLLBAR_TOKEN_ENV=1 run_cycle
assert_eq "0" "$CYCLE_RC" "udany cykl z tokenem Rollbara nadal konczy sie sukcesem"
assert_contains "$(cat "$RECORD")" "service=appserver" \
    "notyfikacja celuje w appservera"

# Martwy appserver (docker ps go widzi, ale `docker exec` pada) nie moze
# sklobrowac kodu wyjscia ani urwac trapa EXIT w polowie. ROLLBAR_TOKEN_ENV=1
# jest tu KONIECZNE (inaczej niz w draftowej wersji tego kroku) - bez tokenu
# notify_rollbar wraca na wczesnym "skip" i sciezka docker-exec-appserver
# nigdy sie nie wykona, a asercja przeszlaby nawet po wyjeciu `|| true`.
# MOCK_FAIL_ON=exec-appserver zwraca z atrapy dockera kod 42 (NIE 1) - dzieki
# temu ta asercja realnie odroznia "notify_rollbar polkniete" (kod zostaje
# na 1, czyli na kodzie z fail("pg_dump",1)) od "notify_rollbar sklobrowalo
# trap" (kod zmienia sie na 42). Zweryfikowane mutacyjnie w raporcie zadania.
: > "$RECORD"
MOCK_YM=2026-08 ROLLBAR_TOKEN_ENV=1 MOCK_FAIL_ON=exec-appserver MOCK_FAIL_ON_STEP=pg_dump run_cycle
assert_eq "1" "$CYCLE_RC" "padly appserver NIE zmienia kodu wyjscia (1, nie sklobrowane)"
assert_contains "$(cat "$CYCLE_LOG")" "FAIL: pg_dump" \
    "log nadal pokazuje prawdziwa przyczyne (pg_dump), nie notyfikacje"

# 8b. notify_sentry (GlitchTip) - ten sam kontrakt co notify_rollbar.
echo
echo "8b. notify_sentry przez appservera"
: > "$RECORD"
MOCK_YM=2026-08 run_cycle
assert_contains "$(cat "$CYCLE_LOG")" "sentry: skip (SENTRY_DSN not set)" \
    "bez SENTRY_DSN notify_sentry jest no-opem"
assert_not_contains "$(cat "$RECORD")" "<sentry-store>" \
    "bez SENTRY_DSN zadnego wywolania pythona dla GlitchTipa"

: > "$RECORD"
MOCK_YM=2026-08 SENTRY_DSN_ENV="https://klucz@glitchtip.example/1" run_cycle
assert_eq "0" "$CYCLE_RC" "udany cykl z SENTRY_DSN konczy sie sukcesem"
assert_contains "$(cat "$RECORD")" "python - <sentry-store>" \
    "notify_sentry podaje scripts/sentry-store.py pythonowi w appserverze"
assert_contains "$(cat "$CYCLE_LOG")" "sentry: http=200" \
    "odpowiedz GlitchTipa trafia do logu cyklu"

# GlitchTip to tracker problemow: czysty sukces NIE zaklada zgloszenia
# (26.11 kazdy host kazdej nocy dawal nowe "Backup OK on ..."). Cykl z uwagami
# idzie jako warning, bledy jako error - oba ze STALYM fingerprintem, zeby
# kolejne noce dopisywaly sie do jednego zgloszenia zamiast zakladac nowe.
# Domyslny run_cycle ma adnotacje obrazy=BRAK-MOUNTU (brak /repo) - czysty
# sukces wymaga wylaczonego archiwum obrazow.
: > "$RECORD"
MOCK_YM=2026-08 SENTRY_DSN_ENV="https://klucz@glitchtip.example/1" \
    IMAGES_FILE="DJANGO_BPP_BACKUP_IMAGES_ENABLED=0" run_cycle
assert_eq "0" "$CYCLE_RC" "czysty sukces z SENTRY_DSN: exit 0"
assert_not_contains "$(cat "$RECORD")" "<sentry-store>" \
    "MUTACYJNY: czysty sukces NIE idzie do GlitchTipa (nowe zgloszenie co noc)"
assert_contains "$(cat "$CYCLE_LOG")" "sentry: sukces bez uwag - bez zgloszenia" \
    "czysty sukces: log mowi, dlaczego GlitchTip pominiety"

: > "$RECORD"
STUB_IMG8B="$TEST_ROOT/images-archive-rezerwa-8b.sh"
printf '#!/bin/sh\necho "REZERWA wolne=13G zajete=78%%"\nexit 8\n' > "$STUB_IMG8B"
MOCK_YM=2026-08 SENTRY_DSN_ENV="https://klucz@glitchtip.example/1" \
    REPO_DIR_ENV="$TEST_ROOT" IMAGES_SCRIPT_ENV="$STUB_IMG8B" run_cycle
rec="$(cat "$RECORD")"
assert_eq "0" "$CYCLE_RC" "sukces z uwagami: exit 0"
assert_contains "$rec" "python - <sentry-store>" \
    "MUTACYJNY: obrazy=ZA-MALO-MIEJSCA dalej trafia do GlitchTipa"
assert_contains "$rec" "BPP_SENTRY_LEVEL=warning" "sukces z uwagami: poziom warning"
assert_contains "$rec" "BPP_SENTRY_FINGERPRINT=backup-cycle,uwagi,test.example " \
    "sukces z uwagami: staly fingerprint per host (bez rozmiarow i czasu)"

: > "$RECORD"
MOCK_YM=2026-08 SENTRY_DSN_ENV="https://klucz@glitchtip.example/1" \
    MOCK_FAIL_ON_STEP=pg_dump run_cycle
rec="$(cat "$RECORD")"
assert_eq "1" "$CYCLE_RC" "fail z SENTRY_DSN: exit 1"
assert_contains "$rec" "BPP_SENTRY_LEVEL=error" "fail: poziom error"
assert_contains "$rec" "BPP_SENTRY_FINGERPRINT=backup-cycle,fail,test.example,pg_dump " \
    "fail: fingerprint per host i krok (koncowka logu nie rozbija grupy)"

# Padly appserver: kod wyjscia zostaje 1 (pg_dump), nie 42 z atrapy dockera.
: > "$RECORD"
MOCK_YM=2026-08 SENTRY_DSN_ENV="https://klucz@glitchtip.example/1" MOCK_FAIL_ON=exec-appserver MOCK_FAIL_ON_STEP=pg_dump run_cycle
assert_eq "1" "$CYCLE_RC" "padly appserver przy notify_sentry NIE zmienia kodu wyjscia"

# ==========================================================================
# 9. fail() przy zepsutym zapisie logu (profil: pelny dysk)
# ==========================================================================
echo
echo "9. fail() przy zepsutym logu"

# Spec §4 kontrakt 1: kazda komenda w sciezce awaryjnej ma `|| true`.
# Realny wyzwalacz to pelny dysk: `tar czf` pada z braku miejsca, rusza
# fail "db-tar" 1, a `log` pada z TEGO SAMEGO powodu (pisze przez tee do
# pliku na tym samym dysku). Bez `|| true` `set -e` urywa funkcje na `log`:
# notyfikacja NIE wychodzi (choc kanal docker exec appserver -> HTTPS dysku
# nie potrzebuje i jest sprawny), `exit "$code"` nie zostaje osiagniety,
# a kod wyjscia jest klobrowany na 1. Dokladnie profil "lokalne kopie sa,
# o awarii nikt sie nie dowie".
#
# Test uruchamia PRAWDZIWA definicje fail() wycieta z backup-cycle.sh
# w harnessie odtwarzajacym warunki skryptu (set -eu -o pipefail,
# trap '' PIPE) z padajacym `log`. Grep po zrodle by tego nie przypial:
# `|| true` moze zniknac z jednej linii, a wzorzec dalej bedzie w pliku.
FAIL_FN="$(awk '/^fail\(\) \{/{f=1} f{print} f && /^\}/{exit}' "$CYCLE")"
if [ -z "$FAIL_FN" ]; then
    fail "nie udalo sie wyciac fail() z backup-cycle.sh (zmienil sie uklad pliku?)"
else
    pass "definicja fail() wycieta z backup-cycle.sh do harnessu"
fi

FAIL_HARNESS="$TEST_ROOT/fail-harness.sh"
NOTIFY_MARKER="$TEST_ROOT/notify-called"
HC_MARKER="$TEST_ROOT/hc-called"
rm -f "$NOTIFY_MARKER" "$HC_MARKER"
{
    printf '%s\n' 'set -eu'
    printf '%s\n' 'set -o pipefail'
    printf '%s\n' "trap '' PIPE"
    printf '%s\n' 'LOG=/dev/null'
    printf '%s\n' 'BPP_INTENDED_EXIT=0'
    # log pada jak przy ENOSPC: status bledny.
    printf '%s\n' 'log() { return 1; }'
    # Atrapa notify CELOWO zwraca 1 (choc prawdziwa gwarantuje 0): dzieki
    # temu test pilnuje `|| true` na OBU liniach fail() - bez tego wyjecie
    # `|| true` z linii notify_rollbar byloby niewykrywalne.
    printf 'notify_rollbar() { : > "%s"; return 1; }\n' "$NOTIFY_MARKER"
    printf 'notify_healthchecks() { : > "%s"; return 1; }\n' "$HC_MARKER"
    printf '%s\n' "$FAIL_FN"
    printf '%s\n' 'fail "rclone-copy" 3'
} > "$FAIL_HARNESS"

FAIL_HARNESS_RC=0
bash "$FAIL_HARNESS" >/dev/null 2>&1 || FAIL_HARNESS_RC=$?
assert_eq "3" "$FAIL_HARNESS_RC" \
    "MUTACYJNY: zepsuty log nie klobruje kodu wyjscia fail() (3, nie 1)"
if [ -f "$NOTIFY_MARKER" ]; then
    pass "MUTACYJNY: notyfikacja Rollbar wychodzi mimo zepsutego logu"
else
    fail "notify_rollbar w ogole sie nie wykonal - zepsuty log urwal fail()"
fi
if [ -f "$HC_MARKER" ]; then
    pass "MUTACYJNY: ping /fail do Healthchecks wychodzi mimo zepsutego logu i padajacego Rollbara"
else
    fail "notify_healthchecks w ogole sie nie wykonal - fail() urwany przed pingiem"
fi

# ==========================================================================
# 10. Heartbeat Healthchecks.io (notify_healthchecks)
# ==========================================================================
echo
echo "10. heartbeat Healthchecks.io"

# Bez klucza: zero wywolan wget (funkcja wylaczona, jak Rollbar bez tokenu).
MOCK_YM=2026-08 HC_KEY_ENV="" run_cycle
assert_eq "0" "$CYCLE_RC" "bez klucza Healthchecks cykl konczy sie sukcesem"
assert_not_contains "$(cat "$RECORD")" "wget " "bez klucza Healthchecks: zadnego pingu"

# Z kluczem, udany cykl: /start na poczatku, potem ping sukcesu z podsumowaniem.
MOCK_YM=2026-08 HC_KEY_ENV="kluczTEST" run_cycle
rec="$(cat "$RECORD")"
assert_eq "0" "$CYCLE_RC" "udany cykl z kluczem Healthchecks: sukces"
assert_contains "$rec" "wget https://hc-ping.com/kluczTEST/test-example-backup/start?create=1" \
    "ping /start na adres z kluczem i slugiem <hostname>-backup (kropki -> '-')"
assert_contains "$rec" "wget https://hc-ping.com/kluczTEST/test-example-backup?create=1 body=Backup OK on test.example" \
    "ping sukcesu z podsumowaniem cyklu w tresci"
assert_not_contains "$rec" "/fail" "udany cykl nie wysyla /fail"
# Kolejnosc: /start przed pg_dump, sukces po rclone copy. Inaczej Healthchecks
# mierzylby zly czas albo raportowal sukces przed wysylka.
order="$(awk '
    /^wget .*\/start\?create=1/      { print "start"; next }
    /^docker exec cid-dbserver/       { print "pg_dump"; next }
    /^copy /                          { print "rclone-copy"; next }
    /^wget .*-backup\?create=1/       { print "sukces"; next }
' "$RECORD")"
assert_eq "start
pg_dump
rclone-copy
sukces" "$order" "kolejnosc: /start -> pg_dump -> rclone copy -> sukces"
assert_not_contains "$(cat "$CYCLE_LOG")" "kluczTEST" "ping key NIE trafia do logu"

# Nieudany krok krytyczny: /fail z nazwa kroku, kod wyjscia kroku zachowany.
MOCK_YM=2026-08 HC_KEY_ENV="kluczTEST" MOCK_FAIL_ON=copy run_cycle
rec="$(cat "$RECORD")"
assert_eq "3" "$CYCLE_RC" "rclone-copy pada: kod 3 mimo heartbeatu"
assert_contains "$rec" "test-example-backup/fail?create=1 body=step=rclone-copy exit=3" \
    "ping /fail z nazwa kroku i kodem wyjscia"
assert_not_contains "$rec" "test-example-backup?create=1" "nieudany cykl nie wysyla pingu sukcesu"

# Brak sieci: kazdy ping pada, a backup MUSI dalej byc sukcesem (exit 0).
MOCK_YM=2026-08 HC_KEY_ENV="kluczTEST" MOCK_FAIL_ON=wget run_cycle
assert_eq "0" "$CYCLE_RC" "MUTACYJNY: padniety ping (brak sieci) nie zmienia wyniku udanego backupu"
assert_eq "6" "$(grep -c '^wget ' "$RECORD")" "nieudany ping: 3 proby dla /start i 3 dla sukcesu"
assert_contains "$(cat "$CYCLE_LOG")" "healthchecks: ping /ok nieudany po 3 probach" \
    "nieudany ping zostawia ostrzezenie w logu"

# Multi-host: brak DJANGO_BPP_HOSTNAME, jest tylko lista HOSTNAMES. Slug z
# pierwszej domeny - inaczej wszystkie takie instalacje pisalyby do jednej
# kontroli `unknown-backup` i maskowaly sobie nawzajem brak backupu.
MOCK_YM=2026-08 HC_KEY_ENV="kluczTEST" HOSTNAME_ENV="" HOSTNAMES_ENV=" a.example.org, b.example.org" run_cycle
rec="$(cat "$RECORD")"
assert_contains "$rec" "wget https://hc-ping.com/kluczTEST/a-example-org-backup/start?create=1" \
    "multi-host: slug z pierwszej domeny DJANGO_BPP_HOSTNAMES"
assert_not_contains "$rec" "unknown-backup" "multi-host: zadnej kontroli unknown-backup"

# Brak sieci przy nieudanym kroku: kod wyjscia kroku zostaje (trap nie klobrowany).
MOCK_YM=2026-08 HC_KEY_ENV="kluczTEST" MOCK_FAIL_ON=wget MOCK_FAIL_ON_STEP=pg_dump run_cycle
assert_eq "1" "$CYCLE_RC" "MUTACYJNY: padniety ping /fail nie klobruje kodu wyjscia pg_dump (1)"

# ==========================================================================
# 11. Wylacznik nocnego cyklu (DJANGO_BPP_BACKUP_ENABLED)
# ==========================================================================
# Kontrakt: wylaczony cykl konczy sie exit 0 PRZED czymkolwiek - zero
# pg_dump, rclone, docker exec (Rollbar/GlitchTip idzie przez appservera)
# i wget (Healthchecks). Brak zmiennej = wlaczony (stare .env bez zmian),
# literowka = ostrzezenie + wlaczony. Wszystkie notyfikacje sa tu WLACZONE
# (token, DSN, ping key), zeby "zero wywolan" znaczylo cos wiecej niz
# "notify i tak bylby no-opem".
echo
echo "11. wylacznik nocnego backupu (DJANGO_BPP_BACKUP_ENABLED)"

# Brak zmiennej (stare .env) - cykl idzie normalnie, z notyfikacjami.
MOCK_YM=2026-08 ROLLBAR_TOKEN_ENV=1 SENTRY_DSN_ENV="https://k@example.invalid/1" \
    HC_KEY_ENV="kluczTEST" run_cycle
rec="$(cat "$RECORD")"
assert_eq "0" "$CYCLE_RC" "brak zmiennej: cykl konczy sie sukcesem"
assert_contains "$rec" "pg_dump" "brak zmiennej: pg_dump wykonany (backwards-compat)"
assert_contains "$rec" "copy " "brak zmiennej: rclone copy wykonany"
assert_not_contains "$(cat "$CYCLE_LOG")" "DJANGO_BPP_BACKUP_ENABLED" \
    "brak zmiennej: zadnego komunikatu o wylaczniku"

for wartosc in 0 nie NIE false No off; do
    MOCK_YM=2026-08 ROLLBAR_TOKEN_ENV=1 SENTRY_DSN_ENV="https://k@example.invalid/1" \
        HC_KEY_ENV="kluczTEST" BACKUP_ENABLED_FILE="DJANGO_BPP_BACKUP_ENABLED=$wartosc" run_cycle
    assert_eq "0" "$CYCLE_RC" "=$wartosc: exit 0"
    assert_eq "" "$(cat "$RECORD")" \
        "MUTACYJNY =$wartosc: zero wywolan (pg_dump/rclone/docker exec/wget)"
done
assert_eq "1" "$(wc -l < "$CYCLE_LOG" | tr -d ' ')" "wylaczony: dokladnie jedna linia na wyjsciu"
assert_contains "$(cat "$CYCLE_LOG")" "backup wylaczony przez DJANGO_BPP_BACKUP_ENABLED=off - pomijam cykl" \
    "wylaczony: linia z nazwa zmiennej i wartoscia"
assert_contains "$(cat "$CYCLE_WORK/backup-cycle.log")" "pomijam cykl" \
    "wylaczony: ta sama linia w pliku logu cyklu"
if [ -z "$(ls -A "$CYCLE_WORK/backup")" ]; then
    pass "wylaczony: zadnego pliku w katalogu backupow"
else
    fail "wylaczony: w katalogu backupow cos powstalo: $(ls -A "$CYCLE_WORK/backup")"
fi

# Formy, ktore operator moze wpisac do .env (cudzyslowy, CRLF z Windows).
for linia in 'DJANGO_BPP_BACKUP_ENABLED="nie"' "DJANGO_BPP_BACKUP_ENABLED='0'" \
        $'DJANGO_BPP_BACKUP_ENABLED=nie\r'; do
    MOCK_YM=2026-08 BACKUP_ENABLED_FILE="$linia" run_cycle
    assert_eq "" "$(cat "$RECORD")" "wylaczony przez $(printf '%q' "$linia")"
done

# Ostatnie wystapienie wygrywa (jak w dotenv Compose).
MOCK_YM=2026-08 BACKUP_ENABLED_FILE=$'DJANGO_BPP_BACKUP_ENABLED=nie\nDJANGO_BPP_BACKUP_ENABLED=tak' run_cycle
assert_contains "$(cat "$RECORD")" "pg_dump" "dwa wpisy: ostatni (tak) wygrywa"

# Wlaczony jawnie - bez ostrzezen.
for wartosc in tak 1 TRUE yes on ""; do
    MOCK_YM=2026-08 BACKUP_ENABLED_FILE="DJANGO_BPP_BACKUP_ENABLED=$wartosc" run_cycle
    assert_eq "0" "$CYCLE_RC" "='$wartosc': cykl idzie"
    assert_not_contains "$(cat "$CYCLE_LOG")" "nieznana wartosc" "='$wartosc': bez ostrzezenia"
done

# Smieci: ostrzezenie, ale backup idzie (literowka nie wylacza backupu).
MOCK_YM=2026-08 BACKUP_ENABLED_FILE="DJANGO_BPP_BACKUP_ENABLED=wylacz" run_cycle
assert_eq "0" "$CYCLE_RC" "smieci: cykl konczy sie sukcesem"
assert_contains "$(cat "$RECORD")" "pg_dump" "MUTACYJNY smieci: backup idzie (bezpieczny default)"
assert_contains "$(cat "$CYCLE_LOG")" "nieznana wartosc DJANGO_BPP_BACKUP_ENABLED=wylacz" \
    "smieci: ostrzezenie w logu"
assert_contains "$(cat "$CYCLE_WORK/backup-cycle.log")" "nieznana wartosc" \
    "smieci: ostrzezenie trafia tez do pliku logu (nie ginie przy jego zerowaniu)"

# Reczne `make backup-cycle` (BPP_BACKUP_CYCLE_FORCE=1) omija wylacznik.
MOCK_YM=2026-08 FORCE_ENV=1 BACKUP_ENABLED_FILE="DJANGO_BPP_BACKUP_ENABLED=nie" run_cycle
assert_eq "0" "$CYCLE_RC" "FORCE: cykl konczy sie sukcesem"
assert_contains "$(cat "$RECORD")" "pg_dump" "MUTACYJNY FORCE: reczne wywolanie robi backup mimo wylacznika"
assert_contains "$(cat "$CYCLE_LOG")" "wywolanie reczne" "FORCE: odnotowane w logu"

# Kontener bez mountu /configs (sprzed `make up`): wartosc z srodowiska.
MOCK_YM=2026-08 CONFIG_SRC_MODE=missing BACKUP_ENABLED_ENV=0 run_cycle
assert_eq "0" "$CYCLE_RC" "bez /configs: exit 0"
assert_eq "" "$(cat "$RECORD")" "bez /configs: wylacznik czytany ze srodowiska"

# Plik wygrywa ze srodowiskiem: srodowisko to migawka env_file z ostatniego
# `make up`. Operator, ktory usunal wylacznik z .env (wlaczyl backup z
# powrotem), nie moze dalej miec backupu wylaczonego do nastepnego deployu.
MOCK_YM=2026-08 BACKUP_ENABLED_ENV=0 run_cycle
assert_contains "$(cat "$RECORD")" "pg_dump" \
    "MUTACYJNY: .env bez wylacznika wygrywa ze stara migawka env (=0)"
MOCK_YM=2026-08 BACKUP_ENABLED_ENV=tak BACKUP_ENABLED_FILE="DJANGO_BPP_BACKUP_ENABLED=nie" run_cycle
assert_eq "" "$(cat "$RECORD")" "wylaczenie w .env dziala bez make up (env kontenera jeszcze =tak)"

# ==========================================================================
# 12. Archiwum obrazow (krok 2c) i jego wysylka (krok 4b)
# ==========================================================================
# Kontrakty: (a) blad archiwum NIGDY nie zmienia kodu wyjscia cyklu - tylko
# adnotacja `obrazy=...`; (b) zestawy jada do WLASNEGO katalogu REMOTE:obrazy/,
# a z miesiecznej wysylki sa wykluczone (inaczej 1-1,5 GB duplikatu w kazdym
# miesiacu i kasowanie jedynego zestawu przez retencje miesieczna); (c) tylko
# `copy`, nigdy `sync`; (d) rotacja zdalna: N najnowszych, jeden zestaw na
# cykl, tylko po udanej wysylce; (e) wylacznik w .env dziala bez `make up`;
# (f) domyslnie WLACZONE, a rezerwa dysku (exit 8) to adnotacja, nie blad.
echo
echo "12. archiwum obrazow (krok 2c) i wysylka REMOTE:obrazy/ (krok 4b)"

# Brak zmiennej w .env = WLACZONE (przed zapchaniem dysku chroni rezerwa,
# exit 8 z images-archive.sh), literowka tez = wlaczone.
MOCK_YM=2026-08 REPO_DIR_ENV="$TEST_ROOT" run_cycle
assert_not_contains "$(cat "$CYCLE_LOG")" "obrazy=wylaczone" "MUTACYJNY: brak zmiennej = archiwum wlaczone"
MOCK_YM=2026-08 REPO_DIR_ENV="$TEST_ROOT" IMAGES_FILE="DJANGO_BPP_BACKUP_IMAGES_ENABLED=tk" run_cycle
assert_not_contains "$(cat "$CYCLE_LOG")" "obrazy=wylaczone" "literowka: archiwum wlaczone"

# Rezerwa dysku (exit 8): cykl OK, czytelna adnotacja z liczbami.
STUB_IMG="$TEST_ROOT/images-archive-rezerwa.sh"
printf '#!/bin/sh\necho "REZERWA wolne=13G zajete=78%%"\nexit 8\n' > "$STUB_IMG"
MOCK_YM=2026-08 REPO_DIR_ENV="$TEST_ROOT" IMAGES_SCRIPT_ENV="$STUB_IMG" run_cycle
assert_eq "0" "$CYCLE_RC" "MUTACYJNY: rezerwa dysku nie zmienia kodu wyjscia"
assert_contains "$(cat "$CYCLE_LOG")" "obrazy=ZA-MALO-MIEJSCA(wolne 13G, zajete 78%)" "rezerwa: adnotacja z liczbami"

# Rotacja lokalna (krok 3) PRZED archiwum obrazow (2c): rezerwa dysku ma
# widziec dysk bez nadmiarowego kompletu kopii. Plus: rotacja nadal tylko po
# udanym backupie bazy (pg_dump pada -> zero kasowania).
log_cyklu="$(cat "$CYCLE_LOG")"
nr_rotacji="$(grep -n 'local rotation:' <<< "$log_cyklu" | cut -d: -f1 | head -1)"
nr_obrazow="$(grep -n 'archiwum obrazow (krok 2c)' <<< "$log_cyklu" | cut -d: -f1 | head -1)"
if [ -n "$nr_rotacji" ] && [ -n "$nr_obrazow" ] && [ "$nr_rotacji" -lt "$nr_obrazow" ]; then
    pass "MUTACYJNY: rotacja lokalna przed archiwum obrazow"
else
    fail "MUTACYJNY: rotacja lokalna przed archiwum obrazow (rotacja: '${nr_rotacji}', obrazy: '${nr_obrazow}')"
fi
MOCK_YM=2026-08 PRE_CONFIG_BACKUPS=9 MOCK_FAIL_ON_STEP=pg_dump run_cycle
assert_eq "1" "$CYCLE_RC" "pg_dump pada: exit 1"
assert_eq "9" "$(find "$CYCLE_WORK/backup" -name 'config-backup-*' | grep -c . || true)" \
    "MUTACYJNY: nieudany backup bazy -> zero rotacji (stare kopie nietkniete)"

# Kontener sprzed `make up` (brak /repo): krok pominiety, cykl OK.
MOCK_YM=2026-08 IMAGES_FILE="DJANGO_BPP_BACKUP_IMAGES_ENABLED=1" run_cycle
assert_eq "0" "$CYCLE_RC" "brak /repo: cykl konczy sie sukcesem"
assert_contains "$(cat "$CYCLE_LOG")" "obrazy=BRAK-MOUNTU(make up)" "brak /repo: adnotacja BRAK-MOUNTU"
assert_contains "$(grep -E '^copy ' "$RECORD" | head -1)" '--exclude /obrazy/**' \
    "MUTACYJNY: wysylka miesieczna wyklucza obrazy/"

# Archiwum pada (atrapa dockera nie umie `docker inspect`) - exit 0, adnotacja.
MOCK_YM=2026-08 REPO_DIR_ENV="$TEST_ROOT" IMAGES_FILE="DJANGO_BPP_BACKUP_IMAGES_ENABLED=1" run_cycle
assert_eq "0" "$CYCLE_RC" "MUTACYJNY: blad archiwum obrazow nie zmienia kodu wyjscia"
assert_contains "$(cat "$CYCLE_LOG")" "obrazy=BLAD(exit=" "blad archiwum: adnotacja BLAD"

# Gotowe zestawy -> copy do REMOTE:obrazy/, rotacja zdalna do 2, jeden na cykl.
MOCK_YM=2026-08 PRE_IMAGE_SETS="20261101-014500" IMAGES_FILE="DJANGO_BPP_BACKUP_IMAGES_ENABLED=1" \
    MOCK_LSF_DIRS=$'20261001-014500/\n20261015-014500/\n20261101-014500/\n20261102-014500/\nobce/' \
    run_cycle
rec="$(cat "$RECORD")"
assert_eq "0" "$CYCLE_RC" "zestawy: cykl OK"
assert_contains "$rec" "copy $CYCLE_WORK/backup/obrazy/ backup_enc:obrazy/" \
    "MUTACYJNY: zestawy ida do backup_enc:obrazy/ (nie do katalogu miesiaca)"
assert_not_contains "$rec" "sync " "MUTACYJNY: zadnego sync"
assert_contains "$rec" "purge backup_enc:obrazy/20261001-014500" \
    "rotacja zdalna: najstarszy zestaw usuniety"
assert_eq "1" "$(grep -c '^purge backup_enc:obrazy/' <<< "$rec" || true)" \
    "MUTACYJNY: maksymalnie jeden zestaw na cykl (nadmiar: 2)"
assert_not_contains "$rec" "purge backup_enc:obrazy/obce" "obce katalogi nietykalne"
assert_contains "$(cat "$CYCLE_LOG")" "usunieto-zdalnie=20261001-014500" "adnotacja o usunieciu"

# Wysylka zestawow pada: brak rotacji, exit 0.
MOCK_YM=2026-08 PRE_IMAGE_SETS="20261101-014500" MOCK_FAIL_COPY_DEST="backup_enc:obrazy/" IMAGES_FILE="DJANGO_BPP_BACKUP_IMAGES_ENABLED=1" \
    MOCK_LSF_DIRS=$'20261001-014500/\n20261015-014500/\n20261101-014500/' run_cycle
assert_eq "0" "$CYCLE_RC" "MUTACYJNY: nieudana wysylka obrazow nie zmienia kodu wyjscia"
assert_not_contains "$(cat "$RECORD")" "purge backup_enc:obrazy/" "nieudana wysylka: zero kasowania"
assert_contains "$(cat "$CYCLE_LOG")" "wysylka=BLAD" "nieudana wysylka: adnotacja"

# Wylacznik w .env: ani archiwum, ani wysylki zestawow.
MOCK_YM=2026-08 PRE_IMAGE_SETS="20261101-014500" REPO_DIR_ENV="$TEST_ROOT" \
    IMAGES_FILE="DJANGO_BPP_BACKUP_IMAGES_ENABLED=0" run_cycle
assert_eq "0" "$CYCLE_RC" "wylaczone: cykl OK"
assert_not_contains "$(cat "$RECORD")" "backup_enc:obrazy/" "wylaczone: zero wysylki zestawow"
assert_contains "$(cat "$CYCLE_LOG")" "obrazy=wylaczone" "wylaczone: adnotacja"

# KEEP_LAST z .env: 3 -> przy 3 zestawach nic do usuniecia.
MOCK_YM=2026-08 PRE_IMAGE_SETS="20261101-014500" IMAGES_FILE=$'DJANGO_BPP_BACKUP_IMAGES_ENABLED=1\nDJANGO_BPP_BACKUP_IMAGES_KEEP_LAST=3' \
    MOCK_LSF_DIRS=$'20261001-014500/\n20261015-014500/\n20261101-014500/' run_cycle
assert_not_contains "$(cat "$RECORD")" "purge backup_enc:obrazy/" "KEEP_LAST=3 z .env: nic do usuniecia"

# Jednostkowo: filtr zestawow i niepoprawne keep.
out="$(printf '%s\n' 20260101-000000 smieci 20260102-000000 2026-08 | rclone_image_sets_to_purge 1)"
assert_eq "20260101-000000" "$out" "image_sets_to_purge: tylko wzorzec YYYYMMDD-HHMMSS, zostaje najnowszy"
out="$(printf '%s\n' 20260101-000000 20260102-000000 | rclone_image_sets_to_purge 0)"
assert_eq "" "$out" "image_sets_to_purge: keep=0 -> nic (nigdy kasowanie wszystkiego)"

echo
echo "=================================="
green "PASS: $PASS"
if [ "$FAIL" -gt 0 ]; then red "FAIL: $FAIL"; exit 1; fi
green "Wszystkie testy przeszly."
