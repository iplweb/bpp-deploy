#!/usr/bin/env bash
#
# autoupdate.sh — JEDEN cykl nienadzorowanej aktualizacji BPP.
#
# Sprawdza, czy pojawil sie nowszy commit na origin/main LUB nowszy obraz Docker.
# Jesli tak: (opcjonalny backup) -> git pull --ff-only -> make run.
# Idempotentny: brak zmian -> nic nie robi, exit 0. Jedyny stan miedzy cyklami to
# .autoupdate-zalegle (obrazy pobrane, a niewdrozone — sekcja 2b).
#
# Harmonogram jest ZEWNETRZNY — `make autoupdate` odpala ten skrypt w petli pod
# screen/tmux; ten sam skrypt dziala tez 1:1 pod cronem/systemd. Skrypt wolany
# swiezo co iteracje, wiec po `git pull` nastepny cykl uzywa juz nowej logiki.
#
# Zmienne srodowiskowe (wszystkie z domyslnymi):
#   AUTOUPDATE_DB_BACKUP=1     -> `make db-backup` przed deployem (domyslnie wyl.);
#                                  z AUTOUPDATE_WARNING_MINUTES — w oknie banera
#   AUTOUPDATE_LOCK_DIR=<dir>   -> nadpisanie katalogu locka (glownie do testow)
#   AUTOUPDATE_LOCK_MAX_AGE_MINUTES=120 -> po tylu minutach trwajacy cykl jest
#                                  glosno zglaszany jako wiszacy (lock zywego
#                                  procesu NIE jest przejmowany), a lock bez
#                                  pliku owner uznawany za osierocony
#   AUTOUPDATE_BOOT_ID=<id>     -> nadpisanie identyfikatora rozruchu (testy)
#   AUTOUPDATE_WARNING_MINUTES  -> gdy > 0, deploy idzie przez sesje z
#                                  ostrzezeniem (baner N minut -> blokada ->
#                                  deploy -> odblokowanie). Puste/0 = jak dotad.
#   AUTOUPDATE_SELF_RESTART=0   -> wylacza samorestart petli po zmianie jej
#                                  wlasnego kodu (patrz sekcja 5)
#   AUTOUPDATE_ZALEGLE_MINUTES=60 -> po tylu minutach obraz pobrany przez kogos
#                                  innego, a niewdrozony, zostaje wdrozony
#                                  (sekcja 2b); 0 = wylaczone
#   AUTOUPDATE_ZALEGLE_FILE     -> nadpisanie pliku stanu sekcji 2b (testy)
#   AUTOUPDATE_CRON_LOG         -> log straznika; tu trafiaja komunikaty, ktore
#                                  musza przezyc sesje screen
#
# `make run` dostaje BPP_SKIP_HEALTH_GATE=1 — inaczej prompt [s]/[d] bramki
# zdrowia zablokowalby petle pod pseudo-TTY screena (kontrakt z CLAUDE.md).
#
# Uruchomienie: bash scripts/autoupdate.sh   (albo w petli: make autoupdate)

set -uo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
MAKE="${MAKE:-make}"

# Ustawienia AUTOUPDATE_WARNING_MINUTES / AUTOUPDATE_DB_BACKUP czytamy z .env
# w KAZDYM cyklu. Petla `make autoupdate` eksportuje .env tylko raz, przy
# starcie, wiec bez tego zmiana w .env dzialalaby dopiero po restarcie sesji.
# .env jest zrodlem prawdy: nadpisuje wartosci zamrozone w srodowisku petli.
if [ -n "${BPP_CONFIGS_DIR:-}" ] && [ -f "$BPP_CONFIGS_DIR/.env" ]; then
	while IFS='=' read -r _klucz _wartosc; do
		case "$_klucz" in
			AUTOUPDATE_WARNING_MINUTES | AUTOUPDATE_DB_BACKUP)
				_wartosc="${_wartosc%\"}"
				_wartosc="${_wartosc#\"}"
				_wartosc="${_wartosc%\'}"
				_wartosc="${_wartosc#\'}"
				export "$_klucz=$_wartosc"
				;;
		esac
	done <"$BPP_CONFIGS_DIR/.env"
	unset _klucz _wartosc
fi
GIT="${GIT:-git}"
DOCKER="${DOCKER:-docker}"
LOCK_DIR="${AUTOUPDATE_LOCK_DIR:-$REPO_DIR/.autoupdate.lock.d}"

