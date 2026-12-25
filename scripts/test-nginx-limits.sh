#!/usr/bin/env bash
# SC2016: skrypty dla `klient` sa w apostrofach CELOWO — $K/$U maja sie
#   rozwinac w kontenerze curla, nie tutaj.
# SC2015: `warunek && ok ... || zle ...` jest bezpieczne, bo `ok` zawsze
#   zwraca 0 — `zle` nie odpali sie po udanym `ok`.
# shellcheck disable=SC2016,SC2015
# Test GLOBALNEGO limitu ruchu do appservera (25-render-bpp-limits.sh).
#
# Stawia obraz produkcyjny (owasp/modsecurity-crs, tag z compose, nginx jako uid 101)
# z PRAWDZIWA konfiguracja z defaults/webserver/ przed atrapa appservera
# i sprawdza zachowanie, nie tekst konfiguracji:
#
#   - wartosci domyslne, smiec w .env i "0 = wylaczone" renderuja sie poprawnie
#     i nginx wstaje (smiec NIE moze polozyc strony),
#   - limit tempa jest GLOBALNY: drugi klient z INNEGO IP dostaje 429 po tym,
#     jak pierwszy wyczerpal pule — dokladnie to, czego per-IP nie umial przy
#     scraperze z ~6800 adresow (2026-09-27),
#   - limit rownoleglosci odrzuca nadmiar 429 (nie 503 -> strona "konserwacja"),
#     a WebSockety (Upgrade) sie do niego nie licza,
#   - /static/ zostaje poza limitem,
#   - spowalnianie per IP (BPP_NGINX_IP_*): nadmiar CZEKA zamiast dostac 429,
#     inny IP w tym czasie dostaje odpowiedz od reki, a klient sekwencyjny
#     (jak job z 2026-10-18) przestaje zjadac pule globalna — z kontrola,
#     ze bez spowalniania ten sam scenariusz konczy sie 429 dla drugiego IP.
#
# Nie wymaga .env ani dzialajacej instalacji BPP — tylko dockera.

set -uo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
W="$REPO_DIR/defaults/webserver"
PRZEBIEG="${LIMITS_TEST_SUFFIX:-$$}"
NET="bpp-limits-test-net-$PRZEBIEG"
BACK="bpp-limits-test-appserver-$PRZEBIEG"
FRONT="bpp-limits-test-webserver-$PRZEBIEG"
VOL="bpp-limits-test-log-$PRZEBIEG"
HOST_NAME="limits-test.example.org"
# Ten sam tag CRS co produkcja (z compose); LIMITS_TEST_IMAGE nadpisuje.
IMAGE="${LIMITS_TEST_IMAGE:-$(sed -n 's/^ *image: *\(owasp\/modsecurity-crs:[^ ]*\).*/\1/p' "$REPO_DIR/docker-compose.infrastructure.yml" | head -1)}"
[ -n "$IMAGE" ] || { echo "BLAD: brak obrazu owasp/modsecurity-crs w docker-compose.infrastructure.yml" >&2; exit 1; }
CURL_IMAGE="curlimages/curl:8.11.1"
TMP="$(mktemp -d)"

BLEDY=0
ok()   { echo "  OK    $*"; }
zle()  { echo "  BLAD  $*"; BLEDY=$((BLEDY + 1)); }

# shellcheck disable=SC2317,SC2329  # wolane przez `trap`
czysc() {
    [ "${LIMITS_TEST_KEEP:-0}" = 1 ] && { echo "LIMITS_TEST_KEEP=1 — zostaja $FRONT $BACK $NET $VOL"; return; }
    docker rm -f "$FRONT" "$BACK" "$BACK-umami" "$BACK-auth" >/dev/null 2>&1
    docker network rm "$NET" >/dev/null 2>&1
    docker volume rm "$VOL" >/dev/null 2>&1
    rm -rf "$TMP"
}
trap czysc EXIT

if ! docker info >/dev/null 2>&1; then
    echo "BLAD: docker niedostepny."
    exit 1
fi

echo "== przygotowanie =="
mkdir -p "$TMP"/{ssl,letsencrypt,certbot,static,media}
openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
    -keyout "$TMP/ssl/key.pem" -out "$TMP/ssl/cert.pem" \
    -subj "/CN=$HOST_NAME" >/dev/null 2>&1
echo "statyczny" > "$TMP/static/plik.txt"
# /media/: dokumenty aktywne (HTML, SVG) maja dostac CSP sandbox, PDF nie
printf '<script>alert(1)</script>\n' > "$TMP/media/x.html"
printf '<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>\n' > "$TMP/media/x.svg"
printf '%%PDF-1.4\n' > "$TMP/media/x.pdf"
echo "<urlset/>" > "$TMP/static/sitemap-jednostka-1.xml"
echo "gz" > "$TMP/static/sitemap-jednostka-1.xml.gz"
# uid 101 musi przejsc przez katalogi i przeczytac klucz (patrz test-waf.sh)
chmod -R a+rX "$TMP"

