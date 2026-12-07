#!/usr/bin/env bash
set -Eeuo pipefail

# Autotune entrypoint wrapper. Python-free — it shells out to autotune.sh, so it
# runs equally well INSIDE a custom image or BIND-MOUNTED onto the stock
# `postgres` image (no build, no python3). See examples/docker-compose.yml.

# Honour whatever PGDATA the image uses; default to the classic layout. Stock
# postgres:18+ defaults PGDATA to /var/lib/postgresql/18/docker, so we pin it
# and export it, both for our own appends below and for the upstream scripts.
: "${PGDATA:=/var/lib/postgresql/data}"
export PGDATA

# Path to the (Python-free) autotune script. Bind-mounted to /autotune.sh by
# default; override with AUTOTUNE_SCRIPT when mounting it elsewhere.
AUTOTUNE_SCRIPT="${AUTOTUNE_SCRIPT:-/autotune.sh}"

# Zainicjuj bazę danych standardowo (standardowo dla tego obrazu)
/usr/local/bin/docker-ensure-initdb.sh

# Jeżeli postgresql.conf nie zawiera linii "include_if_exists = /postgresql_optimized.conf"
# to dopisz ją na końcu pliku (idempotentnie):
conf="${PGDATA}/postgresql.conf"
grep -qxF "include_if_exists = '/postgresql_optimized.conf'" "$conf" \
  || echo "include_if_exists = '/postgresql_optimized.conf'" >> "$conf"

# Wygeneruj /postgresql_optimized.conf. Dwa tryby:
#  1. Sa ustawienia POSTGRESQL_CONF_<nazwa>=<wartosc> — plik
#     /bpp-postgresql/autotune.env (`make db-autotune` na hoscie) i/lub
#     nadpisania z .env (wygrywaja): przepisujemy je 1:1, bez liczenia
#     i wykrywania (conf-z-env.sh).
#  2. Brak (instalacje sprzed make db-autotune): autotune.sh liczy z cgroup
#     kontenera — dokladnie jak dotad.
# BPP_AUTOTUNE_IGNORE_CONF=1 wymusza tryb 2 (shadow-baza test-upgrade ma inny
# limit RAM niz produkcja, wiec produkcyjne shared_buffers nie pasuja).
CONF_Z_ENV="${CONF_Z_ENV:-/conf-z-env.sh}"
conf_rc=3
if [ "${BPP_AUTOTUNE_IGNORE_CONF:-}" != "1" ] && [ -f "$CONF_Z_ENV" ]; then
  conf_rc=0
  sh "$CONF_Z_ENV" > /postgresql_optimized.conf.tmp || conf_rc=$?
fi
if [ "$conf_rc" -eq 0 ]; then
  mv /postgresql_optimized.conf.tmp /postgresql_optimized.conf
  echo "autotune: ustawienia z make db-autotune / POSTGRESQL_CONF_* ($(grep -c ' = ' /postgresql_optimized.conf) parametrow) — autotune w kontenerze pominiety" >&2
else
  rm -f /postgresql_optimized.conf.tmp
  if [ "$conf_rc" -ne 3 ]; then
    echo "autotune: BLAD conf-z-env.sh (kod $conf_rc) — uzywam autotune.sh" >&2
  fi
  # bez Pythona — czysty shell + awk
  sh "$AUTOTUNE_SCRIPT" > /postgresql_optimized.conf
  if [ "${BPP_AUTOTUNE_IGNORE_CONF:-}" != "1" ]; then
    echo "autotune: strojenie z cgroup kontenera; dysk nie jest mierzony (random_page_cost = domyslne 4.0)." >&2
    echo "autotune: na hoscie uruchom 'make stop && make db-autotune && make up' (docs/konfiguracja/postgresql.md#db-autotune)." >&2
  fi
fi

# Ustawienia BPP niezalezne od sprzetu — na POCZATKU pliku: w postgresql.conf
# wygrywa ostatnie wystapienie parametru, wiec POSTGRESQL_CONF_<nazwa> z .env
# (nizej w pliku) dalej je nadpisuje, np. POSTGRESQL_CONF_jit=on.
#   jit = off — JIT kompiluje zapytania BPP dluzej, niz one sie wykonuja
#   (lista autorow: 234 -> 467 ms), a w zadnym zmierzonym raporcie nie pomogl.
#   Pomiary i warunki powrotu: docs/konfiguracja/postgresql.md#jit
{
  echo "# BPP: ustawienia niezalezne od sprzetu (docs/konfiguracja/postgresql.md#jit)"
  echo "jit = off"
  cat /postgresql_optimized.conf
} > /postgresql_optimized.conf.tmp
mv /postgresql_optimized.conf.tmp /postgresql_optimized.conf

# Na tym etapie NIE ma potrzeby restartu serwera PostgreSQL, ponieważ zatrzymała go procedura
# stop_tempserver z docker-ensure-initdb/docker-entrypoint. Zatem, wystartuj wszystko normalnie
# z parametrami takimi, jak przekazane:

exec /usr/local/bin/docker-entrypoint.sh "$@"