log() { printf '%s  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

# Komunikat, ktory MUSI przezyc sesje screen: bufor okna ginie razem z nia.
# Log straznika to jedyne miejsce, do ktorego operator potem zajrzy.
log_trwaly() {
	printf '%s  autoupdate: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" \
		>> "${AUTOUPDATE_CRON_LOG:-$REPO_DIR/.autoupdate-cron.log}" 2>/dev/null || true
}

# Czy nasz rodzic to petla `while` z `make autoupdate`. Skrypt wolany z crona,
# systemd albo z reki ma innego rodzica i jego nie wolno zabic.
#
# `kill "$PPID"` konczy petle (make pada zaraz po niej) i MUSI byc ostatnia
# czynnoscia: koniec lidera sesji terminala wysyla SIGHUP takze nam.
rodzic_to_petla() {
	case "$(ps -p "$PPID" -o args= 2>/dev/null)" in
		*while*scripts/autoupdate.sh*) return 0 ;;
	esac
	return 1
}

# --- 0. Petla-duch: sesja screen zamknieta, a petla zyje ---------------------
# Zamkniecie sesji (`screen -X quit`, smierc screena) NIE konczy petli. Jadro
# wysyla SIGHUP tylko liderowi sesji terminala, czyli make'owi, a make po SIGHUP
# czeka na swoje dziecko — a tym dzieckiem jest nieskonczony `while`, ktory
# sygnalu nie dostaje. Duch pracuje potem obok nowej petli i szkodzi: pobiera
# obrazy, po czym `make run` pada na zapisie do nieistniejacego terminala, a nowa
# petla widzi obrazy juz pobrane (produkcja, 2026-11: tydzien bez wdrozen).
#
# Sprawdzenie siedzi TUTAJ, a nie w ciele petli, bo tylko ten skrypt dziala takze
# w petlach juz uruchomionych (mk/deployment.mk maja zamrozony). PRZED lockiem:
# duch nie moze go zajmowac. Warunek dotyczy stdout — petla swiadomie odlaczona
# z wyjsciem do pliku to nie duch. /proc jest tylko na Linuksie, wiec na macOS
# sprawdzenie po prostu nie zadziala (petla produkcyjna zyje na Linuksie).
case "$(readlink "/proc/$$/fd/1" 2>/dev/null)" in
	"/dev/pts/"*" (deleted)")
		if rodzic_to_petla; then
			log_trwaly "terminal petli juz nie istnieje (sesja screen \"${STY:-?}\" zamknieta) — koncze osierocona petle (PID $PPID)."
			kill "$PPID"
		else
			log_trwaly "terminal juz nie istnieje, a rodzic (PID $PPID) nie wyglada na petle — pomijam cykl."
		fi
		exit 0 ;;
esac

# --- Lock (mkdir jest atomowy i przenosny; flock nie ma na macOS) ------------
# Zajety lock: inny cykl auto-update trwa — nie nakladamy sie. (Reczny `make run`
# locka NIE sprawdza; `make deploy` z iplweb-hosts bierze go sam, przez bpp-prace.sh.)
#
# OSIEROCONY LOCK. SIGKILL (OOM killer, kill -9) i restart hosta omijaja
# `trap EXIT`, a katalog zostaje na dysku — kazdy kolejny cykl konczylby sie na
# "inny cykl trwa", az ktos zajrzy do screena (produkcja, 2026-09-10: dwie doby).
# Dlatego w locku lezy plik `owner` (pid, rozruch hosta, start), a zajety lock
# przejmujemy TYLKO, gdy da sie wykazac, ze wlasciciel nie zyje: inny rozruch,
# martwy PID albo PID nalezacy juz do innego procesu. Zywego wlasciciela nie
# ruszamy nigdy — ponad AUTOUPDATE_LOCK_MAX_AGE_MINUTES tylko glosno ostrzegamy:
# deploy moze jeszcze trwac, a dwa rownolegle sa gorsze niz jeden stojacy.
LOCK_MAX_AGE_MINUTES="${AUTOUPDATE_LOCK_MAX_AGE_MINUTES:-120}"
case "$LOCK_MAX_AGE_MINUTES" in
	''|*[!0-9]*)
		log "OSTRZEZENIE: AUTOUPDATE_LOCK_MAX_AGE_MINUTES='$LOCK_MAX_AGE_MINUTES' to nie liczba minut — przyjmuje 120."
		LOCK_MAX_AGE_MINUTES=120 ;;
esac

# Rozny po kazdym starcie hosta — PID z locka sprzed restartu nie zostanie
# wziety za zywy, gdy system nada ten numer innemu procesowi.
boot_id() {
	if [ -n "${AUTOUPDATE_BOOT_ID:-}" ]; then
		printf '%s' "$AUTOUPDATE_BOOT_ID"
	elif [ -r /proc/sys/kernel/random/boot_id ]; then
		cat /proc/sys/kernel/random/boot_id
	else
		# macOS. Gdy i tego brak: puste, a porownanie rozruchu jest pomijane
		# (zostaje sprawdzenie PID) — celowo nie przerywamy cyklu.
		sysctl -n kern.boottime 2>/dev/null || true
	fi
}

