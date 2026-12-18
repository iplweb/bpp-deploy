#!/usr/bin/env bash
#
# Testy scripts/autoupdate.sh — bez prawdziwego gita/dockera/make, bez sieci.
#
# Mockujemy w PATH:
#   git    -> fetch/rev-parse/merge-base/pull sterowane zmiennymi MOCK_GIT_*,
#             `git pull` zapisuje marker do $MARKER.
#   docker -> `compose config --images` staly; `compose pull` przelacza stan
#             (gdy MOCK_IMAGE_CHANGE=1); `image inspect` zwraca ID zalezne od
#             stanu (przed/po) -> tak symulujemy nowszy obraz.
#   make   -> zapisuje wywolany cel do $MARKER; `db-backup` moze zwrocic blad
#             (MOCK_BACKUP_FAIL=1).
#
# Sprawdzamy DECYZJE (czy wolano `make run`), a nie prawdziwe wdrozenie.
#
# Wyjatek: testy 35-37 stawiaja prawdziwa petle w prawdziwym screenie (osobny
# SCREENDIR). Bez screena sa pomijane; BPP_REQUIRE_SCREEN=1 robi z tego FAIL.
#
# Uruchomienie: `make test-autoupdate` lub `bash scripts/test-autoupdate.sh`

set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$REPO_DIR/scripts/autoupdate.sh"

if [ ! -f "$SCRIPT" ]; then
	echo "BLAD: brak $SCRIPT" >&2
	exit 1
fi

TEST_ROOT="$(mktemp -d -t bpp-au-test-XXXXXX)"
MOCK_BIN="$TEST_ROOT/mock-bin"
mkdir -p "$MOCK_BIN"

# --- Mock git ---------------------------------------------------------------
# rev-parse HEAD        -> MOCK_GIT_LOCAL   (domyslnie "AAA")
# rev-parse origin/main -> MOCK_GIT_REMOTE  (domyslnie "AAA" == brak zmian)
# merge-base --is-ancestor -> exit 0 gdy MOCK_GIT_ANCESTOR=1 (domyslnie 1)
# fetch                 -> exit 0 (MOCK_GIT_FETCH_FAIL=1 -> blad)
# pull                  -> zapisz "make? git-pull" do MARKER, exit 0
cat > "$MOCK_BIN/git" <<'EOF'
#!/bin/sh
case "$1 $2" in
  "rev-parse --git-dir") echo ".git"; exit 0 ;;
esac
case "$1" in
  fetch) [ "${MOCK_GIT_FETCH_FAIL:-0}" = "1" ] && exit 1; exit 0 ;;
  rev-parse)
    case "$2" in
      HEAD) echo "${MOCK_GIT_LOCAL:-AAA}"; exit 0 ;;
      origin/main) echo "${MOCK_GIT_REMOTE:-AAA}"; exit 0 ;;
      HEAD:*)
        # Odcisk plikow definiujacych petle. Zmienia sie DOPIERO po `git pull`
        # (marker), czyli dokladnie tak jak w rzeczywistosci.
        if [ "${MOCK_LOOP_CHANGED:-0}" = "1" ] && grep -q git-pull "$MARKER" 2>/dev/null; then
          echo "LOOPNEW"; else echo "LOOPOLD"; fi
        exit 0 ;;
    esac
    echo "X"; exit 0 ;;
  merge-base) [ "${MOCK_GIT_ANCESTOR:-1}" = "1" ] && exit 0; exit 1 ;;
  pull) echo "git-pull" >> "$MARKER"; exit 0 ;;
esac
exit 0
EOF
chmod +x "$MOCK_BIN/git"

# --- Mock docker ------------------------------------------------------------
# compose config --images -> jeden obraz
# compose pull            -> gdy MOCK_IMAGE_CHANGE=1, ustaw stan "after"
# image inspect           -> ID zalezne od pliku stanu (przed/po pull)
cat > "$MOCK_BIN/docker" <<'EOF'
#!/bin/sh
# MOCK_CONTAINER_ID   -> dziala kontener na tym ID obrazu (sekcja 2b); puste = brak
# MOCK_CONTAINER_IMAGE / MOCK_CONTAINER_SERVICE -> jego obraz i usluga
if [ "$1" = "compose" ] && [ "$2" = "config" ]; then
	case "$3" in --services) echo "appserver"; exit 0 ;; esac
	echo "iplweb/bpp_appserver:latest"; exit 0
fi
if [ "$1" = "compose" ] && [ "$2" = "pull" ]; then
	# MOCK_PULL_FAIL=1 -> rejestr nie odpowiada, stan obrazow bez zmian.
	[ "${MOCK_PULL_FAIL:-0}" = "1" ] && exit 1
	if [ "${MOCK_IMAGE_CHANGE:-0}" = "1" ] || [ "${MOCK_IMAGE_UNTAGGED:-0}" = "1" ]; then
		echo after > "$STATE_FILE"
	fi
	exit 0
fi
if [ "$1" = "compose" ] && [ "$2" = "ps" ]; then
	[ -n "${MOCK_CONTAINER_ID:-}" ] && echo "c0ffee"
	exit 0
fi
if [ "$1" = "inspect" ]; then
	echo "${MOCK_CONTAINER_IMAGE:-iplweb/bpp_appserver:latest} $MOCK_CONTAINER_ID ${MOCK_CONTAINER_SERVICE:-appserver}"
	exit 0
fi
if [ "$1" = "image" ] && [ "$2" = "inspect" ]; then
	if [ -f "$STATE_FILE" ] && [ "$(cat "$STATE_FILE")" = "after" ]; then
		echo "sha256:new"; exit 0
	fi
	# MOCK_IMAGE_UNTAGGED=1 odwzorowuje obraz, ktory ZOSTAL ODTAGOWANY: tag nie
	# istnieje, ale sam obraz siedzi na dysku (trzyma go dzialajacy kontener).
	# Prawdziwy `docker image inspect` wypisuje wtedy na stdout PUSTA LINIE
	# i konczy sie kodem != 0 — jedno i drugie ma znaczenie dla parsowania.
	if [ "${MOCK_IMAGE_UNTAGGED:-0}" = "1" ]; then
		echo ""; exit 1
	fi
	echo "sha256:old"; exit 0
fi
exit 0
EOF
chmod +x "$MOCK_BIN/docker"

# --- Mock crontab -----------------------------------------------------------
# `crontab -l` zwraca wpis straznika tylko przy MOCK_CRON_WATCHDOG=1.
cat > "$MOCK_BIN/crontab" <<'EOF'
#!/bin/sh
if [ "$1" = "-l" ]; then
	if [ "${MOCK_CRON_WATCHDOG:-0}" = "1" ]; then
		echo "*/15 * * * * cd /repo && make screen-with-autoupdate  # BPP-AUTOUPDATE"
		exit 0
	fi
	exit 1
