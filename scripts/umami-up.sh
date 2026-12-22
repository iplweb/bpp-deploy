#!/usr/bin/env bash
#
# Statystyki odwiedzin (Umami): start / zatrzymanie / panel.
#   umami-up.sh        - miekki krok make up: stawia Umami albo je zdejmuje, gdy
#                        DJANGO_BPP_UMAMI_ENABLED=0. ZAWSZE konczy sie kodem 0 -
#                        statystyki nie moga zatrzymac wdrozenia BPP.
#   umami-up.sh panel  - make umami-panel: stan + adres panelu.
set -uo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_DIR" || exit 0
DOCKER="${DOCKER:-docker}"
USLUGI="umami-db umami umami-init"

if [ -z "${BPP_CONFIGS_DIR:-}" ] && [ -f .env ]; then
    BPP_CONFIGS_DIR="$(sed -n 's/^BPP_CONFIGS_DIR=//p' .env | tail -n 1 | tr -d "\r\"'")"
fi
ENV_FILE="${BPP_CONFIGS_DIR:-}/.env"

zmienna() {
    sed -n "s/^$1=//p" "$ENV_FILE" 2>/dev/null | tail -n 1 | tr -d "\r\"' "
}

wlaczone() {
    local w
    w="$(zmienna DJANGO_BPP_UMAMI_ENABLED | tr '[:upper:]' '[:lower:]')"
    case "$w" in 0|nie|false|no|off) return 1 ;; esac
    return 0
}

start() {
    if ! wlaczone; then
        # Wolumen umami_data zostaje - ponowne wlaczenie wraca do starych danych.
        # shellcheck disable=SC2086  # lista uslug
        if [ -n "$("$DOCKER" compose ps -aq $USLUGI 2>/dev/null)" ]; then
            echo "Statystyki odwiedzin wylaczone (DJANGO_BPP_UMAMI_ENABLED=0) - zdejmuje Umami, dane zostaja."
            "$DOCKER" compose rm -sf $USLUGI \
                || echo "OSTRZEZENIE: nie udalo sie zdjac Umami (BPP dziala dalej)." >&2
        fi
        return 0
    fi
    echo "Statystyki odwiedzin (Umami)..."
    # Uslugi wymienione z nazwy wlaczaja swoj profil. Bez --wait i bez
    # --force-recreate: baza Umami jest stanowa.
    # shellcheck disable=SC2086  # lista uslug
    if ! "$DOCKER" compose up -d $USLUGI; then
        echo "OSTRZEZENIE: Umami nie wstalo - statystyki odwiedzin nie sa zbierane, BPP dziala normalnie." >&2
        echo "  Sprawdz: make umami-panel" >&2
    fi
    return 0
}

panel() {
    local host
    if ! wlaczone; then
        echo "Statystyki odwiedzin sa wylaczone (DJANGO_BPP_UMAMI_ENABLED=0 w $ENV_FILE)."
        return 1
    fi
    echo "=== Stan ==="
    # shellcheck disable=SC2086  # lista uslug
    "$DOCKER" compose ps -a --format 'table {{.Service}}\t{{.Status}}' $USLUGI
    "$DOCKER" compose logs --no-log-prefix --tail 2 umami-init 2>/dev/null
    if [ -z "$("$DOCKER" compose ps -q umami 2>/dev/null)" ]; then
        echo ""
        echo "Umami nie dziala. Uruchom: make up; logi: docker compose logs umami umami-db" >&2
        return 1
    fi
    host="$(zmienna DJANGO_BPP_HOSTNAMES)"
    host="${host%%,*}"
    [ -n "$host" ] || host="$(zmienna DJANGO_BPP_HOSTNAME)"
    echo ""
    echo "Panel: https://${host:-<adres BPP>}/umami/"
    echo "Logowanie: konto superuzytkownika BPP (bez osobnego hasla)."
}

case "${1:-start}" in
    start) start ;;
    panel) panel ;;
    *) echo "Uzycie: $0 [start|panel]" >&2; exit 2 ;;
esac