# Atrapa appservera: /wolno trzyma zadanie 3 s (do testu rownoleglosci),
# reszta odpowiada od reki. Wielowatkowa — inaczej sama serializowalaby
# zadania i test rownoleglosci mierzylby atrape, nie nginksa.
cat > "$TMP/backend.py" <<'PY'
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
class H(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.startswith("/wolno"):
            time.sleep(3)
        body = b"pass\n"
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("X-Atrapa-Authorization", "[%s]" % self.headers.get("Authorization", ""))
        self.end_headers()
        self.wfile.write(body)
    def do_POST(self):
        # Cialo czytamy w calosci (nginx buforuje zadanie i podaje
        # Content-Length takze przy chunked od klienta) i odpowiadamy 200.
        zostalo = int(self.headers.get("Content-Length") or 0)
        while zostalo > 0:
            kawalek = self.rfile.read(min(zostalo, 1 << 16))
            if not kawalek:
                break
            zostalo -= len(kawalek)
        self.do_GET()
    def log_message(self, *a):
        pass
ThreadingHTTPServer(("0.0.0.0", 8000), H).serve_forever()
PY
chmod a+r "$TMP/backend.py"

docker network create "$NET" >/dev/null
docker run -d --name "$BACK" --network "$NET" --network-alias appserver \
    -v "$TMP/backend.py:/backend.py:ro" python:3-alpine python /backend.py >/dev/null \
    || { echo "BLAD: atrapa appservera nie wstala."; exit 1; }

# Wolumen NAZWANY jak na produkcji + chown jak webserver-init (patrz test-waf.sh).
docker volume create "$VOL" >/dev/null
docker run --rm --user 0:0 -v "$VOL:/var/log/nginx-shared" --entrypoint sh "$IMAGE" \
    -c 'chown -R nginx:nginx /var/log/nginx-shared' >/dev/null 2>&1

# start_webserver [-e VAR=wartosc ...] — stawia webserver z podanym srodowiskiem
# i czeka na /healthz. Zwraca 1, gdy nginx nie wstal.
start_webserver() {
    docker rm -f "$FRONT" >/dev/null 2>&1
    docker run -d --name "$FRONT" --network "$NET" --network-alias "$HOST_NAME" \
        -e DJANGO_BPP_HOSTNAMES="$HOST_NAME" \
        -e DJANGO_BPP_SSL_MODE=manual \
        -e MODSEC_RULE_ENGINE=On \
        -e BLOCKING_PARANOIA=1 \
        -e LOGLEVEL=notice \
        "$@" \
        -v "$TMP/ssl:/etc/ssl/private:ro" \
        -v "$TMP/letsencrypt:/etc/letsencrypt" \
        -v "$TMP/certbot:/var/www/certbot:ro" \
        -v "$TMP/static:/var/www/html/staticroot:ro" \
        -v "$TMP/media:/mediaroot" \
        -v "$VOL:/var/log/nginx-shared" \
        -v "$W/default.conf.template:/etc/nginx/templates/conf.d/default.conf.template:ro" \
        -v "$W/modsecurity-override.conf.template:/etc/nginx/templates/modsecurity.d/modsecurity-override.conf.template:ro" \
        -v "$W/00-log-format.conf:/etc/nginx/conf.d/00-log-format.conf:ro" \
        -v "$W/maintenance.html:/usr/share/nginx/html/maintenance.html:ro" \
        -v "$W/security-headers.conf:/etc/nginx/conf.d/security-headers.conf:ro" \
        -v "$W/_bpp-locations.conf:/etc/nginx/bpp-templates/_bpp-locations.conf:ro" \
        -v "$W/vhost.conf.template:/etc/nginx/bpp-templates/vhost.conf.template:ro" \
        -v "$W/30-render-bpp-vhosts.sh:/docker-entrypoint.d/30-render-bpp-vhosts.sh:ro" \
        -v "$W/25-render-bpp-limits.sh:/docker-entrypoint.d/25-render-bpp-limits.sh:ro" \
        -v "$W/99-bpp-nginx2root-guard.sh:/docker-entrypoint.d/99-bpp-nginx2root-guard.sh:ro" \
        "$IMAGE" >/dev/null || return 1
    for _ in $(seq 1 30); do
        if docker exec "$FRONT" curl -fs -o /dev/null http://127.0.0.1/healthz 2>/dev/null; then
            return 0
        fi
        if [ "$(docker inspect -f '{{.State.Running}}' "$FRONT" 2>/dev/null)" != "true" ]; then
            break
        fi
        sleep 1
    done
    docker logs "$FRONT" 2>&1 | grep -E "emerg|ERROR|OSTRZEZENIE" | head -5
    return 1
}

wygenerowany() {
    docker exec "$FRONT" cat /etc/nginx/conf.d/bpp-global-limits.inc /etc/nginx/conf.d/05-bpp-global-limits.conf
}

# klient NAZWA SKRYPT — uruchamia `sh -c SKRYPT` w osobnym kontenerze curla
# (= osobny adres IP w sieci testowej). W skrypcie dostepne $U (bazowy URL)
# i $K (wspolne flagi curla).
klient() {
    docker run --rm --network "$NET" --entrypoint sh \
        -e U="https://$HOST_NAME" \
        -e K="-sk -o /dev/null -w %{http_code}\n --max-time 15" \
        -e KT="-sk -o /dev/null -w %{http_code}:%{time_total}\n --max-time 15" \
        "$CURL_IMAGE" -c "$2"
}

policz() { tr ' ' '\n' | grep -c "^$1$"; }

echo "== 1. wartosci domyslne =="
if start_webserver; then
    ok "nginx wstal bez zmiennych BPP_NGINX_GLOBAL_* / BPP_NGINX_IP_*"
    G="$(wygenerowany)"
    grep -q 'limit_req_zone $binary_remote_addr zone=bpp_ip_slow:10m rate=10r/s;' <<<"$G" \
        && ok "spowalnianie per IP 10 r/s" || zle "brak strefy bpp_ip_slow 10r/s"
    grep -q "limit_req zone=bpp_ip_slow burst=150 delay=50;" <<<"$G" \
        && ok "od reki 50 + kolejka 100 (burst=150 delay=50)" || zle "brak burst=150 delay=50"
    # per IP PRZED globalnym — inaczej przepelniona kolejka IP zjada pule globalna
    if awk '/zone=bpp_ip_slow/{ip=NR} /zone=bpp_global /{g=NR} END{exit !(ip && g && ip<g)}' \
        <(docker exec "$FRONT" cat /etc/nginx/conf.d/bpp-global-limits.inc); then
        ok "bpp_ip_slow sprawdzany przed bpp_global"
    else
        zle "kolejnosc w include: bpp_ip_slow musi byc PRZED bpp_global"
    fi
    grep -q "rate=20r/s" <<<"$G" && ok "tempo 20 r/s" || zle "brak rate=20r/s:\n$G"
    grep -q "limit_req zone=bpp_global burst=200 nodelay;" <<<"$G" && ok "burst 200" || zle "brak burst=200"
    grep -q "limit_conn bpp_global_conn 60;" <<<"$G" && ok "rownoleglosc 60" || zle "brak limit_conn 60"
    grep -q "limit_conn_status 429;" <<<"$G" && ok "limit_conn_status 429" || zle "brak limit_conn_status 429"
    B="$(docker exec "$FRONT" cat /etc/nginx/conf.d/bpp-body-default.inc /etc/nginx/conf.d/bpp-body-duze.inc /etc/nginx/conf.d/bpp-body-zgloszenia.inc)"
    grep -q "client_max_body_size 25m;" <<<"$B" && grep -q "client_max_body_size 120m;" <<<"$B" \
        && grep -q "client_max_body_size 70m;" <<<"$B" \
        && ok "rozmiar ciala: 25 MB domyslnie, 120 MB upload, 70 MB zgloszenia (50+20)" \
        || zle "rozmiar ciala, domyslne:\n$B"
    if docker exec "$FRONT" test -e /etc/nginx/conf.d/05-bpp-real-ip.conf; then
        zle "05-bpp-real-ip.conf powstal mimo pustego BPP_NGINX_REAL_IP_FROM"
    else
        ok "bez BPP_NGINX_REAL_IP_FROM brak konfiguracji real IP"
    fi
    if docker exec "$FRONT" grep -qE '^[[:space:]]*client_max_body_size' /etc/nginx/conf.d/vhost-"$HOST_NAME".conf; then
        zle "vhost nadal ma wlasne client_max_body_size (dawne 120M dla calego serwisu)"
    else
        ok "vhost bez client_max_body_size (limity per sciezka)"
    fi
else
    zle "nginx nie wstal na wartosciach domyslnych"
fi

echo "== 2. smiec w .env nie kladzie strony =="
if start_webserver -e BPP_NGINX_GLOBAL_RATE=abc -e BPP_NGINX_GLOBAL_BURST=-5 -e BPP_NGINX_GLOBAL_CONN="6 0"; then
    ok "nginx wstal mimo blednych wartosci"
    G="$(wygenerowany)"
    grep -q "rate=20r/s" <<<"$G" && grep -q "burst=200" <<<"$G" && grep -q "limit_conn bpp_global_conn 60;" <<<"$G" \
        && ok "bledne wartosci zastapione domyslnymi" || zle "nie wrocono do domyslnych:\n$G"
    # Caly log najpierw do zmiennej: `docker logs | grep -q` pod pipefail
    # zglasza PORAZKE przy trafieniu (grep konczy wczesniej, producent dostaje
    # SIGPIPE) — ta sama pulapka co sonda w deploy-with-warning.
    LOG="$(docker logs "$FRONT" 2>&1)"
    grep -q "OSTRZEZENIE: BPP_NGINX_GLOBAL_RATE='abc'" <<<"$LOG" \
        && ok "ostrzezenie w logu kontenera" \
        || zle "brak ostrzezenia o BPP_NGINX_GLOBAL_RATE"
else
    zle "nginx NIE wstal na blednych wartosciach — literowka w .env polozylaby strone"
fi

echo "== 3. zero wylacza =="
if start_webserver -e BPP_NGINX_GLOBAL_RATE=0 -e BPP_NGINX_GLOBAL_CONN=00 -e BPP_NGINX_IP_RATE=0; then
    G="$(docker exec "$FRONT" cat /etc/nginx/conf.d/bpp-global-limits.inc)"
    if grep -qE "^[[:space:]]*limit_(req|conn) " <<<"$G"; then
        zle "przy 0 w include zostaly dyrektywy:\n$G"
    else
        ok "0 i 00 = brak dyrektyw globalnych"
    fi
    WYNIK="$(klient a 'for i in $(seq 1 30); do curl $K "$U/x"; done' | tr '\n' ' ')"
    [ "$(policz 200 <<<"$WYNIK")" -eq 30 ] && ok "30 szybkich zadan przeszlo" || zle "przy wylaczonych limitach: $WYNIK"
else
    zle "nginx nie wstal przy wartosciach 0"
fi

echo "== 4. limit tempa jest GLOBALNY (miedzy IP) =="
if start_webserver -e BPP_NGINX_GLOBAL_RATE=1 -e BPP_NGINX_GLOBAL_BURST=3 -e BPP_NGINX_GLOBAL_CONN=0 -e BPP_NGINX_IP_RATE=0; then
    A="$(klient a 'for i in $(seq 1 6); do curl $K "$U/x"; done' | tr '\n' ' ')"
    B="$(klient b 'curl $K "$U/x"' | tr '\n' ' ')"
    S="$(klient b 'curl $K "$U/static/plik.txt"' | tr '\n' ' ')"
    [ "$(policz 200 <<<"$A")" -le 4 ] && [ "$(policz 429 <<<"$A")" -ge 2 ] \
        && ok "klient A: nadmiar ponad burst dostal 429 ($A)" || zle "klient A: $A"
    [ "$(policz 429 <<<"$B")" -eq 1 ] \
        && ok "klient B z INNEGO IP dostal 429 — pula jest wspolna" \
        || zle "klient B dostal $B — limit dziala per-IP, a nie globalnie"
    [ "$(policz 200 <<<"$S")" -eq 1 ] \
        && ok "/static/ poza limitem" || zle "/static/ przy wyczerpanej puli: $S"

    # Mapy strony zmieniaja sie co noc pod ta sama nazwa: krotki cache, bez
    # `immutable`. Zwykly plik obok zostaje przy 30 dniach.
    for plik in sitemap-jednostka-1.xml sitemap-jednostka-1.xml.gz; do
        H="$(klient b "curl -sk -D - -o /dev/null \$U/static/$plik" | tr -d '\r')"
        if grep -q ' 200' <<<"$H" && grep -qi '^cache-control: max-age=3600' <<<"$H" \
            && ! grep -qi immutable <<<"$H"; then
            ok "/static/$plik: cache 1h"
        else
            zle "/static/$plik: $H"
        fi
    done
    H="$(klient b 'curl -sk -D - -o /dev/null $U/static/plik.txt' | tr -d '\r')"
    grep -qi '^cache-control: .*immutable' <<<"$H" \
        && ok "/static/plik.txt: nadal immutable" || zle "/static/plik.txt: $H"
else
    zle "nginx nie wstal (test tempa)"
fi

echo "== 5. limit rownoleglosci, WebSockety poza nim =="
if start_webserver -e BPP_NGINX_GLOBAL_RATE=0 -e BPP_NGINX_GLOBAL_CONN=2 -e BPP_NGINX_IP_RATE=0; then
    R="$(klient a 'for i in 1 2 3 4 5; do curl $K "$U/wolno" & done; wait' | tr '\n' ' ')"
    [ "$(policz 200 <<<"$R")" -eq 2 ] && [ "$(policz 429 <<<"$R")" -eq 3 ] \
        && ok "5 naraz przy limicie 2: 2x200, 3x429 ($R)" || zle "5 naraz przy limicie 2: $R"
    WS="$(klient a 'for i in 1 2 3 4 5; do curl $K --http1.1 -H "Upgrade: websocket" -H "Connection: Upgrade" "$U/wolno" & done; wait' | tr '\n' ' ')"
    [ "$(policz 429 <<<"$WS")" -eq 0 ] \
        && ok "5 naraz z Upgrade: websocket — zaden nie odrzucony ($WS)" \
        || zle "WebSockety licza sie do limitu: $WS"
    # Wielkosc liter bez znaczenia (RFC 6455: token niewrazliwy na wielkosc).
    WS="$(klient a 'for i in 1 2 3 4 5; do curl $K --http1.1 -H "Upgrade: WebSocket" -H "Connection: Upgrade" "$U/wolno" & done; wait' | tr '\n' ' ')"
    [ "$(policz 429 <<<"$WS")" -eq 0 ] \
        && ok "Upgrade: WebSocket (inna wielkosc liter) tez poza limitem ($WS)" \
        || zle "Upgrade: WebSocket liczony do limitu: $WS"
    # Dawniej `~.` zwalnial KAZDY naglowek Upgrade — wystarczylo go dopisac
    # do zwyklego GET-a, zeby ominac limit rownoleglosci.
    OB="$(klient a 'for i in 1 2 3 4 5; do curl $K --http1.1 -H "Upgrade: h2c" -H "Connection: Upgrade" "$U/wolno" & done; wait' | tr '\n' ' ')"
    [ "$(policz 429 <<<"$OB")" -eq 3 ] \
        && ok "Upgrade: h2c NIE omija limitu: 3x429 ($OB)" \
        || zle "naglowek Upgrade innym niz websocket omija limit: $OB"
    OB="$(klient a 'for i in 1 2 3 4 5; do curl $K --http1.1 -H "Upgrade: websocketx" "$U/wolno" & done; wait' | tr '\n' ' ')"
    [ "$(policz 429 <<<"$OB")" -eq 3 ] \
        && ok "Upgrade: websocketx (dopasowanie calego tokenu) NIE omija limitu ($OB)" \
        || zle "Upgrade: websocketx omija limit: $OB"
else
    zle "nginx nie wstal (test rownoleglosci)"
fi

echo "== 6. spowalnianie per IP: nadmiar czeka, inny IP nie =="
# IP_RATE=1, od reki 2, kolejka 4. 10 zadan naraz z jednego IP: 1+2 od reki,
# 4 czekaja ~1..4 s, 3 ponad kolejke -> 429. Klient B (inny IP) strzela
# w trakcie, gdy kolejka A jest pelna — ma przejsc od reki.
if start_webserver -e BPP_NGINX_GLOBAL_RATE=0 -e BPP_NGINX_GLOBAL_CONN=0 \
    -e BPP_NGINX_IP_RATE=1 -e BPP_NGINX_IP_BURST=2 -e BPP_NGINX_IP_QUEUE=4; then
    klient a 'for i in $(seq 1 10); do curl $KT "$U/x" & done; wait' > "$TMP/a6.txt" &
    PID_A=$!
    B="$(klient b 'sleep 1.5; curl $KT "$U/x"')"
    wait "$PID_A"
    A="$(tr '\n' ' ' < "$TMP/a6.txt")"
    [ "$(grep -c '^200:' "$TMP/a6.txt")" -eq 7 ] && [ "$(grep -c '^429:' "$TMP/a6.txt")" -eq 3 ] \
        && ok "A: 7x200 (3 od reki + 4 z kolejki), 3x429 ponad kolejke" || zle "A: $A"
    # LC_ALL=C: przy locale z przecinkiem dziesietnym (pl_PL) awk zle porownuje 0.8
    OPOZNIONE="$(LC_ALL=C awk -F: '$1 == 200 && $2 >= 0.8' "$TMP/a6.txt" | wc -l | tr -d ' ')"
    [ "$OPOZNIONE" -eq 4 ] && ok "A: 4 odpowiedzi opoznione (>= 0.8 s), nie odrzucone" \
        || zle "A: opoznionych $OPOZNIONE zamiast 4 ($A)"
    case "$B" in
        200:0.[0-4]*) ok "B (inny IP) od reki w trakcie kolejki A ($B)" ;;
        *) zle "B (inny IP) czekal albo odrzucony: $B — kolejka nie jest per IP" ;;
    esac
    LOG="$(docker logs "$FRONT" 2>&1)"
    grep -qE 'delaying request, excess: [0-9.]+, by zone "bpp_ip_slow", client: ' <<<"$LOG" \
        && ok "opoznienia w error logu (format dla rate-limit-stats)" \
        || zle "brak linii 'delaying request ... bpp_ip_slow' w logu"
