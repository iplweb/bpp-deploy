#!/bin/bash
# Healthcheck kontenera `grobid` z jednorazową ROZGRZEWKĄ po każdym starcie.
#
# Montowany tylko do odczytu na /opt/bpp/healthcheck.sh (docker-compose.application.yml)
# razem z grobid/rozgrzewka.pdf; obraz grobid/grobid:*-crf ma bash i curl.
#
# Po co: nawet z wczytanymi modelami (GROBID_MODEL_PRELOAD=1) PIERWSZY plik po
# starcie kontenera trwał na produkcji 11–24 s (JIT Javy, natywne biblioteki,
# pdfalto), bez preloadu ~40 s; kolejne ~1 s. Rozgrzewka płaci ten koszt
# zamiast pierwszego użytkownika.
#
# Działanie:
#   1. /api/isalive nie odpowiada → exit 1 (w start_period nie liczy się jako błąd).
#   2. Brak znacznika rozgrzewki dla TEGO startu kontenera → jeden POST
#      syntetycznego PDF-u na /api/processHeaderDocument (ten sam endpoint,
#      którego używa BPP). Sukces → znacznik; porażka → exit 1, następna próba
#      przy kolejnym healthchecku. Kontener jest `healthy` dopiero po rozgrzewce.
#   3. Znacznik jest → już tylko isalive.
#
# Znacznik jest związany z czasem startu PID 1 (pole 22 /proc/1/stat), a nie
# z samym istnieniem pliku: /tmp leży w warstwie zapisywalnej kontenera, która
# PRZEŻYWA `docker restart` (restart: unless-stopped, autoheal). Sam plik w /tmp
# oznaczałby, że po restarcie rozgrzewka już się nie wykona.
set -u

URL="http://127.0.0.1:8070"
PDF="/opt/bpp/rozgrzewka.pdf"

curl -fsS --max-time 5 "$URL/api/isalive" >/dev/null || exit 1

start="$(cut -d' ' -f22 /proc/1/stat)"
znacznik="/tmp/bpp-rozgrzewka-${start}"
[ -f "$znacznik" ] && exit 0

# Brak PDF-u (np. stary checkout z niepełnym mountem) nie może trzymać
# kontenera w `unhealthy` — rozgrzewka to optymalizacja, nie warunek działania.
if [ ! -f "$PDF" ]; then
    echo "brak $PDF - pomijam rozgrzewke"
    touch "$znacznik"
    exit 0
fi

# --max-time ponizej `timeout` healthchecku (150 s), żeby curl skończył sam,
# a nie został zabity. Bez preloadu pierwszy plik czeka na modele (~40 s).
t0="$(date +%s)"
if curl -fsS --max-time 140 -o /dev/null -F "input=@${PDF}" \
        "$URL/api/processHeaderDocument"; then
    rm -f /tmp/bpp-rozgrzewka-*
    touch "$znacznik"
    echo "rozgrzewka OK w $(( $(date +%s) - t0 )) s"
    exit 0
fi
echo "rozgrzewka nieudana po $(( $(date +%s) - t0 )) s"
exit 1