fi
exit 0
EOF
chmod +x "$MOCK_BIN/crontab"

# --- Mock screen ------------------------------------------------------------
# Odnotowuje zabicie sesji zamiast je wykonywac.
cat > "$MOCK_BIN/screen" <<'EOF'
#!/bin/sh
for a in "$@"; do
	[ "$a" = "quit" ] && echo "screen-quit" >> "$MARKER"
done
exit 0
EOF
chmod +x "$MOCK_BIN/screen"

# --- Mock make --------------------------------------------------------------
# Zapisuje cel do MARKER. db-backup moze zwrocic blad (MOCK_BACKUP_FAIL=1).
#
# Przy `make run` zapisuje tez zawartosc pliku wlasciciela locka oraz komende
# procesu o zapisanym PID — tak sprawdzamy, ze lock w TRAKCIE cyklu wskazuje
# na zywy autoupdate.sh (inaczej kazdy trwajacy cykl wygladalby na osierocony).
cat > "$MOCK_BIN/make" <<'EOF'
#!/bin/sh
echo "make-$1" >> "$MARKER"
if [ "$1" = "run" ]; then echo "run-ok=${BPP_PRACE_SERWISOWE_OK:-}" >> "$MARKER"; fi
if [ "$1" = "run" ] && [ -f "${AUTOUPDATE_LOCK_DIR:-}/owner" ]; then
	sed 's/^/owner-/' "$AUTOUPDATE_LOCK_DIR/owner" >> "$MARKER"
	owner_pid="$(sed -n 's/^pid=//p' "$AUTOUPDATE_LOCK_DIR/owner")"
	printf 'owner-args=%s\n' "$(ps -p "$owner_pid" -o args= 2>/dev/null)" >> "$MARKER"
fi
if [ "$1" = "db-backup" ] && [ "${MOCK_BACKUP_FAIL:-0}" = "1" ]; then
	exit 1
fi
exit 0
EOF
chmod +x "$MOCK_BIN/make"

# Procesy-atrapy wlascicieli locka (testy 17+). Ubijane w cleanup.
HOLDER_PIDS=""

# shellcheck disable=SC2317  # wywolywane przez trap
cleanup() {
	for p in $HOLDER_PIDS; do
		kill -- "$p" 2>/dev/null || true  # atrapa mogla juz zniknac — to nie blad
	done
	rm -rf "$TEST_ROOT"
}
trap cleanup EXIT

PASS=0
FAIL=0
green() { printf "\033[32m%s\033[0m\n" "$*"; }
red()   { printf "\033[31m%s\033[0m\n" "$*"; }
pass()  { green "  PASS: $1"; PASS=$((PASS + 1)); }
fail()  { red   "  FAIL: $1"; FAIL=$((FAIL + 1)); }

# Odpala jeden cykl w izolacji. Kazdy przebieg: swiezy MARKER, swiezy stan
# obrazu, swiezy katalog locka. Zmienne MOCK_* przekazywane przez srodowisko.
run_cycle() {
	export MARKER="$TEST_ROOT/marker.$$.$RANDOM"
	export STATE_FILE="$TEST_ROOT/state.$$.$RANDOM"
	export LAST_LOCK_DIR="$TEST_ROOT/lock.$$.$RANDOM"
	: > "$MARKER"
	rm -f "$STATE_FILE"
	set +e
	env -u MAKE -u MAKEFLAGS \
		PATH="$MOCK_BIN:$PATH" \
		MARKER="$MARKER" STATE_FILE="$STATE_FILE" \
		AUTOUPDATE_LOCK_DIR="$LAST_LOCK_DIR" \
		AUTOUPDATE_CRON_LOG="$TEST_ROOT/cron.log" \
		BPP_PRACE_SERWISOWE_FILE="${PRACE:-$TEST_ROOT/brak-prac-serwisowych}" \
		AUTOUPDATE_ZALEGLE_FILE="${ZALEGLE:-$TEST_ROOT/zalegle.$$.$RANDOM}" \
		MOCK_CONTAINER_ID="${MOCK_CONTAINER_ID:-}" \
		STY="${MOCK_STY:-}" \
		MOCK_CRON_WATCHDOG="${MOCK_CRON_WATCHDOG:-0}" \
		MOCK_LOOP_CHANGED="${MOCK_LOOP_CHANGED:-0}" \
		AUTOUPDATE_SELF_RESTART="${AUTOUPDATE_SELF_RESTART:-1}" \
		MOCK_GIT_LOCAL="${MOCK_GIT_LOCAL:-AAA}" \
		MOCK_GIT_REMOTE="${MOCK_GIT_REMOTE:-AAA}" \
		MOCK_GIT_ANCESTOR="${MOCK_GIT_ANCESTOR:-1}" \
		MOCK_GIT_FETCH_FAIL="${MOCK_GIT_FETCH_FAIL:-0}" \
		MOCK_IMAGE_CHANGE="${MOCK_IMAGE_CHANGE:-0}" \
		MOCK_IMAGE_UNTAGGED="${MOCK_IMAGE_UNTAGGED:-0}" \
		MOCK_BACKUP_FAIL="${MOCK_BACKUP_FAIL:-0}" \
		AUTOUPDATE_DB_BACKUP="${AUTOUPDATE_DB_BACKUP:-0}" \
		AUTOUPDATE_WARNING_MINUTES="${AUTOUPDATE_WARNING_MINUTES:-0}" \
		bash "$SCRIPT" >/dev/null 2>&1
	RUN_EXIT=$?
	set -e
}

marker_has() { grep -q "$1" "$MARKER" 2>/dev/null; }

assert_deployed() {
	if marker_has "make-run"; then pass "$1"; else fail "$1 (oczekiwano make run)"; fi
}
assert_not_deployed() {
	if marker_has "make-run"; then fail "$1 (make run nie powinien byc wywolany)"; else pass "$1"; fi
}
assert_exit() {
	if [ "$1" = "$RUN_EXIT" ]; then pass "$2"; else fail "$2 (oczekiwane exit=$1, otrzymano $RUN_EXIT)"; fi
}

echo "== Testy scripts/autoupdate.sh =="

# 1. Brak zmian (obraz i commit aktualne) -> brak deployu.
MOCK_GIT_REMOTE=AAA MOCK_IMAGE_CHANGE=0 run_cycle
assert_not_deployed "brak zmian -> brak make run"
assert_exit 0 "brak zmian -> exit 0"
if [ -e "$LAST_LOCK_DIR" ]; then fail "zwykly koniec cyklu zostawil lock ($LAST_LOCK_DIR)"; else pass "zwykly koniec cyklu zwalnia lock"; fi

