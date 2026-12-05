#!/bin/sh
# conf-z-env.sh — zamienia ustawienia POSTGRESQL_CONF_<nazwa>=<wartosc> na linie
# postgresql.conf:  <nazwa> = '<wartosc>'
#
# Dwa zrodla, NICZEGO nie liczy ani nie wykrywa:
#   1. plik $CONF_PLIK (domyslnie /bpp-postgresql/autotune.env = bind-mount
#      $BPP_CONFIGS_DIR/postgresql/autotune.env) — w calosci pisany przez
#      `make db-autotune` na hoscie (scripts/db-autotune.sh);
#   2. zmienne srodowiskowe POSTGRESQL_CONF_* kontenera (z $BPP_CONFIGS_DIR/.env)
#      — reczne nadpisania operatora; WYGRYWAJA z plikiem. Pusta wartosc w .env
#      (POSTGRESQL_CONF_x=) usuwa parametr z pliku = domyslne PostgreSQL.
#
# Wyjscie: konfiguracja na stdout, kod 0. Kod 3 = zadne zrodlo nic nie ustawia
# (entrypoint wraca wtedy do autotune.sh w kontenerze).
#
# Nazwa: tylko litery, cyfry, '_' i '.' (np. auto_explain.log_min_duration),
# inaczej pomijana z ostrzezeniem na stderr — trafia do pliku bez cudzyslowu.
# Wartosc zawsze w apostrofach (PostgreSQL przyjmuje tak kazdy typ: '4GB',
# '1.1', 'on'); apostrof i backslash sa podwajane.
set -eu

CONF_PLIK="${CONF_PLIK:-/bpp-postgresql/autotune.env}"
[ -r "$CONF_PLIK" ] || CONF_PLIK=/dev/null

# awk + ENVIRON: zadnego parsowania wyjscia `env` (wartosci moga miec '=').
awk -v plik="$CONF_PLIK" '
    function ustaw(k, v, skad,   name) {
        name = substr(k, 17)
        if (name !~ /^[A-Za-z_][A-Za-z0-9_.]*$/) {
            printf "conf-z-env: pomijam %s (%s) — niedozwolona nazwa parametru\n", k, skad > "/dev/stderr"
            return
        }
        if (index(v, "\n") > 0) {
            printf "conf-z-env: pomijam %s (%s) — wartosc wielolinijkowa\n", k, skad > "/dev/stderr"
            return
        }
        W[name] = v; Z[name] = skad
    }
    BEGIN {
        while ((getline l < plik) > 0) {
            sub(/\r$/, "", l)
            if (l !~ /^POSTGRESQL_CONF_[^=]*=/) continue
            k = l; sub(/=.*/, "", k); v = substr(l, length(k) + 2)
            if (v != "") ustaw(k, v, "plik")
        }
        for (k in ENVIRON) {
            if (k !~ /^POSTGRESQL_CONF_/) continue
            if (ENVIRON[k] == "") { delete W[substr(k, 17)]; continue }
            ustaw(k, ENVIRON[k], ".env")
        }
        n = 0
        for (name in W) {
            v = W[name]
            gsub(/\\/, "\\\\", v)
            gsub(/\047/, "\047\047", v)
            lines[++n] = sprintf("%s = \047%s\047", name, v)
            if (Z[name] == ".env") env_n++
        }
        if (n == 0) exit 3
        # sortowanie (deterministyczny plik), insertion sort — n jest male
        for (i = 2; i <= n; i++) {
            t = lines[i]
            for (j = i - 1; j >= 1 && lines[j] > t; j--) lines[j + 1] = lines[j]
            lines[j + 1] = t
        }
        print "# Wygenerowane z POSTGRESQL_CONF_*: $BPP_CONFIGS_DIR/postgresql/autotune.env"
        print "# (make db-autotune) + nadpisania z $BPP_CONFIGS_DIR/.env (" env_n + 0 " parametr(ow))."
        print "# autotune w kontenerze jest WYLACZONY, bo te ustawienia istnieja."
        for (i = 1; i <= n; i++) print lines[i]
    }
'
