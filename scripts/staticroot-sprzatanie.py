#!/usr/bin/env python3
"""Kasuje stare wyniki django-compressora z wolumenu staticfiles.

Kazdy start appservera tworzy w CACHE/{css,js} pliki output.<hash>.* i nic nie
usuwalo poprzednich - katalog rosl o gigabajty. Wola Ofelia codziennie w kontenerze
appserver. `--probnie` = tylko policz.

Plik zostaje, gdy: jest mlodszy niz DNI, wymienia go CACHE/manifest.json albo strona
500, albo wskazuje na niego wpis w cache'u compressora mlodszy niz DNI. Compressor
trzyma w Redisie gotowy <link>/<script> przez 30 dni i NIE sprawdza, czy plik
istnieje, wiec razem z plikiem musza zniknac wpisy, ktore na niego wskazuja -
nastepne wyswietlenie strony odtworzy plik.

DJANGO_BPP_STATICROOT_DNI (domyslnie 7; 0 = nic nie kasuj).
"""

import os
import re
import shutil
import sys
import time
from pathlib import Path

DOBA = 86400
PLIK = re.compile(r"output\.[0-9a-f]+\.(?:css|js)")
STARY_KATALOG = re.compile(r"CACHE-\d{6}\.\w+")


def wpisy_cache(cache, waznosc):
    """[(klucz, wiek w sekundach, {nazwy plikow})] z cache'u compressora."""
    wynik = []
    for klucz in cache.iter_keys("django_compressor.*"):
        nazwy = set(PLIK.findall(str(cache.get(klucz))))
        if nazwy:
            ttl = cache.ttl(klucz)
            # None = wpis bez terminu: wiek nieznany, traktujemy jak stary.
            wiek = waznosc if ttl is None else waznosc - ttl
            wynik.append((klucz, wiek, nazwy))
    return wynik


def sprzataj(root, katalog, cache, waznosc, dni, probnie=False):
    root = Path(root)
    wyjscie = root / katalog
    granica = time.time() - dni * DOBA

    manifest = wyjscie / "manifest.json"
    uzywane = set(PLIK.findall(manifest.read_text())) if manifest.exists() else set()
    if not uzywane:
        # Compress jeszcze trwa albo sie nie udal: nie wiadomo, co jest w uzyciu.
        print(f"staticroot-sprzatanie: brak plikow w {manifest} - nic nie kasuje")
        return 0, 0
    strony_500 = [root / "500.html", *(root / "500").glob("*.html")]
    html = "".join(p.read_text() for p in strony_500 if p.exists())
    uzywane |= set(PLIK.findall(html))

    wpisy = wpisy_cache(cache, waznosc)
    for _klucz, wiek, nazwy in wpisy:
        if wiek < dni * DOBA:
            uzywane |= nazwy

    pliki = [p for typ in ("css", "js") for p in (wyjscie / typ).glob("output.*")]
    do_usuniecia = []
    zostaja = set()
    for p in pliki:
        nazwa = p.name.removesuffix(".gz")
        if not PLIK.fullmatch(nazwa):
            continue
        if nazwa in uzywane or p.stat().st_mtime >= granica:
            zostaja.add(p.name)
        else:
            do_usuniecia.append(p)

    # Najpierw wpisy, potem pliki: odwrotnie strona moglaby dostac link donikad.
    martwe = [k for k, _wiek, nazwy in wpisy if not nazwy <= zostaja]
    katalogi = [
        d
        for d in root.glob("CACHE-*")
        if STARY_KATALOG.fullmatch(d.name)
        and d.name != katalog
        and d.is_dir()
        and d.name not in html
        and d.stat().st_mtime < granica
    ]
    bajty = sum(p.stat().st_size for p in do_usuniecia)
    if not probnie:
        for klucz in martwe:
            cache.delete(klucz)
        for p in do_usuniecia:
            p.unlink(missing_ok=True)
        for d in katalogi:
            shutil.rmtree(d)
    print(
        f"staticroot-sprzatanie{' (probnie)' if probnie else ''}: "
        f"{len(do_usuniecia)} plikow, {bajty / 1e6:.0f} MB, "
        f"{len(martwe)} wpisow cache, {len(katalogi)} starych katalogow CACHE-*; "
        f"zostaje {len(zostaja)} plikow"
    )
    return len(do_usuniecia), len(martwe)


def main():
    surowe = os.environ.get("DJANGO_BPP_STATICROOT_DNI") or "7"
    if not surowe.isdecimal():
        sys.exit(
            f"staticroot-sprzatanie: DJANGO_BPP_STATICROOT_DNI={surowe!r} "
            "to nie liczba - nic nie kasuje"
        )
    dni = int(surowe)
    if dni == 0:
        print("staticroot-sprzatanie: wylaczone (0)")
        return

    sys.path.insert(0, "/app/src")
    os.environ.setdefault("DJANGO_SETTINGS_MODULE", "django_bpp.settings.production")
    import django

    django.setup()
    from compressor.conf import settings
    from django.core.cache import caches

    cache = caches[settings.COMPRESS_CACHE_BACKEND]
    if not hasattr(cache, "iter_keys"):
        sys.exit("staticroot-sprzatanie: cache bez iter_keys - nic nie kasuje")
    sprzataj(
        settings.COMPRESS_ROOT,
        settings.COMPRESS_OUTPUT_DIR.strip("/"),
        cache,
        settings.COMPRESS_REBUILD_TIMEOUT,
        dni,
        probnie="--probnie" in sys.argv[1:],
    )


if __name__ == "__main__":
    main()