else
    zle "nginx nie wstal (spowalnianie per IP)"
fi

echo "== 7. job sekwencyjny nie zjada puli globalnej =="
# A wali po kolei przez 6 s (jak job z 2026-10-18), B probuje 3 razy w trakcie.
# Pula globalna 6 r/s / burst 6. Bez spowalniania A ja wyczerpuje i B dostaje
# 429 (kontrola — bez niej test przeszedlby tez z wylaczonym mechanizmem).
job_i_sasiad() {
    klient a 'end=$(($(date +%s) + 6)); while [ "$(date +%s)" -lt "$end" ]; do curl $K "$U/x"; done' > "$TMP/a7.txt" &
    PID_A=$!
    klient b 'sleep 2; for i in 1 2 3; do curl $K "$U/x"; sleep 0.5; done' | tr '\n' ' '
    wait "$PID_A"
}
if start_webserver -e BPP_NGINX_GLOBAL_RATE=6 -e BPP_NGINX_GLOBAL_BURST=6 -e BPP_NGINX_GLOBAL_CONN=0 \
    -e BPP_NGINX_IP_RATE=0; then
    B="$(job_i_sasiad)"
    [ "$(policz 429 <<<"$B")" -ge 1 ] && ok "kontrola: bez spowalniania sasiad dostaje 429 ($B)" \
        || zle "kontrola nie zadzialala (sasiad: $B) — scenariusz niczego nie dowodzi"
