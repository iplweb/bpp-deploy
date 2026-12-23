#!/usr/bin/env bash
# ============================================================================
# db-autotune.sh — strojenie PostgreSQL (baza w Dockerze) liczone NA HOSCIE
# ============================================================================
#   make db-autotune            # policz i zapisz $BPP_CONFIGS_DIR/postgresql/autotune.env
#   make db-autotune DIR=/sciezka   # zmierz dysk w podanym katalogu
#   make db-autotune FORCE=1    # przyjmij wynik inny niz "szybki" takze przy dzialajacej bazie
#   bash scripts/db-autotune.sh --auto   # krok `make up` (patrz nizej)
#
# Co liczy:
#   * pamiec / WAL / rownoleglosc — dbserver/autotune.sh uruchomiony z RAM-em
#     i rdzeniami PRZYDZIELONYMI bazie: DBSERVER_MEM_LIMIT x POSTGRESQL_RAM_PERCENT
#     i DBSERVER_CPU_LIMIT (te same limity, ktore dostaje kontener; puste =
#     domyslne z compose, 2g i 2.0). Wzorow tu nie ma — jedno zrodlo.
#   * random_page_cost / effective_io_concurrency / maintenance_io_concurrency —
#     z POMIARU dysku, na ktorym lezy wolumen danych PostgreSQL: fio, losowy
#     odczyt 8 kB, kolejka 1, O_DIRECT (z pominieciem cache stron), ~5 s.
#     Mapowanie latencja -> klasa -> parametry: scripts/lib-db-tune.sh.
#
# Wynik: $BPP_CONFIGS_DIR/postgresql/autotune.env — linie
# POSTGRESQL_CONF_<parametr>=<wartosc> pod komentarzem (data, dane wejsciowe,
# pomiar). Plik nalezy w CALOSCI do tego skryptu: kazde uruchomienie pisze go
# od nowa. NIE jest to env_file — dbserver montuje katalog postgresql/ (:ro),
# a dbserver/conf-z-env.sh przepisuje plik 1:1 do postgresql.conf. Brakujacy
# katalog nie psuje `docker compose` (brakujacy env_file by psul, a
# `required: false` wymaga Compose >= 2.24, repo wymaga 2.20).
#
# Nadpisania operatora: POSTGRESQL_CONF_<parametr>=<wartosc> w .env — trafiaja
# do kontenera przez env_file i WYGRYWAJA z plikiem (pusta wartosc = parametr
# wyrzucony, czyli domyslne PostgreSQL). Nie edytuj autotune.env recznie.
#
# Migracja: blok "# >>> make db-autotune ... # <<< make db-autotune" w .env
# (wczesna wersja tej galezi) jest przenoszony do autotune.env i usuwany z .env.
#
# Kiedy wolno mierzyc: jawne `make db-autotune` takze przy DZIALAJACYM BPP (sam
# zapis pliku niczego nie restartuje). Ruch na bazie moze latencje tylko ZAWYZYC,
# wiec klasa "szybki" jest wtedy wiarygodna i zapisujemy ja od razu. Klasa
# "sredni"/"wolny" przy dzialajacej bazie moze byc skutkiem ruchu: plik zostaje
# bez zmian, exit 1 (FORCE=1 = przyjmij mimo to).
#
# --auto (krok `make up`, fail-open — zawsze exit 0):
#   * autotune.env jest -> nic nie mierzy; ostrzega tylko, gdy od pomiaru
#     zmienily sie limity bazy (DBSERVER_MEM_LIMIT itd.);
#   * pliku nie ma, dbserver NIE dziala -> liczy i zapisuje (raz na instalacje);
#   * pliku nie ma, dbserver dziala -> jedna linia ostrzezenia, bez pomiaru
#     (kontener zostaje przy autotune.sh z cgroup — jak dotad);
#   * baza zewnetrzna, nie-Linux, BPP_SKIP_DB_AUTOTUNE=1 -> nic.
#   Nigdy nie pyta o haslo (sudo -n).
#
# fio: brak -> instalacja (apt-get / dnf / zypper; przez sudo, gdy nie root).
# Gdy sie nie da (brak sudo, offline) -> metoda zapasowa: dd z O_DIRECT
# w petli, minus koszt uruchomienia dd (kalibracja na /dev/zero). Mniej
# dokladna (rozroznia HDD / siec / SSD, nie SSD / NVMe), wynik oznaczony.
#
# Hooki testowe: BPP_DB_AUTOTUNE_FIO (nazwa polecenia fio), BPP_DB_AUTOTUNE_LAT_US
# (gotowa latencja zamiast pomiaru), BPP_DB_AUTOTUNE_NO_DOCKER=1, BPP_REPO_ENV.
# ============================================================================
set -uo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
AUTOTUNE="$REPO_DIR/dbserver/autotune.sh"
# shellcheck source=lib-db-tune.sh
. "$REPO_DIR/scripts/lib-db-tune.sh"