owner_field() {
	awk -F= -v k="$1" '$1 == k { sub(/^[^=]*=/, ""); print; exit }' "$LOCK_DIR/owner" 2>/dev/null
}

lock_acquire() {
	mkdir "$LOCK_DIR" 2>/dev/null || return 1
	# Przez plik tymczasowy + mv: czytajacy widzi plik pelny albo zaden.
	if ! { printf 'pid=%s\nboot=%s\nstarted=%s\n' "$$" "$(boot_id)" "$(date +%s)" > "$LOCK_DIR/owner.tmp" \
		&& mv "$LOCK_DIR/owner.tmp" "$LOCK_DIR/owner"; }; then
		log "OSTRZEZENIE: nie moge zapisac $LOCK_DIR/owner — po awarii lock zwolni dopiero limit $LOCK_MAX_AGE_MINUTES min."
	fi
	return 0
}

# Bez `rm -rf`: kasujemy wylacznie wlasne pliki, wiec pomylkowy
# AUTOUPDATE_LOCK_DIR wskazujacy na cudzy katalog skonczy sie na bledzie rmdir.
lock_remove() {
	rm -f "$LOCK_DIR/owner" "$LOCK_DIR/owner.tmp"
	[ -d "$LOCK_DIR" ] || return 0
	rmdir "$LOCK_DIR" 2>/dev/null && return 0
	log "OSTRZEZENIE: nie moge usunac $LOCK_DIR (zawiera obce pliki?)."
	return 1
}

lock_release() {
	# Cudzego locka nie zwalniamy.
	if [ -f "$LOCK_DIR/owner" ] && [ "$(owner_field pid)" != "$$" ]; then
		return 0
	fi
	lock_remove
}

# 0 + $lock_stale_reason, gdy wlasciciel na pewno nie zyje; 1, gdy zyje albo
# nie da sie tego rozstrzygnac.
lock_is_stale() {
	lock_stale_reason=""
	owner_pid="$(owner_field pid)"
	case "$owner_pid" in
		''|*[!0-9]*)
			# Brak wlasciciela: lock ze starszej wersji skryptu albo SIGKILL
			# miedzy mkdir a zapisem pliku. Zostaje sam wiek katalogu.
			if [ -n "$(find "$LOCK_DIR" -maxdepth 0 -mmin +"$LOCK_MAX_AGE_MINUTES" 2>/dev/null)" ]; then
				lock_stale_reason="lock bez wlasciciela starszy niz $LOCK_MAX_AGE_MINUTES min"
				return 0
			fi
			return 1 ;;
	esac

	owner_boot="$(owner_field boot)"
	current_boot="$(boot_id)"
	if [ -n "$owner_boot" ] && [ -n "$current_boot" ] && [ "$owner_boot" != "$current_boot" ]; then
		lock_stale_reason="zalozony przed restartem hosta przez PID $owner_pid"
		return 0
	fi

	# Pusty wynik `ps` znaczy "nie ma procesu" tylko wtedy, gdy `ps` w ogole
	# dziala — inaczej brak ps wzielibysmy za martwego wlasciciela.
	[ -n "$(ps -p "$$" -o args= 2>/dev/null)" ] || return 1
	owner_args="$(ps -p "$owner_pid" -o args= 2>/dev/null)"
	if [ -z "$owner_args" ]; then
		lock_stale_reason="proces PID $owner_pid nie zyje"
		return 0
	fi
	case "$owner_args" in
		# bpp-prace: reczny deploy z iplweb-hosts (`make deploy` -> bpp-prace.sh deploy)
		# bierze ten sam lock na czas git pull + make run.
		*autoupdate.sh* | *bpp-prace*) return 1 ;;
	esac
	lock_stale_reason="PID $owner_pid nalezy juz do innego procesu ($owner_args)"
	return 0
}

# Przejecie pod osobna blokada (tez mkdir): bez niej dwa procesy moglyby naraz
# uznac lock za martwy, a drugi skasowalby SWIEZY lock pierwszego. Pod blokada
# stan sprawdzamy jeszcze raz.
lock_take_over() {
	takeover="$LOCK_DIR.takeover"
	if [ -n "$(find "$takeover" -maxdepth 0 -mmin +1 2>/dev/null)" ]; then
		log "Usuwam osierocona blokade przejmowania ($takeover)."
		rmdir "$takeover" 2>/dev/null || log "OSTRZEZENIE: nie moge usunac $takeover."
	fi
	mkdir "$takeover" 2>/dev/null || return 1

	rc=1
	if lock_acquire; then
		rc=0
	elif lock_is_stale && lock_remove && lock_acquire; then
		rc=0
	fi
	rmdir "$takeover" 2>/dev/null || log "OSTRZEZENIE: nie moge usunac $takeover."
	return "$rc"
}

