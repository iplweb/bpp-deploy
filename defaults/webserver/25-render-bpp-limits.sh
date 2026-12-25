#!/bin/sh
# ============================================================================
# GLOBALNY (AGREGATOWY) LIMIT RUCHU DO APPSERVERA
# ============================================================================
#
# Uruchamiany przez docker-entrypoint obrazu nginx (jak 30-render-bpp-vhosts.sh).
# Generuje dwa pliki:
#
#   /etc/nginx/conf.d/05-bpp-global-limits.conf   (kontekst http — strefy)
#   /etc/nginx/conf.d/bpp-global-limits.inc       (kontekst location — uzycie)
#
# Ten drugi ma rozszerzenie .inc CELOWO: nginx.conf includuje conf.d/*.conf
# w kontekscie http, a `limit_req`/`limit_conn` z burstem musza siedziec
# w locationach (/, /api/, /admin/ w _bpp-locations.conf).
#
# DLACZEGO SKRYPT, A NIE envsubst: _bpp-locations.conf nie jest renderowany
# wcale, a envsubst nie umie ani wartosci domyslnej, ani "0 = wylaczone",
# ani walidacji. Zla wartosc w .env nie moze polozyc calej strony, wiec
# smiec -> ostrzezenie + wartosc domyslna, a nie [emerg].
#
# Po co to jest: 2026-09-27 scraper z ~6800 adresow IP (1 zadanie na IP,
# osiem podrobionych UA Chrome) doszedl do ~2000 zadan/min. Limity per-IP nie
# mialy czego zlapac, appserver spietrzyl zadania ponad max_connections
# PostgreSQL i strona lezala ~3 minuty. Szczegoly:
# docs/architektura/rate-limiting.md#limit-globalny
#
# Do tego SPOWALNIANIE PER IP (2026-10-18): job zaciagajacy cala baze przez
# API z jednego adresu (~24 r/s ciagle, natychmiastowe ponawianie po 429)
# zjadal pule globalna i 429 dostawalo rykoszetem ~55 innych IP. Kolejka
# GLOBALNA nic by nie dala — jego 100 zadan w kolejce stoi przed kazdym.
# Kolejka PER IP: kazdy adres ma wlasny kubelek, wiec ten, kto dlugo trzyma
# wysokie tempo, czeka w SWOJEJ kolejce. Czekajac na odpowiedz sam wysyla
# wolniej (back-pressure), wiec przestaje zjadac pule globalna. Szpila
# (otwarcie strony = kilkanascie XHR) miesci sie w IP_BURST i idzie od reki.
#
# Zmienne (z $BPP_CONFIGS_DIR/.env przez liste `environment:` webservera
# w docker-compose.infrastructure.yml — nowa zmienna musi tam trafic):
#   BPP_NGINX_GLOBAL_RATE   zadan/s do appservera, lacznie ze wszystkich IP (20)
#   BPP_NGINX_GLOBAL_BURST  zapas na szpile ponad RATE, obslugiwany od reki (200)
#   BPP_NGINX_GLOBAL_CONN   zadan do appservera obslugiwanych naraz (60)
#   BPP_NGINX_IP_RATE       zadan/s z JEDNEGO IP w dluzszym okresie (10)
#   BPP_NGINX_IP_BURST      ile ponad IP_RATE z jednego IP idzie od reki (50)
#   BPP_NGINX_IP_QUEUE      ile kolejnych CZEKA, zamiast dostac 429 (100);
#                           0 = bez kolejki (nadmiar ponad IP_BURST -> 429)
# Pusta/brak = domyslna, 0 = dany limit wylaczony.
#
# ROZMIAR CIALA ZADANIA (client_max_body_size), w MB — trzy pliki .inc:
#   bpp-body-default.inc     (kontekst server, caly serwis)
#   bpp-body-duze.inc        (locationy z uploadem: admin, importy, redakcja API)
#   bpp-body-zgloszenia.inc  (formularz zgloszen publikacji — anonimowy)
#   BPP_NGINX_MAX_BODY_MB             domyslnie dla calego serwisu (25)
#   BPP_NGINX_MAX_BODY_DUZE_MB        sciezki z duzymi plikami (120)
#   BPP_NGINX_MAX_BODY_ZGLOSZENIA_MB  formularz zgloszen; pusta = limit BPP
#                                     ZGLOS_MAX_LACZNY_ROZMIAR_MB (50) + 20
#   0 = bez limitu nginksa (nie zalecane; dawniej 120 MB wszedzie).
#
# REAL IP (opcjonalnie): BPP_NGINX_REAL_IP_FROM — lista adresow/podsieci
# (przecinki lub spacje) zaufanych proxy PRZED webserverem (load balancer
# uczelni). Pusta = nginx widzi adres polaczenia, jak dawniej. Ustawiona =
# 05-bpp-real-ip.conf z set_real_ip_from + X-Forwarded-For. Limity per IP
# i logi licza wtedy prawdziwego klienta. NIE wpisuj tu podsieci Dockera
# "na wszelki wypadek" — kazdy kontener w niej moglby podac dowolny adres.
#
# BRAMA (opcjonalnie): BPP_BRAMA_HASLO — wspolne haslo na CALY serwis, dla
# serwerow testowych. Puste = bramy nie ma. Bez ciasteczka bpp_brama=<SHA-256
# hasla> kazdy adres oddaje strone z pytaniem o haslo (brama.html, 403).
# Ciasteczko, a nie HTTP Basic: Basic zajmuje naglowek Authorization, ktorego
# uzywa API BPP. Opis: docs/architektura/utwardzenie-brzegu.md#brama
# ============================================================================

