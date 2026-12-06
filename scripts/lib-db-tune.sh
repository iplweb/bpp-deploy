# shellcheck shell=bash
# ============================================================================
# lib-db-tune.sh — wspolne klocki strojenia PostgreSQL liczonego NA HOSCIE
# ============================================================================
# Uzywane przez:
#   scripts/db-autotune.sh           (make db-autotune: baza w Dockerze -> .env)
#   scripts/db-autotune-external.sh  (make db-autotune-external: gotowiec)
#
# Wzory pamieci/WAL/rownoleglosci NIE sa tutaj — zostaja w jednym miejscu,
# dbserver/autotune.sh, uruchamianym z jawnym RAM-em i liczba rdzeni.
# Tutaj jest tylko to, czego autotune.sh nie wie: klasa dysku -> parametry
# planera i prefetchu.
#
# Klasy dysku (pomiar: losowy odczyt 8 kB, kolejka 1, O_DIRECT, srednia latencja):
#
#   klasa    latencja      random_page_cost  effective_io_conc.  maintenance_io_conc.
#   szybki   < 0,5 ms      1.1               200                 100   SSD / NVMe lokalnie
#   sredni   0,5 - 2 ms    1.5               32                  16    wolny SSD, dysk sieciowy (Ceph, SAN, chmura)
#   wolny    >= 2 ms       4.0               2                   10    dysk talerzowy (HDD)
#
# PostgreSQL domyslnie zaklada dysk talerzowy (random_page_cost = 4.0), co na
# SSD zniecheca planera do indeksow. Progi sa zgrubne i zachowawcze: klasa
# zmienia sie skokowo, wiec szum pomiaru (inne kontenery, cache macierzy)
# rzadko przenosi wynik do innej klasy.
# ============================================================================

# Wypisuje "klucz = wartosc" dla klasy dysku (szybki|sredni|wolny). Kod 1 = zla klasa.
dbtune_disk_settings() {
    case "$1" in
        szybki) printf '%s\n' "random_page_cost = 1.1" "effective_io_concurrency = 200" "maintenance_io_concurrency = 100" ;;
        sredni) printf '%s\n' "random_page_cost = 1.5" "effective_io_concurrency = 32" "maintenance_io_concurrency = 16" ;;
        wolny)  printf '%s\n' "random_page_cost = 4.0" "effective_io_concurrency = 2" "maintenance_io_concurrency = 10" ;;
        *) return 1 ;;
    esac
}

# Srednia latencja w mikrosekundach (liczba calkowita) -> klasa dysku.
dbtune_class_from_latency_us() {
    local us="$1"
    case "$us" in ''|*[!0-9]*) return 1 ;; esac
    if [ "$us" -lt 500 ]; then
        echo szybki
    elif [ "$us" -lt 2000 ]; then
        echo sredni
    else
        echo wolny
    fi
}

# Slowo podane przez operatora (DISK=...) -> klasa. Kod 1 = nieznane.
dbtune_normalize_disk_class() {
    case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
        szybki|ssd|nvme) echo szybki ;;
        sredni|siec|sieciowy|network|san|ceph) echo sredni ;;
        wolny|hdd|talerzowy|rotational) echo wolny ;;
        *) return 1 ;;
    esac
}

# Linie "klucz = wartosc" z dbserver/autotune.sh dla RAM (MB) i liczby rdzeni.
# Komentarze autotune'a (o zmiennych srodowiskowych KONTENERA) odcinamy.
# Pozostale knoby autotune'a (POSTGRESQL_MAX_LOCKS_PER_TRANSACTION,
# POSTGRESQL_UNSAFE_BUT_FAST...) przekazuje wywolujacy przez srodowisko.
#   $1 = RAM w MB, $2 = rdzenie, $3 = sciezka do autotune.sh
dbtune_autotune_lines() {
    POSTGRESQL_RAM_THIS_MUCH_GB="$1" POSTGRESQL_NPROC="$2" \
        sh "$3" | grep -E '^[a-z_]+ = '
}

# Scala dwa zestawy "klucz = wartosc": linie z $2 zastepuja te same klucze z $1.
# Nadpisania ida przez ENVIRON, nie `-v`: BSD awk (macOS) nie przyjmuje
# wartosci -v z nowa linia ("newline in string").
dbtune_merge_lines() {
    DBTUNE_NADPIS="$2" awk '
        BEGIN {
            n = split(ENVIRON["DBTUNE_NADPIS"], L, "\n")
            for (i = 1; i <= n; i++) if (L[i] != "") { k = L[i]; sub(/ = .*/, "", k); N[k] = L[i]; kol[++m] = k }
        }
        { k = $0; sub(/ = .*/, "", k); if (k in N) next; print }
        END { for (i = 1; i <= m; i++) print N[kol[i]] }
    ' <<<"$1"
}