if ! lock_acquire; then
	if lock_is_stale; then
		log "Osierocony lock $LOCK_DIR: $lock_stale_reason — przejmuje."
		if ! lock_take_over; then
			log "Inny cykl auto-update trwa albo wlasnie przejmuje lock ($LOCK_DIR) — pomijam."
			exit 0
		fi
	else
		owner_pid="$(owner_field pid)"
		started="$(owner_field started)"
		log "Inny cykl auto-update trwa (lock: $LOCK_DIR${owner_pid:+, PID $owner_pid}) — pomijam."
		case "$started" in
			''|*[!0-9]*) ;;
			*)
				wiek=$(( ($(date +%s) - started) / 60 ))
				if [ "$wiek" -gt "$LOCK_MAX_AGE_MINUTES" ]; then
					log "UWAGA: ten cykl trwa juz $wiek min — dluzej niz limit $LOCK_MAX_AGE_MINUTES min (AUTOUPDATE_LOCK_MAX_AGE_MINUTES)."
					log "  Lock NIE jest przejmowany, bo proces zyje: $(ps -p "$owner_pid" -o args= 2>/dev/null)"
					log "  Na czym stoi: pstree -p $owner_pid"
					log "  Jesli wisi: kill $owner_pid (w ostatecznosci kill -9) — nastepny cykl przejmie lock sam."
				fi ;;
		esac
		exit 0
	fi
fi
trap lock_release EXIT

# --- Prace serwisowe: BPP celowo zatrzymany (scripts/prace-serwisowe.sh) -----
# Sprawdzane PO zajeciu locka: kto zaklada znacznik, ten potem czeka, az lock
# zwolni zywy cykl (iplweb-hosts upgrade.yml). Cykl, ktory zajal lock przed
# znacznikiem, dokonczy sie, zanim prace rusza; kazdy pozniejszy zobaczy znacznik.
# Sam plik, nie kod wyjscia skryptu: brak skryptu (stary checkout) nie moze
# ani blokowac auto-update, ani przepuszczac go mimo znacznika.
PRACE_FILE="${BPP_PRACE_SERWISOWE_FILE:-$REPO_DIR/.prace-serwisowe}"
if [ -e "$PRACE_FILE" ]; then
	_opis="$(BPP_PRACE_SERWISOWE_FILE="$PRACE_FILE" bash "$REPO_DIR/scripts/prace-serwisowe.sh" status 2>/dev/null || echo "znacznik $PRACE_FILE")"
	log "Trwaja $_opis — pomijam cykl."
	exit 0
fi
# Ten cykl sprawdzil znacznik pod lockiem; kto zaklada go pozniej, czeka na lock. Bramka
# `make up` nie moze wiec przerwac NASZEGO `make run` w pol drogi (git pull i obrazy juz
# sa, kontenery stare — patrz #obrazy-niewdrozone).
export BPP_PRACE_SERWISOWE_OK=1

cd "$REPO_DIR" || { log "BLAD: nie moge wejsc do $REPO_DIR."; exit 1; }

# --- 1. Git: czy origin/main wyprzedza HEAD (fast-forward mozliwy)? ----------
git_changed=0
if "$GIT" rev-parse --git-dir >/dev/null 2>&1; then
	if "$GIT" fetch --quiet origin 2>/dev/null; then
		local_rev="$("$GIT" rev-parse HEAD 2>/dev/null || true)"
		remote_rev="$("$GIT" rev-parse origin/main 2>/dev/null || true)"
		if [ -n "$remote_rev" ] && [ "$local_rev" != "$remote_rev" ]; then
			if "$GIT" merge-base --is-ancestor HEAD origin/main 2>/dev/null; then
				git_changed=1
				log "Nowe commity na origin/main (fast-forward mozliwy)."
			else
				log "OSTRZEZENIE: lokalny main rozjechal sie z origin/main (nie fast-forward) — pomijam git pull."
			fi
		fi
	else
		log "OSTRZEZENIE: 'git fetch' nieudany — pomijam sprawdzenie commitow."
	fi
else
	log "OSTRZEZENIE: $REPO_DIR to nie repozytorium git — pomijam sprawdzenie commitow."
fi