# 2. Nowy obraz -> deploy (bez git pull, bo commit ten sam).
MOCK_GIT_REMOTE=AAA MOCK_IMAGE_CHANGE=1 run_cycle
assert_deployed "nowy obraz -> make run"
if marker_has "git-pull"; then fail "nowy obraz nie powinien wolac git pull"; else pass "nowy obraz -> bez git pull"; fi

# 3. Nowy commit (fast-forward) -> git pull + deploy.
MOCK_GIT_REMOTE=BBB MOCK_GIT_ANCESTOR=1 MOCK_IMAGE_CHANGE=0 run_cycle
assert_deployed "nowy commit -> make run"
if marker_has "git-pull"; then pass "nowy commit -> git pull"; else fail "nowy commit -> brak git pull"; fi

# 4. Rozjazd (nie fast-forward) i brak nowego obrazu -> brak deployu.
MOCK_GIT_REMOTE=BBB MOCK_GIT_ANCESTOR=0 MOCK_IMAGE_CHANGE=0 run_cycle
assert_not_deployed "rozjazd bez nowego obrazu -> brak make run"

# 5. Backup wlaczony i pada -> brak deployu, exit != 0.
AUTOUPDATE_DB_BACKUP=1 MOCK_BACKUP_FAIL=1 MOCK_IMAGE_CHANGE=1 run_cycle
assert_not_deployed "backup pada -> brak make run"
if [ "$RUN_EXIT" -ne 0 ]; then pass "backup pada -> exit != 0"; else fail "backup pada -> exit powinien byc != 0"; fi

# 6. Backup wlaczony i OK -> backup + deploy.
AUTOUPDATE_DB_BACKUP=1 MOCK_BACKUP_FAIL=0 MOCK_IMAGE_CHANGE=1 run_cycle
if marker_has "make-db-backup"; then pass "backup on -> make db-backup"; else fail "backup on -> brak db-backup"; fi
assert_deployed "backup on + OK -> make run"

# 7. AUTOUPDATE_WARNING_MINUTES -> deploy przez sesje z ostrzezeniem.
# Rozroznik: sesja z ostrzezeniem zaczyna od `make pull`, a zwykla sciezka
# autoupdate wola `docker compose pull` bezposrednio i `make pull` nie pada.
# Obraz w tym tescie nie zna komend countdownu (mock dockera nie zwraca
# 'show_countdown'), wiec sprawdzamy tez, ze brak wsparcia NIE zatrzymuje petli.
AUTOUPDATE_WARNING_MINUTES=5 MOCK_IMAGE_CHANGE=1 run_cycle
assert_deployed "ostrzezenie wlaczone -> make run"
if marker_has "make-pull"; then pass "ostrzezenie wlaczone -> sesja z ostrzezeniem (make pull)"; else fail "ostrzezenie wlaczone -> brak make pull"; fi
assert_exit 0 "ostrzezenie + stary obraz -> exit 0 (petla nie staje)"

# 8. Ostrzezenie + backup -> kopia W OKNIE BANERA (w sesji z ostrzezeniem, po
# `make pull`), a nie przed nia; dokladnie jedna kopia.
AUTOUPDATE_WARNING_MINUTES=1 AUTOUPDATE_DB_BACKUP=1 MOCK_IMAGE_CHANGE=1 run_cycle
assert_deployed "ostrzezenie + backup -> make run"
kopie="$(grep -c "make-db-backup" "$MARKER" 2>/dev/null || true)"
if [ "$kopie" = "1" ]; then pass "ostrzezenie + backup -> dokladnie jedna kopia"; else fail "ostrzezenie + backup -> kopii: $kopie (oczekiwano 1)"; fi
p_pull="$(grep -n "make-pull" "$MARKER" | head -1 | cut -d: -f1)"
p_kopia="$(grep -n "make-db-backup" "$MARKER" | head -1 | cut -d: -f1)"
if [ -n "$p_pull" ] && [ -n "$p_kopia" ] && [ "$p_pull" -lt "$p_kopia" ]; then
	pass "ostrzezenie + backup -> kopia w sesji z ostrzezeniem (po make pull)"
else
	fail "ostrzezenie + backup -> kopia nie w oknie banera (pull=${p_pull:-brak}, kopia=${p_kopia:-brak})"
fi

AUTOUPDATE_WARNING_MINUTES=1 AUTOUPDATE_DB_BACKUP=1 MOCK_BACKUP_FAIL=1 MOCK_IMAGE_CHANGE=1 run_cycle
assert_not_deployed "ostrzezenie + backup pada -> brak make run"
if [ "$RUN_EXIT" -ne 0 ]; then pass "ostrzezenie + backup pada -> exit != 0"; else fail "ostrzezenie + backup pada -> exit powinien byc != 0"; fi

# 8b. Ustawienie z .env dziala od razu (czytane w kazdym cyklu), nawet gdy
# srodowisko petli ma stara wartosc.
CFG_TMP="$TEST_ROOT/cfg.$$"
mkdir -p "$CFG_TMP"
printf 'AUTOUPDATE_WARNING_MINUTES="1"\nINNA=x\n' >"$CFG_TMP/.env"
export BPP_CONFIGS_DIR="$CFG_TMP"
AUTOUPDATE_WARNING_MINUTES=0 MOCK_IMAGE_CHANGE=1 run_cycle
unset BPP_CONFIGS_DIR
if marker_has "make-pull"; then pass ".env w kazdym cyklu -> ostrzezenie z .env"; else fail ".env w kazdym cyklu -> ostrzezenie z .env nie zadzialalo"; fi

# 9. Odtagowany obraz ("none -> ID") NIE jest nowsza wersja.
#
# REGRESJA Z PRODUKCJI (2026-08-05). `mcuadros/ofelia:0.3.21` gubil tag po
# kazdym deployu: `docker system prune -af` z konca `make up` nie mogl skasowac
# obrazu (trzyma go dzialajacy kontener ofelii), wiec zdjal z niego referencje.
# Kolejny cykl widzial "none -> ID", uznawal to za nowsza wersje i wdrazal cala
# produkcje od nowa — i tak w kolko, co AUTOUPDATE_INTERVAL. Obraz przez caly
# czas byl na dysku; pull trwal 2 sekundy, bo wracal sam TAG.
MOCK_GIT_REMOTE=AAA MOCK_IMAGE_CHANGE=0 MOCK_IMAGE_UNTAGGED=1 run_cycle
assert_not_deployed "odtagowany obraz -> brak make run"
assert_exit 0 "odtagowany obraz -> exit 0"

