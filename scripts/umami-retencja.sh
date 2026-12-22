#!/bin/sh
#
# Kasuje statystyki odwiedzin (Umami) starsze niz
# DJANGO_BPP_UMAMI_RETENCJA_MIESIECY (domyslnie 24; 0 = nigdy).
# Wola Ofelia codziennie w backup-runnerze; SQL idzie przez `docker exec` do
# umami-db. Nie wieszac joba na samym umami-db: Ofelia czyta labele przy swoim
# starcie, a umami-db wstaje po niej (scripts/umami-up.sh).
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=scripts/lib-container.sh
. "$SCRIPT_DIR/lib-container.sh"

M="${DJANGO_BPP_UMAMI_RETENCJA_MIESIECY:-24}"
case "$M" in
    *[!0-9]*)
        echo "umami-retencja: DJANGO_BPP_UMAMI_RETENCJA_MIESIECY='$M' to nie liczba - nic nie kasuje" >&2
        exit 1 ;;
esac
if [ "$M" -eq 0 ]; then
    echo "umami-retencja: wylaczona (0)"
    exit 0
fi
CID="$(bpp_container umami-db)" || {
    echo "umami-retencja: umami-db nie dziala (statystyki wylaczone?) - pomijam"
    exit 0
}

# Tabele z danymi o odwiedzinach; to_regclass, bo ich lista zalezy od wersji Umami.
# Sesja znika dopiero, gdy nie ma juz zadnego jej zdarzenia.
docker exec -i "$CID" psql -U umami -d umami -v ON_ERROR_STOP=1 -qX -v miesiace="$M" <<'SQL'
SELECT set_config('bpp.granica', (now() - make_interval(months => :miesiace))::text, false) \g /dev/null
DO $$
DECLARE
    granica timestamptz := current_setting('bpp.granica')::timestamptz;
    t text;
    n bigint;
BEGIN
    FOREACH t IN ARRAY ARRAY['event_data', 'session_data', 'session_link', 'revenue',
                             'heatmap_event', 'error_event', 'session_replay',
                             'session_replay_saved', 'website_event'] LOOP
        CONTINUE WHEN to_regclass(t) IS NULL;
        EXECUTE format('DELETE FROM %I WHERE created_at < $1', t) USING granica;
        GET DIAGNOSTICS n = ROW_COUNT;
        IF n > 0 THEN RAISE NOTICE 'umami-retencja: %: usunieto %', t, n; END IF;
    END LOOP;
    IF to_regclass('session') IS NOT NULL THEN
        DELETE FROM session s WHERE s.created_at < granica
            AND NOT EXISTS (SELECT 1 FROM website_event e WHERE e.session_id = s.session_id);
        GET DIAGNOSTICS n = ROW_COUNT;
        IF n > 0 THEN RAISE NOTICE 'umami-retencja: session: usunieto %', n; END IF;
    END IF;
END
$$;
SQL
echo "umami-retencja: ok (starsze niz $M mies.)"
