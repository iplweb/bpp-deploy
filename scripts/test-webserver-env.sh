#!/usr/bin/env bash
# Webserver uruchomiony z PRAWDZIWEJ definicji serwisu w compose.
#
# Po co: test-waf.sh i test-nginx-limits.sh stawiaja obraz CRS przez
# `docker run -e ...` z wlasnorecznie podanymi zmiennymi, wiec zmiana w
# `environment:` webservera jest dla nich niewidoczna. 22.12.2026 pozycja
# `NGINX_WORKER_PROCESSES:` bez wartosci (i bez zmiennej w .env) skasowala
# domyslne `auto` z obrazu — compose przekazuje Dockerowi sama nazwe bez `=`,
# a Docker usuwa wtedy wartosc obrazu. nginx dostal `worker_processes ;`
# i nie wstal na serwerach z autoupdate, a CI bylo zielone.
#
# Sprawdza:
#   1. kazda zmienna, dla ktorej obraz CRS ma wartosc domyslna i ktora jest
#      w `environment:` webservera, renderuje sie z wartoscia (nie pusta)
#      i rowna domyslnej obrazu, gdy .env jej nie ustawia;
#   2. ustawiona w .env wartosc wygrywa z domyslna;
#   3. `docker compose run webserver nginx -t` (z webserver-init, ktory
#      ustawia uprawnienia woluminow) — skrypty startowe obrazu
#      i BPP przechodza, a nginx akceptuje wynikowa konfiguracje.
#
# Wymaga: docker (z compose), jq, openssl.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PROJ="bpp-test-webserver-env-$$"
CFG="$(mktemp -d)"
FAIL=0

pass() { printf '  PASS: %s\n' "$1"; }
fail() { printf '  FAIL: %s\n' "$1"; FAIL=$((FAIL + 1)); }

sprzataj() {
    (cd "$REPO_DIR" && BPP_CONFIGS_DIR="$CFG" docker compose -p "$PROJ" down -v --remove-orphans \
        >/dev/null 2>&1) || echo "uwaga: docker compose down nie powiodl sie (projekt $PROJ)" >&2
    # Pliki w $CFG moga nalezec do roota (zapisy z kontenera).
    if ! rm -rf "$CFG" 2>/dev/null; then
        docker run --rm -v "$CFG:/c" alpine sh -c 'rm -rf /c/* /c/.[!.]*' \
            || echo "uwaga: nie wyczyscilem $CFG" >&2
        rm -rf "$CFG" || echo "uwaga: nie usunalem $CFG" >&2
    fi
}
trap sprzataj EXIT

for k in docker jq openssl; do
    command -v "$k" >/dev/null || { echo "brak: $k" >&2; exit 2; }
done

HOST=bpp-test.example
mkdir -p "$CFG/ssl" "$CFG/letsencrypt"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$HOST" \
    -keyout "$CFG/ssl/key.pem" -out "$CFG/ssl/cert.pem" >/dev/null 2>&1
chmod 644 "$CFG/ssl/key.pem"
# Podsiec paneli inna niz domyslna, zeby nie kolidowac z instalacja na hoscie.
printf 'DJANGO_BPP_HOST_BACKUP_DIR=%s\nDJANGO_BPP_HOSTNAME=%s\nBPP_SIEC_PANELE=10.213.%d\n' \
    "$CFG" "$HOST" $((200 + RANDOM % 40)) > "$CFG/.env"

render() {
    (cd "$REPO_DIR" && BPP_CONFIGS_DIR="$CFG" docker compose -p "$PROJ" config --format json)
}

echo "=== 1. Domyslne obrazu CRS w environment webservera ==="
CONF="$(render)"
IMAGE="$(jq -r '.services.webserver.image' <<<"$CONF")"
docker image inspect "$IMAGE" >/dev/null 2>&1 || docker pull -q "$IMAGE" >/dev/null
IMG_ENV="$(docker image inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$IMAGE")"

INFRA="$REPO_DIR/docker-compose.infrastructure.yml"
sprawdzone=0
while IFS= read -r linia; do
    [ -n "$linia" ] || continue
    k="${linia%%=*}"; v="${linia#*=}"
    # Tylko zmienne wymienione w environment webservera.
    if ! jq -e --arg k "$k" '.services.webserver.environment | has($k)' <<<"$CONF" >/dev/null; then
        continue
    fi
    sprawdzone=$((sprawdzone + 1))
    jest="$(jq -r --arg k "$k" '.services.webserver.environment[$k] // ""' <<<"$CONF")"
    if [ -z "$jest" ] && [ -n "$v" ]; then
        fail "$k: compose nie daje wartosci, a obraz ma domyslne '$v' — pozycja bez wartosci KASUJE domyslna obrazu; wpisz \${$k:-$v}"
        continue
    fi
    # `${K:-x}` w pliku compose = przepisana domyslna obrazu; po zmianie tagu
    # CRS musi sie nadal zgadzac. Inna stala wartosc (np. MODSEC_RULE_ENGINE: On)
    # to swiadome ustawienie BPP — nie porownujemy.
    wpis="$(grep -E "^      $k: \\\$\{$k:-" "$INFRA" || true)"
    if [ -n "$wpis" ]; then
        x="${wpis#*:-}"; x="${x%\}}"
        if [ "$x" = "$v" ]; then
            pass "$k: domyslna w compose = domyslna obrazu ($v)"
        else
            fail "$k: domyslna w compose '$x' != domyslna obrazu '$v' (zmienil sie tag CRS?)"
        fi
    else
        pass "$k=$jest (wartosc ustawiona przez BPP)"
    fi
done <<<"$IMG_ENV"
[ "$sprawdzone" -gt 0 ] || fail "zadna zmienna obrazu nie jest w environment webservera — test nic nie sprawdzil"

echo "=== 2. Wartosc z .env wygrywa z domyslna ==="
printf 'NGINX_WORKER_PROCESSES=3\n' >> "$CFG/.env"
jest="$(render | jq -r '.services.webserver.environment.NGINX_WORKER_PROCESSES')"
if [ "$jest" = "3" ]; then
    pass "NGINX_WORKER_PROCESSES z .env (3)"
else
    fail "NGINX_WORKER_PROCESSES z .env: oczekiwane 3, jest '$jest'"
fi
sed -i.bak '/^NGINX_WORKER_PROCESSES=/d' "$CFG/.env" && rm -f "$CFG/.env.bak"

echo "=== 3. docker compose run webserver nginx -t ==="
# Make eksportuje zmienne z .env (Makefile: export) — tu robimy to samo.
# .env tworzony wyzej w tym skrypcie.
set -a
# shellcheck disable=SC1091
. "$CFG/.env"
set +a
if out="$(cd "$REPO_DIR" && BPP_CONFIGS_DIR="$CFG" docker compose -p "$PROJ" run --rm -T \
        webserver nginx -t 2>&1)"; then
    pass "nginx -t na konfiguracji z compose"
else
    fail "nginx -t nie przeszedl:"
    printf '%s\n' "$out" | tail -20
fi
if grep -q 'worker_processes' <<<"$out" && grep -q 'emerg' <<<"$out"; then
    fail "nginx: blad worker_processes"
fi

echo
if [ "$FAIL" -eq 0 ]; then
    echo "OK"
else
    echo "BLEDY: $FAIL"
    exit 1
fi