set -eu

ME="25-render-bpp-limits.sh"
OUT_DIR="${BPP_LIMITS_OUT_DIR:-/etc/nginx/conf.d}"   # zmienna: tylko testy
HTTP_CONF="$OUT_DIR/05-bpp-global-limits.conf"
LOC_INC="$OUT_DIR/bpp-global-limits.inc"
REAL_IP_CONF="$OUT_DIR/05-bpp-real-ip.conf"
BODY_DEFAULT_INC="$OUT_DIR/bpp-body-default.inc"
BODY_DUZE_INC="$OUT_DIR/bpp-body-duze.inc"
BODY_ZGLOSZENIA_INC="$OUT_DIR/bpp-body-zgloszenia.inc"

log() {
    echo "$ME: $*"
}

# liczba_lub_domyslna NAZWA DOMYSLNA -> wypisuje nieujemna liczbe calkowita
liczba_lub_domyslna() {
    _nazwa="$1"
    _domyslna="$2"
    eval "_wartosc=\${$_nazwa:-}"
    # shellcheck disable=SC2154  # ustawiana przez eval wyzej
    # tylko biale znaki z BRZEGOW (w tym \r z .env edytowanego na Windows);
    # "6 0" ma byc bledem, a nie po cichu 60
    _wartosc=$(printf '%s' "$_wartosc" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    if [ -z "$_wartosc" ]; then
        echo "$_domyslna"
        return
    fi
    case "$_wartosc" in
        *[!0-9]*)
            log "OSTRZEZENIE: $_nazwa='$_wartosc' nie jest liczba nieujemna — uzywam $_domyslna" >&2
            echo "$_domyslna"
            ;;
        *)
            # zera wiodace precz — "08" to dla arytmetyki sh liczba osemkowa
            # (blad), a "00" ma dalej znaczyc 0, czyli "wylaczone"
            printf '%s\n' "$_wartosc" | sed 's/^0*//; s/^$/0/'
            ;;
    esac
}

RATE=$(liczba_lub_domyslna BPP_NGINX_GLOBAL_RATE 20)
BURST=$(liczba_lub_domyslna BPP_NGINX_GLOBAL_BURST 200)
CONN=$(liczba_lub_domyslna BPP_NGINX_GLOBAL_CONN 60)
# Budzet polaczen (scripts/db-budget.sh, BPP_BUDGET_NGINX_CONN = mniejsza
# z wartosci: pula w procesie appservera i max_connections bazy minus rezerwa):
# bez jawnego BPP_NGINX_GLOBAL_CONN nginx nie wpuszcza wiecej zadan naraz, niz
# appserver ma polaczen — nadmiar dostaje 429 od reki, zamiast czekac na
# wolne polaczenie (pula appservera 10 s -> 500). Linia wyzej zostaje w formie
# `liczba_lub_domyslna VAR N` — z niej czyta domyslne make configure-rate-limits.
BUDZET_CONN=$(liczba_lub_domyslna BPP_BUDGET_NGINX_CONN 0)
_jawny_conn=$(printf '%s' "${BPP_NGINX_GLOBAL_CONN:-}" | tr -d '[:space:]')
if [ -z "$_jawny_conn" ] && [ "$BUDZET_CONN" -gt 0 ] && [ "$BUDZET_CONN" -lt "$CONN" ]; then
    log "rownoleglosc z budzetu polaczen: $BUDZET_CONN (pula polaczen z baza), zamiast $CONN"
    CONN=$BUDZET_CONN