ENV_FILE="${BPP_CONFIGS_DIR:-}/.env"
TUNE_DIR="${BPP_CONFIGS_DIR:-}/postgresql"
TUNE_FILE="$TUNE_DIR/autotune.env"
REPO_ENV="${BPP_REPO_ENV:-$REPO_DIR/.env}"
FIO="${BPP_DB_AUTOTUNE_FIO:-fio}"
ZNACZNIK_START="# >>> make db-autotune"
ZNACZNIK_KONIEC="# <<< make db-autotune"
ROZMIAR_MB=256         # plik testowy: tyle zapisujemy losowymi danymi
CZAS_S=5               # czas odczytow

AUTO=0
if [ "${1:-}" = "--auto" ]; then
    AUTO=1
    DIR=""   # DIR/FORCE tylko w jawnym make db-autotune (nie ze srodowiska powloki)
fi

info()  { echo "  $*"; }
uwaga() { echo "  UWAGA: $*" >&2; }
blad() {
    if [ "$AUTO" -eq 1 ]; then
        echo "  db-autotune: pominiety ($1)" >&2
        exit 0
    fi
    echo "BLAD: $1" >&2
    exit 1
}

if [ -z "${BPP_CONFIGS_DIR:-}" ] || [ ! -f "$ENV_FILE" ]; then
    blad "brak $ENV_FILE (BPP_CONFIGS_DIR)"
fi

ma_strojenie() { grep -q '^POSTGRESQL_CONF_' "$TUNE_FILE" 2>/dev/null; }

# --- migracja: blok z .env (wczesna wersja) -> postgresql/autotune.env --------
if grep -q "^$ZNACZNIK_START" "$ENV_FILE"; then
    _blok="$(awk -v s="$ZNACZNIK_START" -v k="$ZNACZNIK_KONIEC" '
        index($0, s) == 1 { w = 1; next } w && $0 == k { w = 0; next } w { print }' "$ENV_FILE")"
    if ! ma_strojenie && grep -q '^POSTGRESQL_CONF_' <<<"$_blok"; then
        if ! { mkdir -p "$TUNE_DIR" \
            && ( umask 022; printf '# Przeniesione z .env (blok make db-autotune) %s\n%s\n' \
                   "$(date '+%Y-%m-%d %H:%M')" "$_blok" > "$TUNE_FILE" ); }; then
            blad "nie moge zapisac $TUNE_FILE"
        fi
    fi
    _tmp="$ENV_FILE.db-autotune.$$"
    ( umask 077
      awk -v s="$ZNACZNIK_START" -v k="$ZNACZNIK_KONIEC" '
          index($0, s) == 1 { w = 1; next } w && $0 == k { w = 0; next } !w { print }' "$ENV_FILE" > "$_tmp"
    ) && cat "$_tmp" > "$ENV_FILE"
    rm -f "$_tmp"
    info "db-autotune: blok strojenia przeniesiony z .env do $TUNE_FILE"
fi

# get VAR [PLIK] — ostatnia wartosc z .env, bez \r i bialych znakow z brzegow
get() {
    grep -E "^$1=" "${2:-$ENV_FILE}" 2>/dev/null | tail -1 | cut -d= -f2- \
        | tr -d '\r' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' || true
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

host_ram_mb() {
    if [ -r /proc/meminfo ]; then
        awk '/^MemTotal:/ { printf "%d", $2 / 1024; exit }' /proc/meminfo
    elif command -v sysctl >/dev/null 2>&1; then
        sysctl -n hw.memsize 2>/dev/null | awk '{ printf "%d", $1 / 1048576 }'
    fi
}
host_nproc() { getconf _NPROCESSORS_ONLN 2>/dev/null || nproc 2>/dev/null || echo 1; }

dbserver_dziala() {  # 0 = dziala, 1 = nie, 2 = nie wiadomo
    [ "${BPP_DB_AUTOTUNE_NO_DOCKER:-}" = "1" ] && return 1
    local out
    out="$(cd "$REPO_DIR" && docker compose ps -q --status running dbserver 2>/dev/null)" || return 2
    [ -n "$out" ] && return 0
    return 1
}

# --- tryb bazy -----------------------------------------------------------------
if [ "$(get BPP_DATABASE_COMPOSE "$REPO_ENV")" = "docker-compose.database.external.yml" ]; then
    [ "$AUTO" -eq 1 ] && exit 0
    blad "baza zewnetrzna — ten host jej nie stroi. Uzyj: make db-autotune-external RAM=... CPU=... [DISK=ssd|siec|hdd]"
fi

# --- wejscie: RAM i rdzenie przydzielone bazie --------------------------------
WEJSCIE=()       # opis do komentarza w .env (i do wykrycia nieaktualnosci)
RAM_MB=""
_force="$(get POSTGRESQL_RAM_THIS_MUCH_GB)"
case "$_force" in ''|*[!0-9]*) _force="" ;; esac
_lim="$(get DBSERVER_MEM_LIMIT)"
_pct="$(get POSTGRESQL_RAM_PERCENT)"; _pct="${_pct:-0.95}"
if [ -n "$_force" ] && [ "$_force" -gt 0 ]; then
    RAM_MB="$_force"   # sic: autotune.sh traktuje te wartosc jako MB
    WEJSCIE+=("POSTGRESQL_RAM_THIS_MUCH_GB=$_force")
    RAM_OPIS="$RAM_MB MB (POSTGRESQL_RAM_THIS_MUCH_GB, w MB)"