# --- 2. Obrazy: porownaj ID przed/po `docker compose pull` -------------------
# Registry-agnostic, dziala dla :latest (porownujemy digesty, nie tagi).
#
# `head -1` i `${id:-none}` zamiast `|| echo none`: `docker image inspect` na
# NIEISTNIEJACYM tagu wypisuje na stdout PUSTA LINIE i dopiero potem konczy sie
# bledem. Stare `$(... || echo none)` dawalo wiec "\nnone", czyli wpis ROZBITY
# NA DWIE LINIE — mylacy przy czytaniu i psujacy parsowanie ponizej.
compose_image_ids() {
	"$DOCKER" compose config --images 2>/dev/null | sort -u | while IFS= read -r img; do
		[ -n "$img" ] || continue
		id="$("$DOCKER" image inspect --format '{{.Id}}' "$img" 2>/dev/null | head -1)"
		printf '%s %s\n' "$img" "${id:-none}"
	done
}

# 12 znakow po "sha256:" — tyle, ile pokazuje `docker images`.
krotkie_id() {
	case "$1" in
		none) printf 'BRAK' ;;
		*)    printf '%.12s' "${1#sha256:}" ;;
	esac
}

log "Sprawdzam obrazy (docker compose pull)..."
ids_before="$(compose_image_ids)"
"$DOCKER" compose pull 2>&1 | sed 's/^/  /' || log "OSTRZEZENIE: 'docker compose pull' zwrocil blad — porownuje mimo to."
ids_after="$(compose_image_ids)"

# Porownujemy WPIS PO WPISIE, a nie dwa slepe bloki tekstu — z dwoch powodow.
#
# 1. Komunikat musi mowic, KTORY obraz sie zmienil. "Wykryto nowszy obraz
#    Docker." bez nazwy jest niediagnozowalny: przy 18 obrazach nie ma jak
#    ustalic, czy to prawdziwa aktualizacja, czy artefakt.
#
# 2. Przejscia z/na `none` NIE SA nowsza wersja i nie moga wyzwalac deployu.
#    Zmierzone na produkcji 2026-08-05: `mcuadros/ofelia:0.3.21` znikal
#    z listy tagow po KAZDYM deployu, a kolejny cykl widzial "none -> ID"
#    i wdrazal cala produkcje od nowa. Obraz przy tym ani na chwile nie
#    znikal z dysku — pull trwal 2 sekundy, bo nie mial czego sciagac —
#    wracal sam TAG. Ten obraz ma dwa tagi (`0.3.21` oraz nienalezacy do
#    naszego repo `latest`), a `docker system prune -af` z konca `make up`
#    nie mogl go skasowac (trzyma go dzialajacy kontener ofelii), wiec
#    zdjal z niego referencje. Efekt: samopodtrzymujaca sie petla
#    prune -> pull -> "zmiana" -> deploy -> prune, czyli pelny redeploy
#    produkcji co AUTOUPDATE_INTERVAL, w nieskonczonosc.
#
#    Pominiecie tych przejsc niczego nie gubi: prawdziwie nowy obraz zawsze
#    daje `ID_stare -> ID_nowe`, bo dzialajacy stack ma swoje tagi na miejscu.
#    Jedyny przypadek "none -> ID" z prawdziwa trescia to NOWA usluga
#    w compose — a ta przychodzi razem z commitem, wiec deploy i tak sie
#    odpali sciezka `git_changed`.
image_changed=0
while IFS=' ' read -r img id_after; do
	[ -n "$img" ] || continue
	id_before="$(printf '%s\n' "$ids_before" | awk -v i="$img" '$1 == i { print $2; exit }')"
	[ -n "$id_before" ] || id_before=none
	[ "$id_before" = "$id_after" ] && continue

	if [ "$id_before" = none ] || [ "$id_after" = none ]; then
		log "  $img: sam TAG $(krotkie_id "$id_before") -> $(krotkie_id "$id_after") — to nie jest nowsza wersja, pomijam."
		continue
	fi

	image_changed=1
	log "  $img: $(krotkie_id "$id_before") -> $(krotkie_id "$id_after")"
done <<EOF
$ids_after
EOF

if [ "$image_changed" -eq 1 ]; then
	log "Wykryto nowszy obraz Docker."
fi