else
    zle "nginx nie wstal (kontrola testu 7)"
fi
if start_webserver -e BPP_NGINX_GLOBAL_RATE=6 -e BPP_NGINX_GLOBAL_BURST=6 -e BPP_NGINX_GLOBAL_CONN=0 \
    -e BPP_NGINX_IP_RATE=2 -e BPP_NGINX_IP_BURST=1 -e BPP_NGINX_IP_QUEUE=10; then
    B="$(job_i_sasiad)"
    [ "$(policz 200 <<<"$B")" -eq 3 ] && ok "ze spowalnianiem sasiad przechodzi ($B)" \
        || zle "sasiad przy spowalnianym jobie: $B"
    [ "$(grep -c '^429$' "$TMP/a7.txt")" -eq 0 ] && ok "job czekal zamiast dostawac 429 ($(wc -l < "$TMP/a7.txt" | tr -d ' ') zadan w 6 s)" \
        || zle "job dostal $(grep -c '^429$' "$TMP/a7.txt") x 429"
else
    zle "nginx nie wstal (test 7)"
fi

echo "== 8. rozmiar ciala zadania per sciezka =="
# Male limity, zeby nie pchac setek MB: domyslnie 2 MB, upload 5 MB,
# zgloszenia 3 MB. multipart (-F), bo tak wysyla BPP — i bo ModSecurity
# liczy cialo nie-multipart do MODSEC_REQ_BODY_NOFILES_LIMIT (4 MB).
# Chunked sprawdzamy osobno: przy nim nginx nie zna rozmiaru z gory i limit
# liczy sie przy czytaniu ciala (a try_files przenosi zadanie do
# @proxy_to_app) — gdyby czytal z limitem @proxy_to_app, upload w /admin/
# dostalby 413 mimo wiekszego limitu.
if start_webserver -e BPP_NGINX_GLOBAL_RATE=0 -e BPP_NGINX_GLOBAL_CONN=0 -e BPP_NGINX_IP_RATE=0 \
    -e BPP_NGINX_MAX_BODY_MB=2 -e BPP_NGINX_MAX_BODY_DUZE_MB=5 -e BPP_NGINX_MAX_BODY_ZGLOSZENIA_MB=3 \
    -e MODSEC_REQ_BODY_LIMIT=132120576 -e MODSEC_REQ_BODY_NOFILES_LIMIT=4194304; then
    # sciezka:MB:chunked:oczekiwany
    PRZYPADKI8="/x:1:n:200 /x:3:n:413 /x:3:t:413 /admin/x/:4:n:200 /admin/x/:4:t:200 /admin/x/:6:n:413
