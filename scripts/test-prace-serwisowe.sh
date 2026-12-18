#!/usr/bin/env bash
#
# Testy scripts/prace-serwisowe.sh i celu `make prace-serwisowe-sprawdz`
# (bramka przed `make up`). Bez dockera, bez sieci.
#
# Uruchomienie: `make test-prace-serwisowe` lub `bash scripts/test-prace-serwisowe.sh`

set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$REPO_DIR/scripts/prace-serwisowe.sh"
TEST_ROOT="$(mktemp -d -t bpp-prace-test-XXXXXX)"
trap 'rm -rf "$TEST_ROOT"' EXIT
export BPP_PRACE_SERWISOWE_FILE="$TEST_ROOT/znacznik"

PASS=0
FAIL=0
pass() { printf '  PASS: %s\n' "$1"; PASS=$((PASS + 1)); }
fail() { printf '  FAIL: %s\n' "$1"; FAIL=$((FAIL + 1)); }

echo "== Testy scripts/prace-serwisowe.sh =="

if bash "$SCRIPT" sprawdz >/dev/null; then pass "brak znacznika -> sprawdz exit 0"; else fail "brak znacznika -> sprawdz exit 0"; fi

if bash "$SCRIPT" wlacz >/dev/null 2>&1; then fail "wlacz bez powodu powinno odmowic"; else pass "wlacz bez powodu -> odmowa"; fi
if [ -e "$BPP_PRACE_SERWISOWE_FILE" ]; then fail "wlacz bez powodu zalozyl znacznik"; else pass "wlacz bez powodu -> bez znacznika"; fi

BPP_PRACE_SERWISOWE_KTO="ansible" bash "$SCRIPT" wlacz "apt + reboot" >/dev/null
if grep -qx 'kto=ansible' "$BPP_PRACE_SERWISOWE_FILE" && grep -qx 'powod=apt + reboot' "$BPP_PRACE_SERWISOWE_FILE" && grep -q '^od=[0-9][0-9]*$' "$BPP_PRACE_SERWISOWE_FILE"; then
	pass "wlacz -> kto, powod, od w pliku"
else
	fail "wlacz -> zla zawartosc: $(cat "$BPP_PRACE_SERWISOWE_FILE")"
fi

out="$(bash "$SCRIPT" sprawdz)" && rc=0 || rc=$?
if [ "$rc" = 1 ] && printf '%s' "$out" | grep -q 'apt + reboot'; then pass "znacznik -> sprawdz exit 1 z powodem"; else fail "znacznik -> sprawdz rc=$rc out=$out"; fi

if bash "$SCRIPT" wlacz "drugie prace" >/dev/null 2>&1; then fail "drugie wlacz powinno odmowic"; else pass "drugie wlacz -> odmowa, nie nadpisuje"; fi
if grep -qx 'powod=apt + reboot' "$BPP_PRACE_SERWISOWE_FILE"; then pass "drugie wlacz -> pierwszy powod zostaje"; else fail "drugie wlacz nadpisalo znacznik"; fi

# Bramka `make up`: odmawia przy znaczniku, BPP_PRACE_SERWISOWE_OK=1 wymusza.
if make -s -C "$REPO_DIR" -f mk/deployment.mk prace-serwisowe-sprawdz >/dev/null 2>&1; then
	fail "make prace-serwisowe-sprawdz przy znaczniku powinno odmowic"
else
	pass "make prace-serwisowe-sprawdz przy znaczniku -> odmowa"
fi
if BPP_PRACE_SERWISOWE_OK=1 make -s -C "$REPO_DIR" -f mk/deployment.mk prace-serwisowe-sprawdz >/dev/null 2>&1; then
	pass "BPP_PRACE_SERWISOWE_OK=1 -> bramka przepuszcza"
else
	fail "BPP_PRACE_SERWISOWE_OK=1 -> bramka nadal odmawia"
fi

# Glowna bramka (Makefile): przy znaczniku kazdy cel spoza listy dozwolonych odmawia.
# `make -n`: bez wykonywania; odmowe poznajemy po komunikacie (w repo bez .env
# czesc celow nie istnieje - "brak regul" to nie odmowa bramki).
# Wyjscie do zmiennej: pod pipefail kod make (2) przykrylby wynik grepa.
odmawia() { local out; out="$(make -n -C "$REPO_DIR" "$@" 2>&1 >/dev/null || true)"; case "$out" in *'trwaja prace serwisowe'*) return 0 ;; esac; return 1; }
for cel in run up restart refresh up-quick up-appserver migrate celery-status createsuperuser test-upgrade setup; do
	if odmawia "$cel"; then pass "bramka: make $cel odmawia"; else fail "bramka: make $cel przepuszczony mimo znacznika"; fi
done
for cel in prace-serwisowe-status prace-serwisowe-wylacz logs ps health stop db-backup shell test-autoupdate help version; do
	if odmawia "$cel"; then fail "bramka: make $cel zablokowany, a jest dozwolony"; else pass "bramka: make $cel dozwolony"; fi
done
if odmawia logs run; then pass "bramka: dozwolony + zabroniony w jednym wywolaniu -> odmowa"; else fail "bramka: logs run przepuszczony"; fi
if BPP_PRACE_SERWISOWE_OK=1 odmawia run; then fail "bramka: BPP_PRACE_SERWISOWE_OK=1 nie przepuszcza"; else pass "bramka: BPP_PRACE_SERWISOWE_OK=1 przepuszcza"; fi
if odmawia run BPP_PRACE_SERWISOWE_OK=1; then fail "bramka: OK=1 z linii polecen nie przepuszcza"; else pass "bramka: OK=1 z linii polecen przepuszcza"; fi

bash "$SCRIPT" wylacz >/dev/null
if [ -e "$BPP_PRACE_SERWISOWE_FILE" ]; then fail "wylacz nie usunal znacznika"; else pass "wylacz -> znacznik usuniety"; fi
if odmawia run; then fail "bez znacznika: make run zablokowany"; else pass "bez znacznika: make run przepuszczony"; fi
if make -s -C "$REPO_DIR" -f mk/deployment.mk prace-serwisowe-sprawdz >/dev/null 2>&1; then pass "bez znacznika -> bramka przepuszcza"; else fail "bez znacznika -> bramka odmawia"; fi
if bash "$SCRIPT" wylacz >/dev/null; then pass "wylacz bez znacznika -> exit 0"; else fail "wylacz bez znacznika -> blad"; fi

echo ""
echo "Wynik: $PASS PASS, $FAIL FAIL"
[ "$FAIL" -eq 0 ]