elif [ "$BUDZET_CONN" -gt 0 ] && [ "$CONN" -gt "$BUDZET_CONN" ]; then
    log "OSTRZEZENIE: BPP_NGINX_GLOBAL_CONN=$CONN przekracza budzet polaczen ($BUDZET_CONN, make db-budget) — nadmiar czeka w kolejce zamiast dostac 429" >&2
fi
IP_RATE=$(liczba_lub_domyslna BPP_NGINX_IP_RATE 10)
IP_BURST=$(liczba_lub_domyslna BPP_NGINX_IP_BURST 50)
IP_QUEUE=$(liczba_lub_domyslna BPP_NGINX_IP_QUEUE 100)

{
    echo "# Wygenerowane przez $ME — NIE EDYTOWAC, zmieniaj BPP_NGINX_GLOBAL_* / BPP_NGINX_IP_* w .env."
    # 429, nie domyslne 503: 503 wpadloby w `error_page 503 504
    # /maintenance.html` (dlawiony user widzialby "konserwacje") i odpalalo
    # alarm netdaty na 5xx. Ten sam powod co limit_req_status w
    # default.conf.template. `warn`, bo przy floodzie kazde odrzucenie na
    # poziomie `error` zalalo by dashboard error-monitoring.
    echo "limit_conn_status 429;"
    echo "limit_conn_log_level warn;"
    if [ "$IP_RATE" -gt 0 ]; then
        echo "limit_req_zone \$binary_remote_addr zone=bpp_ip_slow:10m rate=${IP_RATE}r/s;"
    fi
    if [ "$RATE" -gt 0 ]; then
        # Klucz STALY ("bpp") = jeden wspolny kubelek dla wszystkich IP
        # i wszystkich vhostow (multi-host dzieli jednego appservera).
        echo "limit_req_zone bpp zone=bpp_global:1m rate=${RATE}r/s;"
    fi
    if [ "$CONN" -gt 0 ]; then
        # WebSockety (/asgi/notifications/) wisza godzinami — liczone zjadalyby
        # limit samym faktem, ze redaktorzy maja otwarte karty. Pusty klucz =
        # zadanie nie jest liczone (tak dziala limit_conn).
        # TYLKO `Upgrade: websocket` (bez wzgledu na wielkosc liter). Dawniej
        # `~.` zwalnial KAZDY niepusty naglowek Upgrade — scraper dopisujacy
        # `Upgrade: x` do zwyklych GET-ow omijal limit rownoleglosci.
        # shellcheck disable=SC2016  # $http_upgrade to zmienna NGINKSA, nie sh
        echo 'map $http_upgrade $bpp_global_conn_key {'
        echo '    default         "bpp";'
        echo '    ~*^websocket$   "";'
        echo '}'
        # shellcheck disable=SC2016  # jw.
        echo 'limit_conn_zone $bpp_global_conn_key zone=bpp_global_conn:1m;'
    fi
} > "$HTTP_CONF"