# 10. Odtagowanie NIE MOZE maskowac prawdziwej zmiany, gdy przyszla razem
# z commitem — deploy ma sie odpalic sciezka git_changed. To wlasnie dlatego
# pominiecie "none -> ID" niczego nie gubi przy NOWEJ usludze w compose.
MOCK_GIT_REMOTE=BBB MOCK_GIT_ANCESTOR=1 MOCK_IMAGE_UNTAGGED=1 run_cycle
assert_deployed "odtagowany obraz + nowy commit -> make run"

# 11-15. Samorestart petli po zmianie JEJ WLASNEGO kodu (Makefile/deployment.mk).
#
# Petla `make autoupdate` rozwinela swoje cialo i AUTOUPDATE_INTERVAL w chwili
# startu, wiec `git pull` jej NIE odswieza — w przeciwienstwie do tego skryptu,
# ktory jest wolany swiezo co iteracje. Jedyne wyjscie to zakonczyc sesje screen
# i dac sie wskrzesic straznikowi z crona.
assert_screen_quit() {
	if marker_has "screen-quit"; then pass "$1"; else fail "$1 (oczekiwano zabicia sesji screen)"; fi
}
assert_no_screen_quit() {
	if marker_has "screen-quit"; then fail "$1 (sesja screen NIE powinna zostac zabita)"; else pass "$1"; fi
}

# 11. Komplet warunkow -> sesja ginie, straznik ja podniesie.
MOCK_GIT_REMOTE=BBB MOCK_GIT_ANCESTOR=1 MOCK_LOOP_CHANGED=1 \
	MOCK_STY="12345.bpp-autoupdate" MOCK_CRON_WATCHDOG=1 run_cycle
assert_deployed "zmiana kodu petli -> najpierw deploy"
assert_screen_quit "zmiana kodu petli + screen + straznik -> koniec sesji"

# 12. LOCK MUSI BYC ZWOLNIONY PRZED ZABICIEM SESJI.
# `screen -X quit` ubija proces bez szansy na `trap EXIT`. Osierocony lock
# zatrzymalby KAZDY nastepny cykl ("inny cykl trwa") — auto-update bylby martwy,
# a jedynym sladem jedna linijka w logu. To najgrozniejszy blad tej sciezki.
if [ -d "$LAST_LOCK_DIR" ]; then
	fail "zabicie sesji zostawilo osierocony lock ($LAST_LOCK_DIR)"
else
	pass "zabicie sesji nie zostawia osieroconego locka"
fi

# 13. Brak straznika -> NIE zabijamy. Petla stanelaby na zawsze, czyli
# auto-update umarlby po cichu przy okazji wlasnej aktualizacji.
MOCK_GIT_REMOTE=BBB MOCK_GIT_ANCESTOR=1 MOCK_LOOP_CHANGED=1 \
	MOCK_STY="12345.bpp-autoupdate" MOCK_CRON_WATCHDOG=0 run_cycle
assert_no_screen_quit "zmiana kodu petli bez straznika -> sesja zostaje"
assert_exit 0 "zmiana kodu petli bez straznika -> exit 0"

# 14. Poza screenem (np. reczne `make autoupdate` na wprost) -> nie ma czego
# zabijac ani co wskrzeszac.
MOCK_GIT_REMOTE=BBB MOCK_GIT_ANCESTOR=1 MOCK_LOOP_CHANGED=1 \
	MOCK_STY="" MOCK_CRON_WATCHDOG=1 run_cycle
assert_no_screen_quit "zmiana kodu petli poza screenem -> sesja zostaje"

# 15. Furtka awaryjna.
MOCK_GIT_REMOTE=BBB MOCK_GIT_ANCESTOR=1 MOCK_LOOP_CHANGED=1 \
	MOCK_STY="12345.bpp-autoupdate" MOCK_CRON_WATCHDOG=1 AUTOUPDATE_SELF_RESTART=0 run_cycle
assert_no_screen_quit "AUTOUPDATE_SELF_RESTART=0 -> sesja zostaje"

# 16. Deploy bez zmiany kodu petli NIE moze zabijac sesji — inaczej kazda
# aktualizacja obrazu kosztowalaby przerwe w petli do nastepnego straznika.
MOCK_GIT_REMOTE=BBB MOCK_GIT_ANCESTOR=1 MOCK_LOOP_CHANGED=0 \
	MOCK_STY="12345.bpp-autoupdate" MOCK_CRON_WATCHDOG=1 run_cycle
assert_deployed "zwykly deploy -> make run"
assert_no_screen_quit "zwykly deploy -> sesja zostaje"

# 8. Lock zajety -> exit 0, brak deployu.
export MARKER="$TEST_ROOT/marker.lock"
: > "$MARKER"
LOCKED="$TEST_ROOT/held-lock.d"
mkdir -p "$LOCKED"
set +e
env -u MAKE -u MAKEFLAGS PATH="$MOCK_BIN:$PATH" MARKER="$MARKER" \
	STATE_FILE="$TEST_ROOT/state.lock" \
	AUTOUPDATE_LOCK_DIR="$LOCKED" MOCK_IMAGE_CHANGE=1 \
	AUTOUPDATE_ZALEGLE_FILE="$TEST_ROOT/zalegle.lock" \
	bash "$SCRIPT" >/dev/null 2>&1
LOCK_EXIT=$?
set -e
if [ "$LOCK_EXIT" = "0" ]; then pass "lock zajety -> exit 0"; else fail "lock zajety -> exit 0 (otrzymano $LOCK_EXIT)"; fi
if grep -q "make-run" "$MARKER" 2>/dev/null; then fail "lock zajety -> nie powinien deployowac"; else pass "lock zajety -> brak make run"; fi

# 17-26. Osierocony lock.
#
# REGRESJA Z PRODUKCJI (2026-09-10). Cykl nie dokonczyl sie (SIGKILL albo
# restart hosta — oba omijaja `trap EXIT`), katalog locka zostal na dysku
# i kazdy nastepny cykl przez dwie doby konczyl sie na "inny cykl trwa".
# Lock trzyma wiec plik `owner` (pid, rozruch, start), a zajety lock jest
# przejmowany tylko wtedy, gdy DA SIE WYKAZAC, ze wlasciciel nie zyje.
# Zywego wlasciciela NIGDY nie przejmujemy — nawet ponad limit wieku tylko
# ostrzegamy (deploy moze jeszcze trwac; dwa rownolegle bylyby gorsze).

# Cykl z lockiem przygotowanym przez test. $1 = katalog locka. Wyjscie w $OUT.
# Rozruch hosta podstawiony na sztywno, zeby testy nie zalezaly od platformy.
run_with_lock() {
	export MARKER="$TEST_ROOT/marker.$$.$RANDOM"
	OUT="$TEST_ROOT/out.$$.$RANDOM"
	: > "$MARKER"
	set +e
	env -u MAKE -u MAKEFLAGS PATH="$MOCK_BIN:$PATH" MARKER="$MARKER" \
		STATE_FILE="$TEST_ROOT/state.$$.$RANDOM" \
		AUTOUPDATE_LOCK_DIR="$1" AUTOUPDATE_BOOT_ID="rozruch-A" \
		AUTOUPDATE_ZALEGLE_FILE="$TEST_ROOT/zalegle.$$.$RANDOM" \
		MOCK_IMAGE_CHANGE=1 \
		bash "$SCRIPT" >"$OUT" 2>&1
	RUN_EXIT=$?
	set -e
}

