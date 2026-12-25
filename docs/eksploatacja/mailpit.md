# Poczta na serwerze testowym (Mailpit)

Serwer testowy ma kopię danych produkcyjnych, w tym prawdziwe adresy e-mail.
[Mailpit](https://mailpit.axllent.org/) łapie **całą** pocztę wysyłaną przez BPP:
nic nie dociera do ludzi, a treść maili widać w panelu `https://<serwer>/mailpit/`
(tylko superużytkownik BPP).

Domyślnie jest wyłączony. **Nie włączaj go na produkcji** — maile przestałyby
docierać do użytkowników.

## Włączenie

1. W `.env` w **katalogu repo** `bpp-deploy` dopisz profil (po przecinku do istniejących):

    ```bash
    COMPOSE_PROFILES=grobid,mailpit
    ```

2. W `$BPP_CONFIGS_DIR/.env` skieruj pocztę do Mailpita:

    ```bash
    EMAIL_URL=smtp://mailpit:1025
    ```

    W instalacji wielouczelnianej zmień tak samo **każde** `EMAIL_URL_<SKRÓT>`.
    Pominięte nadal wysyła prawdziwe maile.

3. `make up`, potem `make test-email`. Dwa maile testowe powinny pojawić się w panelu.

`make config-check` przypomina ostrzeżeniem, że maile nie docierają do adresatów.

## Reset hasła i wyjątki

Mail z linkiem do ustawienia hasła też trafia do Mailpita, więc zwykły użytkownik
**nie zresetuje sobie sam hasła** na serwerze testowym. Są dwa wyjścia:

- superużytkownik otwiera mail w panelu i przekazuje link, albo ustawia hasło
  w module redagowania;
- adres testującego trafia na listę wyjątków. Maile do niego wychodzą normalnie
  (i dodatkowo zostają w Mailpicie).

Kto loguje się przez LDAP, Microsoft albo ORCID, nie potrzebuje tu niczego.

Wyjątki w `$BPP_CONFIGS_DIR/.env`:

```bash
# pełne adresy rozdzielone znakiem |
BPP_MAILPIT_WYJATKI=jan@example.pl|ola@example.pl
# prawdziwy serwer SMTP, przez który wyjdą
BPP_MAILPIT_SMTP_HOST=smtp.example.pl
BPP_MAILPIT_SMTP_USER=bpp
BPP_MAILPIT_SMTP_PASSWORD=...
```

| Zmienna | Domyślnie | Znaczenie |
|---|---|---|
| `BPP_MAILPIT_WYJATKI` | puste | Adresaci, do których maile naprawdę wychodzą. Wyrażenie regularne dopasowywane do całego adresu, bez rozróżniania wielkości liter; cała domena: `.*@example.pl` |
| `BPP_MAILPIT_SMTP_HOST` | — | Serwer SMTP; wymagany, gdy są wyjątki |
| `BPP_MAILPIT_SMTP_PORT` | `587` | Port |
| `BPP_MAILPIT_SMTP_STARTTLS` | `true` | STARTTLS (port 587) |
| `BPP_MAILPIT_SMTP_TLS` | `false` | TLS od początku połączenia (port 465); ustaw wtedy `BPP_MAILPIT_SMTP_STARTTLS=false` |
| `BPP_MAILPIT_SMTP_AUTH` | `plain` | `plain`, `login`, `cram-md5` albo `none` (serwer bez logowania) |
| `BPP_MAILPIT_SMTP_USER`, `BPP_MAILPIT_SMTP_PASSWORD` | puste | Login i hasło |
| `BPP_MAILPIT_MAX_MAILI` | `1000` | Ile ostatnich maili trzymać |

Ta sama lista ogranicza przycisk *Release* w panelu. Gdy jest pusta, Mailpit
nie zna żadnego serwera SMTP i nie może wysłać niczego na zewnątrz.

Przechwycone maile znikają przy odtworzeniu kontenera (zmiana ustawień, nowa wersja).

## Wyłączenie

Przywróć prawdziwy `EMAIL_URL`, usuń `mailpit` z `COMPOSE_PROFILES`, potem
`make up` i `docker compose --profile mailpit rm -sf mailpit`.