{
    echo "# Wygenerowane przez $ME — NIE EDYTOWAC, zmieniaj BPP_NGINX_GLOBAL_* / BPP_NGINX_IP_* w .env."
    # PER IP PRZED globalnym: limit_req sprawdza strefy po kolei i konczy na
    # pierwszej odmowie, wiec zadanie odrzucone z przepelnionej kolejki IP
    # nie zuzywa globalnej puli.
    if [ "$IP_RATE" -gt 0 ]; then
        if [ "$IP_QUEUE" -gt 0 ]; then
            # burst = od reki + kolejka; delay = ile z tego od reki
            echo "limit_req zone=bpp_ip_slow burst=$((IP_BURST + IP_QUEUE)) delay=${IP_BURST};"
        else
            echo "limit_req zone=bpp_ip_slow burst=${IP_BURST} nodelay;"
        fi
    else
        echo "# BPP_NGINX_IP_RATE=0 — spowalnianie per IP wylaczone"
    fi
    if [ "$RATE" -gt 0 ]; then
        echo "limit_req zone=bpp_global burst=${BURST} nodelay;"
    else
        echo "# BPP_NGINX_GLOBAL_RATE=0 — globalny limit zadan/s wylaczony"
    fi
    if [ "$CONN" -gt 0 ]; then
        echo "limit_conn bpp_global_conn ${CONN};"
    else
        echo "# BPP_NGINX_GLOBAL_CONN=0 — globalny limit rownoleglosci wylaczony"
    fi
} > "$LOC_INC"

# --- rozmiar ciala zadania -------------------------------------------------
BODY_MB=$(liczba_lub_domyslna BPP_NGINX_MAX_BODY_MB 25)
BODY_DUZE_MB=$(liczba_lub_domyslna BPP_NGINX_MAX_BODY_DUZE_MB 120)
# Zgloszenia: limit BPP + zapas na reszte formularza i narzut multipart.
ZGLOS_BPP_MB=$(liczba_lub_domyslna ZGLOS_MAX_LACZNY_ROZMIAR_MB 50)
BODY_ZGLOSZENIA_MB=$(liczba_lub_domyslna BPP_NGINX_MAX_BODY_ZGLOSZENIA_MB $((ZGLOS_BPP_MB + 20)))

# rozmiar_body PLIK MB OPIS — pisze jeden plik .inc z client_max_body_size
rozmiar_body() {
    {
        echo "# Wygenerowane przez $ME — NIE EDYTOWAC, zmieniaj BPP_NGINX_MAX_BODY_* w .env."
        # 0 w nginksie = bez limitu — dokladnie znaczenie "0 = wylaczone"
        echo "client_max_body_size ${2}m;"
    } > "$1"
    if [ "$2" -gt 0 ]; then
        log "rozmiar ciala zadania ($3): ${2} MB"
    else
        log "rozmiar ciala zadania ($3): bez limitu"
    fi
}
rozmiar_body "$BODY_DEFAULT_INC" "$BODY_MB" "domyslnie"
rozmiar_body "$BODY_DUZE_INC" "$BODY_DUZE_MB" "upload w adminie/importach"
rozmiar_body "$BODY_ZGLOSZENIA_INC" "$BODY_ZGLOSZENIA_MB" "formularz zgloszen"

# --- real IP za zaufanym proxy ---------------------------------------------
# Kazdy element: IPv4/IPv6 z opcjonalna maska. Smiec -> ostrzezenie i pominiecie
# (zly wpis nie moze polozyc nginksa [emerg]em). Pusta lista = brak pliku,
# czyli zachowanie sprzed tej zmiennej.
_real_ip_lista=$(printf '%s' "${BPP_NGINX_REAL_IP_FROM:-}" | tr ',;' '  ' | tr -s '[:space:]' ' ')
_real_ip_wpisy=""
for _adres in $_real_ip_lista; do
    case "$_adres" in
        *[!0-9a-fA-F.:/]*|"")
            log "OSTRZEZENIE: BPP_NGINX_REAL_IP_FROM: '$_adres' nie wyglada na adres/podsiec — pomijam" >&2
            ;;
        *)
            _real_ip_wpisy="$_real_ip_wpisy $_adres"
            ;;
    esac
done
if [ -n "$_real_ip_wpisy" ]; then
    {
        echo "# Wygenerowane przez $ME — NIE EDYTOWAC, zmieniaj BPP_NGINX_REAL_IP_FROM w .env."
        for _adres in $_real_ip_wpisy; do
            echo "set_real_ip_from $_adres;"
        done
        echo "real_ip_header X-Forwarded-For;"
        # recursive: przy lancuchu zaufanych proxy bierz pierwszy adres SPOZA
        # listy, a nie ostatni wpis naglowka.
        echo "real_ip_recursive on;"
    } > "$REAL_IP_CONF"
    log "real IP z X-Forwarded-For od:$_real_ip_wpisy"
