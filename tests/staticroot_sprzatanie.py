"""Test scripts/staticroot-sprzatanie.py na sztucznym wolumenie (bez Django)."""

import importlib.util
import os
import tempfile
import time
from pathlib import Path

SKRYPT = Path(__file__).parent.parent / "scripts" / "staticroot-sprzatanie.py"
spec = importlib.util.spec_from_file_location("sprzatanie", SKRYPT)
modul = importlib.util.module_from_spec(spec)
spec.loader.exec_module(modul)

DOBA = 86400
WAZNOSC = 30 * DOBA


class Cache:
    def __init__(self, wpisy):
        self.wpisy = wpisy  # klucz -> (wartosc, wiek w dniach)

    def iter_keys(self, wzorzec):
        assert wzorzec == "django_compressor.*"
        return list(self.wpisy)

    def get(self, klucz):
        return self.wpisy[klucz][0]

    def ttl(self, klucz):
        return WAZNOSC - self.wpisy[klucz][1] * DOBA

    def delete(self, klucz):
        del self.wpisy[klucz]


def plik(sciezka, dni, tresc="x"):
    sciezka.parent.mkdir(parents=True, exist_ok=True)
    sciezka.write_text(tresc)
    czas = time.time() - dni * DOBA
    os.utime(sciezka, (czas, czas))


def css(litera):
    return f"output.{litera * 12}.css"


def zbuduj(root, manifest=True):
    katalog = root / "CACHE" / "css"
    # a: manifest, b: strona 500, c: swiezy wpis cache, d: nowy plik,
    # e: stary z wpisem cache, f: stary bez wpisu
    for litera, dni in zip("abcdef", (40, 40, 40, 1, 40, 40)):
        plik(katalog / css(litera), dni)
        plik(katalog / (css(litera) + ".gz"), dni)
    plik(katalog / "wlasny.css", 40)
    if manifest:
        plik(root / "CACHE" / "manifest.json", 0, f'{{"k": "/static/CACHE/css/{css("a")}"}}')
    plik(root / "500" / "przyklad.html", 0, f"<link href=/static/CACHE/css/{css('b')}>")
    for nazwa in ("CACHE-202606.1", "CACHE-moje"):
        plik(root / nazwa / "css" / "x.css", 40)
        os.utime(root / nazwa, (0, 0))
    return Cache(
        {
            "swiezy": (css("c"), 1),
            "stary": (css("e"), 20),
            "osierocony": (css("0"), 1),
            "manifest": (css("a"), 20),
            "bez_pliku": (12345, 1),
        }
    )


def pozostale(root):
    return {p.name for p in (root / "CACHE" / "css").iterdir()}


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    cache = zbuduj(root)
    wszystkie = pozostale(root)

    modul.sprzataj(root, "CACHE", cache, WAZNOSC, 7, probnie=True)
    assert pozostale(root) == wszystkie and len(cache.wpisy) == 5, "--probnie skasowalo"

    assert modul.sprzataj(root, "CACHE", cache, WAZNOSC, 7) == (4, 2)
    oczekiwane = {css(x) + gz for x in "abcd" for gz in ("", ".gz")} | {"wlasny.css"}
    assert pozostale(root) == oczekiwane, pozostale(root)
    assert set(cache.wpisy) == {"swiezy", "manifest", "bez_pliku"}, cache.wpisy
    assert not (root / "CACHE-202606.1").exists()
    assert (root / "CACHE-moje").exists()

with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    cache = zbuduj(root, manifest=False)
    wszystkie = pozostale(root)
    assert modul.sprzataj(root, "CACHE", cache, WAZNOSC, 7) == (0, 0)
    assert pozostale(root) == wszystkie, "bez manifestu nic nie wolno kasowac"