else
    _lim_opis="DBSERVER_MEM_LIMIT=${_lim:-2g}"
    [ -n "$_lim" ] || _lim_opis="$_lim_opis(domyslny)"
    if _lim_mb="$(mem_to_mb "${_lim:-2g}")"; then
        _host="$(host_ram_mb)"
        # jak autotune w kontenerze: limit cgroup wiekszy niz RAM hosta nic nie znaczy
        if [ -n "$_host" ] && [ "$_lim_mb" -gt "$_host" ]; then
            uwaga "DBSERVER_MEM_LIMIT ($_lim_mb MB) > RAM hosta ($_host MB) — licze od RAM hosta"
            _lim_mb="$_host"
        fi
        RAM_OPIS="$_lim_opis x $_pct"
    else
        _lim_mb="$(host_ram_mb)"
        [ -n "$_lim_mb" ] || blad "nie da sie odczytac ani DBSERVER_MEM_LIMIT='$_lim', ani RAM hosta"
        echo "  !!! DBSERVER_MEM_LIMIT='$_lim' nieczytelny — licze od CALEGO RAM-u hosta ($_lim_mb MB)." >&2
        echo "  !!! Popraw limit (make configure-resources) i uruchom make db-autotune ponownie." >&2
        RAM_OPIS="RAM hosta $_lim_mb MB x $_pct (DBSERVER_MEM_LIMIT nieczytelny)"
    fi
    RAM_MB="$(LC_ALL=C awk -v m="$_lim_mb" -v p="$_pct" 'BEGIN { printf "%d", m * p }')"
    WEJSCIE+=("$_lim_opis" "POSTGRESQL_RAM_PERCENT=$_pct")
    RAM_OPIS="$RAM_MB MB ($RAM_OPIS)"
fi
[ "$RAM_MB" -ge 256 ] 2>/dev/null || blad "RAM bazy $RAM_MB MB — za malo (minimum 256 MB)"

_nproc="$(get POSTGRESQL_NPROC)"
case "$_nproc" in ''|*[!0-9]*|0) _nproc="" ;; esac
_cpu="$(get DBSERVER_CPU_LIMIT)"
if [ -n "$_nproc" ]; then
    CPU="$_nproc"
    WEJSCIE+=("POSTGRESQL_NPROC=$_nproc")
    CPU_OPIS="$CPU (POSTGRESQL_NPROC)"
else
    _cpu_opis="DBSERVER_CPU_LIMIT=${_cpu:-2.0}"
    [ -n "$_cpu" ] || _cpu_opis="$_cpu_opis(domyslny)"
    # limit CPU jest ulamkowy (2.0, 1.5) -> w gore do pelnego rdzenia
    if CPU="$(printf '%s' "${_cpu:-2.0}" | LC_ALL=C awk '
            /^[0-9]+(\.[0-9]+)?$/ { v = $0 + 0; c = int(v); if (c < v) c++; if (c < 1) c = 1; print c; ok = 1 }
            END { exit ok ? 0 : 1 }')"; then
        _hn="$(host_nproc)"
        [ "$CPU" -gt "$_hn" ] 2>/dev/null && CPU="$_hn"
        CPU_OPIS="$CPU ($_cpu_opis)"
    else
        CPU="$(host_nproc)"
        echo "  !!! DBSERVER_CPU_LIMIT='$_cpu' nieczytelny — licze od WSZYSTKICH rdzeni hosta ($CPU)." >&2
        CPU_OPIS="$CPU (rdzenie hosta; DBSERVER_CPU_LIMIT nieczytelny)"
    fi
    WEJSCIE+=("$_cpu_opis")
fi
WEJSCIE_TXT="${WEJSCIE[*]}"