# --- 2b. Obrazy pobrane, a niewdrozone ----------------------------------------
# Porownanie przed/po nie widzi obrazu, ktory pobral ktos inny: reczne
# `make pull`, cykl przerwany po pull, deploy zakonczony bledem. Takie wdrozenie
# przepadalo az do nastepnej wersji obrazu. Dlatego, gdy nic innego nie wyzwala
# deployu, porownujemy obrazy DZIALAJACYCH kontenerow z obrazami spod ich tagow.
#
# Bezpieczniki (nie upraszczac — docs/rozwoj/pulapki-wdrozenia.md):
#   * zwloka AUTOUPDATE_ZALEGLE_MINUTES od zauwazenia: miedzy `pull` a `up`
#     recznego wdrozenia (zwlaszcza run-with-warning w fazie banera) roznica jest
#     normalna, a drugie rownolegle `make run` grozniejsze niz spoznione;
#   * para obraz+ID jest wdrazana ta sciezka NAJWYZEJ RAZ. Gdyby kontener mimo
#     deployu zostal na starym ID, byloby to wdrazanie w kolko — dokladnie ta
#     petla, ktora opisuje komentarz o `none` wyzej;
#   * brak tagu (`none`) nie jest zaleglosc; kontener spoza aktywnych uslug
#     (profil wylaczony) tez nie, bo `make up` go nie odtworzy;
#   * blad dockera albo zapisu stanu = brak deployu.
ZALEGLE_FILE="${AUTOUPDATE_ZALEGLE_FILE:-$REPO_DIR/.autoupdate-zalegle}"
ZALEGLE_MINUTES="${AUTOUPDATE_ZALEGLE_MINUTES:-60}"
case "$ZALEGLE_MINUTES" in
	*[!0-9]*)
		log "OSTRZEZENIE: AUTOUPDATE_ZALEGLE_MINUTES='$ZALEGLE_MINUTES' to nie liczba minut — przyjmuje 60."
		ZALEGLE_MINUTES=60 ;;
esac

# "obraz ID_spod_tagu" dla kontenerow dzialajacych na innym ID.
obrazy_niewdrozone() {
	kontenery="$("$DOCKER" compose ps -q 2>/dev/null)" || return 0
	uslugi="$("$DOCKER" compose config --services 2>/dev/null)" || return 0
	[ -n "$kontenery" ] && [ -n "$uslugi" ] || return 0
	# shellcheck disable=SC2086  # lista ID, celowo dzielona na slowa
	"$DOCKER" inspect --format '{{.Config.Image}} {{.Image}} {{index .Config.Labels "com.docker.compose.service"}}' $kontenery 2>/dev/null \
		| while IFS=' ' read -r img id_kontenera usluga; do
			grep -qxF -- "$usluga" <<< "$uslugi" || continue
			id_tagu="$(awk -v i="$img" '$1 == i { print $2; exit }' <<< "$ids_after")"
			case "$id_tagu" in ''|none|"$id_kontenera") continue ;; esac
			printf '%s %s\n' "$img" "$id_tagu"
		done | sort -u
}

# Stan: wiersze "obraz ID od=<epoch>" (czeka) albo "obraz ID wdrazano". Wpis
# "wdrazano" zostaje, dopoki tag wskazuje na to ID; "od=" — dopoki trwa roznica.
zalegle_stan() {
	awk -v i="$1" -v d="$2" '$1 == i && $2 == d { print $3; exit }' "$ZALEGLE_FILE" 2>/dev/null
}
zalegle_zapisz() {
	{ printf '%s' "$1" > "$ZALEGLE_FILE.tmp" && mv "$ZALEGLE_FILE.tmp" "$ZALEGLE_FILE"; } 2>/dev/null && return 0
	log "OSTRZEZENIE: nie moge zapisac $ZALEGLE_FILE — zaleglych obrazow nie wdrazam."
	return 1
}

zalegle_wdroz=0
zalegle_po_probie=""
if [ "$git_changed" -eq 0 ] && [ "$image_changed" -eq 0 ] && [ "${ZALEGLE_MINUTES:-0}" -gt 0 ]; then
	teraz="$(date +%s)"
	stan=""
	while IFS=' ' read -r img id; do
		if [ -n "$img" ] && [ "$(zalegle_stan "$img" "$id")" = wdrazano ]; then
			stan="$stan$img $id wdrazano"$'\n'
		fi
	done <<< "$ids_after"
	zalegle_po_probie="$stan"

	while IFS=' ' read -r img id; do
		[ -n "$img" ] || continue
		wpis="$(zalegle_stan "$img" "$id")"
		if [ "$wpis" = wdrazano ]; then
			log "  $img: kontener nadal nie dziala na $(krotkie_id "$id") mimo wdrozenia — nie ponawiam. Recznie: make run"
			continue
		fi
		od="${wpis#od=}"
		case "$od" in ''|*[!0-9]*) od="$teraz" ;; esac
		stan="$stan$img $id od=$od"$'\n'
		zalegle_po_probie="$zalegle_po_probie$img $id wdrazano"$'\n'
		if [ $((teraz - od)) -ge $((ZALEGLE_MINUTES * 60)) ]; then
			zalegle_wdroz=1
			log "  $img: $(krotkie_id "$id") pobrany, ale niewdrozony od ponad $ZALEGLE_MINUTES min."
		else
			log "  $img: $(krotkie_id "$id") pobrany, ale niewdrozony — wdroze, jesli potrwa to $ZALEGLE_MINUTES min."
		fi
	done <<< "$(obrazy_niewdrozone)"

	if [ -n "$stan" ] || [ -e "$ZALEGLE_FILE" ]; then
		zalegle_zapisz "$stan" || zalegle_wdroz=0
	fi
