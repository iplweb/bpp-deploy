#!/usr/bin/env bash
#
# Znacznik prac serwisowych: "BPP jest celowo zatrzymany, nie podnos go sam".
#
# Plik `.prace-serwisowe` w katalogu repo. Przezywa reboot (w przeciwienstwie do
# locka auto-update), bo zaklada go to, co BPP zatrzymuje na czas prac:
# `make upgrade` w iplweb-hosts (apt + reboot), restart bazy zewnetrznej, admin.
# Szanuja go:
#   - scripts/autoupdate.sh  - pomija cykl (nie zrobi `make run` w trakcie prac),
#   - kazdy cel make spoza PRACE_SERWISOWE_DOZWOLONE (Makefile; m.in. up, run,
#     migrate) - odmawia (BPP_PRACE_SERWISOWE_OK=1 wymusza),
#   - start BPP przy starcie systemu (bpp-start.service z iplweb-hosts) - nie
#     podnosi stosu.
# Zdejmuje go ten, kto go zalozyl, po udanym starcie BPP. Po nieudanych pracach
# zostaje: host stoi, dopoki ktos nie sprawdzi i nie zdejmie go recznie.
#
# Uzycie:
#   bash scripts/prace-serwisowe.sh wlacz "powod"   # albo: make prace-serwisowe-wlacz POWOD="..."
#   bash scripts/prace-serwisowe.sh wylacz          #       make prace-serwisowe-wylacz
#   bash scripts/prace-serwisowe.sh status          #       make prace-serwisowe-status
#   bash scripts/prace-serwisowe.sh sprawdz         # exit 1 + opis, gdy zalozony
#
# Plik: key=value (kto, powod, od - epoch, boot - boot_id przy zalozeniu).
# Sciezka do testow: BPP_PRACE_SERWISOWE_FILE.

set -uo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PLIK="${BPP_PRACE_SERWISOWE_FILE:-$REPO_DIR/.prace-serwisowe}"

pole() {
	awk -F= -v k="$1" '$1 == k { sub(/^[^=]*=/, ""); print; exit }' "$PLIK" 2>/dev/null
}

opis() {
	od="$(pole od)"
	case "$od" in
		'' | *[!0-9]*) kiedy="?" ;;
		*) kiedy="$(date -d "@$od" '+%Y-%m-%d %H:%M' 2>/dev/null || date -r "$od" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "$od")" ;;
	esac
	printf 'prace serwisowe od %s: %s (%s)\n' "$kiedy" "$(pole powod)" "$(pole kto)"
}

case "${1:-status}" in
	wlacz)
		powod="${2:-}"
		[ -n "$powod" ] || { echo "Podaj powod: $0 wlacz \"powod\"" >&2; exit 2; }
		if [ -e "$PLIK" ]; then
			echo "Znacznik juz jest - $(opis)" >&2
			echo "Zdejmij go najpierw (wylacz), jesli to stare prace." >&2
			exit 1
		fi
		boot="$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || true)"
		# noclobber = O_EXCL: z dwoch rownoczesnych `wlacz` znacznik dostaje tylko jeden.
		if ! (set -o noclobber; printf 'kto=%s\npowod=%s\nod=%s\nboot=%s\n' \
			"${BPP_PRACE_SERWISOWE_KTO:-${USER:-?}@$(hostname 2>/dev/null || echo ?)}" \
			"$(printf '%s' "$powod" | tr '\n' ' ')" "$(date +%s)" "$boot" > "$PLIK") 2>/dev/null; then
			echo "Nie moge zalozyc $PLIK (juz jest albo brak zapisu)" >&2
			exit 1
		fi
		echo "Zalozony: $(opis)"
		;;
	wylacz)
		if [ -e "$PLIK" ]; then
			echo "Zdejmuje: $(opis)"
			rm -f "$PLIK"
		else
			echo "Brak znacznika prac serwisowych."
		fi
		;;
	status)
		if [ -e "$PLIK" ]; then opis; else echo "Brak znacznika prac serwisowych."; fi
		;;
	sprawdz)
		[ -e "$PLIK" ] || exit 0
		opis
		exit 1
		;;
	*)
		echo "Uzycie: $0 wlacz \"powod\" | wylacz | status | sprawdz" >&2
		exit 2
		;;
esac