# $1=katalog $2=pid $3=rozruch $4=start (epoch)
make_lock() {
	mkdir -p "$1"
	printf 'pid=%s\nboot=%s\nstarted=%s\n' "$2" "$3" "$4" > "$1/owner"
}

out_has() { grep -q "$1" "$OUT" 2>/dev/null; }

assert_lock_kept() {
	if [ -f "$1/owner" ] && grep -qx "pid=$2" "$1/owner"; then pass "$3"; else fail "$3 (lock wlasciciela $2 zniknal lub zostal nadpisany)"; fi
}

NOW="$(date +%s)"

# Atrapa zywego cyklu: proces, ktorego komenda zawiera `autoupdate.sh`.
mkdir -p "$TEST_ROOT/holder"
printf 'while :; do sleep 1; done\n' > "$TEST_ROOT/holder/autoupdate.sh"
bash "$TEST_ROOT/holder/autoupdate.sh" &
HOLDER_PID=$!
# Atrapa recznego deployu z iplweb-hosts (bpp-prace.sh deploy trzyma ten sam lock).
printf 'while :; do sleep 1; done\n' > "$TEST_ROOT/holder/x-bpp-prace.sh"
bash "$TEST_ROOT/holder/x-bpp-prace.sh" &
DEPLOY_PID=$!
# Zywy proces, ale NIE autoupdate.sh (PID uzyty ponownie przez system).
sleep 300 &
OTHER_PID=$!
HOLDER_PIDS="$HOLDER_PID $OTHER_PID $DEPLOY_PID"
# PID na pewno martwy.
sh -c 'exit 0' &
DEAD_PID=$!
wait "$DEAD_PID" || true  # kod wyjscia atrapy bez znaczenia, liczy sie tylko to, ze nie zyje

# 17. W trakcie cyklu lock wskazuje na zywy autoupdate.sh. Bez tego pliku
# kazdy trwajacy cykl wygladalby dla nastepnego na lock bez wlasciciela.
MOCK_IMAGE_CHANGE=1 run_cycle
if marker_has "^owner-pid=[0-9][0-9]*$"; then pass "lock w trakcie cyklu ma pid wlasciciela"; else fail "lock w trakcie cyklu nie ma pid wlasciciela"; fi
if marker_has "^owner-boot=."; then pass "lock w trakcie cyklu ma identyfikator rozruchu"; else fail "lock w trakcie cyklu nie ma identyfikatora rozruchu"; fi
if marker_has "^owner-started=[0-9][0-9]*$"; then pass "lock w trakcie cyklu ma czas startu"; else fail "lock w trakcie cyklu nie ma czasu startu"; fi
if marker_has "^owner-args=.*autoupdate\.sh"; then pass "pid w locku to proces autoupdate.sh"; else fail "pid w locku nie wskazuje na autoupdate.sh"; fi

# 18. Zywy wlasciciel, ten sam rozruch, swiezy -> pomijamy, lock nietkniety.
L="$TEST_ROOT/l18.d"; make_lock "$L" "$HOLDER_PID" rozruch-A "$NOW"
run_with_lock "$L"
if marker_has "make-run"; then fail "zywy wlasciciel -> nie powinien deployowac"; else pass "zywy wlasciciel -> brak make run"; fi
assert_exit 0 "zywy wlasciciel -> exit 0"
assert_lock_kept "$L" "$HOLDER_PID" "zywy wlasciciel -> lock nietkniety"
if out_has "limit"; then fail "swiezy zywy wlasciciel -> nie powinno byc ostrzezenia o limicie"; else pass "swiezy zywy wlasciciel -> bez ostrzezenia o limicie"; fi

# 19. Zywy wlasciciel ponad limit (180 min > 120) -> TYLKO ostrzezenie.
L="$TEST_ROOT/l19.d"; make_lock "$L" "$HOLDER_PID" rozruch-A "$((NOW - 180 * 60))"
run_with_lock "$L"
if marker_has "make-run"; then fail "zywy wlasciciel ponad limit -> nie powinien deployowac"; else pass "zywy wlasciciel ponad limit -> brak make run"; fi
assert_lock_kept "$L" "$HOLDER_PID" "zywy wlasciciel ponad limit -> lock nietkniety"
if out_has "limit" && out_has "$HOLDER_PID"; then pass "zywy wlasciciel ponad limit -> ostrzezenie z PID"; else fail "zywy wlasciciel ponad limit -> brak ostrzezenia z PID"; fi

# 20. Limit z AUTOUPDATE_LOCK_MAX_AGE_MINUTES: 30 min przy limicie 10 -> ostrzezenie.
L="$TEST_ROOT/l20.d"; make_lock "$L" "$HOLDER_PID" rozruch-A "$((NOW - 30 * 60))"
AUTOUPDATE_LOCK_MAX_AGE_MINUTES=10 run_with_lock "$L"
if out_has "limit"; then pass "AUTOUPDATE_LOCK_MAX_AGE_MINUTES obnizony -> ostrzezenie"; else fail "AUTOUPDATE_LOCK_MAX_AGE_MINUTES ignorowany"; fi

# 21. Zywy PID z INNEGO rozruchu -> host wstawal, lock martwy -> przejecie.
L="$TEST_ROOT/l21.d"; make_lock "$L" "$HOLDER_PID" rozruch-B "$NOW"
run_with_lock "$L"
if marker_has "make-run"; then pass "lock sprzed restartu hosta -> przejecie i deploy"; else fail "lock sprzed restartu hosta -> brak przejecia"; fi
# Powod w logu jest czescia kontraktu — to jedyna wskazowka dla operatora,
# DLACZEGO lock zniknal. Bez tych asercji galezie "martwy PID" i "inny proces"
# bylyby nierozroznialne (obie przejmuja).
if out_has "restartem hosta"; then pass "lock sprzed restartu hosta -> powod w logu"; else fail "lock sprzed restartu hosta -> brak powodu w logu"; fi