fi

# --- 3. Decyzja --------------------------------------------------------------
if [ "$git_changed" -eq 0 ] && [ "$image_changed" -eq 0 ] && [ "$zalegle_wdroz" -eq 0 ]; then
	log "Brak zmian (commity i obrazy aktualne) — nic nie robie."
	exit 0
fi

log "Wykryto zmiany -> deploy."

warning_minutes="${AUTOUPDATE_WARNING_MINUTES:-0}"
z_ostrzezeniem=0
if [ -n "$warning_minutes" ] && [ "$warning_minutes" != "0" ]; then
	z_ostrzezeniem=1
fi

# Z ostrzezeniem kopia idzie W OKNIE BANERA (deploy-with-warning.sh, BACKUP=db):
# uzytkownicy juz wiedza o przerwie, a baza jest kopiowana tuz przed migracjami.
# Bez ostrzezenia — jak dotad, przed git pull.
if [ "${AUTOUPDATE_DB_BACKUP:-0}" = "1" ] && [ "$z_ostrzezeniem" -eq 0 ]; then
	log "AUTOUPDATE_DB_BACKUP=1 -> backup bazy przed deployem."
	if ! "$MAKE" db-backup; then
		log "BLAD: backup bazy nieudany — PRZERYWAM deploy (fail-safe)."
		exit 1
	fi
fi

# Proba odnotowana PRZED wdrozeniem: deploy, ktory padnie albo zostanie
# przerwany, nie moze sie powtarzac co cykl.
if [ "$zalegle_wdroz" -eq 1 ]; then
	zalegle_zapisz "$zalegle_po_probie" || exit 1
fi

# Odcisk plikow, ktore definiuja SAMA PETLE (patrz sekcja 5). Musi byc zdjety
# PRZED `git pull`, inaczej nie ma z czym porownac.
loop_files_hash() {
	"$GIT" rev-parse "HEAD:Makefile" "HEAD:mk/deployment.mk" 2>/dev/null | tr '\n' ' '
}
loop_before="$(loop_files_hash)"

if [ "$git_changed" -eq 1 ]; then
	log "git pull --ff-only origin main"
	if ! "$GIT" pull --ff-only origin main; then
		log "BLAD: 'git pull --ff-only' nieudany — PRZERYWAM."
		exit 1
	fi
fi

if [ "$z_ostrzezeniem" -eq 1 ]; then
	# Nienadzorowana aktualizacja z uprzedzeniem uzytkownikow: baner na
	# $warning_minutes minut, potem blokada, deploy i odblokowanie. Sesja jest
	# tu bez TTY, wiec okno banera to zwykly sleep, a stary obraz (bez komend
	# django-countdown) degraduje sie do zwyklego deployu zamiast pytac.
	log "AUTOUPDATE_WARNING_MINUTES=$warning_minutes -> deploy z ostrzezeniem."
	backup_w_oknie=""
	if [ "${AUTOUPDATE_DB_BACKUP:-0}" = "1" ]; then
		backup_w_oknie="db"
		log "AUTOUPDATE_DB_BACKUP=1 -> backup bazy w oknie banera."
	fi
	MINUTES="$warning_minutes" BACKUP="$backup_w_oknie" \
		bash "$REPO_DIR/scripts/deploy-with-warning.sh"
	rc=$?
else
	log "make run (BPP_SKIP_HEALTH_GATE=1)"
	BPP_SKIP_HEALTH_GATE=1 "$MAKE" run
	rc=$?
fi

if [ "$rc" -eq 0 ]; then
	log "✓ Auto-update zakonczony sukcesem."
else
	log "BLAD: deploy zakonczony kodem $rc."
	exit "$rc"
fi