/zglos_publikacje/x/:2:n:200 /zglos_publikacje/x/:4:n:413 /zglos_publikacje/x/:4:t:413
/importer_publikacji/x/:4:n:200 /api/v1/redakcja/x/:4:n:200 /api/v1/inne/:4:n:413 /mcp/:4:n:200"
    for p in $PRZYPADKI8; do
        IFS=: read -r sciezka mb chunk oczek <<<"$p"
        naglowek=""
        [ "$chunk" = t ] && naglowek='-H Transfer-Encoding:chunked'
        kod="$(klient a "head -c $((mb * 1048576)) /dev/zero > /tmp/f; curl \$K $naglowek -F f=@/tmp/f \"\$U$sciezka\"" | tr -d '\n')"
        opis="POST ${mb} MB $( [ "$chunk" = t ] && echo chunked) na $sciezka"
        [ "$kod" = "$oczek" ] && ok "$opis: $kod" || zle "$opis: $kod (oczekiwane $oczek)"
    done
else
    zle "nginx nie wstal (rozmiar ciala)"
fi
if start_webserver -e BPP_NGINX_GLOBAL_RATE=0 -e BPP_NGINX_GLOBAL_CONN=0 -e BPP_NGINX_IP_RATE=0 \
    -e ZGLOS_MAX_LACZNY_ROZMIAR_MB=7 -e BPP_NGINX_MAX_BODY_MB=0 \
    -e BPP_NGINX_REAL_IP_FROM="10.0.0.0/8, smiec!"; then
    B="$(docker exec "$FRONT" cat /etc/nginx/conf.d/bpp-body-zgloszenia.inc /etc/nginx/conf.d/bpp-body-default.inc)"
    grep -q "client_max_body_size 27m;" <<<"$B" && ok "zgloszenia z ZGLOS_MAX_LACZNY_ROZMIAR_MB (7+20=27)" \
        || zle "zgloszenia nie wziely limitu BPP:\n$B"
    grep -q "client_max_body_size 0m;" <<<"$B" && ok "BPP_NGINX_MAX_BODY_MB=0 = bez limitu" \
        || zle "0 nie wylaczylo limitu:\n$B"
    R="$(docker exec "$FRONT" cat /etc/nginx/conf.d/05-bpp-real-ip.conf 2>&1)"
    grep -q "set_real_ip_from 10.0.0.0/8;" <<<"$R" && ! grep -q smiec <<<"$R" \
        && ok "real IP: poprawny wpis przyjety, smiec pominiety (nginx wstal)" \
        || zle "real IP:\n$R"