# 22. Martwy PID -> przejecie.
L="$TEST_ROOT/l22.d"; make_lock "$L" "$DEAD_PID" rozruch-A "$NOW"
run_with_lock "$L"
if marker_has "make-run"; then pass "martwy wlasciciel -> przejecie i deploy"; else fail "martwy wlasciciel -> brak przejecia"; fi
if out_has "PID $DEAD_PID nie zyje"; then pass "martwy wlasciciel -> powod w logu"; else fail "martwy wlasciciel -> brak powodu w logu"; fi
if [ -e "$L" ]; then fail "po przejeciu lock nie zostal zwolniony na koncu cyklu"; else pass "po przejeciu lock zwolniony na koncu cyklu"; fi
if ls -d "$L".* >/dev/null 2>&1; then fail "przejecie zostawilo smieci ($(ls -d "$L".*))"; else pass "przejecie nie zostawia smieci"; fi

# 23. PID zyje, ale to inny proces niz autoupdate.sh -> przejecie.
L="$TEST_ROOT/l23.d"; make_lock "$L" "$OTHER_PID" rozruch-A "$NOW"
run_with_lock "$L"
if marker_has "make-run"; then pass "PID zajety przez inny proces -> przejecie i deploy"; else fail "PID zajety przez inny proces -> brak przejecia"; fi
if out_has "PID $OTHER_PID nalezy juz do innego procesu"; then pass "PID zajety przez inny proces -> powod w logu"; else fail "PID zajety przez inny proces -> brak powodu w logu"; fi

# 23a. Lock recznego deployu z iplweb-hosts (bpp-prace.sh) -> zywy, pomijamy.
L="$TEST_ROOT/l23a.d"; make_lock "$L" "$DEPLOY_PID" rozruch-A "$NOW"
run_with_lock "$L"
if marker_has "make-run"; then fail "reczny deploy (bpp-prace) trwa -> nie powinien deployowac"; else pass "reczny deploy (bpp-prace) trwa -> brak make run"; fi
assert_lock_kept "$L" "$DEPLOY_PID" "reczny deploy (bpp-prace) trwa -> lock nietkniety"

# 24. Lock bez pliku owner (starsza wersja skryptu), starszy niz limit -> przejecie.
L="$TEST_ROOT/l24.d"; mkdir -p "$L"; touch -t 202001010000 "$L"
run_with_lock "$L"
if marker_has "make-run"; then pass "stary lock bez wlasciciela -> przejecie i deploy"; else fail "stary lock bez wlasciciela -> brak przejecia"; fi

# 25. Ktos inny wlasnie przejmuje (swiezy katalog przejmowania) -> pomijamy.
# Bez tej blokady dwa procesy mogly uznac lock za martwy naraz, a drugi
# przenioslby w bok SWIEZY lock pierwszego — i oba wdrazalyby rownolegle.
L="$TEST_ROOT/l25.d"; make_lock "$L" "$DEAD_PID" rozruch-A "$NOW"; mkdir -p "$L.takeover"
run_with_lock "$L"
if marker_has "make-run"; then fail "przejmowanie w toku -> nie powinien deployowac"; else pass "przejmowanie w toku -> brak make run"; fi

# 26. Osierocona blokada przejmowania (starsza niz minuta) nie moze zablokowac
# przejecia na zawsze — to bylby ten sam blad pietro wyzej.
L="$TEST_ROOT/l26.d"; make_lock "$L" "$DEAD_PID" rozruch-A "$NOW"; mkdir -p "$L.takeover"; touch -t 202001010000 "$L.takeover"
run_with_lock "$L"
if marker_has "make-run"; then pass "osierocona blokada przejmowania -> przejecie i deploy"; else fail "osierocona blokada przejmowania -> brak przejecia"; fi

# 27-34. Obraz pobrany przez kogos innego, a niewdrozony.
#
# REGRESJA Z PRODUKCJI (2026-11). Obrazy pobrala petla-duch (patrz 35), a wlasciwa
# petla porownywala ID tylko przed i po WLASNYM pull — "brak zmian", wdrozenie
# przepadlo na tydzien. To samo robi reczne `make pull`.
#
# Mock: tag wskazuje na sha256:old (bez zmian w tym cyklu), kontener na inne ID.
APP="iplweb/bpp_appserver:latest"
Z="$TEST_ROOT/zalegle"
dawno="od=$(( $(date +%s) - 61 * 60 ))"

# 27. Pierwsze zauwazenie -> tylko zapis. Miedzy `pull` a `up` recznego
# wdrozenia roznica jest normalna; drugie rownolegle `make run` byloby grozne.
rm -f "$Z"; ZALEGLE="$Z" MOCK_CONTAINER_ID="sha256:stary" run_cycle
assert_not_deployed "zaleglosc zauwazona pierwszy raz -> jeszcze bez make run"
if grep -q "^$APP sha256:old od=[0-9]" "$Z" 2>/dev/null; then pass "zaleglosc -> zapisana z czasem"; else fail "zaleglosc -> brak zapisu z czasem"; fi

# 28. Kolejny cykl przed uplywem zwloki -> nadal nic, czas zauwazenia bez zmian.
mlody="od=$(( $(date +%s) - 59 * 60 ))"
echo "$APP sha256:old $mlody" > "$Z"; ZALEGLE="$Z" MOCK_CONTAINER_ID="sha256:stary" run_cycle
assert_not_deployed "zaleglosc mlodsza niz zwloka -> bez make run"
if grep -qx "$APP sha256:old $mlody" "$Z"; then pass "zaleglosc -> czas zauwazenia sie nie przesuwa"; else fail "zaleglosc -> czas zauwazenia przesuniety"; fi

# 29. Po zwloce -> deploy, a proba odnotowana.
echo "$APP sha256:old $dawno" > "$Z"; ZALEGLE="$Z" MOCK_CONTAINER_ID="sha256:stary" run_cycle
assert_deployed "zaleglosc po zwloce -> make run"
if grep -qx "$APP sha256:old wdrazano" "$Z"; then pass "zaleglosc -> proba odnotowana"; else fail "zaleglosc -> proba nieodnotowana"; fi

# 30. Kontener mimo deployu zostal na starym ID -> NIE ponawiamy. Bez tego
# wracalaby petla z testu 9: pelny redeploy produkcji co cykl.
ZALEGLE="$Z" MOCK_CONTAINER_ID="sha256:stary" run_cycle
assert_not_deployed "zaleglosc po nieskutecznym wdrozeniu -> bez ponawiania"
ZALEGLE="$Z" MOCK_CONTAINER_ID="sha256:stary" run_cycle
assert_not_deployed "zaleglosc po nieskutecznym wdrozeniu -> takze w nastepnym cyklu"
if grep -qx "$APP sha256:old wdrazano" "$Z"; then pass "zaleglosc -> znacznik proby nie ginie"; else fail "zaleglosc -> znacznik proby zginal"; fi