# --- 5. Samorestart petli, gdy `git pull` zmienil JEJ WLASNY kod -------------
#
# CO JEST ZAMROZONE. Ten skrypt jest wolany SWIEZO w kazdej iteracji
# (`bash scripts/autoupdate.sh` w petli z mk/deployment.mk), wiec po `git pull`
# nastepny cykl bierze juz nowa jego wersje — tak samo `make run` odpala nowego
# make'a i widzi nowe cele, skrypty i pliki compose. Zamrozona jest WYLACZNIE
# tresc samej petli: `make autoupdate` rozwinal cialo `while` i wartosc
# $(AUTOUPDATE_INTERVAL) w chwili startu, a ten proces zyje dalej. Zmiana
# interwalu albo ciala petli nie zadziala, dopoki sesja nie wstanie od nowa.
#
# DLACZEGO ZABICIE SESJI, A NIE `exit` Z KODEM-SYGNALEM. Petla ma ksztalt
# `bash scripts/autoupdate.sh || echo ...; sleep; done` — zaden kod wyjscia jej
# nie przerywa. Dodanie `break` wymagaloby zmiany mk/deployment.mk, czyli
# dokladnie tego pliku, ktory w DZIALAJACEJ sesji jest juz zamrozony: mechanizm
# nie zadzialalby dla wlasnego wdrozenia. Zabicie sesji dziala od razu, bo
# siedzi w calosci w tym skrypcie.
#
# CZTERY WARUNKI, wszystkie musza byc spelnione:
#   1. odcisk Makefile + mk/deployment.mk faktycznie sie zmienil,
#   2. AUTOUPDATE_SELF_RESTART != 0 (furtka awaryjna),
#   3. dzialamy pod screenem ($STY) — inaczej nie ma czego zabic ani co wskrzesic,
#   4. w crontabie stoi straznik (marker `# BPP-AUTOUPDATE`) — BEZ NIEGO petla
#      po prostu by stanela na zawsze, czyli auto-update umarlby po cichu przy
#      okazji wlasnej aktualizacji.
# Gdy 1 jest prawda, a 3 albo 4 nie — NIE zabijamy, tylko glosno prosimy
# o reczny restart. Cicha smierc petli jest tu gorsza niz stara petla.
loop_after="$(loop_files_hash)"

if [ "$loop_before" = "$loop_after" ] || [ "${AUTOUPDATE_SELF_RESTART:-1}" = "0" ]; then
	exit 0
fi

log "Zmienil sie kod samej petli (Makefile / mk/deployment.mk)."

# Nazwa sesji prosto z $STY ("<pid>.<nazwa>") — dziala takze przy wlasnym
# AUTOUPDATE_SCREEN_NAME, ktorego make do skryptu nie eksportuje.
sesja="${STY:+${STY#*.}}"
straznik=0
if "${CRONTAB:-crontab}" -l 2>/dev/null | grep -qF '# BPP-AUTOUPDATE'; then
	straznik=1
fi

if [ -z "$sesja" ] || [ "$straznik" -eq 0 ]; then
	log "UWAGA: petla NIE zrestartuje sie sama — dziala ze starym cialem petli i starym AUTOUPDATE_INTERVAL."
	[ -z "$sesja" ]        && log "  powod: nie dziala pod screenem (\$STY puste)"
	[ "$straznik" -eq 0 ]  && log "  powod: brak straznika w crontabie — zainstaluj: make setup-autoupdate-cron"
	log "  zrob to recznie: screen -S <sesja> -X quit  &&  make screen-with-autoupdate"
	exit 0
fi

log_trwaly "kod petli zmieniony przez git pull — koncze sesje screen \"$sesja\", straznik podniesie ja w nowej wersji."

log "Koncze sesje screen '$sesja' — straznik podniesie petle w nowej wersji (do 15 min)."

# LOCK LECI PRZED ZABICIEM SESJI. Zaleznie od tego, kto jest liderem terminala,
# `screen -X quit` moze ubic ten proces od razu, bez szansy na `trap EXIT`, a
# osierocony katalog locka zatrzymalby nastepne cykle komunikatem "inny cykl
# auto-update trwa".
trap - EXIT
lock_release

# Pelne $STY, nie sama nazwa: przy dwoch sesjach o tej samej nazwie `-S nazwa`
# jest niejednoznaczne i screen nie zamyka zadnej.
if ! screen -S "$STY" -X quit; then
	log_trwaly "nie moge zamknac sesji screen \"$STY\" — petla dziala dalej ze starym kodem."
	exit 0
fi

# Sama sesja NIE WYSTARCZA (nie wracac do `exec screen ... quit`): petla `while`
# przezywa jej zamkniecie — patrz sekcja 0. Najpierw sesja, potem petla: odwrotnie
# koniec petli zabiera terminal i ten proces moze nie zdazyc zamknac sesji.
if rodzic_to_petla; then
	kill "$PPID"
fi
exit 0