else
    # Plik z poprzedniego startu (kontener zrestartowany po wyczyszczeniu
    # zmiennej) nie moze dalej ufac naglowkowi.
    rm -f "$REAL_IP_CONF"
fi

# --- brama: wspolne haslo na serwer testowy ----------------------------------
BRAMA_CONF="$OUT_DIR/05-bpp-brama.conf"
BRAMA_INC="$OUT_DIR/bpp-brama.inc"
# Brzegi obcinamy tak samo jak brama.html (trim), w tym \r z .env z Windows.
BRAMA_HASLO=$(printf '%s' "${BPP_BRAMA_HASLO:-}" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
if [ -n "$BRAMA_HASLO" ]; then
    BRAMA_SKROT=$(printf '%s' "$BRAMA_HASLO" | sha256sum | cut -d' ' -f1)
    # `volatile`: po `rewrite` i `error_page` zmienia sie $uri, a zwykla mapa
    # pamietalaby wynik dla pierwszego adresu (petla zamiast strony z haslem).
    # Wyjatki po $uri (znormalizowanym — tym samym, po ktorym nginx wybiera
    # location), osobno od ciasteczka: sklejone w jeden napis daloby sie
    # oszukac trescia ciasteczka.
    # shellcheck disable=SC2016  # $uri itd. to zmienne NGINKSA, nie sh
    {
        echo "# Wygenerowane przez $ME — NIE EDYTOWAC, zmieniaj BPP_BRAMA_HASLO w .env."
        echo 'map $uri $bpp_brama_wyjatek {'
        echo '    volatile;'
        echo '    default               0;'
        echo '    /healthz              1;'
        echo '    /__brama/             1;'
        echo '    /__brama/brama.html   1;'
        echo '}'
        echo 'map $cookie_bpp_brama $bpp_brama_haslo_ok {'
        echo '    default 0;'
        # regex, nie zwykly klucz: 64 znaki nie mieszcza sie w domyslnym
        # map_hash_bucket_size (64) i nginx nie wstaje ([emerg]).
        echo "    ~^$BRAMA_SKROT\$ 1;"
        echo '}'
        echo 'map $bpp_brama_wyjatek$bpp_brama_haslo_ok $bpp_brama_zamknieta {'
        echo '    volatile;'
        echo '    default "";'
        echo '    00      1;'
        echo '}'
    } > "$BRAMA_CONF"
    # shellcheck disable=SC2016  # jw.
    {
        echo "# Wygenerowane przez $ME — NIE EDYTOWAC, zmieniaj BPP_BRAMA_HASLO w .env."
        echo 'if ($bpp_brama_zamknieta) { rewrite ^ /__brama/ last; }'
        echo 'location = /__brama/ {'
        echo '    error_page 403 /__brama/brama.html;'
        echo '    return 403;'
        echo '}'
        echo 'location = /__brama/brama.html {'
        echo '    internal;'
        echo '    alias /usr/share/nginx/html/brama.html;'
        echo '    include /etc/nginx/conf.d/security-headers.conf;'
        echo '    add_header Cache-Control "no-store" always;'
        echo '    add_header X-Robots-Tag "noindex, nofollow" always;'
        echo '}'
    } > "$BRAMA_INC"
    log "brama: serwis za wspolnym haslem (BPP_BRAMA_HASLO)"
else
    rm -f "$BRAMA_CONF"
    echo "# BPP_BRAMA_HASLO puste — brama wylaczona" > "$BRAMA_INC"
fi

if [ "$RATE" -gt 0 ]; then
    OPIS_RATE="${RATE} r/s (burst ${BURST})"
else
    OPIS_RATE="wylaczony"
fi
if [ "$CONN" -gt 0 ]; then
    OPIS_CONN="${CONN} naraz"
else
    OPIS_CONN="wylaczony"
fi
if [ "$IP_RATE" -gt 0 ]; then
    OPIS_IP="${IP_RATE} r/s (od reki ${IP_BURST}, kolejka ${IP_QUEUE})"
else
    OPIS_IP="wylaczone"
fi
log "globalny limit do appservera: tempo $OPIS_RATE, rownoleglosc $OPIS_CONN"
log "spowalnianie per IP: $OPIS_IP"
