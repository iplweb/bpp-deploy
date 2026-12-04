#!/bin/sh
# conf-z-env.sh — zamienia zmienne POSTGRESQL_CONF_<nazwa>=<wartosc> ze
# srodowiska kontenera na linie postgresql.conf:  <nazwa> = '<wartosc>'
#
# NICZEGO nie liczy ani nie wykrywa. Wartosci liczy host (`make db-autotune`,
# scripts/db-autotune.sh) i zapisuje w $BPP_CONFIGS_DIR/.env; operator moze je
# poprawic albo dopisac dowolny inny parametr tak samo.
#
# Wyjscie: konfiguracja na stdout, kod 0. Kod 3 = brak niepustych zmiennych
# POSTGRESQL_CONF_* (entrypoint wraca wtedy do autotune.sh w kontenerze).
#
# Nazwa: tylko litery, cyfry, '_' i '.' (np. auto_explain.log_min_duration),
# inaczej linia jest pomijana z ostrzezeniem na stderr — nazwa trafia do pliku
# konfiguracyjnego bez cudzyslowu. Wartosc zawsze w apostrofach (PostgreSQL
# przyjmuje tak kazdy typ: '4GB', '1.1', 'on'); apostrof podwajamy, backslash
# tez, wartosc wielolinijkowa jest odrzucana.
set -eu

# awk + ENVIRON: zadnego parsowania wyjscia `env` (wartosci moga miec '=').
awk '
    BEGIN {
        n = 0
        for (k in ENVIRON) {
            if (k !~ /^POSTGRESQL_CONF_/) continue
            v = ENVIRON[k]
            if (v == "") continue
            name = substr(k, 17)
            if (name !~ /^[A-Za-z_][A-Za-z0-9_.]*$/) {
                printf "conf-z-env: pomijam %s — niedozwolona nazwa parametru\n", k > "/dev/stderr"
                continue
            }
            if (index(v, "\n") > 0) {
                printf "conf-z-env: pomijam %s — wartosc wielolinijkowa\n", k > "/dev/stderr"
                continue
            }
            gsub(/\\/, "\\\\", v)
            gsub(/\047/, "\047\047", v)
            lines[++n] = sprintf("%s = \047%s\047", name, v)
        }
        if (n == 0) exit 3
        # sortowanie (deterministyczny plik), insertion sort — n jest male
        for (i = 2; i <= n; i++) {
            t = lines[i]
            for (j = i - 1; j >= 1 && lines[j] > t; j--) lines[j + 1] = lines[j]
            lines[j + 1] = t
        }
        print "# Wygenerowane z POSTGRESQL_CONF_* ($BPP_CONFIGS_DIR/.env, make db-autotune)."
        print "# autotune w kontenerze jest WYLACZONY, bo te zmienne sa ustawione."
        for (i = 1; i <= n; i++) print lines[i]
    }
'