# 31. Kontener na wlasciwym obrazie -> zapis zaleglosci znika (wdrozyl kto inny).
echo "$APP sha256:old $dawno" > "$Z"; ZALEGLE="$Z" MOCK_CONTAINER_ID="sha256:old" run_cycle
assert_not_deployed "kontener aktualny -> brak make run"
if [ -s "$Z" ]; then fail "kontener aktualny -> zaleglosc nie wyczyszczona"; else pass "kontener aktualny -> zaleglosc wyczyszczona"; fi

# 32. Odtagowany obraz (none) nie jest zalegloscia: ani gdy pull przywrocil tag
# (to samo ID co kontener), ani gdy pull sie nie udal i tagu nadal nie ma.
echo "$APP sha256:new $dawno" > "$Z"; ZALEGLE="$Z" MOCK_IMAGE_UNTAGGED=1 MOCK_CONTAINER_ID="sha256:new" run_cycle
assert_not_deployed "odtagowany obraz dzialajacego kontenera -> brak make run"

rm -f "$Z"; ZALEGLE="$Z" MOCK_PULL_FAIL=1 MOCK_IMAGE_UNTAGGED=1 MOCK_CONTAINER_ID="sha256:new" run_cycle
if [ -s "$Z" ]; then fail "brak tagu po nieudanym pull -> zapisany jako zaleglosc"; else pass "brak tagu po nieudanym pull -> to nie zaleglosc"; fi

# 33. Usluga spoza aktywnych profili — `make up` jej nie odtworzy.
echo "$APP sha256:old $dawno" > "$Z"
ZALEGLE="$Z" MOCK_CONTAINER_SERVICE=workerserver-status MOCK_CONTAINER_ID="sha256:stary" run_cycle
assert_not_deployed "usluga spoza aktywnych profili -> brak make run"

# 34. Wylacznik, zly zapis, padajacy backup.
echo "$APP sha256:old $dawno" > "$Z"
AUTOUPDATE_ZALEGLE_MINUTES=0 ZALEGLE="$Z" MOCK_CONTAINER_ID="sha256:stary" run_cycle
assert_not_deployed "AUTOUPDATE_ZALEGLE_MINUTES=0 -> wylaczone"
mkdir "$Z.tmp"  # zapis stanu idzie przez ten plik, wiec katalog go psuje
ZALEGLE="$Z" MOCK_CONTAINER_ID="sha256:stary" run_cycle
assert_not_deployed "nie mozna zapisac stanu -> brak make run"
assert_exit 0 "nie mozna zapisac stanu -> exit 0"
rmdir "$Z.tmp"
ZALEGLE="$Z" AUTOUPDATE_DB_BACKUP=1 MOCK_BACKUP_FAIL=1 MOCK_CONTAINER_ID="sha256:stary" run_cycle
assert_not_deployed "zaleglosc, backup pada -> brak make run"
if grep -qx "$APP sha256:old $dawno" "$Z"; then pass "zaleglosc, backup pada -> proba nie jest zuzyta"; else fail "zaleglosc, backup pada -> proba zuzyta"; fi

# 35-37. Petla przezywa zamkniecie sesji screen — na PRAWDZIWYM screenie
# i prawdziwym ciele petli z mk/deployment.mk (reszta to atrapy).
#
# REGRESJA Z PRODUKCJI (2026-11). `screen -X quit` zamyka terminal, jadro wysyla
# SIGHUP tylko liderowi sesji (make), a make czeka na dziecko, czyli na
# nieskonczona petle. Mock screena z testow 11-16 nie mial szans tego zauwazyc.
if ! command -v screen >/dev/null 2>&1 || [ ! -d /proc/self/fd ]; then
	if [ "${BPP_REQUIRE_SCREEN:-0}" = "1" ]; then
		fail "brak screena lub /proc, a BPP_REQUIRE_SCREEN=1"
	else
		echo "  SKIP: prawdziwa petla w screenie (brak screena lub /proc)"
	fi