# --- tryb --auto: czy w ogole cos robic -----------------------------------------
if [ "$AUTO" -eq 1 ]; then
    [ "${BPP_SKIP_DB_AUTOTUNE:-}" = "1" ] && exit 0
    if ma_strojenie; then
        _bylo="$(sed -n 's/^# wejscie: //p' "$TUNE_FILE" | tail -1)"
        if [ -n "$_bylo" ] && [ "$_bylo" != "$WEJSCIE_TXT" ]; then
            uwaga "strojenie PostgreSQL (make db-autotune) liczone dla: $_bylo"
            uwaga "  teraz w .env:                                    $WEJSCIE_TXT"
            uwaga "  -> przelicz: make db-autotune (bez zatrzymywania BPP), potem make up"
        fi
        exit 0
    fi
    [ "$(uname -s)" = "Linux" ] || exit 0
    dbserver_dziala; _st=$?
    if [ "$_st" -eq 0 ]; then
        echo "  db-autotune: brak $TUNE_FILE, a dbserver dziala — nie mierze dysku (wynik bylby zaklocony)." >&2
        echo "               Baza dalej stroi sie sama (autotune.sh). Przy okazji: make db-autotune (bez zatrzymywania BPP)" >&2
        exit 0
    elif [ "$_st" -eq 2 ]; then
        echo "  db-autotune: pominiety (docker compose ps nie odpowiada)" >&2
        exit 0
    fi
    echo "  db-autotune: pierwsze strojenie PostgreSQL na tym hoscie (stack zatrzymany, ~10 s)..."
else
    dbserver_dziala; _st=$?
    [ "$_st" -eq 0 ] && info "dbserver dziala — mierze bez zatrzymywania (ruch na bazie moze latencje tylko zawyzyc)"
fi

SUDO=""
sudo_ok() {  # czy mozemy uzyc sudo (w --auto: bez pytania o haslo)
    command -v sudo >/dev/null 2>&1 || return 1
    if [ "$AUTO" -eq 1 ] || [ ! -t 0 ]; then sudo -n true 2>/dev/null; else return 0; fi
}
sudo_cmd() { if [ "$AUTO" -eq 1 ] || [ ! -t 0 ]; then echo "sudo -n"; else echo "sudo"; fi; }

# --- gdzie leza dane PostgreSQL --------------------------------------------------
# Wolumen postgresql_data: zrodlo mountu /var/lib/postgresql/data kontenera
# dbserver (zatrzymany kontener tez to zna). Swieza instalacja bez kontenera:
# katalog Dockera (tam powstanie wolumen).
sciezka_danych() {
    [ "${BPP_DB_AUTOTUNE_NO_DOCKER:-}" = "1" ] && return 1
    local id src
    id="$(cd "$REPO_DIR" && docker compose ps -a -q dbserver 2>/dev/null | head -1)"
    if [ -n "$id" ]; then
        src="$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/var/lib/postgresql/data"}}{{.Source}}{{end}}{{end}}' "$id" 2>/dev/null)"
        [ -n "$src" ] && { echo "$src"; return 0; }
    fi
    src="$(docker info -f '{{.DockerRootDir}}' 2>/dev/null)"
    [ -n "$src" ] && { echo "$src"; return 0; }
    return 1
}

# Wpis z /proc/self/mountinfo dla sciezki (najdluzszy pasujacy punkt montowania;
# nie wymaga prawa wejscia do katalogu — /var/lib/docker bywa 0710 root).
# Wypisuje: "maj:min<TAB>typ_fs<TAB>zrodlo<TAB>punkt_montowania"
mount_dla() {
    [ -r /proc/self/mountinfo ] || return 1
    awk -v p="$1" '
        {
            mp = $5; gsub(/\\040/, " ", mp)
            for (i = 7; i <= NF; i++) if ($i == "-") break
            if (mp == "/" || p == mp || index(p, mp "/") == 1) {
                if (length(mp) >= best) { best = length(mp); w = $3 "\t" $(i + 1) "\t" $(i + 2) "\t" mp }
            }
        }
        END { if (w == "") exit 1; print w }' /proc/self/mountinfo
}