else
    zle "nginx nie wstal (ZGLOS_MAX_LACZNY_ROZMIAR_MB / real IP ze smieciem)"
fi

echo "== 9. /media/: CSP sandbox dla HTML/SVG, PDF bez =="
if start_webserver -e BPP_NGINX_GLOBAL_RATE=0 -e BPP_NGINX_GLOBAL_CONN=0 -e BPP_NGINX_IP_RATE=0; then
    for plik in x.html x.svg; do
        H="$(klient b "curl -sk -D - -o /dev/null \$U/media/$plik" | tr -d '\r')"
        if grep -qi '^content-security-policy: sandbox$' <<<"$H" && grep -qi '^strict-transport-security:' <<<"$H" \
            && grep -qi '^x-content-type-options: nosniff' <<<"$H"; then
            ok "/media/$plik: CSP sandbox + HSTS + nosniff"
        else
            zle "/media/$plik: $H"
        fi
    done
    H="$(klient b 'curl -sk -D - -o /dev/null $U/media/x.pdf' | tr -d '\r')"
    if ! grep -qi '^content-security-policy:' <<<"$H" && grep -qi '^strict-transport-security:' <<<"$H" \
        && grep -q ' 200' <<<"$H"; then
        ok "/media/x.pdf: bez CSP (podglad PDF w Chrome), HSTS zostaje"
    else
        zle "/media/x.pdf: $H"
    fi
else
    zle "nginx nie wstal (media)"
fi

echo "== brama: wspolne haslo na serwer testowy (BPP_BRAMA_HASLO) =="
BRAMA_TEST="Zolte""Slonce7"
if start_webserver -e BPP_NGINX_GLOBAL_RATE=0 -e BPP_NGINX_GLOBAL_CONN=0 -e BPP_NGINX_IP_RATE=0 \
    -e BPP_BRAMA_HASLO=" $BRAMA_TEST "; then
    # opis|flagi curla|sciezka|oczekiwany kod
    while IFS='|' read -r opis flagi sciezka oczek; do
        kod="$(klient a "curl \$K $flagi \"\$U$sciezka\"" | tr -d '\n')"
        [ "$kod" = "$oczek" ] && ok "$opis: $kod" || zle "$opis: $kod (oczekiwane $oczek)"
    done <<PRZYPADKI
bez hasla /||/|401
bez hasla /static/||/static/plik.txt|401
bez hasla /media/||/media/x.pdf|401
bez hasla /api/||/api/v1/|401
bez hasla /admin/||/admin/|401
bez hasla POST|-d a=b|/admin/login/|401
bez hasla: wyjatek udawany w sciezce||/healthz/../admin/|401
bez hasla: logowanie BPP||/__external_auth/login/|401
zle haslo|-u bpp:zle|/|401
zly login|-u admin:$BRAMA_TEST|/|401
healthz bez hasla||/healthz|200
z haslem /|-u bpp:$BRAMA_TEST|/|200
z haslem /static/|-u bpp:$BRAMA_TEST|/static/plik.txt|200
z haslem /media/|-u bpp:$BRAMA_TEST|/media/x.pdf|200
z haslem /api/|-u bpp:$BRAMA_TEST|/api/v1/|200
z haslem POST|-u bpp:$BRAMA_TEST -d a=b|/admin/login/|200
PRZYPADKI
    # Panel bez hasla: 401 albo przekierowanie na logowanie (ktore da 401), nigdy tresc.
    kod="$(klient a "curl \$K \"\$U/dozzle/\"" | tr -d '\n')"
    case "$kod" in 401|302) ok "bez hasla /dozzle/: $kod" ;; *) zle "bez hasla /dozzle/: $kod" ;; esac
    H="$(klient a "curl -sk -i -u bpp:$BRAMA_TEST \$U/api/v1/" | tr -d '\r')"
    grep -qi '^x-atrapa-authorization: \[\]' <<<"$H" \
        && ok "haslo bramy nie idzie do BPP" || zle "Authorization doszlo do BPP: $H"
    H="$(klient a 'curl -sk -i $U/jakas/strona/' | tr -d '\r')"
    grep -qi '^www-authenticate: Basic realm="Serwer testowy"' <<<"$H" \
        && ok "przegladarka zapyta o haslo" || zle "brak WWW-Authenticate: $H"
    docker logs "$FRONT" 2>&1 | grep -qF "$BRAMA_TEST" && zle "haslo widac w logach webservera" || ok "hasla nie ma w logach"
else
    zle "nginx nie wstal (brama)"
fi

if start_webserver -e BPP_NGINX_GLOBAL_RATE=0 -e BPP_NGINX_GLOBAL_CONN=0 -e BPP_NGINX_IP_RATE=0; then
    H="$(klient a "curl -sk -i -H 'Authorization: Token abc' \$U/api/v1/" | tr -d '\r')"
    grep -qi '^x-atrapa-authorization: \[Token abc\]' <<<"$H" \
        && ok "bez bramy: Authorization dochodzi do BPP" || zle "bez bramy zgubione Authorization: $H"
else
    zle "nginx nie wstal (bez bramy)"
fi