else
	LOOP_REPO="$TEST_ROOT/petla-repo"
	mkdir -p "$LOOP_REPO/scripts" "$TEST_ROOT/screen-bin" "$TEST_ROOT/sock"
	# Gniazdo screena ma limit dlugosci sciezki; TEST_ROOT jest krotki.
	chmod 700 "$TEST_ROOT/sock"
	cp "$REPO_DIR/mk/deployment.mk" "$LOOP_REPO/Makefile"
	cp "$SCRIPT" "$LOOP_REPO/scripts/autoupdate.sh"
	for m in docker crontab; do cp "$MOCK_BIN/$m" "$TEST_ROOT/screen-bin/$m"; done
	# Pierwszy krok cyklu czeka na bramke — inaczej szybki cykl potrafi skonczyc
	# petle, zanim test zdazy ustalic jej PID.
	{
		printf '#!/bin/sh\nwhile [ ! -e "%s" ]; do sleep 0.1; done\n' "$TEST_ROOT/bramka"
		sed 1d "$MOCK_BIN/git"
	} > "$TEST_ROOT/screen-bin/git"
	chmod +x "$TEST_ROOT/screen-bin/git"
	# `make` prawdziwy dla petli, atrapa dla skryptu (przez zmienna MAKE).
	cp "$MOCK_BIN/make" "$TEST_ROOT/screen-bin/make-atrapa"

	petla_srodowisko() {
		env -u STY -u MAKEFLAGS -u MAKELEVEL \
			SCREENDIR="$TEST_ROOT/sock" PATH="$TEST_ROOT/screen-bin:$PATH" \
			MAKE="$TEST_ROOT/screen-bin/make-atrapa" \
			MARKER="$MARKER" STATE_FILE="$TEST_ROOT/state.$$.$RANDOM" \
			AUTOUPDATE_CRON_LOG="$TEST_ROOT/petla-cron.log" \
			AUTOUPDATE_LOCK_DIR="$TEST_ROOT/petla.lock" \
			AUTOUPDATE_ZALEGLE_FILE="$TEST_ROOT/petla.zalegle" \
			AUTOUPDATE_INTERVAL=2 AUTOUPDATE_SCREEN_NAME=bpp-test \
			MOCK_CRON_WATCHDOG=1 "$@"
	}

	# Start petli; PID make'a (lidera sesji terminala) w PETLA_PID.
	petla_start() {
		export MARKER="$TEST_ROOT/marker.$$.$RANDOM"
		: > "$MARKER"
		: > "$TEST_ROOT/petla-cron.log"
		rm -f "$TEST_ROOT/bramka"
		petla_srodowisko "$@" make -C "$LOOP_REPO" screen-with-autoupdate </dev/null >"$TEST_ROOT/petla.out" 2>&1 || cat "$TEST_ROOT/petla.out"
		PETLA_PID=""
		for _ in 1 2 3 4 5 6 7 8 9 10; do
			# `screen -list` bez sesji konczy sie kodem 1 — to stan do odczekania.
			SCREEN_PID="$({ petla_srodowisko screen -list 2>/dev/null || true; } | sed -n 's/^[[:space:]]*\([0-9]*\)\.bpp-test.*/\1/p')"
			if [ -n "$SCREEN_PID" ]; then
				PETLA_PID="$(ps -e -o pid= -o ppid= | awk -v p="$SCREEN_PID" '$2 == p { print $1; exit }')"
				[ -n "$PETLA_PID" ] && break
			fi
			sleep 0.2
		done
		touch "$TEST_ROOT/bramka"
		HOLDER_PIDS="$HOLDER_PIDS ${PETLA_PID:+-$PETLA_PID}"
		if [ -z "$PETLA_PID" ]; then
			echo "  Petla nie wystartowala:"; cat "$TEST_ROOT/petla.out"
			petla_srodowisko screen -list || true  # kod 1 = brak sesji; tu tylko diagnostyka
		fi
	}

	# Petla = zywe procesy sesji terminala, ktorej liderem byl make.
	petla_zyje() { ps -e -o sid= -o stat= | awk -v s="$PETLA_PID" '$1 == s && $2 !~ /^Z/ { z = 1 } END { exit !z }'; }
	czekaj_na_koniec_petli() {
		for _ in $(seq 1 40); do
			petla_zyje || return 0
			sleep 0.2
		done
		return 1
	}

	# Scenariusz produkcyjny: git pull zmienil kod petli -> cykl konczy sesje.
	# 35. Sesja I petla maja zniknac.
	petla_start MOCK_GIT_REMOTE=BBB MOCK_LOOP_CHANGED=1
	if [ -z "$PETLA_PID" ] && ! marker_has make-run; then fail "petla w screenie nie wystartowala"; fi
	if [ -n "$PETLA_PID" ] && czekaj_na_koniec_petli; then pass "samorestart -> petla konczy sie razem z sesja"; else fail "samorestart -> petla-duch PID $PETLA_PID zyje po zamknieciu sesji"; fi
	if grep -q 'osierocona' "$TEST_ROOT/petla-cron.log"; then fail "samorestart -> petla skonczyla sie dopiero jako duch, w nastepnym cyklu"; else pass "samorestart -> petla konczy sie od razu, nie jako duch"; fi
	if marker_has make-run; then pass "samorestart -> deploy byl przed koncem petli"; else fail "samorestart -> brak deployu"; fi
	if grep -q 'koncze sesje screen "bpp-test"' "$TEST_ROOT/petla-cron.log"; then pass "samorestart -> wpis w logu straznika"; else fail "samorestart -> brak wpisu w logu straznika"; fi
	if [ -e "$TEST_ROOT/petla.lock" ]; then fail "samorestart zostawil lock"; else pass "samorestart nie zostawia locka"; fi
	if petla_srodowisko screen -list 2>/dev/null | grep -q '\.bpp-test'; then fail "samorestart -> sesja screen nadal jest"; else pass "samorestart -> sesja screen zniknela"; fi

	# 36. Sesja zamknieta z zewnatrz (operator, smierc screena): duch konczy sie
	# w najblizszym cyklu i NIE wykonuje juz zadnej pracy.
	petla_start
	for _ in 1 2 3 4 5 6 7 8 9 10; do
		[ -n "$PETLA_PID" ] && [ ! -d "$TEST_ROOT/petla.lock" ] && break
		sleep 0.2
	done
	sleep 0.5
	petla_srodowisko screen -S bpp-test -X quit >/dev/null 2>&1 || true
	if [ -n "$PETLA_PID" ] && czekaj_na_koniec_petli; then pass "zamknieta sesja -> petla-duch konczy sie sama"; else fail "zamknieta sesja -> petla-duch PID $PETLA_PID zyje dalej"; fi
	if grep -q 'koncze osierocona petle' "$TEST_ROOT/petla-cron.log"; then pass "zamknieta sesja -> powod w logu straznika"; else fail "zamknieta sesja -> brak powodu w logu straznika"; fi
	if [ -e "$TEST_ROOT/petla.lock" ]; then fail "duch zostawil lock"; else pass "duch nie zostawia locka"; fi

	# 37. Zywa sesja -> petla NIE moze uznac sie za ducha. Falszywe wykrycie to
	# cicha smierc auto-update, gorsza niz sam duch.
	petla_start
	sleep 5
	if [ -n "$PETLA_PID" ] && petla_zyje; then pass "zywa sesja -> petla dziala dalej (kilka cykli)"; else fail "zywa sesja -> petla zakonczyla sie sama"; fi
	if [ -s "$TEST_ROOT/petla-cron.log" ]; then fail "zywa sesja -> wpis o duchu w logu straznika"; else pass "zywa sesja -> bez wpisu o duchu"; fi
	petla_srodowisko screen -S bpp-test -X quit >/dev/null 2>&1 || true
	czekaj_na_koniec_petli || true  # sprzatanie; ducha i tak ubije cleanup
fi

# 38. Znacznik prac serwisowych -> cykl pominiety mimo nowego commita i obrazu,
# lock zwolniony, znacznik nietkniety.
export PRACE="$TEST_ROOT/prace-serwisowe"
printf 'kto=test\npowod=apt + reboot\nod=%s\nboot=x\n' "$(date +%s)" > "$PRACE"
MOCK_GIT_REMOTE=BBB MOCK_IMAGE_CHANGE=1 run_cycle
assert_not_deployed "prace serwisowe -> brak make run"
if marker_has "git-pull"; then fail "prace serwisowe -> git pull nie powinien byc wolany"; else pass "prace serwisowe -> bez git pull"; fi
assert_exit 0 "prace serwisowe -> exit 0"
if [ -e "$LAST_LOCK_DIR" ]; then fail "prace serwisowe -> lock zostal"; else pass "prace serwisowe -> lock zwolniony"; fi
if [ -f "$PRACE" ]; then pass "prace serwisowe -> znacznik nietkniety"; else fail "prace serwisowe -> znacznik zniknal"; fi
rm -f "$PRACE"; unset PRACE

# 39. Bez znacznika ten sam cykl wdraza (kontrola testu 38).
MOCK_GIT_REMOTE=BBB MOCK_IMAGE_CHANGE=1 run_cycle
assert_deployed "bez znacznika -> make run"
# 40. Znacznik zalozony W TRAKCIE cyklu nie przerywa jego `make run` na bramce `up`.
if marker_has "run-ok=1"; then pass "cykl po sprawdzeniu -> make run z BPP_PRACE_SERWISOWE_OK=1"; else fail "cykl po sprawdzeniu -> make run bez BPP_PRACE_SERWISOWE_OK=1"; fi

echo ""
echo "Wynik: $PASS PASS, $FAIL FAIL"
[ "$FAIL" -eq 0 ]