# Nazwa urzadzenia blokowego w /sys/class/block dla wpisu z mount_dla.
blk_nazwa() {
    local majmin="$1" zrodlo="$2" n d
    if [ -e "/sys/dev/block/$majmin" ]; then
        basename "$(readlink -f "/sys/dev/block/$majmin")"; return 0
    fi
    case "$zrodlo" in
        /dev/mapper/*)
            n="${zrodlo#/dev/mapper/}"
            for d in /sys/block/dm-*; do
                [ "$(cat "$d/dm/name" 2>/dev/null)" = "$n" ] && { basename "$d"; return 0; }
            done ;;
        /dev/*)
            n="$(basename "$(readlink -f "$zrodlo" 2>/dev/null || echo "$zrodlo")")"
            [ -e "/sys/class/block/$n" ] && { echo "$n"; return 0; } ;;
    esac
    return 1
}

# Fizyczne dyski pod urzadzeniem (partycja -> dysk, dm/md/LVM -> slaves).
liscie() {
    local n="$1" d s jest=0
    if [ -e "/sys/class/block/$n/partition" ]; then
        n="$(basename "$(dirname "$(readlink -f "/sys/class/block/$n")")")"
    fi
    for s in /sys/block/"$n"/slaves/*; do
        [ -e "$s" ] || continue
        jest=1; liscie "$(basename "$s")"
    done
    [ "$jest" -eq 0 ] && echo "$n"
}

# Klasa wg sysfs: "nvme" / "ssd" / "hdd" (+ " wirtualny"). Tylko podpowiedz —
# maszyny wirtualne czesto zglaszaja rotational=1 dla dysku na SSD.
opis_dysku() {
    local n="$1" l rot typ wirt out="" agg="" v
    for l in $(liscie "$n" | sort -u); do
        rot="$(cat "/sys/block/$l/queue/rotational" 2>/dev/null || echo '?')"
        case "$l" in nvme*) typ=nvme ;; *) if [ "$rot" = 1 ]; then typ=hdd; elif [ "$rot" = 0 ]; then typ=ssd; else typ='?'; fi ;; esac
        wirt=""
        v="$(cat "/sys/block/$l/device/vendor" "/sys/block/$l/device/model" 2>/dev/null | tr '\n' ' ')"
        case "$l $v" in
            vd*|xvd*|*QEMU*|*VMware*|*VBOX*|*Virtual*|*Msft*|*XENVBD*|*Google*|*Amazon*) wirt=" wirtualny" ;;
        esac
        out="$out $l:$typ$wirt"
        case "$typ" in
            hdd) agg=hdd ;;
            ssd) [ "$agg" = hdd ] || agg=ssd ;;
            nvme) [ -n "$agg" ] || agg=nvme ;;
        esac
        [ -n "$wirt" ] && SYSFS_WIRTUALNY=1
    done
    SYSFS_KLASA="${agg:-?}"
    echo "${out# }"
}

# --- pomiar ----------------------------------------------------------------------
zapewnij_fio() {
    command -v "$FIO" >/dev/null 2>&1 && return 0
    local pm="" s=""
    if command -v apt-get >/dev/null 2>&1; then pm=apt
    elif command -v dnf >/dev/null 2>&1; then pm=dnf
    elif command -v zypper >/dev/null 2>&1; then pm=zypper
    else
        uwaga "brak fio i nie znam menedzera pakietow tego systemu — zainstaluj fio recznie"
        return 1
    fi
    if [ "$(id -u)" -ne 0 ]; then
        if sudo_ok; then s="$(sudo_cmd)"; else
            uwaga "brak fio, a instalacja wymaga roota (sudo niedostepne bez hasla) — zainstaluj: $pm install fio"
            return 1
        fi
    fi
    info "brak fio — instaluje pakiet fio ($pm${s:+, przez $s})..."
    case "$pm" in
        apt)
            # shellcheck disable=SC2086  # $s: puste albo "sudo [-n]"
            $s env DEBIAN_FRONTEND=noninteractive apt-get install -y -q fio >/dev/null 2>&1 \
                || { info "apt-get install nieudany — apt-get update i ponowna proba..."
                     $s apt-get update -q >/dev/null 2>&1
                     $s env DEBIAN_FRONTEND=noninteractive apt-get install -y -q fio >/dev/null 2>&1; } ;;
        dnf)    $s dnf install -y -q fio >/dev/null 2>&1 ;;
        zypper) $s zypper --non-interactive install fio >/dev/null 2>&1 ;;
    esac
    if command -v "$FIO" >/dev/null 2>&1; then
        info "fio zainstalowane: $("$FIO" --version 2>/dev/null)"
        return 0
    fi
    uwaga "instalacja fio nie powiodla sie (brak sieci? brak uprawnien?)"
    return 1
}

# fio: losowy odczyt 8 kB, kolejka 1, O_DIRECT. Plik testowy zaklada samo fio
# (wypelnia go danymi, nie dziurami — dziury czytaja sie "za darmo").
# Wypisuje "latencja_us iops" albo kod 1.
pomiar_fio() {
    local dir="$1" out iops
    # shellcheck disable=SC2086  # $SUDO: puste albo "sudo [-n]"
    out="$($SUDO "$FIO" --name=bpp-dysk --directory="$dir" --filename=bpp-dysk.fio \
        --size="${ROZMIAR_MB}M" --rw=randread --bs=8k --direct=1 --ioengine=psync \
        --iodepth=1 --numjobs=1 --runtime="$CZAS_S" --time_based --minimal 2>&1)" || {
        uwaga "fio zakonczylo sie bledem: $(printf '%s' "$out" | tail -1)"
        return 1
    }
    # terse v3: pole 5 = blad, pole 8 = IOPS odczytu
    iops="$(printf '%s\n' "$out" | awk -F';' 'NF > 8 && $5 == 0 { print int($8); exit }')"
    case "$iops" in ''|0|*[!0-9]*) uwaga "fio: nieczytelny wynik"; return 1 ;; esac
    awk -v i="$iops" 'BEGIN { printf "%d %d", 1000000 / i, i }'
}

# Zapas bez pakietow: GNU dd z iflag=direct, jedno wywolanie na odczyt. Koszt
# fork+exec dd i date (~1 ms) odejmujemy, mierzac te sama petle na /dev/zero.
# Wystarcza do odroznienia HDD (ms) od SSD (dziesiatki-setki us), nie SSD od NVMe.
pomiar_dd() {
    local dir="$1" f="$1/bpp-dysk.dd" bloki n=0 t0 t1 tz0 tz1 off DD=dd
    # Ubuntu 25.10+ ma dd z uutils (Rust) — nie umie O_DIRECT ("IO error:
    # Invalid input"); GNU dd jest tam jako gnudd.
    command -v gnudd >/dev/null 2>&1 && DD=gnudd
    # shellcheck disable=SC2086
    $SUDO "$DD" if=/dev/urandom of="$f" bs=1M count="$ROZMIAR_MB" conv=fsync 2>/dev/null \
        || { uwaga "dd: nie moge zapisac pliku testowego"; return 1; }
    # shellcheck disable=SC2086
    $SUDO "$DD" if="$f" of=/dev/null bs=8192 count=1 iflag=direct 2>/dev/null \
        || { uwaga "dd bez iflag=direct (to nie GNU dd albo system plikow nie obsluguje O_DIRECT)"; return 1; }
    bloki=$(( ROZMIAR_MB * 128 ))
    local offsety
    offsety="$(awk -v b="$bloki" 'BEGIN { srand(); for (i = 0; i < 3000; i++) print int(rand() * b) }')"
    t0=$(date +%s%N)
    while read -r off; do
        # shellcheck disable=SC2086
        $SUDO "$DD" if="$f" of=/dev/null bs=8192 skip="$off" count=1 iflag=direct 2>/dev/null
        n=$((n + 1))
        t1=$(date +%s%N)
        [ $(( (t1 - t0) / 1000000 )) -ge $(( CZAS_S * 1000 )) ] && break
    done <<<"$offsety"
    tz0=$(date +%s%N)
    local i
    for ((i = 0; i < n; i++)); do
        # shellcheck disable=SC2086
        $SUDO "$DD" if=/dev/zero of=/dev/null bs=8192 count=1 2>/dev/null
        tz1=$(date +%s%N)   # ten sam koszt co zegar w petli pomiarowej
    done
    [ "$n" -gt 0 ] || return 1
    awk -v d=$((t1 - t0)) -v z=$((tz1 - tz0)) -v n="$n" \
        'BEGIN { l = (d - z) / n / 1000; if (l < 1) l = 1; printf "%d", l }'
}

# --- dysk: wykrycie + pomiar ------------------------------------------------------
DYSK_OPIS=""; SYSFS_KLASA="?"; SYSFS_WIRTUALNY=0; POMIAR_IOPS=""; METODA=""; LAT_US=""
KLASA=""
TMPDIR_BENCH=""
# shellcheck disable=SC2317  # wolane z trap EXIT
sprzataj() {
    # shellcheck disable=SC2086
    [ -n "$TMPDIR_BENCH" ] && $SUDO rm -rf "$TMPDIR_BENCH"
    return 0
}
trap sprzataj EXIT

if [ "$(uname -s)" != "Linux" ]; then
    uwaga "nie-Linux: dysku nie mierze (dane PostgreSQL leza w maszynie wirtualnej Dockera)"
else
    DANE="${DIR:-}"
    [ -n "$DANE" ] || DANE="$(sciezka_danych)" || DANE="/var/lib/docker"
    DANE="$(readlink -f "$DANE" 2>/dev/null || echo "$DANE")"
    if MNT="$(mount_dla "$DANE")"; then
        IFS=$'\t' read -r _majmin _fstyp _zrodlo _mp <<<"$MNT"
        DYSK_OPIS="$DANE -> $_zrodlo ($_fstyp)"
        if _blk="$(blk_nazwa "$_majmin" "$_zrodlo")"; then
            # bez $( ): opis_dysku ustawia SYSFS_KLASA / SYSFS_WIRTUALNY
            opis_dysku "$_blk" > "${TMPDIR:-/tmp}/bpp-dysk-opis.$$"
            DYSK_OPIS="$DYSK_OPIS, $(cat "${TMPDIR:-/tmp}/bpp-dysk-opis.$$")"
            rm -f "${TMPDIR:-/tmp}/bpp-dysk-opis.$$"
        else
            case "$_fstyp" in
                nfs*|cifs|smb*|ceph|glusterfs|fuse.*) SYSFS_KLASA=siec; DYSK_OPIS="$DYSK_OPIS, dysk sieciowy" ;;
            esac
        fi

        # katalog na plik testowy — na TYM SAMYM systemie plikow co dane. Nie w
        # samym PGDATA (wolumen .../_data): obok, w katalogu wolumenu.
        GDZIE="$DANE"
        [ "$(basename "$DANE")" = "_data" ] && GDZIE="$(dirname "$DANE")"
        if [ -n "${DIR:-}" ]; then
            TMPDIR_BENCH="$(mktemp -d "$DANE/bpp-dysk.XXXXXX" 2>/dev/null)" || uwaga "nie moge pisac w $DANE"
        elif [ -w "$GDZIE" ] || [ "$(id -u)" -eq 0 ]; then
            TMPDIR_BENCH="$(mktemp -d "$GDZIE/bpp-dysk.XXXXXX" 2>/dev/null)"
        fi
        if [ -z "$TMPDIR_BENCH" ] && [ -z "${DIR:-}" ]; then
            for c in "$BPP_CONFIGS_DIR" "$(get DJANGO_BPP_HOST_BACKUP_DIR)" "$REPO_DIR" "${HOME:-}" /var/tmp; do
                if [ -z "$c" ] || [ ! -d "$c" ] || [ ! -w "$c" ]; then continue; fi
                _m="$(mount_dla "$(readlink -f "$c")")" || continue
                [ "$(cut -f1 <<<"$_m")" = "$_majmin" ] || continue
                TMPDIR_BENCH="$(mktemp -d "$c/.bpp-dysk.XXXXXX" 2>/dev/null)" && break
            done
        fi
        if [ -z "$TMPDIR_BENCH" ] && [ -z "${DIR:-}" ] && sudo_ok; then
            SUDO="$(sudo_cmd)"
            info "$DANE niedostepny dla $(id -un) — pomiar przez $SUDO"
            # shellcheck disable=SC2086
            TMPDIR_BENCH="$($SUDO mktemp -d "$GDZIE/bpp-dysk.XXXXXX" 2>/dev/null)" || SUDO=""
        fi
    else
        uwaga "nie znalazlem $DANE w /proc/self/mountinfo"
    fi

    if [ -n "${BPP_DB_AUTOTUNE_LAT_US:-}" ]; then
        LAT_US="$BPP_DB_AUTOTUNE_LAT_US"; METODA="test (BPP_DB_AUTOTUNE_LAT_US)"
    elif [ -z "$TMPDIR_BENCH" ]; then
        uwaga "brak zapisywalnego katalogu na systemie plikow danych PostgreSQL — dysku nie zmierze (uruchom jako root albo podaj DIR=)"
    else
        _wolne_mb="$($SUDO df -Pk "$TMPDIR_BENCH" 2>/dev/null | awk 'NR == 2 { printf "%d", $4 / 1024 }')"
        if [ -n "$_wolne_mb" ] && [ "$_wolne_mb" -lt $(( ROZMIAR_MB * 4 )) ]; then
            uwaga "za malo miejsca na pomiar ($_wolne_mb MB wolnego, potrzeba $(( ROZMIAR_MB * 4 )) MB)"
        else
            info "pomiar dysku: $DYSK_OPIS"
            info "  losowy odczyt 8 kB, kolejka 1, O_DIRECT, plik ${ROZMIAR_MB} MB, ${CZAS_S} s..."
            if zapewnij_fio && _w="$(pomiar_fio "$TMPDIR_BENCH")"; then
                LAT_US="${_w% *}"; POMIAR_IOPS="${_w#* }"
                METODA="fio $("$FIO" --version 2>/dev/null)"
            else
                uwaga "metoda zapasowa (dd w petli) — wynik MNIEJ wiarygodny niz z fio"
                if LAT_US="$(pomiar_dd "$TMPDIR_BENCH")"; then
                    METODA="dd (zapasowa, mniej dokladna)"
                else
                    LAT_US=""
                fi
            fi
        fi
    fi
fi

if [ -n "$LAT_US" ]; then
    KLASA="$(dbtune_class_from_latency_us "$LAT_US")"
    if [ "$AUTO" -eq 0 ] && [ "$_st" -eq 0 ] && [ "$KLASA" != szybki ] && [ "${FORCE:-}" != "1" ]; then
        blad "dysk wyszedl '$KLASA' ($LAT_US us), ale dbserver dziala — to moze byc skutek ruchu na bazie. Nic nie zapisuje.
       Powtorz przy mniejszym ruchu; gdy wynik sie powtarza, przyjmij go: make db-autotune FORCE=1"
    fi
    DYSK_WYNIK="$METODA: srednio $(LC_ALL=C awk -v u="$LAT_US" 'BEGIN { printf "%.2f", u / 1000 }') ms${POMIAR_IOPS:+, $POMIAR_IOPS IOPS} -> klasa $KLASA"
    case "$SYSFS_KLASA:$KLASA" in
        hdd:szybki|hdd:sredni) DYSK_WYNIK="$DYSK_WYNIK (sysfs mowi rotational=1 — typowe w VM, wygrywa pomiar)" ;;
    esac
else
    # bez pomiaru: tylko pewne przypadki z sysfs; reszta = domyslne PostgreSQL
    case "$SYSFS_KLASA" in
        hdd) KLASA=wolny ;;
        nvme|ssd) [ "$SYSFS_WIRTUALNY" -eq 0 ] && KLASA=szybki ;;
    esac
    if [ -n "$KLASA" ]; then
        DYSK_WYNIK="bez pomiaru, tylko sysfs ($SYSFS_KLASA) -> klasa $KLASA"
    else
        DYSK_WYNIK="bez pomiaru — parametry dysku zostaja domyslne PostgreSQL (random_page_cost 4.0)"
    fi
    uwaga "$DYSK_WYNIK"
fi

# --- ustawienia ---------------------------------------------------------------------
AT_LINIE="$(
    POSTGRESQL_MAX_LOCKS_PER_TRANSACTION="$(get POSTGRESQL_MAX_LOCKS_PER_TRANSACTION)" \
    POSTGRESQL_MAX_PRED_LOCKS_PER_TRANSACTION="$(get POSTGRESQL_MAX_PRED_LOCKS_PER_TRANSACTION)" \
    POSTGRESQL_UNSAFE_BUT_FAST="$(get POSTGRESQL_UNSAFE_BUT_FAST)" \
        dbtune_autotune_lines "$RAM_MB" "$CPU" "$AUTOTUNE"
)" || blad "dbserver/autotune.sh nie dziala"
LINIE="$AT_LINIE"
if [ -n "$KLASA" ]; then
    LINIE="$(dbtune_merge_lines "$LINIE" "$(dbtune_disk_settings "$KLASA")")"
fi

# Nadpisania operatora w .env (wygrywaja w kontenerze) — tylko do raportu.
NADPISANE="$(sed -n 's/^POSTGRESQL_CONF_\([A-Za-z0-9_.]*\)=.*/\1/p' "$ENV_FILE" | sort -u | tr '\n' ' ')"

TRESC="# Wygenerowane przez make db-autotune ($(date '+%Y-%m-%d %H:%M')) — plik jest
# w CALOSCI nadpisywany przy kazdym uruchomieniu. Nie edytuj go: wlasne
# wartosci (i dowolne inne parametry PostgreSQL) wpisuj do $ENV_FILE
# jako POSTGRESQL_CONF_<parametr>=<wartosc> — tam wygrywaja z tym plikiem.
# RAM bazy: $RAM_OPIS; rdzenie: $CPU_OPIS
# Dysk: ${DYSK_OPIS:-nieznany}
# Pomiar: $DYSK_WYNIK
# wejscie: $WEJSCIE_TXT"
while IFS= read -r l; do
    [ -n "$l" ] || continue
    TRESC="$TRESC
POSTGRESQL_CONF_${l%% = *}=${l#* = }"
done <<<"$LINIE"

# Caly plik od nowa: tmp + mv w tym samym katalogu (atomowo). 0644 — nie ma
# tu sekretow, a katalog czyta kontener jako bind-mount.
mkdir -p "$TUNE_DIR" || blad "nie moge utworzyc $TUNE_DIR"
tmp="$TUNE_FILE.tmp.$$"
( umask 022; printf '%s\n' "$TRESC" > "$tmp" ) && mv "$tmp" "$TUNE_FILE"
rc=$?
rm -f "$tmp"
[ "$rc" -eq 0 ] || blad "nie udalo sie zapisac $TUNE_FILE"

# Odtworzenie dbservera po zmianie pliku: scripts/infra-files-hash.sh liczy go
# do sumy plikow startowych (label uslugi), a `make up` przelicza ja w
# ensure-config-files — PO kroku db-autotune-auto.

echo
info "Strojenie PostgreSQL zapisane w $TUNE_FILE:"
info "  RAM bazy: $RAM_OPIS; rdzenie: $CPU_OPIS"
info "  Dysk: $DYSK_WYNIK"
grep '^POSTGRESQL_CONF_' "$TUNE_FILE" | sed 's/^/      /'
[ -n "${NADPISANE// /}" ] && info "  Nadpisane w .env (wygrywaja z plikiem): $NADPISANE"
if [ "$AUTO" -eq 0 ]; then
    echo
    if [ "$_st" -eq 0 ]; then
        info "Baza dziala jeszcze na starych ustawieniach. Nowe wejda przy najblizszym wdrozeniu"
        info "(make up / make run / auto-update) — bez dodatkowej przerwy. Nic wiecej nie trzeba robic."
    else
        info "Zastosuj: make up"
    fi
fi
exit 0