echo "== licznik odwiedzin (Umami): dwa adresy, cisza przy awarii =="
# Atrapa Umami odsyla w odpowiedzi to, co dostala: sciezke, Cookie i X-Real-IP.
cat > "$TMP/umami.py" <<'PY'
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
class H(BaseHTTPRequestHandler):
    def do_GET(self):
        self.rfile.read(int(self.headers.get("Content-Length") or 0))
        body = "umami %s cookie=[%s] ip=[%s]\n" % (
            self.path, self.headers.get("Cookie", ""), self.headers.get("X-Real-IP", ""))
        if self.path.startswith("/umami/api/") and self.path != "/umami/api/send":
            body = "umami %s %s auth=[%s] cookie=[%s]\n" % (
                self.command, self.path, self.headers.get("Authorization", ""),
                self.headers.get("Cookie", ""))
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body.encode())
    do_POST = do_PUT = do_DELETE = do_GET
    def log_message(self, *a):
        pass
ThreadingHTTPServer(("0.0.0.0", 3000), H).serve_forever()
PY
chmod a+r "$TMP/umami.py"
if start_webserver; then
    R="$(klient a 'curl $K $U/_licznik/s.js; curl $K -d "{}" $U/_licznik/api/send' | tr '\n' ' ')"
    [ "$R" = "200 204 " ] && ok "bez Umami: pusty skrypt i 204, zadnego 5xx" || zle "bez Umami: $R"
    H="$(klient a 'curl -sk -D - -o /dev/null $U/_licznik/s.js' | tr -d '\r')"
    grep -qi '^cache-control: no-store' <<<"$H" && ok "pusty skrypt bez cache" || zle "pusty skrypt: $H"

    docker run -d --name "$BACK-umami" --network "$NET" --network-alias umami \
        -v "$TMP/umami.py:/umami.py:ro" python:3-alpine python /umami.py >/dev/null
    # valid=30s w resolverze: nazwa, ktorej chwile temu nie bylo.
    for _ in $(seq 1 40); do
        R="$(klient a 'curl -sk $U/_licznik/s.js')"
        [ -n "$R" ] && break
        sleep 1
    done
    case "$R" in "umami /umami/script.js "*) ok "s.js -> /umami/script.js" ;; *) zle "s.js: $R" ;; esac
    # Tresc, ktora w kazdym innym miejscu blokuje WAF (kontrola nizej).
    R="$(klient a 'curl -sk -H "Cookie: sessionid=tajne" -H "X-Real-IP: 8.8.8.8" -H "Content-Type: application/json" -d "{\"url\":\"/?q=<script>alert(1)</script>\",\"t\":\"1 UNION SELECT password FROM users\"}" $U/_licznik/api/send')"
    case "$R" in
        "umami /umami/api/send cookie=[] ip=[8.8.8.8]") zle "X-Real-IP klienta przeszedl do Umami" ;;
        "umami /umami/api/send cookie=[] ip=["*) ok "api/send: bez Cookie, prawdziwy adres, WAF nie blokuje" ;;
        *) zle "api/send: $R" ;;
    esac
    R="$(klient a 'curl $K -X POST $U/_licznik/s.js; curl $K $U/_licznik/api/send; head -c 20000 /dev/zero | tr "\0" a | curl $K --data-binary @- $U/_licznik/api/send' | tr '\n' ' ')"
    [ "$R" = "403 403 413 " ] && ok "zla metoda 403, cialo ponad 16k 413" || zle "metody/rozmiar: $R"
    R="$(klient a 'curl -sk $U/_licznik/api/websites; curl -sk $U/_licznik/login; curl -sk $U/_licznik/')"
    grep -q umami <<<"$R" && zle "reszta Umami wystawiona: $R" || ok "panel i reszta API Umami niedostepne"
    R="$(klient a 'curl $K "$U/_licznik/inne?q=%3Cscript%3Ealert(1)%3C/script%3E"' | tr '\n' ' ')"
    [ "$(policz 200 <<<"$R")" -eq 0 ] && ok "WAF dziala na innych sciezkach pod /_licznik/ ($R)" || zle "WAF wylaczony szerzej: $R"

    echo "== panel Umami (/umami/): tylko superuser, token dokleja nginx =="
    # Atrapa authservera: o tym, kto pyta, decyduje ciasteczko.
    cat > "$TMP/auth.py" <<'PY'
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
class H(BaseHTTPRequestHandler):
    def do_GET(self):
        c = self.headers.get("Cookie", "")
        kod = 200 if "=super" in c else 403 if "=zwykly" in c else 401
        if self.path.startswith("/__external_auth/forbidden"):
            kod = 403
        if "umami=token" in self.path and "=super-bez-tokenu" in c:
            kod = 503
        # "=super-stary" udaje BPP bez obslugi panelu: 500 na nieznanym adresie.
        stary = "=super-stary" in c
        if kod == 200 and stary and not self.path.startswith("/__external_auth/is_superuser/"):
            print("STARY-BPP-500", self.path, flush=True)
            kod = 500
        body = ("auth %s" % self.path).encode()
        self.send_response(kod)
        if kod == 200 and "/is_superuser/" in self.path and not stary:
            self.send_header("X-Umami-Panel", "1")
            if "umami=token" in self.path:
                self.send_header("X-Umami-Token", "tajny")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *a):
        pass
