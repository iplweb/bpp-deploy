# Monitoring — przegląd

Stack monitoringu dzieli się na dwie nogi: **metryki** (Netdata) i **logi**
(Alloy → Loki → Grafana). Dozzle daje live tail kontenerów.

| Usługa | Rola | Ścieżka |
|---|---|---|
| **netdata** | Metryki hosta / kontenerów / PostgreSQL / nginx, 1s rozdzielczość, gotowe alerty, push na ntfy.sh | `/netdata/` |
| **loki** | Agregacja i retencja logów (per service) | — (tylko przez Grafanę) |
| **alloy** | Kolektor logów z kontenerów Docker → Loki | — |
| **grafana** | Frontend do Loki/LogQL + dashboardy PostgreSQL | `/grafana/` |
| **dozzle** | Live tail logów kontenerów | `/dozzle/` |
| **flower** | UI monitorowania Celery | `/flower/` |
| **umami** | [Statystyki odwiedzin](statystyki-odwiedzin.md) serwisu | — (tunel SSH, `make umami-panel`) |

## Dwie nogi obserwowalności

- **Metryki @1s (Netdata)** — host, Docker, PostgreSQL (kolektor `go.d/postgres`),
  nginx (`stub_status` + `web_log`). Wbudowane setki reguł health; alerty push na telefon
  przez ntfy.sh. Szczegóły: [Netdata i alerty](netdata-alerty.md).
- **Logi (Alloy → Loki → Grafana)** — surowe linie logów do przeszukiwania w LogQL,
  retencja czasowa per service. Szczegóły: [Logowanie](logowanie.md).

To **nie** dubluje: Loki trzyma surowe linie do forensyki, Netdata liczy metryki i alertuje.

## Dostęp i uwierzytelnianie

Wszystkie panele są **za nginx + authserver** (Django auth proxy):

```
https://<domena>/netdata/
https://<domena>/grafana/
https://<domena>/flower/
https://<domena>/dozzle/
```

Loki **nie jest** publicznie wystawiony — odpytywany tylko przez Grafanę.

Grafana działa w trybie **auth proxy** za nginx + authserver. Nagłówki: `X-WEBAUTH-USER`,
`X-WEBAUTH-EMAIL`, `X-WEBAUTH-NAME`. Auto-signup jako Admin. Nagłówek jest
przyjmowany **wyłącznie od webservera** (`GF_AUTH_PROXY_WHITELIST` = jego stały
adres w sieci `panele`), a logowanie hasłem (Basic Auth, formularz) jest
wyłączone — [Sieci Dockera](../architektura/sieci.md). Bezpośrednie
`curl http://grafana:3000/…` z innego kontenera dostaje 401; używaj Grafany
przez `https://<domena>/grafana/`.

## CLI

```bash
make logs-<service>   # logi konkretnej usługi
make logs-netdata     # logi Netdaty
make celery-stats     # statystyki zadań Celery
make celery-status    # status workerów
make health           # healthcheck wszystkich usług
make ps               # lista kontenerów
make test-ntfy        # test pushu na ntfy (alias: make ntfy-test)
make doctor           # menu diagnostyczne: mail/ntfy/rollbar/sentry/health/backup
make test-sentry      # testowe zdarzenie do GlitchTip/Sentry (patrz Zgłaszanie błędów)
```

Netdata ma wbudowany healthcheck (Docker `HEALTHCHECK` w obrazie) — `make ps` pokazuje
jego stan.