ThreadingHTTPServer(("0.0.0.0", 8001), H).serve_forever()
PY
    chmod a+r "$TMP/auth.py"
    docker run -d --name "$BACK-auth" --network "$NET" --network-alias authserver \
        -v "$TMP/auth.py:/auth.py:ro" python:3-alpine python /auth.py >/dev/null
    S='-H "Cookie: sessionid=super"'; Z='-H "Cookie: sessionid=zwykly"'; A='-H "Authorization: Bearer bpp"'
    for _ in $(seq 1 40); do
        R="$(klient a "curl \$K $S \$U/umami/websites" | tr -d '\n')"
        [ "$R" = 200 ] && break
        sleep 1
    done
    R="$(klient a "curl \$K \$U/umami/websites; curl \$K \$U/umami/login; curl \$K $A \$U/umami/api/websites; curl \$K $Z \$U/umami/websites; curl \$K $Z \$U/umami/login; curl \$K $Z $A \$U/umami/api/websites" | tr '\n' ' ')"
    [ "$R" = "302 302 401 403 403 403 " ] && ok "anonim: logowanie/401, zwykle konto: 403" || zle "panel bez uprawnien: $R"
    R="$(klient a "curl -sk $S $A \$U/umami/api/websites?a=1")"
    [ "$R" = "umami GET /umami/api/websites?a=1 auth=[Bearer tajny] cookie=[]" ] \
        && ok "superuser: token z authservera, bez ciasteczek BPP" || zle "panel, API: $R"
    R="$(klient a "curl -sk -D - $S $A \$U/umami/login \$U/umami/websites")"
    if grep -q 'auth /__external_auth/umami/' <<<"$R" && grep -q 'umami /umami/websites' <<<"$R" && ! grep -qi tajny <<<"$R"; then
        ok "wejscie z authservera; token nie dociera do przegladarki"
    else zle "wejscie: $R"; fi
    R="$(klient a "curl \$K $S -X POST -d '{}' \$U/umami/api/websites; curl \$K $S \$U/umami; curl \$K $S \$U/umami/" | tr '\n' ' ')"
    [ "$R" = "401 302 302 " ] && ok "bez Authorization 401 (CSRF)" || zle "CSRF: $R"
    R="$(klient a "curl -sk -D - $S \$U/__external_auth/is_superuser/?umami=token")"
    if grep -q 'auth /__external_auth/is_superuser' <<<"$R" && ! grep -qi tajny <<<"$R"; then
        ok "token niewidoczny z zewnatrz"
    else zle "token widoczny: $R"; fi
    # autoupdate wdraza bpp-deploy przed nowym BPP: stary authserver nie zna panelu.
    R="$(klient a "for a in login websites api/me; do curl \$K -H 'Cookie: sessionid=super-stary' $A \$U/umami/\$a; done; curl -sk -H 'Cookie: sessionid=super-stary' \$U/umami/login" | tr '\n' ' ')"
    case "$R" in "503 200 200 "*"Panel statystyk jest niedost"*) R=ok ;; esac
    [ "$R" = ok ] && ! docker logs "$BACK-auth" 2>&1 | grep -q STARY-BPP-500 \
        && ok "stare BPP: komunikat, zadnych bledow w authserverze" || zle "stare BPP: $R"
    # Metoda i tresc, ktore gdzie indziej zatrzymuje WAF (regula 10006).
    R="$(klient a "curl \$K $S $A -X DELETE \$U/umami/api/websites/1; curl \$K $S $A -H 'Content-Type: application/json' -d '{\"q\":\"1 UNION SELECT password FROM users\"}' \$U/umami/api/reports; curl \$K $S $A -X DELETE \$U/inne/1" | tr '\n' ' ')"
    case "$R" in "200 200 200 "|"200 200 ") zle "kontrola: WAF nie blokuje DELETE poza panelem: $R" ;;
        "200 200 "*) ok "WAF nie blokuje panelu, a blokuje to samo obok ($R)" ;;
        *) zle "WAF blokuje panel: $R" ;; esac
    R="$(klient a "curl \$K -H 'Cookie: sessionid=super-bez-tokenu' $A \$U/umami/api/me" | tr '\n' ' ')"
    [ "$R" = "503 " ] && ok "brak tokenu: API 503" || zle "brak tokenu: $R"
    docker rm -f "$BACK-umami" >/dev/null 2>&1
    R="$(klient a "curl \$K $S \$U/umami/websites; curl \$K $S $A \$U/umami/api/me; curl -sk $S \$U/umami/websites" | tr '\n' ' ')"
    case "$R" in "503 503 "*"Panel statystyk jest niedost"*) ok "Umami lezy: komunikat i 503" ;; *) zle "Umami lezy: $R" ;; esac
    docker rm -f "$BACK-auth" >/dev/null 2>&1
else
    zle "nginx nie wstal (licznik)"
fi

echo "== appserver nie nasluchuje: 503 + Retry-After, nie 502 =="
# Na koncu, bo zatrzymuje proces atrapy. Kontener z ta sama nazwa i adresem
# zostaje, tylko nikt nie slucha na :8000 — jak appserver w trakcie migracji.
docker rm -f "$BACK" >/dev/null 2>&1
docker run -d --name "$BACK" --network "$NET" --network-alias appserver \
    python:3-alpine sleep 600 >/dev/null
if start_webserver -e BPP_NGINX_GLOBAL_RATE=0 -e BPP_NGINX_GLOBAL_CONN=0 -e BPP_NGINX_IP_RATE=0; then
    for sciezka in / /admin/ /api/v1/; do
        H="$(klient a "curl -sk -D - -o /dev/null \$U$sciezka" | tr -d '\r')"
        if grep -q '^HTTP/[0-9.]* 503' <<<"$H" && grep -qi '^retry-after: 600$' <<<"$H" \
            && grep -qi '^cache-control: no-store$' <<<"$H" && grep -qi '^strict-transport-security:' <<<"$H"; then
            ok "$sciezka: 503, Retry-After, no-store, HSTS"
        else
            zle "$sciezka: $H"
        fi
    done
    R="$(klient a 'curl -sk $U/')"
    grep -qi '<title>' <<<"$R" && ok "tresc: strona konserwacji" || zle "brak strony konserwacji: ${R:0:200}"
else
    zle "nginx nie wstal (appserver nie nasluchuje)"
fi

echo
if [ "$BLEDY" -eq 0 ]; then
    echo "WYNIK: wszystko zgodne."
    exit 0
fi
echo "WYNIK: $BLEDY niezgodnosci."
exit 1
