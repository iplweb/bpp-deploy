# CLAUDE.md

Guidance for Claude Code working in this repository.

> **Operator documentation lives in `docs/`** (MkDocs Material, published to
> [iplweb.github.io/bpp-deploy](https://iplweb.github.io/bpp-deploy/)). This file is
> **agent steering** — repo conventions, CRITICAL safety rules, contracts and file
> pointers. When you need a full operational how-to (SSL, PostgreSQL upgrade, monitoring,
> backups), read the linked `docs/` page rather than duplicating it here.
>
> **Keeping docs in sync is a first-class task.** When you change deployment behavior,
> use the **`docs-sync` skill** (`.claude/skills/docs-sync/`) — it maps what belongs in
> README vs `docs/` vs this file, and lists which pages to touch for each kind of change.

## Project Overview

**Django-based academic publication management system (BPP — Bibliografia Publikacji Pracowników)**, deployment configuration only. Django source code lives at `/src/` **inside the Docker containers** — this repo contains Docker Compose orchestration and deployment scripts.

**Stack**: Django + PostgreSQL, Celery + Redis (broker + result backend), Nginx, Ofelia (cron), Netdata (metryki + alerty → ntfy.sh) + Loki + Grafana + Alloy (logi), custom `iplweb/*` images.

## Documentation map

| Surface | Audience | Owns |
|---|---|---|
| `README.md` | New operator on GitHub | Install + first-run config + pointer into docs |
| `docs/` (MkDocs) | Operator running BPP | All operational + reference detail |
| `CLAUDE.md` (this file) | AI agents editing the repo | Conventions, CRITICAL rules, contracts, file pointers |

Operator topics and their canonical pages:

- Config architecture / force-sync: `docs/konfiguracja/architektura.md`
- SSL (manual/Let's Encrypt): `docs/konfiguracja/ssl.md`
- Multi-host: `docs/konfiguracja/multi-host.md`
- Resource limits: `docs/konfiguracja/limity-zasobow.md`
- PostgreSQL versions/upgrade, tuning (`make db-autotune`, `POSTGRESQL_CONF_*`): `docs/konfiguracja/postgresql.md`
- External DB (server prep, roles, ICU, pg_hba, `make db-autotune-external`): `docs/konfiguracja/baza-zewnetrzna.md`
- Appserver DB connection pool (in-process, psycopg 3; pgbouncer removed 2026-12): `docs/konfiguracja/pula-polaczen.md`
- Make commands: `docs/eksploatacja/komendy.md`
- Planned-downtime deploys (`run-with-warning`): `docs/eksploatacja/przerwa-techniczna.md`
- Backups / server migration: `docs/eksploatacja/backup-i-rclone.md`, `docs/eksploatacja/przenosiny-serwera.md`
- Monitoring / logging / slow queries: `docs/monitoring/*`
- Services / healthchecks / Ofelia jobs: `docs/architektura/*`
- Visit statistics (Umami, `/_licznik/`, panel `/umami/`, privacy paragraph): `docs/monitoring/statystyki-odwiedzin.md`
- Rate limiting (nginx, per-tier `limit_req`): `docs/architektura/rate-limiting.md`
- Edge hardening (nginx, `server_tokens`, blokady `*.php`/CMS/`{{…}}`, timeouty): `docs/architektura/utwardzenie-brzegu.md`
- WAF (ModSecurity + OWASP CRS, wykluczenia reguł): `docs/architektura/waf.md`
- Docker networks (segmentation, `BPP_SIEC_PANELE`, Redis password opt-in): `docs/architektura/sieci.md`
- Backwards-compat contract: `docs/rozwoj/backwards-compatibility.md` (summarized below — read both)

**Traps for code authors — read the page BEFORE editing the matching file.** Each collects failure modes that are invisible in review and produce a "nothing works" symptom with no log trace:

| Editing… | Read first |
|---|---|
| `defaults/grafana/provisioning/dashboards/*.json` | `docs/rozwoj/pulapki-grafany.md` |
| `defaults/alloy/config.alloy` | `docs/rozwoj/pulapki-alloy.md` |
| `scripts/autoupdate.sh`, `scripts/deploy-with-warning.sh`, `scripts/site-down-warning.sh`, `scripts/stop-db-consumers.sh`, `mk/deployment.mk` | `docs/rozwoj/pulapki-wdrozenia.md` |
| `defaults/webserver/*` | `docs/architektura/waf.md` + `docs/architektura/utwardzenie-brzegu.md` |
| `scripts/backup-cycle.sh`, `scripts/lib-rclone.sh`, `scripts/lib-container.sh`, `scripts/config-backup.sh`, `scripts/restore-config.sh`, `mk/rclone.mk`, `docker-compose.backup.yml` | `docs/eksploatacja/backup-i-rclone.md` |
| kompresja (`gzip_*`, brotli, zstd) w `_bpp-locations.conf` | `docs/rozwoj/pulapki-kompresji.md` |

## Configuration Architecture (essentials)

Full detail: `docs/konfiguracja/architektura.md`.

### Modular Docker Compose (`include`, v2.20+)

```
docker-compose.yml                    # Main orchestration — includes only, declares no services
├── docker-compose.monitoring.yml     # Netdata, Loki, Grafana, Alloy, Dozzle
├── docker-compose.database.yml       # PostgreSQL + postgresql_data volume  (default)
│   └ docker-compose.database.external.yml   # external DB — swapped in via ${BPP_DATABASE_COMPOSE}
├── docker-compose.infrastructure.yml # Nginx, Redis
├── docker-compose.application.yml    # appserver, authserver, ofelia, autoheal + staticfiles/media volumes
├── docker-compose.workers.yml        # workerserver, denorm-queue, workerserver-status, celerybeat, flower
└── docker-compose.backup.yml         # backup-runner (orchestrator) + rclone
```

Volumes are defined in the file that owns them but referenced cross-file (e.g. `staticfiles`/`media` in `application.yml`, used by workers). Each `include:` has `env_file: ${BPP_CONFIGS_DIR}/.env`. `BPP_CONFIGS_DIR` is read from repo-local `.env` by Compose — `docker compose up` works without `make`.

### Config dir (`BPP_CONFIGS_DIR`) and `defaults/`

Configuration lives **outside the repository** (e.g. `~/publikacje-uczelnia/`), created on first `make` by `init-configs`. `defaults/` holds templates copied in by `init-configs` **without overwriting** (`copy_if_missing`) — user-tuned configs survive upgrades.

### CRITICAL: force-synced files (overwritten on every `make up`/`refresh`/`run`)

These are overwritten from `defaults/` via `copy_always` (only when content differs):

- `grafana/provisioning/dashboards/*`
- `grafana/provisioning/datasources/datasources.yaml.tpl`
- `netdata/netdata.conf` (rendered host-side from `defaults/netdata/netdata.conf.tpl`)
- `netdata/go.d/docker.conf` (rendered host-side from `defaults/netdata/go.d/docker.conf.tpl`; interval via `NETDATA_DOCKER_UPDATE_EVERY`, default 30)
- `alloy/config.alloy`
- `loki/local-config.yaml` (rendered host-side from `defaults/loki/local-config.yaml.tpl`)

Everything else under the config dir stays `copy_if_missing`. Dashboards removed from `defaults/` are left in place; UI-created Grafana dashboards live in Grafana's DB and are unaffected.

**Rule:** versioned, read-only-in-UI artifacts must reach existing installs on `git pull && make up`. Anything the operator may legitimately tune is parametrized via `.env` instead (`NETDATA_DBENGINE_*`, `LOKI_RETENTION_*`) so the overwrite can't wipe it. **Never tell users to hand-edit a force-synced file — point them at the `.env` knob.**

**Adding a file to this list:** an existing install must keep its tuned values. Read them out of the operator's current file and write them into `.env` (what the Loki retention migration does with `awk`) — writing repo constants silently resets tuning on a plain `git pull && make up`, exactly what the backwards-compat contract forbids. Render guards and the `init-configs`-before-`.env` ordering: `docs/konfiguracja/architektura.md`.

**go.d `docker` collector interval stays ≥ 30 s.** Symptom: `dockerd` **and** `containerd` each burn ~35% of a core non-stop, and stopping `netdata` drops both to ~3%. Every collection runs `Info` + `ImageList` + 4× `ContainerList(all)`, and on Docker 29+'s containerd image store `ImageList` alone costs ~0.6 s CPU in each daemon. **Anti-fixes — do NOT:** lower `update_every` back to single seconds "for resolution" (per-container CPU/RAM/IO comes from `cgroups.plugin`, not this collector); blame healthchecks or dozzle/alloy (measured: no effect); turn the file back into `copy_if_missing`. The migration only reads a file **without** the `AUTO-GENERATED` header and never carries over `3` (the old buggy default). Detail: `docs/konfiguracja/architektura.md`.

Leaving a config on `copy_if_missing` freezes it **at install time forever** — an existing install never sees the new version. That has already cost a CRS severity mapping (reached no deployment at all) and a Loki level-detection fix (had to ship as a CLI flag instead).

### Staticfiles volume — contract with appserver image

`staticfiles` is populated by `appserver` (mount `/staticroot`) and served by `webserver`/nginx (mount `/var/www/html/staticroot`). Source is `/app/staticroot.baked/` baked into the appserver image at build time. Entrypoint Phase 2 runs `cp -rf /app/staticroot.baked/. "$STATIC_ROOT/"` — seeds an empty volume and **always overwrites** on upgrade (`-u` was a trap: `.baked` mtimes come from image build, so a recent restart made `-u` skip the copy and leave stale files). Files absent from `.baked` survive — `cp` doesn't delete. Runtime does **not** run `collectstatic` (fallback only for pre-`.baked` images). `STATIC_ROOT=/staticroot/` in `.env` overrides image default. After `make refresh`/`prune-orphan-volumes`, volume is repopulated from `.baked`.

**Old `CACHE/{css,js}/output.*` are deleted nightly by `scripts/staticroot-sprzatanie.py`** (Ofelia 04:40, `DJANGO_BPP_STATICROOT_DNI`). **Anti-fix — do NOT** replace it with `find -mtime -delete`: django-compressor keeps the rendered `<link>` in Redis for 30 days and never checks that the file exists, so pages lose their CSS; the script removes those cache entries together with the files. Guarded by `test_staticroot_sprzatanie`.

**Compression is the appserver image's job, not ours.** `gzip_static on` is set in `_bpp-locations.conf`, but it only means "serve `x.js.gz` if it exists" — with no `.gz` files it is a **silent no-op** (it was, for the whole life of that config: 3429 files, 0 `.gz`). The `.gz` must be generated **in the same build step as the source file**, because nginx serving `x.js.gz` **does not compare mtime with `x.js`** — a stale `.gz` means serving old JS forever, to every browser, with no log trace. Don't "fix" a missing-`.gz` by adding a runtime compression step over the `staticfiles` volume. Brotli/zstd have been measured and rejected — **don't re-propose them without reading the page**, three separate blockers make it a custom-image project, not a config change. Detail: `docs/rozwoj/pulapki-kompresji.md`.

**`datasources.yaml` carries no secret:** `generate-grafana-datasources.sh` leaves `${DJANGO_BPP_PG_MONITOR_PASSWORD}` literal and Grafana expands it from its own environment (compose passes that one var). Don't "fix" file permissions instead — it's a bind-mount read by uid 472, `0600` would lock Grafana out.

### Media volume — `DJANGO_BPP_MEDIA_ROOT` is required

User uploads land in the `media` volume mounted at `/mediaroot` in every Django container. **`DJANGO_BPP_MEDIA_ROOT=/mediaroot` in `.env` is required** — without it Django falls back to its built-in default (`~/bpp-media` = `/root/bpp-media` in the container), which is **not** on the volume: uploads vanish on recreate and are excluded from backups (`backup-cycle.sh` tars `/mediaroot`). Set in two places (sibling of `STATIC_ROOT`): the fresh-`.env` heredoc + `ensure_env_var` in `scripts/init-configs.sh`, and an append-only self-heal (`_ensure_var`) in `scripts/ensure-config-files.sh` so `git pull && make up` fixes old `.env` files with no manual step. Don't add a new media path without keeping all three in sync. Detail: `docs/konfiguracja/architektura.md`.

### `.env` is 0600 — `env_perms_harden` at the end of `ensure-config-files`

`$BPP_CONFIGS_DIR/.env` (DB password, `DJANGO_BPP_FIELD_ENCRYPTION_KEY`, SMTP, tokens) and its copies `.env.*` get `chmod go-rwx` on every `make up`/`refresh`/`run` (`scripts/lib-env-perms.sh`, one info line per changed file). Symptom it answers: `.env` found `0664` on production — `init-configs` created it with the operator's umask, and every `tmp + mv` rewrite inherits that umask again. **Anti-fixes — do NOT:** (1) put a global `umask 077` in `ensure-config-files.sh`/`init-configs.sh` — the same scripts `cp` Grafana/Netdata/Loki configs that non-root containers must read; scope it to a subshell around `.env` writes (`( umask 077; … > "$tmp" ) && mv`), or rewrite in place with `cat >` (keeps the mode); (2) move the call before the `_ensure_var` writes; (3) let it fail the deploy (Windows `chmod` is a no-op — fail-open, always exit 0); (4) detect the mode with `stat`/`find -perm /077` (GNU vs BSD) — `ls -ld | cut` is the portable form. Only `backup-runner` (root) mounts the config dir; everything else reads `.env` as the operator. Guarded by `test_env_perms`. Detail: `docs/konfiguracja/architektura.md#prawa-do-env`.

### Host-side template rendering has NO gettext dependency

`scripts/generate-grafana-datasources.sh` renders `datasources.yaml.tpl` with
`render_template` from `scripts/lib-render-template.sh` (whitelist substitution of
`${VAR}`/`$VAR`, byte-identical to `envsubst '<whitelist>'`), **not** with `envsubst`.
The other three host-rendered templates (`netdata/go.d/postgres.conf.tpl`,
`netdata.conf.tpl`, `loki/local-config.yaml.tpl`) use plain `sed` in
`ensure-config-files.sh`. The nginx image's own `envsubst` (`defaults/webserver/*`) runs
**inside the container** and is unrelated.

**Symptom if it comes back:** `envsubst: command not found` / exit 127 on Windows —
Git Bash and MSYS2 don't ship it and winget has no usable gettext package. And it is
not just install: this script hangs off `update-configs`, a prerequisite of `make up`,
so **every** deploy dies, not only the first one.

**Anti-fixes — do NOT:** re-introduce `envsubst` "because it's shorter" (guarded by
`make test-grafana-datasources`, which runs the real script with `envsubst` stripped
from `PATH`); or swap `render_template` for `sed` — the values are **passwords**, and
`&`, `\` and `/` are sed metacharacters (that is why the `sed`-based renders in
`ensure-config-files.sh` need their `_esc` helper). Don't add `gettext` back to the
install docs either.

### Config dir path handling — `scripts/lib-config-path.sh`

Everything `init-configs` does with the path the operator types (whitespace/CR trim,
stripping pasted quotes, native-Windows → POSIX, tilde, absolutization, the
inside-the-repo guard) lives in `scripts/lib-config-path.sh`; tests are
`make test-config-path` plus `test_init_configs_path_validation` in
`tests/test_makefile.sh`.

**Symptom that puts you here:** on Windows/Git Bash *every* path the user gives is
rejected with `nie moze byc wewnatrz repozytorium`, and only `..` gets through.
`C:\dane\bpp` doesn't match `/*`, so it was treated as **relative** and appended to
`$(pwd)` — i.e. to the repo — and the guard then fired correctly on a path the user
never typed. `..` passed only because it exists and went down the `cd && pwd` branch.

**Anti-fixes — do NOT:** (1) restore a plain `case "$INPUT_DIR" in /*)` absolute-path
test as the only one — it is blind to `C:\…`, `C:/…` and UNC; (2) match the repo with
`"$REPO_DIR"*` — without the slash it also rejects **siblings** sharing a name prefix
(`bpp-deploy-config` next to `bpp-deploy`); (3) translate `C:/…` unconditionally — on
Linux that is a legal *relative* dir, so the conversion is gated on Windows
(`cygpath` present, or `uname -s` = MINGW/MSYS/CYGWIN).

`make test-config-path` fakes Windows with `cygpath`/`uname` stubs in `PATH`, so the
regression is caught on Linux and macOS too — don't "simplify" it into a
Windows-only skip, that is exactly how this shipped unnoticed.

### PostgreSQL version vars

`dbserver` uses the **stock official** `postgres:${DJANGO_BPP_POSTGRESQL_VERSION}` image (Debian, **not** `-alpine` — the entrypoint needs `bash`) with the autotune scripts in **`dbserver/`** **bind-mounted** read-only on top. The old `iplweb/bpp_dbserver` image is **discontinued** — autotune was its only delta. Those scripts are versioned code delivered by `git pull` — **not** force-synced into `$BPP_CONFIGS_DIR`.

Four contracts, each fatal if dropped:

1. **`PGDATA` pinned to `/var/lib/postgresql/data`** — stock `postgres:18+` defaults to a versioned subdir → would ignore the existing volume and re-init blank. Never change the mount to `/var/lib/postgresql`.
2. **Fresh installs init with `POSTGRES_INITDB_ARGS=--locale-provider=icu --icu-locale=pl-PL`** — fresh PGDATA only, never re-collates an existing cluster.
3. **`dbserver` defines its own healthcheck** (`pg_isready`) — stock postgres has none, and appserver/authserver `depend_on: service_healthy`.
4. **`dbserver` needs a service-level `env_file`** — the `include`-level one is interpolation-only and is NOT injected into the container.

Fresh installs default **`18.4`**; the Compose safety-net stays **`:-16.13`** so an ancient `.env`-less PG16 install isn't handed a PG18 image. The nightly backup's `pg_dump` runs **inside `dbserver`** via `docker exec` (external mode: inside the sentinel), so the client always matches the server — `backup-runner` is a `docker:28-cli` orchestrator with no Postgres image at all. `BPP_BACKUP_PG_IMAGE` is **dead** (2026-09): nothing reads it; tolerated and ignored in old `.env`, no removal migration (the `DJANGO_BPP_ENABLE_HTML2DOCX_IMAGE` pattern — guarded by `test_backup_pg_image_retired`). Major upgrades require dump/restore — use `make upgrade-postgres`, do **not** edit the vars manually. Detail: `docs/konfiguracja/postgresql.md`.

### PostgreSQL tuning — computed on the HOST (`make db-autotune`), container only copies

`scripts/db-autotune.sh` runs `dbserver/autotune.sh` **on the host** with the DB's own limits (`DBSERVER_MEM_LIMIT`×`POSTGRESQL_RAM_PERCENT`, `DBSERVER_CPU_LIMIT` rounded up — not host RAM/CPU) plus an `fio` random-read measurement of the filesystem holding the `postgresql_data` volume, and rewrites the WHOLE file `$BPP_CONFIGS_DIR/postgresql/autotune.env` (`POSTGRESQL_CONF_<param>=<value>` + comment header with date/inputs/measurement; 0644) — **never `.env`**. dbserver bind-mounts the directory `${BPP_CONFIGS_DIR}/postgresql:/bpp-postgresql:ro`; in the container `dbserver/conf-z-env.sh` turns file lines into `<param> = '<value>'`, then applies `POSTGRESQL_CONF_*` env vars from `.env` on top (**`.env` wins; empty value drops the param**) — no computation. **Neither file nor env → old in-container `autotune.sh` path, byte-for-byte unchanged** (the fleet keeps working after `git pull`); one or more settings → autotune is skipped entirely. **Directory mount, NOT `env_file`:** a missing short-syntax env_file breaks every `docker compose` call (`config`, `pull`), `required: false` needs Compose 2.24 (repo floor: 2.20); `ensure-config-files` pre-creates the dir so Docker doesn't make it root-owned. The file is in the `infra-files-hash.sh` sum (bind-mount content changes need a recreate), hence `db-autotune-auto` runs BEFORE `ensure-config-files` in `up`. A legacy `# >>> make db-autotune` block in `.env` (early version of this feature) is migrated into the file and removed from `.env` automatically. Disk mapping/thresholds: `scripts/lib-db-tune.sh` (shared with `db-autotune-external DISK=`). **Anti-fixes — do NOT:** (1) measure while `dbserver` runs — `make up`'s `db-autotune-auto` measures only when `autotune.env` is missing **and** dbserver is stopped, otherwise one warning line; never let it slow a routine deploy or prompt (`sudo -n` only); (2) put detection/maths back into the container; (3) copy autotune's formulas into the host script; (4) trust `/sys/block/*/queue/rotational` over the measurement (VMs report 1 for SSD); (5) let the shadow DB (`lib-shadow.sh`) read prod `POSTGRESQL_CONF_*` — it has a smaller memory cap, hence `BPP_AUTOTUNE_IGNORE_CONF=1`. A new start-time file in `dbserver/` must also go to `PLIKI` in `infra-files-hash.sh`. Tests: `test_db_autotune`. Detail: `docs/konfiguracja/postgresql.md#db-autotune`.

**`jit = off` is a BPP default, not hardware tuning:** `docker-entrypoint-autotune.sh` prepends it to `/postgresql_optimized.conf` in BOTH modes (first line, so a later `POSTGRESQL_CONF_jit=on` from `.env` wins — PostgreSQL takes the last occurrence); `db-autotune-external.sh` merges it into its output. Do NOT move it into `autotune.sh` (existing `autotune.env` files are never regenerated, so it would not reach the fleet) and do NOT recommend `ALTER SYSTEM SET jit` (auto.conf would beat every later override). Measurements and when to revisit: `docs/konfiguracja/postgresql.md#jit`.

### Image version pinning (`DOCKER_VERSION`) and upgrade rehearsal

`DOCKER_VERSION` pins the 5 `iplweb/bpp_*` images (default `latest` — compose
fallback `${DOCKER_VERSION:-latest}` must stay for backwards compat).
`make zaspawaj-wersje` welds the version **actually running in the appserver
container** (not the local `latest` tag) into `.env` via the stable
`set_env_var` helper; updating a pinned host requires an explicit
`make zaspawaj-wersje TAG=<new>`. `make test-upgrade` is the upgrade
rehearsal: DB size (prod `dbserver` volume via `du`; external → `pg_database_size`
through the sentinel) → disk check (2.5×) → RAM check (sum of `SHADOW_*_MEM`, migrate and app counted as max — they never overlap — vs `MemAvailable` read **from a container**, i.e. the Docker VM on macOS) → fresh `db-backup` → shadow stack
(`bpp-shadow-*`, plain `docker run` outside the Compose project; shadow DB =
**the image the running prod `dbserver` uses** + bind-mounted `dbserver/`
autotune, pinned `PGDATA`, ICU — never the discontinued `iplweb/bpp_dbserver`)
→ `pg_restore --no-owner --no-privileges` → candidate-image `manage.py migrate`
→ candidate appserver started on the copy, must answer `/health/` and `/`
(2xx/3xx). Success = both. No monitoring/workers/nginx. Non-interactive by contract (exit 0/1, `2` = another run holds the host-wide lock — `bpp-shadow-*` names are global to the Docker daemon); after a failure the shadow stack is kept only when stdin is a TTY, otherwise cleaned after printing the candidate log (`KEEP_SHADOW=0|1` overrides). It must never touch
production containers, volumes, the local `latest` tag, or `.env`. Under
`pipefail`, every probe whose failure has a fallback needs `|| true` (a bare
failing `df` used to kill the script silently). Candidate
images are pulled **by version tag**, never via `:latest`. Shared
digest↔CalVer logic lives in `scripts/lib-docker-versions.sh`
(tests: `make test-docker-versions`, incl. a mocked full `test-upgrade` run). Detail: `docs/eksploatacja/aktualizacje.md`.

## Critical Deployment Patterns

### Running commands in containers

Images are slim — `uv` is no longer present. Use native `python` / `celery`:

- Django: `python src/manage.py <command>` (CWD is the dir above `src/`)
- Celery: `celery -A django_bpp.celery_tasks <command>`

### CRITICAL: DB password never in host argv

Symptom: during `make db-backup` any local user saw `docker compose exec -T -e PGPASSWORD=<plaintext> …` in `ps`. **Never pass a secret as the value of `-e`** (nor as a positional script argument) — the value lands in the argv of `sh -c`/`docker`, world-readable via `ps`/`/proc`. Instead: (1) for `dbserver` (local DB and the external sentinel both have a service-level `env_file`) read it **inside** the container — Makefile: `docker compose exec [-T] dbserver $(PG_HASLO_Z_KONTENERA) pg_dump …` (`mk/database.mk`), scripts: the `PG_HASLO_Z_KONTENERA` array — same `sh -c 'PGPASSWORD="$DJANGO_BPP_DB_PASSWORD" exec "$@"' sh` form `backup-cycle.sh` uses; (2) for `docker run` without our env: `-e VAR` **without a value**, `VAR` set in the docker process's environment (`detect-postgres-version.sh`, `test-upgrade.sh`); (3) SQL embedding a password goes via stdin, not `psql -c`. Guarded by `test_db_password_not_in_argv` (`make -n` with a sentinel password + grep over `Makefile`/`mk`/`scripts` for `-e …PASSWORD=<value>`).

### Safe migrations

`make migrate` automatically: stops denorm workers → runs migrations → restarts workers.

### CRITICAL: denorm-queue is single-instance

`denorm-queue` (PG `LISTEN` → Celery bridge) **must** run as a **single instance** to avoid duplicate message processing. **Do not scale.**

### Single `workerserver` — both queues

There is **one** Celery worker, `workerserver`, consuming both the `celery` and `denorm` queues. We set `CELERY_QUEUE: "celery,denorm"` **explicitly** in compose (not relying on the new image default) so the merge works on the **current published image too** — otherwise the `denorm` queue would have no consumer until the new image ships. **No strict priority** — kombu round-robins the queues (deliberate per the BPP single-worker spec: `denorm`/`flush_single` tasks are short). Concurrency (default **75% cores**) and child recycling are configured in the **BPP image** `app.conf` (via `celery_tasks.py`) through `CELERY_WORKER_*` env (`CELERY_WORKER_CONCURRENCY`, `_CONCURRENCY_PERCENT`, `_MAX_MEMORY_PER_CHILD`, `_MAX_TASKS_PER_CHILD`, `_POOL`, `_PREFETCH_MULTIPLIER`) — read only by the June-2026+ image. Env rename (`WORKER_GENERAL_*`→`WORKER_*`, drop `WORKER_DENORM_*`) has the mandatory two-layer protection: Compose fallback `${WORKER_MEM_LIMIT:-${WORKER_GENERAL_MEM_LIMIT:-…}}` + `init-configs` migration (`configure-resources` also recomputes + cleans). Detail: `docs/konfiguracja/limity-zasobow.md#concurrency-celery`.

### Log level (`detected_level`) — single source, closed vocabulary

`defaults/alloy/config.alloy` is the **only** producer of `detected_level` (Loki's built-in `discover_log_levels` is off; its twin `discover_service_name` can't be disabled compatibly and stays on as a cosmetic duplicate). Vocabulary is a **closed set of 7**: `critical, error, warn, info, debug, trace, unknown` — every detector writes its own `lvl_*` key and a single `stage.template` gate picks the first non-empty in trust order. **Don't add normalization as another `stage.replace`** — extend the gate.

**Before editing that file read `docs/rozwoj/pulapki-alloy.md`.** Three ways to break it invisibly: consecutive `stage.regex` overwrite the same key (**last wins**), `stage.template` referencing a key `stage.json` didn't create renders the literal `<no value>`, and `\berror\b` matches *inside* a URL path. Verify with `make test-alloy` (real config, real log lines).

WAF hits produce **two Loki entries per request** (`modsec_src` = `audit` / `nginx`) with **different field sets**. **Any aggregation must filter BOTH `modsec_src="audit"` (or it double-counts) AND `modsec_rule_id != ""`** (or 401s/429s/5xx count as attacks); the logs panel deliberately shows `nginx`. The 15 `modsec_*` fields are structured metadata, never stream labels. Hits are levelled `warn`, not `error`. Detail: `docs/architektura/waf.md`.

### Logging — add `logging` to new services

All services use the `local` log driver via a per-file `x-logging` YAML anchor. **YAML anchors do not cross `include:` boundaries** — every compose file that declares services defines its own `x-logging` (the root file declares none). **When adding a new service: include `logging: *default-logging` or it falls back to unrotated `json-file`.** Full logging/retention detail: `docs/monitoring/logowanie.md`.

### Rate limiting (nginx)

Per-IP `limit_req` on `/admin/` (50r/s), `/api/` (60r/s) and the rest (`location /`, 100r/s), all `nodelay`, `burst = rate`. **Two-file split: zones (`limit_req_zone` + `rate`) live in `defaults/webserver/default.conf.template` (http context); the `limit_req` directives (+ `burst`) live in `defaults/webserver/_bpp-locations.conf` (server context).** Hardcoded, **not** `.env` — nginx `envsubst` can't do `${VAR:-default}` and `_bpp-locations.conf` isn't envsubst'd at all. Versioned bind-mounted files (not `$BPP_CONFIGS_DIR`), so `git pull && make up` activates changes with no migration. CRITICAL: (1) `limit_req_status 429;` MUST stay — default 503 would hit `error_page 503 504 /maintenance.html` (throttled users get the maintenance page) and trip netdata's 5xx alert; `limit_req_log_level warn;` keeps 429 floods out of the `error`-level error-monitoring dashboard. (2) **Global (aggregate) cap exists since 2026-09-27** — one bucket for all IPs, env-tunable `BPP_NGINX_GLOBAL_RATE`/`_BURST`/`_CONN` (defaults 20 r/s, 200, 60 concurrent; empty = default, `0` = off, garbage = warning + default, never `[emerg]`). Symptom it answers: PostgreSQL `too many clients` + site dead while `make request-stats` shows no heavy IP (distributed scraper, 1 req per IP). Rendered at container start by `defaults/webserver/25-render-bpp-limits.sh` into `conf.d/05-bpp-global-limits.conf` (zones) + `conf.d/bpp-global-limits.inc` (`.inc`, NOT `.conf` — `conf.d/*.conf` is included in http context). **The include must sit in every location that does `try_files … @proxy_to_app`, never in `@proxy_to_app` itself** — limits count once per main request, so after the per-IP `limit_req` a copy in the named location is silently skipped (measured). WebSockets are keyed out of `limit_conn` (they'd eat the cap by just being open) — **only `Upgrade: websocket`** (`~*^websocket$`); the old `~.` exempted any `Upgrade` header, so a scraper adding `Upgrade: x` skipped the cap. `/__external_auth/` (authserver login for panels) uses zone `bpp_admin`. Guarded by `test_nginx_global_limits_wired` + `make test-nginx-limits` (live nginx, second client IP must get 429). **Per-IP slowdown since 2026-10-18** (zone `bpp_ip_slow`, `BPP_NGINX_IP_RATE`/`_BURST`/`_QUEUE`, defaults 10 r/s, 50 instant, 100 queued; `0` = off): symptom it answers — `make rate-limit-stats` shows one IP with ~100% of `bpp_global` rejections and dozens of other IPs hit by ricochet (an API harvester retrying instantly on 429). Excess is **delayed** (`delay=`), so the client slows itself by waiting. Delays are logged one level below refusals (`notice`), so `webserver` sets **`LOGLEVEL: notice`** — the CRS image defaults to `warn`, which silently drops every `delaying request` line (`rate-limit-stats` shows 0 slowed; `make test-nginx-limits` fails only on a newer image pull). Don't fix it with `limit_req_log_level error` (429s would hit the error dashboard). **Anti-fixes — do NOT:** (a) "solve" it with a queue on the *global* zone — one client fills the shared queue and everyone waits behind it; (b) move the `bpp_ip_slow` line after `bpp_global` in the `.inc` — evaluation stops at the first rejection, so per-IP must come first or overflow still eats the global pool; (c) raise `BPP_NGINX_GLOBAL_RATE` instead — it mostly feeds the offender. Tuning is interactive: `make configure-rate-limits` (writes only changed vars; defaults are parsed from `25-render-bpp-limits.sh` — keep the `liczba_lub_domyslna VAR N` form or the wizard dies). Second layer lives in the BPP image: `GUNICORN_LIMIT_CONCURRENCY` (per worker, default 80 — deliberately not `UVICORN_*`, dev `uvicorn --reload` reads those itself). (3) `/static/`, `/media/`, `/healthz` and auth-gated panels are deliberately unlimited. Measure real per-IP peaks with `make request-stats` before tuning. Detail: `docs/architektura/rate-limiting.md`.

### Request body size (nginx) — per path, not 120M everywhere

`client_max_body_size` is **not** in `vhost.conf.template` any more. `25-render-bpp-limits.sh` writes three `.inc` files from `.env`: `bpp-body-default.inc` (server context, `BPP_NGINX_MAX_BODY_MB`, 25), `bpp-body-duze.inc` (`BPP_NGINX_MAX_BODY_DUZE_MB`, 120 — `/admin/`, the `/import*/` apps, `/integrator2/`, `/mcp/`, `/api/v1/redakcja/`), `bpp-body-zgloszenia.inc` (`/zglos_publikacje/`, anonymous: `ZGLOS_MAX_LACZNY_ROZMIAR_MB`+20 unless `BPP_NGINX_MAX_BODY_ZGLOSZENIA_MB`). Symptom that puts you here: an upload gets **413 from nginx** (nothing in Django logs) — a new BPP upload path over 25 MB needs its own prefix `location` with `include …/bpp-body-duze.inc;` (plus the per-IP `limit_req` and `bpp-global-limits.inc`, `test_nginx_global_limits_wired` checks the latter). Operator escape hatch: `BPP_NGINX_MAX_BODY_MB=120`. **Anti-fixes — do NOT:** put the include into `@proxy_to_app` (limit for a known Content-Length is checked in the *matched* location); use `^~` on these prefixes (the regex hardening blocks must still apply); drop `MODSEC_REQ_BODY_LIMIT` below the largest limit. Chunked bodies verified in `make test-nginx-limits`.

### Webserver gets NO `env_file` — explicit `environment:` list

The webserver parses internet traffic, so it must not carry `SECRET_KEY`/DB password. Passthrough entries are map-form `NAME:` (no value) — Compose copies the value from the `.env` (Makefile `export`). **Unset is NOT "unset, image default wins":** Compose passes the bare name without `=` and Docker then **deletes the image's default** (22.12.2026: `NGINX_WORKER_PROCESSES:` → `worker_processes ;` → nginx crash-loop on every autoupdate host). So a variable the CRS image has a default for must be written `NAME: ${NAME:-<image default>}` (copied from `docker image inspect` of the pinned tag); bare `NAME:` only for variables without an image default (BPP scripts apply their own). **A new variable read by `defaults/webserver/*.sh` must be added to that list**, otherwise its default silently wins (`test_webserver_env_explicit` greps the scripts and fails). CRS image knobs an operator might have set (`CLIENT_BODY_TIMEOUT`, `MODSEC_*`, `ANOMALY_*`…) are passed as `${NAME:-<image default>}`. Guarded at runtime by `scripts/test-webserver-env.sh` (`make test-webserver-env`, CI `test-runtime`): every image-default variable in the list renders non-empty and `${…:-x}` equals the image default; then `docker compose run webserver nginx -t` from the REAL service definition (`test-waf.sh`/`test-nginx-limits.sh` use `docker run -e` and cannot see `environment:` changes). Ofelia, Flower and certbot lost `env_file` too (Flower builds its broker URL itself).

### Docker networks — `dane` / `sidecary` / `panele`

Services are segmented (`docs/architektura/sieci.md`): Redis + local `dbserver` only on internal `dane`; GROBID + html2docx only on internal `sidecary` (with appserver/workerserver); panels + webserver on `panele`. **A service without `networks:` sees neither Redis nor the DB** — a new DB/Redis client must list `dane` (+ `default` for internet). Grafana trusts `X-WEBAUTH-USER` only from webserver's fixed IP (`${BPP_SIEC_PANELE:-10.213.250}.10`, dynamic pool `.128/25`) and has Basic Auth + login form off — **don't re-enable basic auth** (the built-in `admin` has the image default password, any container on `panele` would walk in). External-DB sentinel stays on `default` (needs egress); Grafana/Netdata reach an external DB via `panele` (not internal). Guarded by `test_compose_network_segmentation`.

### Umami — profile `statystyki`, on by default

`umami`, `umami-db`, `umami-init` sit behind a Compose profile ON PURPOSE: `up --wait` fails on any unhealthy service, and statistics must never stop a BPP deploy. They are started by the soft step `scripts/umami-up.sh` (always exit 0; off = `DJANGO_BPP_UMAMI_ENABLED=0`). **Don't** drop the profile, add `--wait`, or make a BPP service depend on them; `stop`/`rm`/`down` need `--profile statystyki`. Anonymous traffic reaches exactly two paths (`/_licznik/s.js`, `/_licznik/api/send`; empty/204 when Umami is down) — don't widen to a prefix. The panel `/umami/` is superuser-only: nginx fetches the Umami token from authserver (`auth_request` → `is_superuser/?umami=token` → `X-Umami-Token`) and sets `Authorization` itself, so the browser never holds a token and BPP logout closes the panel; keep the "no `Authorization` → 401" check in `/umami/api/` (CSRF). Older BPP has no panel (no `X-Umami-Panel` header) — don't make nginx call an authserver path it doesn't know: it answers 500 and reports an error. Image `iplweb/bpp_umami` = upstream code built with `BASE_PATH=/umami` (bpp repo, `docker/umami/zbuduj.sh`) — publish it before bumping the version here. `UMAMI_ADMIN_PASSWORD` goes to authserver only; every other `env_file` service blanks the `UMAMI_*` secrets. Guarded by `test_umami_miekki` and `scripts/test-nginx-limits.sh`.

### Redis password — opt-in `DJANGO_BPP_REDIS_PASSWORD`

Empty = no password (old installs unchanged). Set = `redis-server -` reads `requirepass` from **stdin** (never `--requirepass` in argv: host `ps`), value lives in the container as `REDISCLI_AUTH` (redis-cli reads it; the healthcheck `unset`s an empty one and greps `PONG`, because NOAUTH exits 0). Flower URL `redis://${…:+:}${…}${…:+@}redis:6379/…`. Shadow stacks (`lib-shadow.sh`, `test-upgrade.sh`) zero it. Enabling requires a BPP image that reads the variable — docs say so; never auto-generate it. URL-safe chars only (`make config-check`).

### Edge hardening (nginx) — blocks that are *not* the WAF

Requests that are not attacks but are **not ours** (CRS passes them, correctly). All in versioned bind-mounts → `git pull && make up`, no `.env` migration. Four rules + `server_tokens`, all covered by `make test-waf`. Detail: `docs/architektura/utwardzenie-brzegu.md`.

Four rules → `444` (executable extensions, ~30 foreign-app prefixes, template literals `{{…}}`/`${…}`) plus client timeouts. Constraints that are non-obvious and were each established by measurement:

- **`php[0-9]*` is a class, not an enumeration** — real probes include `.php73`, `.php56`, `.PhP7`.
- **The trailing `(/|$)` on the prefix list is mandatory** — without it `administrator` also catches `/admin/` (the Django panel). Generic English words (`console`, `debug`) are deliberately excluded — they could become real BPP paths.
- **Do not extend the prefix list speculatively.** Measured volume is ~0.3 req/h, scanner wordlists have tens of thousands of entries (completeness is unreachable), and every entry risks colliding with a future BPP URL. Re-derive from your own log, don't copy from the internet.
- **Template-literal matching must not rely on `\s*`** — nginx does not decode `+` to space in the *path*, so `%7B%7B+clickURL+%7D%7D` slipped past the previous pattern for months.
- **Raw `..` segment → `400`** (server-context `if ($request_uri …)` at the top of `_bpp-locations.conf`). nginx picks the location from the *normalized* path but proxies the *raw* `$request_uri`, and ModSecurity sees it raw — `/grafana/../bpp/x?q=<xss>` used to bypass the WAF via exception `10006` (also 10002/10003/10009; measured 2026-12-21, 200 instead of block). Only whole segments (`a..b` passes), `%2e`/`%2f`/`%5c` and case variants included. Tested with `curl --path-as-is` in `make test-waf` — without that flag curl normalizes and the test proves nothing.
- **TLS 1.2/1.3 + ECDHE-AEAD ciphers live in `default.conf.template` (http context)** — protocol is negotiated before SNI picks a vhost, so the catch-all default server is what counts. The CRS image doesn't set them (if a future image does → `[emerg] duplicate`).
- **`/media/` sends `Content-Security-Policy: sandbox` only for HTML/SVG/XML** (map on `$sent_http_content_type`); PDFs must not get it (Chrome's viewer breaks). Both `/media/` locations re-include `security-headers.conf` because their own `add_header` kills inheritance.
- **`server_tokens off;` is a regression fix, not a new policy** — the image's own directive vanished with the template we overwrite, and **setting `SERVER_TOKENS` in Compose does nothing** (no template reads it any more).

**CRITICAL — never add `client_body_timeout` to `default.conf.template`.** The CRS image sets it in the `http` context; a repeat there is `[emerg] directive is duplicate` → the whole site fails to start. Tune it via the `CLIENT_BODY_TIMEOUT` env var instead; same for `KEEPALIVE_TIMEOUT` and `WORKER_CONNECTIONS`. `client_header_timeout`/`send_timeout` are *not* set by the image, so they live in our file.

**Trap for any change here: regex `location` beats plain prefix.** That is *why* these rules also cover `/static/` and `/media/` — and why no extension we actually serve may enter the list (`\.js$` would kill the site's static assets, even though the identical entry inside the `/media/` block is correct). Same class of bug that forced `^~` on `/.well-known/`.

**NGINX2Root guard (`defaults/webserver/99-bpp-nginx2root-guard.sh`, last in `/docker-entrypoint.d/`).** h2/h3 are ON in the templates again (nginx ≥ 1.30.7 in the CRS image since 2026-11-19), but **`make up` does not pull** and the (now pinned) tag can be bumped to a bad image — a host with a stale local image would run h2 on the vulnerable 1.30.6. The guard reads `nginx -v` and, on < 1.30.7 / 1.31.0–1.31.8 / unparseable, rewrites the *rendered* config (`http2 off`, drop `listen … quic`, `Alt-Svc 'clear'`, incl. the CRS `nginx.conf` `http2 ${HTTP2}`). **Anti-fixes — do NOT:** make it exit non-zero (site down over a protocol downgrade); edit the templates instead (they're `:ro` bind-mounts and must stay h2-on for patched images); drop it "because the image is patched now" — old local images exist until `make pull`. Guarded by `test_nginx2root_guard`. Detail: `docs/architektura/utwardzenie-brzegu.md#http2-http3-wylaczone`.

### WAF (ModSecurity + OWASP CRS)

**WAF false positives on legitimate BPP traffic are fixed PROACTIVELY — no asking.** Legitimate use of the application must never be blocked. Whenever you see a WAF block on a real BPP feature (audit log, access-log `444`, a user report, or just noticed in passing while investigating something else), write the targeted exclusion in `modsecurity-override.conf.template`, add FP/`CENA:`/control cases to `scripts/test-waf.sh`, run it green, and open the PR — don't stop at reporting it and asking whether to fix it. Scanners hitting `/.env`, `/.git/` etc. are not false positives; leave those blocked.

`webserver` is `owasp/modsecurity-crs:nginx` and **blocks** (`MODSEC_RULE_ENGINE=On`, `BLOCKING_PARANOIA=1`). Local exclusions live in `defaults/webserver/modsecurity-override.conf.template` (versioned bind-mount, ID range `1-99999`). CRITICAL: the file is included **before** CRS rules, so `SecRuleRemoveById` there is a no-op — you must use a `ctl` action inside your own rule, which runs during the transaction. **`ctl:responseBodyAccess` does not exist in libmodsecurity v3** — nginx refuses to start with it (`Expecting an action, got: …`); working `ctl` actions include `ruleEngine`, `auditEngine`, `ruleRemoveById` (ranges `A-B` OK) and `ruleRemoveByTag`.

**Outbound rules (`RESPONSE-95x`) are the trap** — they scan the *response body*, a single `severity:ERROR` hit already meets `ANOMALY_OUTBOUND=4`, and `959100` fires in `phase:4` when headers are usually already sent, so it can't return 403 and the access log records **`500 0`** — a symptom pointing nowhere near the WAF. Rule `10004` strips `950000-959999` for `/grafana/`, `/dozzle/`, `/flower/`, `/netdata/`; inbound protection there stays fully enforced. Rule `10005` disables `920280` for h2/h3 (connector can't see `:authority`).

**Rule `10007` strips `931100` + `934110` on `^/(o|\.well-known)/` — without it the whole OAuth flow is dead.** CRS 4.29 moved the loopback hit from `931100` (RFI) to `934110` (SSRF); keep **both** — installs switch CRS at their own `make pull` after a tag bump. Symptom: API/MCP login dies on a **torn connection** (`curl 52`, no 403 — we map blocks to 444) and Grafana shows *"RFI Attack: URL Parameter using IP Address"*. Cause: CRS treats the loopback `redirect_uri=http://127.0.0.1:<port>/callback` as RFI — the form RFC 8252 §7.3 **requires** (`localhost` is NOT RECOMMENDED there, and ironically passes). Severity CRITICAL = 5 at threshold 5, so one hit blocks. **Don't narrow this to `ctl:ruleRemoveTargetById=…;ARGS:redirect_uri`** — it fixes `/o/authorize/` + `/o/token/` but not DCR, where the arg is `ARGS:json.redirect_uris.array_0` (name depends on body format *and* array index), so client registration still 403s. **Don't widen it past those two prefixes** either: control assertions in `make test-waf` require the same payload to stay blocked elsewhere, because without them the OAuth cases pass even with the rule deleted. **`/o/` and `/.well-known/` are one surface — keep them together**: the client reads `authorization_endpoint`/`token_endpoint` out of the discovery document before it can touch `/o/` at all. Escape the dot (`\.well-known`) — unescaped, the alternation with `o` matches any one-char prefix. Separately, `/.well-known/` also has a **routing** trap that looks identical but leaves no WAF log at all: regex `location ~ /\.` outranks a plain prefix and 403s discovery, which is why `_bpp-locations.conf` needs `^~` there. Detail: `docs/architektura/waf.md#oauth-petla-zwrotna`.

**Rule `10008` drops `accept-charset` from `920450`'s restricted-header list.** Symptom to recognize: a user is blocked on a **perfectly valid URL** (the report was `/bpp/rekord/`) — `920450` is the **only** CRS rule that blocks with no relation to path, args or body, so check it first whenever the URI looks innocent. It matches header *names* against `tx.restricted_headers`; `accept-charset` is there as a bot fingerprint (deprecated header), not as an attack signature, and older HTTP libraries and bibliographic harvesters still send it. **Don't `ctl:ruleRemoveById=920450`** — the same list carries `proxy` (httpoxy, CVE-2016-5385); redefine the list via `SecAction` instead, which works only because our file is included *before* CRS and `REQUEST-901-INITIALIZATION.conf` sets the default only if unset. Don't move this to `crs-setup.conf`'s commented `900250` — that file isn't ours and `git pull` wouldn't update it. Both test cases are mandatory: without the `Proxy`-still-blocked control, deleting the whole rule would also pass. Detail: `docs/architektura/waf.md#naglowki-zakazane`.

**`/grafana/` is exempt from the WAF entirely (rule `10006`, `ctl:ruleEngine=Off`) — not the same thing as `10004`.** Symptom when it's missing: **every panel on every dashboard shows "No data"** while Grafana itself looks healthy (only `POST /grafana/api/ds/query` is 403'd, GETs pass). **Don't "fix" this by excluding `932110`** — the coupling is structural: LogQL is metacharacter-dense by nature and the WAF dashboard's cross-filters feed the WAF its own findings, so every new dashboard field would add another rule to exclude. Exempting is safe only because the location sits behind `auth_request /_bpp_superuser_auth`. **Don't extend `10006` to the other three panels without measuring**, and don't drop `/grafana/` from `10004`.

**Admin model forms (`^/admin/<app>/<model>/`) run with `ctl:ruleEngine=DetectionOnly` (rule `10009`) — the login form deliberately does NOT.** Symptom that puts you here: an editor can't save a record and the request leaves **no trace in the Django logs at all** (it never reached Django). Free scientific text at PL1 lights a new CRS rule every few weeks — `932130`, then `932115`, `933210`, `930110` — so **don't "fix" a new one by appending another rule ID**; the whole path is already permissive, and a fresh block there means `10009` isn't reaching the install. **Never re-target this rule at `REQUEST_URI`** — the pattern has two variable segments, so `?next=/admin/` closes it on `/admin/login/` and would strip the entire CRS from the only anonymously reachable admin endpoint, which is exactly where the real attacks land (338 blocks in 7 days, measured 2026-08-23). Accepting real RCE/SQLi/XSS on those forms is the deliberate price, pinned by three `CENA:` PASS assertions in `make test-waf`; a green run with those flipped to BLOK means someone narrowed the rule. Detail: `docs/architektura/waf.md#formularze-admina`.

**The multiseek report title — `ARGS:suggested-title` on `/bpp/build_search/` and `ARGS:value` on `/bpp/update-multiseek-title/` — is excluded by tag from LFI/RFI/RCE/PHP/SQLi (rule `10011`); XSS deliberately stays.** Symptom: "Szukaj publikacji" / "Pokaż wszystkie publikacje" on one particular unit/author/source page dies on an instant torn connection (`POST /bpp/build_search/ … 444 0`) — the field carries the object's `__str__`, e.g. `… [09.2024...] (WBIOTECH)` lights `933210`. **Anti-fixes — do NOT:** (1) drop the path to `DetectionOnly` like `10009` — both endpoints are **anonymous** and `@csrf_exempt`, the other args must stay protected; (2) remove `attack-xss` "for consistency" — the title is rendered `|safe` and CSRF can plant it into a victim's session, so the WAF is the second layer behind `nh3`; (3) swap tags for a rule-ID list — it's free text, the same losing game as `10009`. Detail: `docs/architektura/waf.md#tytul-raportu`.

**Rule `10012` removes the whole CRS from ONE cookie: `ph_phc_…_posthog`, set domain-wide by Netdata's dashboard JS (PostHog; `DISABLE_TELEMETRY` does not stop it).** Symptom: after visiting `/netdata/` that browser gets `444` on **every** page incl. `GET /`, other browsers are fine, Django logs nothing; audit log shows `942290` `found within REQUEST_COOKIES:ph_phc_…` (`$initial_person_info` read as Mongo `$in` on CRS 4.25). Safe because nothing server-side reads the cookie. **The name is a literal, not a regex, on purpose** — the `ctl` lexer rejects `^`, `\`, `+`, `[` (nginx `[emerg]`), and an unanchored regex would also exempt `x_ph_…`. If Netdata changes its PostHog key, **add** a second `ctl` with the new name, don't replace (browsers keep the cookie a year). Detail: `docs/architektura/waf.md#ciasteczko-posthoga`.

**Multiseek form — `ARGS:json` on `/multiseek/{results,live-results,save_form,do-djangoql,export/<fmt>}/` — is excluded by tag from LFI/RFI/RCE/PHP/SQLi (rule `10013`); XSS deliberately stays.** Symptom: advanced search "doesn't work", `POST /multiseek/live-results/ … 444 0`, audit log `942550 JSON-Based SQL Injection` on `ARGS:json`. Cause (CRS 4.30+): "Zakres lat" / "Data utworzenia" serialize `value` as a JSON array inside a string (`"value":"[2017,2022]"`), which is literally the 942550 pattern. Same anti-fixes as `10011`. Detail: `docs/architektura/waf.md#formularz-multiseek`.

**Rules `10014`–`10017` (login `next`, `/api/v1/whoami/`, MCP).** `10014`: `ARGS:next` on `/accounts/login/` + `/admin/login/` drops only `attack-rce` (`&print` → `932370`); everything else on the login form stays fully protected. `10015`: `932260` removed from `REQUEST_FILENAME` on exactly `/api/v1/whoami/` (a no-op since CRS 4.31, which dropped that target — keep it for older images; scope guarded by `test_waf_whoami_zakres`). `10016`: `930120` off `ARGS_NAMES` on `/mcp` and `/mcp/auth` (Claude Code's `_meta.claudecode/toolUseId` contains `.claude`). `10017`: `/mcp/auth` in `DetectionOnly` — Bearer-gated, tools take DjangoQL (same reasoning as `10003`/`10009`); public `/mcp` argument values stay protected. Detail: `docs/architektura/waf.md#logowanie-whoami-mcp`.

**Rule `10018` removes `950150` ("ASP.NET exception leakage") only on the PBN screens `^/(pbn_export_queue|pbn_import|importer_publikacji|importer_autorow_pbn)/`.** Symptom (FD#612): the PBN export queue "doesn't exist" / blank page, access log `500 0`, nginx `header already sent`, audit `HttpException found within RESPONSE_BODY`. Cause: `asp-dotnet-errors.data` has a bare `HttpException` entry (substring, case-insensitive), which is also the PBN client's Python exception class shown in error headers and tracebacks. One rule only, not `950000-959999` — those screens show raw tracebacks, so the other leak rules make sense there. If it fires on yet another BPP page, switch to an unconditional `SecAction` (10010 reasoning: no .NET in BPP) rather than growing the path list. `make test-waf` has 4 PASS paths + a `/bpp/` control that must still fire 950150; covered for real (no `auth_request`), verified red without the rule. Detail: `docs/architektura/waf.md#httpexception-pbn`.

**Rules `10019`/`10020` — publication importer: pasted BibTeX (`ARGS:text_input` on `^/importer_publikacji/fetch/$`, LFI/RCE/PHP/SQLi removed by tag) and the work's URL (`ARGS:identifier` there and on `/importer_publikacji/`, RCE only); XSS, RFI and SSRF deliberately stay.** Symptom: an editor pastes a BibTeX entry and gets „Błąd połączenia z serwerem" (the importer shows it only on `htmx:sendError` = no HTTP response = our 444), nothing in Django logs, and *other* entries work — a plain Zotero/Mendeley/JabRef export lights `932235` on the `file = {…}` line (newline + `file`). **Anti-fixes — do NOT:** (1) append rule IDs — it's free scientific text, five rules from four families fired in the first measurement; (2) add `attack-xss` "for consistency" — the imported title becomes a record title, which BPP renders as HTML, and legitimate `<i>`/`<sub>` already pass 941; (3) widen the path to `^/importer_publikacji/` or add `lista_doi`/verify fields speculatively — they were measured and pass without any exclusion (guard cases `straznik:` in `make test-waf`; a red guard after `make pull` is a *new* upstream FP, add the argument after measuring); (4) drop `identifier`'s LFI/RFI/SSRF — that value is a URL the server itself fetches. Test trap: BibTeX is multi-line, so those cases must not go through the `IFS='|' read` loop (it truncates at the first newline and passes vacuously), and the `identifier` `CENA:` payload must carry no file path (LFI stays there and would block it regardless). Detail: `docs/architektura/waf.md#importer-publikacji`.

**Path-based exceptions use `REQUEST_FILENAME` + `t:none,t:normalizePath`, never raw `REQUEST_URI`** (10002, 10003, 10004, 10006, 10007; 10009/10018 got `t:normalizePath`). Raw `REQUEST_URI` lets `/grafana/../bpp/…` match `^/grafana` while nginx routes it to Django. Only `10001` (`@streq /healthz`) stays on `REQUEST_URI`. Verified with the nginx `..` guard removed: every bypass variant then gets 444 from the WAF.

**CRS image is pinned** (`owasp/modsecurity-crs:4.31.0-nginx-202612200312`, in **both** `webserver-init` and `webserver`); `test-waf.sh`/`test-nginx-limits.sh` read the tag from compose (`WAF_TEST_IMAGE`/`LIMITS_TEST_IMAGE` override). Bumping it = edit both lines (tag **and** `@sha256`) + green `make test-waf`.

**Third-party images carry `tag@sha256:…`** (guard: `test_obrazy_przypiete_suma`): a re-pushed upstream tag must not reach hosts through autoupdate's `compose pull`. Bump = new tag + new index digest (`docker buildx imagetools inspect`), in the same commit; `docker:28-cli` and `rclone` also in `Makefile`/`scripts/*restore*.sh`/`upgrade-postgres.sh`. Exceptions: `postgres` (version from `.env`), `redis` (parsed by `restore-server.sh`), `certbot` (ofelia label runs it by bare tag). `docker save` of such a ref drops the name, hence the temporary tag in `images-archive.sh`.

**CRS tag bumps (formerly a floating tag): when `make test-waf` turns red after a pull, first check whether a *control* stopped blocking** because upstream fixed the FP it was built on (CRS 4.29 did that to `..`/930110, `; type`/932115, `[..] (..)`/933210; CRS 4.31 to `/api/v1/whoami/x/`/932260). Rebuild the control with a real attack from the same family — don't delete it, and don't read "FP case passes" as proof the exclusion works.

Two asymmetries to know before trusting a green run: `make test-waf` does **not** cover the `10004` exclusion (locally `auth_request` suppresses response inspection; production differs, cause unexplained) — but it **does** cover `10006` and h3 for real, verified red-without-the-rule. Detail: `docs/architektura/waf.md`.

### Grafana dashboards — two traps that both look like "everything is No data"

Both were live in shipped dashboards; both were invisible to assertions that only grepped the JSON. **Read `docs/rozwoj/pulapki-grafany.md` before editing dashboard JSON.**

**1. A data link starting with `?` loses the dashboard path.** `"url": "?var-service=…"` *looks* like a valid relative URL, but Grafana does no URL resolution — the string goes to `locationService.push()`, whose router parses it as `pathname: ''` → **Grafana home page**. **Always write `"/d/<uid>?…"`** (works under the production subpath too). Interpolate with **`${var:queryparam}`** — only that expands multi-value variables and preserves `$__all` — and add **`:percentencode`** on `${__data.fields.X}` accessors, or a `?` inside the value splits the query string. Every link must carry the **complete** variable set, otherwise a click silently resets the other filters.

**2. Grafana's own "Filter for value" breaks any dashboard querying structured metadata.** The ad-hoc filter is injected into the **stream selector**, `modsec_*` are structured metadata by design, so no stream matches and **every** panel goes empty at once. **The button cannot be removed from dashboard JSON.** The fix is a **no-op parser** ending every `waf.json` query — `| logfmt bpp_noop="__bpp_noop__" | drop bpp_noop` — which flips Grafana's internal guess to the label-filter branch. **It must stay the LAST pipeline stage** (otherwise it chews the whole webserver stream instead of the already-filtered lines); a separate assertion guards the position independently of the presence check. `error-monitoring.json` deliberately does **not** get this: its ad-hoc filters target real stream labels, and moving them into the pipeline would trade an index lookup for a full scan on the one dashboard querying *all* containers.

Field-set asymmetry any new WAF filter must respect: `modsec_attack`, `modsec_rules`, `modsec_code`, `modsec_method`, `modsec_paranoia` exist **only** on the audit twin. Applying `$attack` to the logs panel (which deliberately shows `nginx`) would empty it whenever a category is selected — i.e. reproduce the very bug. Guarded by `test_waf_crossfilter` in `tests/test_makefile.sh`. Detail: `docs/architektura/waf.md#pulapka-filtrow-ad-hoc`.

### CRITICAL: webserver runs unprivileged — `webserver-init` must precede it

`owasp/modsecurity-crs:nginx` is built on the **unprivileged** nginx variant (`USER nginx`, uid 101, pid in `/tmp`). The plain `nginx` image used before the WAF migration ran master as **root** and could read anything. Now every file nginx opens must be reachable by uid 101 — and two are not, both fatal at startup (`[emerg]` → the whole site is down):

1. **Named volumes** are created by Docker as `root:root 0755` → nginx cannot create `bpp_access.log`.
2. **Private keys** are created `root` `0600` — `openssl` default in `generate-snakeoil-certs.sh`, and certbot's hardcoded `BASE_PRIVKEY_MODE = 0o600` with `live/`+`archive/` at `0700`. Affects **both** SSL modes (in `letsencrypt` mode a missing cert falls back to the same snakeoil).

The one-shot `webserver-init` service (`docker-compose.infrastructure.yml`, `user: "0:0"`, `restart: "no"`, `depends_on: service_completed_successfully`) fixes both on every `make up`. Ownership model: **owner stays root, group becomes `nginx`, mode `0640` (dirs `0750`)** — never world-readable. `chown`/`chgrp` **by name, not uid**, so an upstream uid change can't silently break it. `letsencrypt/accounts/` is deliberately untouched (ACME account key can issue/revoke certs).

**Renewals happen without a restart**, so `webserver-init` alone is not enough — the same `chgrp`/`chmod` lives in certbot's `--deploy-hook` in two places: the Ofelia label in `docker-compose.application.yml` and `LE_DEPLOY_HOOK` in `scripts/letsencrypt.sh` (used for issue **and** renew). Without it a renewed cert would be unreadable, reload would fail, and the cert would expire despite a successful `renew`.

**`webserver-init` also completes manual cert chains** (`scripts/ssl-fix-chain.sh --auto`, bind-mounted, runs BEFORE the chown/chmod). Symptom it answers: curl/Python/harvesters get `unable to get local issuer certificate`, bpp-updater shows „niekompletny cert SSL” (Certum certs uploaded leaf-only). It fetches the intermediate from the cert's AIA `CA Issuers` URL and writes **only if the full chain verifies** against the system CA store — that is what makes the plain-`http://` fetch safe (guarded by the forged-intermediate case in `make test-ssl-chain`, mutation-verified). **Anti-fixes — do NOT:** (1) move it to the host / `ensure-config-files` — `ssl/` is `0750 root:nginx`, the operator can't even list it; (2) drop `--auto` or let a script error fail `webserver-init` — `set -e` there would keep nginx down over a cosmetic chain issue; (3) append the root CA. Manual: `make ssl-napraw-lancuch` / `ssl-sprawdz-lancuch`. Detail: `docs/konfiguracja/ssl.md#lancuch`.

**Testing trap:** bind mounts from `mktemp -d` do NOT reproduce this — they inherit host ownership (and on macOS/OrbStack appear as the container user), so uid 101 can write. Only **named volumes** reproduce production. `test-waf.sh` uses one deliberately, and `chmod -R a+rX "$TMP"` on its cert dir (0700 dir + 0600 key would block nginx on Linux). Static assertions in `tests/test_makefile.sh` guard the compose wiring.

### Healthchecks & autoheal

Restart policy is `restart: unless-stopped` everywhere (never `always`: a daemon restart would bring up containers stopped on purpose, all at once; see `docs/rozwoj/pulapki-wdrozenia.md#restart-unless-stopped`). Docker does NOT restart on failed healthcheck (`restart: unless-stopped` only reacts to process exit). Sidecar `autoheal` restarts containers labeled `autoheal=true` on `Health.Status=unhealthy` (watched: `workerserver`, `celerybeat`). `celerybeat`'s healthcheck is a lightweight **heartbeat-file freshness** probe (`HeartbeatScheduler` in the bpp image touches `/tmp/celerybeat-heartbeat` every tick; the Compose `test:` is a dispatcher that falls back to the old `healthcheck_broker.py` cold-import probe on pre-June-2026 images — the heavy probe under a low CPU cap was what delayed celerybeat to ~218s on startup). **`denorm-queue` is intentionally NOT autoheal-watched** — its Compose healthcheck is commented out, so it has no health status to react to; it relies on the nightly staggered restart (Ofelia, 05:25) instead. **That restart is `kill -INT 1`, never `kill 1`** — PID 1 there is a bare `python manage.py denorm_queue` with no SIGTERM handler, and PID 1 ignores unhandled signals, so `kill 1` is a silent no-op (symptom: `StartedAt` never changes; same reason as its `stop_signal: SIGINT`). The other four nightly `kill 1` targets (gunicorn, celery worker/beat, flower) do catch SIGTERM — don't "unify" them in either direction. Guarded by `test_ofelia_restart_signals` (rendered `compose config`). Double-dollar escaping (`$$DJANGO_BPP_DB_USER`) in healthcheck commands prevents premature Compose expansion. Detail: `docs/architektura/healthchecks-autoheal.md`.

### CRITICAL: `$$` in *every* inline shell — `command:`, `entrypoint:`, `healthcheck:`, Ofelia labels

Compose interpolates `$VAR` **before** the string reaches the container and cannot tell a shell variable from its own. **Every `$` meant for the shell must be `$$`** — including loop variables, not just env vars. Failure is silent: Compose substitutes an empty string (with a `WARN The "d" variable is not set` that scrolls past in `make up`), the code still parses, and `set -e` reports nothing. `webserver-init`'s Let's Encrypt fixup shipped as `for d in …; do [ -d "$d" ]` and rendered `[ -d "" ]` → always false → **the whole loop was a no-op from day one**.

**Comments inside a `- |` block scalar are NOT YAML comments** — they are part of the string, so Compose interpolates them too. A comment *explaining* the `$$` rule, written inside the block with a bare `$d`, generates the very warning it documents. Put such notes above the `command:` key as real YAML comments.

**Don't assert this by grepping the YAML source** — a source grep cannot see interpolation, which is exactly how the buggy loop stayed green under an assertion matching `chgrp -R nginx "$d"`. The check must run `docker compose config` and inspect the rendered output (`test_compose_shell_vars_escaped` in `tests/test_makefile.sh`). Note `config` round-trips `$$` as `$$` (its output is itself a compose file), so **`$$d` in the render is the passing state**; a bare `""` is the bug.

### Service dependencies

`appserver` (migrations) before the worker; `workerserver` depends on `appserver` healthy; `denorm-queue` requires `workerserver` healthy; `celerybeat` uses `service_started` for `appserver` (faster start). Service table + data flow: `docs/architektura/uslugi.md`.

**`depends_on` orders `docker compose up` only — after a host/daemon restart Docker starts everything at once.** Newer BPP images therefore wait by themselves (entrypoint → `czekaj_na_zaleznosci.py`: Redis, DB, and for workers `migrate --check`; iplweb/bpp#1519). Symptom to recognize: log lines `[czekaj] czekam (N s): …` right after a reboot — that is the image waiting, **not** an error; a traceback loop instead means an old image. **Anti-fixes — do NOT:** (1) remove `depends_on` "because the image waits now" — old pinned images don't, and `make up` ordering still relies on it; (2) drop iplweb-hosts' `bpp-stop.service` — the wait covers start, not shutdown; (3) add a Compose default for `BPP_CZEKAJ_*` — they are optional, read by the image, and reach it via `env_file`. Detail: `docs/rozwoj/pulapki-wdrozenia.md#obraz-czeka-na-zaleznosci`.

### DB connections — in-process pool in appserver, no pgbouncer

pgbouncer was **removed** (2026-12, user decision: "not the direction"). `appserver` connects straight to `DJANGO_BPP_DB_HOST`/`_PORT` like every other service and keeps a **psycopg 3 pool inside its process**, **on by default**: `DJANGO_BPP_DB_POOL: ${BPP_APPSERVER_DB_POOL:-true}` in its `environment:`; `BPP_APPSERVER_DB_POOL=0` turns it off (old BPP images ignore the var and run `CONN_MAX_AGE=0` — that must keep working). `denorm-queue` pins `DJANGO_BPP_DB_POOL: "false"` (LISTEN on a pooled connection would outlive `close()`) — never put `DJANGO_BPP_DB_POOL` itself in `.env` (every service would get it; test `test_pula_polaczen_appserver`). **Anti-fixes — do NOT:** (1) bring pgbouncer (or any proxy) back, or re-add `BPP_APPSERVER_DB_HOST`/`_PORT` overrides — old `.env` files still carry `BPP_APPSERVER_DB_HOST=pgbouncer`, honouring it would point appserver at a non-existent service (`test_appserver_bez_pgbouncera`); (2) delete leftover `PGBOUNCER_*`/`BPP_APPSERVER_DB_HOST/_PORT` lines from the operator's `.env` — `configure.sh` (`rej_ostrzez_po_pgbouncerze`: `make up`, `config-check`, `doctor`) only **warns** (`test_ostrzezenie_po_pgbouncerze`); only machine-written `BPP_BUDGET_POOL` is removed by `db-budget.sh --zapisz`. **External-DB sentinel healthcheck must log in (`psql … select 1`), never `pg_isready`** — `pg_isready` returns 0 for a missing DB / bad password, the stack would then die later on appserver migrations with the cause buried in its logs (`test_external_sentinel_logs_in`). Operator doc: `docs/konfiguracja/pula-polaczen.md`; history/migration: `docs/konfiguracja/pgbouncer.md`.

**Connection budget (`scripts/db-budget.sh`, run by `make up` via `ensure-config-files`).** Symptom it answers: under a scan users get **`PoolTimeout` 500s after 10 s instead of 429** — nginx admits more concurrent requests (`BPP_NGINX_GLOBAL_CONN`, 60) than appserver has DB connections (incident 13.12.2026: nginx 60 vs pool 2×10). Chain: `max_connections` **asked from the DB** (`SHOW max_connections` via `docker compose exec dbserver`, both modes; bounded by `timeout`, any failure = fallback) — fallback: DB RAM (`DBSERVER_MEM_LIMIT`×0.95, or optional **`BPP_DB_RAM`** for external) via **`dbserver/autotune.sh`** (don't copy its formula) → minus reserve `max(40, 20 + 0.75×nproc)` for pool-less services = room for appserver; pool = `WEB_CONCURRENCY`(2) × `DJANGO_BPP_DB_POOL_MAX_SIZE`(15) (defaults set in `docker-compose.application.yml`, image alone would be 1 × 10); `BPP_BUDGET_NGINX_CONN` = min(60, room, pool) (pool off: min(60, room)), written to `.env` even without a known DB RAM, read by `25-render-bpp-limits.sh`; `BPP_BUDGET_GUNICORN_LIMIT` = max(25, 2 × `DJANGO_BPP_DB_POOL_MAX_SIZE` + 10) per process → `GUNICORN_LIMIT_CONCURRENCY` in compose (pool off: removed, image default 80; explicit value incl. `0` wins). With pool defaults the nginx cap is **30** — intended. Precedence: **explicit var > budget > default**. Pool larger than room → warning only (budget never resizes the pool). **Anti-fixes — do NOT:** (1) let the budget *raise* nginx above 60; (2) make `--zapisz` fail the deploy — it's fail-open (exit 0); (3) rewrite the `CONN=$(liczba_lub_domyslna BPP_NGINX_GLOBAL_CONN 60)` line — `configure-rate-limits` parses defaults from that exact form; (4) "simplify" the Docker-mode rule to "the DB's answer always wins" — after a RAM/tuning change the running DB still has the old value while the same `make up` recreates it; the script tells this from `ALTER SYSTEM` by comparing with `/postgresql_optimized.conf` (a difference ≤ 2 is MB rounding, not a change); (5) drop `unexport BPP_BUDGET_*` in `Makefile` — the blanket `.env` export carries the pre-recalculation value and beats `.env` in Compose, so containers would get the old budget until the next `make up`; (6) let psql's stderr or the password through; (7) read `POSTGRESQL_CONF_max_connections` with `get` instead of running `dbserver/conf-z-env.sh` — an empty value in `.env` deletes the param, and any other `POSTGRESQL_CONF_*` disables autotune, so the DB starts with PostgreSQL's default 100, not the RAM figure. Tests: `test_db_budget`. Detail: `docs/konfiguracja/pula-polaczen.md#budzet-polaczen`.

**Global-limit 429 alert (ntfy).** Alloy counts `limiting … by zone "bpp_global(_conn)"` error-log lines (`loki.process "global_limit_alert"`), Netdata scrapes `alloy:12345/metrics` (`go.d/prometheus.conf`) and alerts (`health.d/bpp_global_limit.conf`, > 60 in 10 min). **Anti-fixes — do NOT:** drop `stage.drop older_than` (Alloy re-reads the whole docker log after every recreate → false alert per deploy); merge the branch into `log_levels` (the drop would remove lines from Loki); count per-IP zones; derive it from the access log (status 429 doesn't name the zone); rename the metric in one file only. Guarded by `test_alert_limitu_globalnego` + `make test-alloy`. Detail: `docs/rozwoj/pulapki-alloy.md#licznik-odmow`.

### Scheduled jobs / nightly restarts (Ofelia)

Daily maintenance, SSL renew, log rotation, and staggered 05:00–05:25 nightly restarts (`kill 1` via read-only `docker.sock`) are Ofelia labels in the compose files. Full schedule: `docs/architektura/zadania-ofelia.md`.

### Backup zdalny (rclone) — katalog MIESIĘCZNY i `copy`, nigdy `sync`

Zdalne ma **jeden katalog na miesiąc** (`REMOTE:YYYY-MM/`), a wysyłką jest
`rclone copy` całego lokalnego katalogu backupów. Ścieżkę liczy wyłącznie
`rclone_month_dir` z `scripts/lib-rclone.sh` — jedno źródło dla
`backup-cycle.sh` i `rclone-sync.sh`.

**CRITICAL: nigdy `sync` do katalogu miesięcznego.** Cel jest teraz stały przez
cały miesiąc, więc `sync` skasowałby z niego wszystko poza bieżącym oknem
7 lokalnych kopii. **Symptom: archiwum po cichu kurczy się do ostatnich 7 dni,
a cykl raportuje sukces — zero śladu w logach.** Do sierpnia 2026 było
`sync .../YYYY-MM/DD/` do świeżego, pustego katalogu dziennego: rclone nie miał
czego pominąć i codziennie wysyłał całe okno, czyli 14 plików zamiast 2 i 7×
narzutu miejsca.

**Anti-fixes — do NOT:** (1) wrócić do `sync` „bo czyściej"; (2) wysyłać tylko
dwa dzisiejsze pliki — cały `$BACKUP_DIR` jest oferowany celowo, dzięki temu
dzień, w którym rclone padł, uzupełnia się sam następnej nocy; (3) wpisywać
ścieżkę docelową z powrotem do `mk/rclone.mk` — była tam zdublowana i nic nie
pilnowało zgodności z `backup-cycle.sh`.

**Retencja zdalna `DJANGO_BPP_RCLONE_KEEP_MONTHS` jest domyślnie WŁĄCZONA (12).**
To świadome odstępstwo od kontraktu backwards-compat, i ostrzejsze, niż wygląda:
`scripts/` jest bind-mountem, a Ofelia woła `/scripts/backup-cycle.sh` w
**działającym** kontenerze, więc **sam `git pull` wystarcza** — bez `make up`,
bez restartu. Kasowanie rusza przy najbliższym cyklu o 01:45, a `purge` zdejmuje
katalog miesiąca **wraz z podkatalogami `DD/`**, czyli zjada też stary układ
dzienny. Zmienna celowo **nie** jest
dopisywana do `.env` ani do `init-configs` — brak zmiennej to już właściwy
default, więc migracji nie ma. **Czytaj ją przez `${VAR-12}`, nie `${VAR:-12}`**:
dokumentacja obiecuje, że pusta wartość wyłącza retencję, a z dwukropkiem pusty
string jest nieodróżnialny od braku zmiennej i wpada na 12 — operator wyłączający
kasowanie dostawałby je włączone. Cztery bezpieczniki, każdy nośny (mutacje na nich
zapala `make test-rclone`): maksymalnie **jeden** katalog na cykl, nigdy bieżący
miesiąc, wyłącznie katalogi pasujące dokładnie do `^[0-9]{4}-[0-9]{2}$` (`99` czy
`2026-08-01` przechodzą dalsze filtry i zostałyby policzone jako starożytne),
błąd retencji to ostrzeżenie a nie `fail`.

**Anti-fixes — do NOT:** (1) zdejmować limitu jednego katalogu na cykl — to on
zamienia nieodwracalne zdarzenie w dobę na reakcję; (2) brać najstarszego przez
`| head -1` — pod `set -o pipefail` producent dostaje SIGPIPE, pipeline zwraca
błąd i trap EXIT wywraca cały backup (ta sama pułapka co `grep -q` w sondzie
wsparcia); (3) liczyć progu przez `date -d "-N months"` — busybox w obrazach
orkiestratora (`docker:cli`) i serwisu `rclone` tego nie umie.

**CRITICAL: `backup-runner` to orkiestrator na `docker:28-cli` — niczego nie
doinstalowuje w runtime.** Sam wykonuje tylko sekwencję cyklu i busybox `tar`;
`pg_dump` robi przez `docker exec` w `dbserverze` (hasło czytane TAM,
z `DJANGO_BPP_DB_PASSWORD` — nigdy przez `-e`), `rclone` w serwisie `rclone`
(shim `rclone()` w `backup-cycle.sh`), a notyfikację Rollbara przez
`docker exec appserver python` — `curl`/`jq`/`apt-get` już nie istnieją.
Tripwire'y, każdy nośny:

- **Kontenery adresuj po labelach compose** (`bpp_container` w
  `scripts/lib-container.sh`), nigdy po nazwie — compose nazwy generuje
  (`<projekt>-<usługa>-<n>`), a to repo nie ustawia `container_name:`.
- **`notify_sentry` (GlitchTip, `SENTRY_DSN`) to bliźniak `notify_rollbar` — te same
  reguły** (funkcja zawsze zwraca 0, `|| true`, wysyłka z appservera). **Czysty
  sukces NIE idzie do GlitchTipa** (każde zdarzenie o innej treści zakładało nowe
  zgłoszenie — co noc na każdym hoście); sukces z uwagami (`uwagi_cyklu`) idzie
  jako `warning`, błąd jako `error`, oba ze stałym `BPP_SENTRY_FINGERPRINT`
  (`backup-cycle,<uwagi|fail>,<host>[,<krok>]`). Nowa adnotacja problemu w
  komunikacie musi trafić do `uwagi_cyklu`, inaczej zniknie z GlitchTipa. Program leży w
  `scripts/sentry-store.py` (tylko stdlib, podawany na stdin `python -`) i jest
  wspólny z `make test-sentry`. **Nie przepisuj go na `sentry-sdk`** — musi działać
  na obrazach appservera sprzed tej biblioteki. Kanały są niezależne: wyłączenie
  Rollbara = usunięcie `ROLLBAR_ACCESS_TOKEN`. Operator doc: `docs/monitoring/bledy-aplikacji.md`.
- **Każda komenda w trapie EXIT (`on_exit`, `notify_rollbar`) musi mieć
  `|| true`** — błąd w trapie urywa go przed `exit "$rc"` i klobruje kod wyjścia
  na 1, a kanał notyfikacji (`docker exec appserver`) pada dokładnie wtedy, gdy
  appserver leży, czyli w scenariuszu, o którym raportujemy.
- **`env_file: ${BPP_CONFIGS_DIR}/.env` na orkiestratorze jest krytyczny, nie
  kosmetyczny** — bez niego cykl czyta same defaulty ze skryptu i pusty
  `DJANGO_BPP_RCLONE_KEEP_MONTHS=` (udokumentowany wyłącznik) przestaje wyłączać
  retencję zdalną: operator dostaje WŁĄCZONE kasowanie zdalnych kopii.
- **Sonda CA (`[ -s /etc/ssl/certs/ca-certificates.crt ]`) zostaje w healthchecku
  serwisu `rclone`** mimo że upstreamowy obraz ma bundle wbudowany —
  `BPP_RCLONE_IMAGE` pozwala podstawić dowolny obraz, a brak CA nie objawia się
  niczym aż do nocnego cyklu (01:45). **Symptom: `x509: certificate signed by unknown
  authority` poprzedzone mylącym `couldn't fetch token - maybe it has
  expired?`** — wygląda na wygasły token OAuth, a jest pusty magazyn CA
  (historyczna awaria z ery `apt-get`, `a6d96b0`). NIE „naprawiać" przez
  `rclone config reconnect`/rotację tokenu ani `--no-check-certificate`.
- **Heartbeat Healthchecks.io (`notify_healthchecks`) idzie busyboxowym `wget`
  z SAMEGO orkiestratora — nie przenoś go do appservera „jak Rollbar".** Ma dojść
  dokładnie wtedy, gdy aplikacja leży. Opcjonalny (`DJANGO_BPP_HEALTHCHECKS_PING_KEY`,
  pusty = no-op), funkcja zawsze zwraca 0, każde wywołanie ma `|| true` — nieudany
  ping nie zmienia wyniku backupu (asercje w §9–10 `scripts/test-rclone.sh`). Adresu
  pingu nie loguj (zawiera klucz). Slug `<hostname>-backup` + `?create=1` = kontrola
  zakłada się sama; zmiana sluga osieroci istniejące kontrole u operatorów.
- **Wyłącznik `DJANGO_BPP_BACKUP_ENABLED` (kanonicznie `0`; też `false`/`nie`/`no`/`off` = pomiń
  nocny cykl) stoi na samym początku `backup-cycle.sh` — przed trapem EXIT, logiem
  i `/start` — i kończy `exit 0` z ZEROWĄ liczbą notyfikacji i pingów.** Brak/pusta
  = włączony (stare `.env`), literówka = ostrzeżenie + włączony. Wartość czytana
  **najpierw z `/configs/.env`**, env kontenera tylko jako zapas — env to migawka
  z `make up`, więc „env first" zostawiałby backup wyłączony po jego ponownym
  włączeniu w `.env`. `make backup-cycle` przekazuje `BPP_BACKUP_CYCLE_FORCE=1`
  (ręczny cykl omija wyłącznik — nie zdejmuj tego). Testy: §11 `test-rclone.sh`. Detail: `docs/eksploatacja/backup-i-rclone.md#wylaczenie-backupu`.
- **Nie dodawaj `user:` do orkiestratora** — `docker:cli` działa jako uid 0
  i tylko dlatego czyta socket `root:root`.
- **Wdrożeniowo orkiestrator + notyfikacja przez appservera to JEDNA jednostka**
  (pośredni stan wołałby w `notify_rollbar` `jq`/`curl`, których w `docker:cli`
  nie ma), a zmiana siedzi w obrazach i `command:` — **sam `git pull` jej nie
  wdraża, potrzebny `make up`** (inaczej niż reszta tej sekcji, jadąca na
  bind-mouncie `scripts/`).

**CRITICAL: `${BPP_CONFIGS_DIR}/rclone` montujemy read-WRITE — nigdy `:ro`.**
rclone tego katalogu nie tylko czyta: `rclone config` zapisuje `rclone.conf` przez
temp-plik + `rename` w tym samym katalogu, a przy remote'ach OAuth dopisuje tam
odświeżony token po każdym wygaśnięciu access-tokenu. **Symptom: `make rclone-config`
sypie `Failed to save config after 10 tries: … read-only file system`, ale kreator
brnie dalej** — operator przeklikuje całość i dopiero potem widzi, że konfiguracja nie
powstała; tam, gdzie refresh-token jest jednorazowy (Box), brak zapisu rozwala
autoryzację **na trwałe**. Dotyczy mountu w serwisie **`rclone`**; bliźniaczy mount
w orkiestratorze (`backup-runner`) jest CELOWO `:ro` — on tylko sprawdza
`[ -f "$RCLONE_CONFIG" ]` przed wysyłką, pisze wyłącznie serwis `rclone`.
**Anti-fixes — do NOT:** (1) przywracać `:ro` w serwisie `rclone` „dla porządku"
ani „ujednolicać" obu mountów w którąkolwiek stronę; (2) obchodzić tego
jednorazowym kontenerem rw tylko na czas `rclone config` — nie naprawia zapisu
tokenu w cyklu nocnym. Mount siedzi w `volumes:`, więc **sam `git pull` nie
wystarcza — potrzebny `make up`**. Broni tego
`test_rclone_config_mount_writable` w `tests/test_makefile.sh`.

`make rclone-config` deleguje do `scripts/rclone-config.sh`, który po kreatorze woła
`rclone_fix_config_owner` (`scripts/lib-rclone.sh`) — **nie „upraszczaj" tego targetu
z powrotem do gołego `docker compose exec … rclone config`**: kontener jest rootem,
więc `rclone.conf` powstaje jako `root:root`, a przenosiny serwera robi zwykły `rsync`
z konta operatora, który tego pliku nie przeczyta (nowy host wstaje bez backupu
zdalnego). Funkcja celuje we właściciela **katalogu**, nie w przekazany `id -u` —
inaczej `sudo make rclone-config` wpisywałby roota.

`BPP_BACKUP_DIR`/`BPP_MEDIA_DIR`/`BPP_RCLONE_CONFIG`/`BPP_BACKUP_LOG` w
`backup-cycle.sh` istnieją **wyłącznie** po to, by `scripts/test-rclone.sh` mógł
uruchomić prawdziwy skrypt na hoście — asercja „copy, nie sync" musi odpalać kod,
bo grep po źródle nie widzi tego, co naprawdę poleci do rclone. Operator doc:
`docs/eksploatacja/backup-i-rclone.md`.

### Archiwum obrazów + `git bundle` (`scripts/images-archive.sh`, krok 2c)

Cel: odtworzenie serwera, gdy Docker Hub/GitHub nie działa. **Domyślnie
włączone, ale z rezerwą dysku** (`images-archive.sh` exit 8 → adnotacja
`ZA-MALO-MIEJSCA(...)`): po zapisie ≥ `DJANGO_BPP_BACKUP_IMAGES_MIN_FREE_GB`
(10) GB wolnego i ≤ `_MAX_USED_PCT` (80)% zajęte, liczone od **unikalnych warstw**
(`RootFS.Layers` sparowane z `docker history`, rozmiar przed kompresją, +10%;
obraz, którego nie da się sparować, wchodzi całym `.Size`). **Nie wracaj do sumy
`.Size` obrazów** — archiwum to jeden `docker save`, wspólne warstwy są w nim
raz, a suma liczyła je per obraz (5× ~1 GB BPP → ~8,6 GiB zamiast ~4,7) i rezerwa
fałszywie pomijała archiwum. Rotacja lokalna (krok 3) stoi w `backup-cycle.sh`
**przed** 2c, żeby rezerwa nie widziała nadmiarowego kompletu kopii — nie
przenoś jej przed krok 1/2 (nieudany backup kasowałby dobre kopie). To rezerwa, a nie opt-in, pozwala włączyć archiwum
wszędzie: host z małym dyskiem sam pomija krok i sam rusza po powiększeniu —
**nie zamieniaj jej na wyłącznik w `.env` ani nie licz od rozmiaru po
kompresji** (pierwszy zestaw nie ma poprzednika). Atrapa `df` w
`test-images.sh` jest bezwarunkowa: prawdziwy `df` runnera CI zapaliłby
rezerwę. Zestaw
`$BACKUP_DIR/obrazy/<YYYYMMDD-HHMMSS>/` (`obrazy.tar.gz` z jednego `docker save`,
`manifest.txt`, `bpp-deploy.bundle`) powstaje tylko, gdy zmienił się zestaw
`ref|ID` działających kontenerów; wczytuje go `make images-load` (przed `ifdef
FIRST_RUN`, `scripts/images-load.sh`). Testy: `make test-images` + §12
`test-rclone.sh`. **Anti-fixes — do NOT:** (1) wysyłać zestawów do katalogu
miesięcznego ani zdejmować `--exclude /obrazy/**` z kroku 4 — `copy` wrzucałby
te same 1,5 GB do każdego nowego miesiąca, a retencja miesięczna skasowałaby
jedyny zestaw; mają własny `REMOTE:obrazy/` z rotacją „N najnowszych, jeden na
cykl, tylko po udanej wysyłce”; (2) `sync` także tutaj — pusty lokalny katalog
na świeżym hoście zjadłby zdalne archiwum DR; (3) `docker save <ID>` (nie
zapisuje tagów — po load obraz bez nazwy) albo save po refie z compose bez
sprawdzenia, że wskazuje DZIAŁAJĄCE ID (po `make pull` bez recreate `latest` to
już inny obraz — stąd tymczasowy tag `bpp-archiwum-<id12>`); (4) weryfikować
load samym ID — klasyczny `overlay2` i store containerd liczą ID inaczej
(zmierzone: ten sam obraz, inne ID), dlatego fallback na odcisk `RootFS.Layers`;
(5) czytać w orkiestratorze `DOCKER_VERSION` jako wersję BPP — obraz
`docker:cli` sam ustawia tę zmienną (wersja Dockera); (6) pozwolić, by ten krok
zmienił kod wyjścia cyklu (adnotacja `obrazy=...`, jak 2b). Mount `.:/repo:ro`
w `backup-runner` (nie `./.git` — bez gita Docker założyłby pusty `.git`)
wymaga `make up`. Operator doc: `docs/eksploatacja/backup-i-rclone.md#archiwum-obrazow`.

### `make restore-server` / `make proba-odtworzenia` (`scripts/restore-server.sh`)

Cały serwer z kopii ZDALNEJ: najnowszy komplet db+media+config z jednym `TS` →
`restore-config.sh` → obrazy (`images-load`, bez archiwum `docker pull`
`repo@digest` z manifestu) → `restore.sh` → `make up` → `/health/` + `/`.
Próba = ten sam kod w shadow stacku (`scripts/lib-shadow.sh`, wspólnym z
`test-upgrade` — **jedna blokada, te same nazwy `bpp-shadow-*`**). Testy:
`make test-restore-server` (mocki) + `scripts/test-docker-versions.sh` (shadow).
**Anti-fixes — do NOT:** (1) wywołać jakiekolwiek `make` przed
`restore-config.sh` — świeży host bez repo `.env` wchodzi w FIRST_RUN →
`init-configs` → NOWY klucz szyfrowania (pilnuje test kolejności); target musi
zostać przed `ifdef FIRST_RUN`; (2) zrobić z próby `restore-server PROBA=1` —
literówka w zmiennej = destrukcyjne odtworzenie na produkcji; (3) `docker load`
w próbie — przepiąłby produkcyjne tagi (`latest`) na obrazy z archiwum, a
następny `make up` wdrożyłby starą wersję; próba tylko sprawdza sumę, manifest
i bundle; (4) podawać hasło crypt w argv (`rclone obscure <hasło>`, `-e VAR=…`) —
`rclone obscure -` ze stdin, potem `-e VAR` bez wartości; (5) brać do
odtworzenia najnowszy zestaw obrazów zamiast najnowszego **nie nowszego niż
kopia**. Operator doc: `docs/eksploatacja/odtworzenie-serwera.md`.

### Backup konfiguracji (`.env` z kluczem szyfrowania)

`$BPP_CONFIGS_DIR` (`.env` z `DJANGO_BPP_FIELD_ENCRYPTION_KEY`, `rclone.conf`, `ssl/`…) is archived **like the DB**: step 2b of `backup-cycle.sh` writes `config-backup-<TS>.tar.gz` (same `TIMESTAMP`, mode 0600, owner = backup dir owner) next to the dumps — same `prune_type` rotation, same `rclone copy`. Single source: `scripts/config-backup.sh` (POSIX, busybox-tested in `test-rclone.sh` §6), also behind `make config-backup` (ephemeral container on `BPP_HELPER_IMAGE` = the `backup-runner` image, so `make up`'s `prune -af` never removes it — don't switch these `docker run --rm` helpers back to `alpine`; like `media-backup`) and `make backup`. Source mount `${BPP_CONFIGS_DIR}:/configs:ro` on `backup-runner` → needs `make up`. **Anti-fixes — do NOT:** (1) let the config step change the cycle's exit code — `scripts/` rides the bind-mount, so after a bare `git pull` the old container has no `/configs`; a fatal step would fail every nightly DB backup until `make up` (missing mount = exit 4 → `config=BRAK-MOUNTU(make up)`, tar error → `config=BLAD(...)`, both annotations only); (2) put `.env` inside the DB tarball; (3) `chmod` after creating instead of `umask 077` before (world-readable window). `make restore-config FILE=…` (`scripts/restore-config.sh`) is defined **before** `ifdef FIRST_RUN` — on a fresh host `make` → `setup` → `init-configs` would mint a NEW encryption key; it requires typing `tak` (EOF/no TTY = abort), shows var NAMES only, saves `.env.przed-restore-<TS>`, extracts from the archive with `p` (never from the 0700 mktemp stage — that would chmod the config dir 0700 and lock out non-root containers). Tests: `test_config_backup_script`, `test_restore_config*` in `tests/test_makefile.sh`, §3b in `scripts/test-rclone.sh`. Operator doc: `docs/eksploatacja/backup-i-rclone.md#backup-konfiguracji-env`.

### `make up` stops DB/Redis consumers BEFORE `--force-recreate`

Symptom it answers: every deploy floods Sentry/GlitchTip/Rollbar with `could not translate host name "dbserver"`, `Error -3 connecting to redis:6379`, kombu `'NoneType' object has no attribute 'hostname'` at `WorkerShutdown`. Compose recreates in dependency order — `dbserver`/`redis` first — while the old appserver/workers are still alive; `depends_on` orders start and `down`, not this. First step of the `up` recipe is `scripts/stop-db-consumers.sh`: `docker compose stop -t ${BPP_DEPLOY_STOP_TIMEOUT:-30}` on running containers that **transitively** `depends_on` those two (read from the `com.docker.compose.depends_on` container label — computed, not hardcoded), filtered to services in the current `docker compose config --services` (an orphan such as the old `pgbouncer` container: Compose 5.8 stops it by name fine, older v2 may answer `no such service` and drop the whole stop; `up --remove-orphans` removes it right after). Fail-open (exit 0 on no containers / docker error). **Anti-fixes — do NOT:** remove it "because depends_on handles it"; stop `webserver` (nginx must serve `maintenance.html` meanwhile); make it fail the deploy; hardcode the service list. `denorm-queue` has **`stop_signal: SIGINT`** — its PID 1 is bare python without a SIGTERM handler, so `docker stop` waited the full timeout and blocked workerserver/appserver behind it; don't drop it. `up-quick` deliberately skips the step. Guarded by `test_up_stops_consumers_first` (runs the real recipe on a mock docker, checks call order). Detail: `docs/rozwoj/pulapki-wdrozenia.md#kolejnosc-restartu`.

**`dbserver`/`redis` are NOT `--force-recreate`d** — `make up` runs `docker compose up -d --wait $(BPP_INFRA_SERVICES)` first, then `--force-recreate` for `$$(docker compose config --services | grep -vx …)` (empty list on error = old recreate-everything behaviour). Compose detects image/env_file/config changes itself but **not bind-mount content**, so `scripts/infra-files-hash.sh --zapisz` (in `ensure-config-files`) writes a `cksum` of `dbserver/*.sh` to `.env` as `BPP_INFRA_FILES_HASH`, used as label `pl.iplweb.bpp.pliki-startowe` on `dbserver`. Symptom if broken: after `git pull && make up` autotune keeps running the old script, no log trace. **Anti-fixes — do NOT:** add a start-time bind mount to dbserver without adding it to `PLIKI` there; move webserver/monitoring/ofelia off `--force-recreate` (they read bind mounts / other containers' labels only at start); export the hash from the Makefile instead of `.env` (bare `docker compose up` would see an empty label and restart the DB, ping-pong); drop `BPP_INFRA_FILES_HASH` from the `unexport` line in `Makefile` — the blanket `.env` export carries the pre-recalculation sum into the label, so the **next** `make up` restarts the DB a second time for nothing. Guarded by `test_up_stops_consumers_first` + `test_infra_files_hash` + `test_db_budget` (the `unexport`). Detail: `docs/rozwoj/pulapki-wdrozenia.md#infra-bez-force-recreate`.

### Planned downtime — `make run-with-warning`

Deploy session that warns users first: `make pull` → banner for N min → cutoff → `make run` → unblock (`scripts/deploy-with-warning.sh`, primitives in `scripts/site-down-warning.sh`, targets in `mk/deployment.mk`). **This repo holds ZERO countdown logic** — the banner/503 page and every state change belong to `django-countdown` (>= 0.3.0) in the BPP image; we only shell out to `manage.py`. Don't reintroduce a `manage.py shell` path writing to `SiteCountdown`. Operator doc: `docs/eksploatacja/przerwa-techniczna.md`.

Contracts that are easy to break while "cleaning up" — rationale and failure modes in `docs/rozwoj/pulapki-wdrozenia.md`:

- **Default targets differ per upstream command**: `stop_countdown`/`show_countdown` hit **all** sites, `start_countdown`/`extend_countdown`/`shorten_countdown` only the **current** one — and `start_countdown` has **no `--all`**. Multi-host therefore needs the `SITE_IDS` loop, or you block one domain and leave the rest open.
- **Never `|| true` the heartbeat.** An empty target is *deliberately* a success for `extend_countdown --at-least`, so a non-zero exit really does mean "the dead-man's floor lapsed" — log it loudly and continue, don't silence it.
- **The support probe must not pipe into `grep -q`.** Under `set -o pipefail` a *successful* match returns failure (producer dies of SIGPIPE) → random silent degradation to a deploy with no warning. Read the whole output first, then match in bash.
- **`BPP_SKIP_HEALTH_GATE=1` on `make run`** (same reason as `autoupdate.sh`), then invoke `post-deploy-check.sh` explicitly with `</dev/null` so its `[s]/[d]` prompt can't hang the session while the site is blocked.
- **Trap is phase-dependent**: interrupted during the banner → `stop_countdown` (nothing happened); interrupted/failed after cutoff → **keep the block** (stack in unknown state) and let the heartbeat floor expire it.
- Depends on `proxy_intercept_errors` staying **off** — otherwise nginx swallows Django's 503 and shows `maintenance.html` instead of the countdown page.

New vars (`SITE_DOWN_*`, `AUTOUPDATE_WARNING_MINUTES`) are all optional with in-script defaults — no `.env` migration needed. `make test-deploy-with-warning` runs as **its own CI step**, next to `scripts/test-autoupdate.sh`; both exercise the `make run` path, so a regression in one tends to surface in the other.

### Unattended auto-update (`scripts/autoupdate.sh`)

One cycle: new commit on `origin/main` **or** new Docker image → optional backup → `git pull --ff-only` → `make run`. The loop lives in `mk/deployment.mk` (`make autoupdate`, usually under `screen`); the script is invoked **fresh each iteration**, so a `git pull` reaches the next cycle by itself. Operator doc: `docs/eksploatacja/aktualizacje.md`.

**Image change detection compares entries pairwise, and `none` transitions never count.** A missing local *tag* is not a newer version — `docker system prune -af` (end of `make up`) can't delete an image a running container holds, so it drops the reference instead, and reading `none → ID` as an update redeployed **all of production, every cycle, forever**. Skipping those transitions loses nothing: a genuinely new image always yields `ID_old → ID_new`, and a new compose service arrives with a commit anyway. Also **log which image changed** — a nameless "Wykryto nowszy obraz Docker." over 18 images is undiagnosable. Note `docker image inspect` on a missing tag prints an **empty line on stdout** before failing; use `| head -1` + `${id:-none}`.

**Loop self-restart — the only frozen thing is the loop itself.** `make autoupdate` expands its `while` body and `$(AUTOUPDATE_INTERVAL)` at start, so changes to `Makefile`/`mk/deployment.mk` don't reach a running session. The script fingerprints those two files **before** the pull and, if they changed, ends its own screen session so the cron watchdog respawns it. Four hard conditions: fingerprint differs, `AUTOUPDATE_SELF_RESTART != 0`, running under `screen` (`$STY`, which also yields the session name), and a watchdog marker `# BPP-AUTOUPDATE` in `crontab -l`. Missing screen/watchdog → **warn, don't kill**: a silently dead loop is worse than a stale one.

**Closing the screen session does NOT end the loop.** Symptom: two `make autoupdate` processes, the older with PPID 1 and stdout on `/dev/pts/N (deleted)`. The kernel HUPs only the session leader (`make`), and `make` then waits for its child — the infinite `while`. Such a ghost pulls images, then fails `make run` on EIO, and the real loop sees nothing new. `scripts/autoupdate.sh` (never `mk/deployment.mk` — frozen in running loops) ends the loop when stdout is a deleted pts, and section 5 kills `$PPID` after `screen -X quit`. **Anti-fixes — do NOT:** (1) go back to `exec screen … quit`; (2) detect ghosts by `$STY`/PPID; (3) log after `kill "$PPID"`. Detail: `docs/rozwoj/pulapki-wdrozenia.md#petla-duch`.

**Pulled-but-not-deployed images (section 2b)** — running containers are compared with their tags, so a `make pull` by someone else isn't a lost deploy. Never drop the delay (`AUTOUPDATE_ZALEGLE_MINUTES`, else a parallel `make run` during `run-with-warning`'s banner) or the once-per-image+ID limit in `.autoupdate-zalegle` (else redeploy every cycle, forever).

**CRITICAL: release the lock dir (and clear the `trap`) *before* `screen -X quit`** — the script may die mid-step right after it, and an orphaned lock stops every later cycle with "inny cykl trwa", i.e. auto-update dies with one log line as the only trace. Guarded by an explicit assertion in `scripts/test-autoupdate.sh`. Don't try to make the loop `break` on an exit code instead: that edit lives in the very file a running session has already frozen, so it could never deploy itself.

**Orphaned lock takeover — only on proof the owner is dead.** SIGKILL/OOM and host reboot skip `trap EXIT` (SIGHUP/SIGTERM don't), so the lock dir carries `owner` (`pid`, `boot`, `started`) and a busy lock is taken over only when the boot id differs, the PID is gone, or the PID is no longer `autoupdate.sh`. **Anti-fixes — do NOT:** (1) take over a *live* owner by age — past `AUTOUPDATE_LOCK_MAX_AGE_MINUTES` (120) we only log a warning, since a takeover means two parallel `make run`s; age alone decides only for an `owner`-less lock from an older script; (2) `rm -rf` the lock dir — remove `owner`/`owner.tmp` then `rmdir`; (3) drop the `.takeover` mutex or the `ps -p $$` self-probe (without it a missing/busybox `ps` makes every live lock look dead); (4) release with a bare `rmdir` — it fails on the non-empty dir, and the next cycle's takeover silently hides that. Each guard has a mutation-verified case in `scripts/test-autoupdate.sh`. Detail: `docs/rozwoj/pulapki-wdrozenia.md`.

**The loop has no SSH agent.** Symptom: every cycle logs `OSTRZEZENIE: 'git fetch' nieudany` — images still deploy, commits never arrive. Fix is `make git-bez-klucza` (origin fetch over HTTPS, `scripts/git-remote.sh`; public repo only; private → deploy key). **Don't** forward/symlink `SSH_AUTH_SOCK` into the screen session (the cron-respawned session never has one) or suggest a PAT (expires silently). Any git/ssh call in the loop must never be able to prompt — under screen's pseudo-TTY a prompt hangs the cycle *while it holds the lock*; `git-remote.sh` checks with `GIT_TERMINAL_PROMPT=0` + `BatchMode=yes` (`make test-git-remote`).

**Maintenance marker `.prace-serwisowe` (`scripts/prace-serwisowe.sh`) = BPP stopped on purpose** (iplweb-hosts `make upgrade`, a DB restart, an admin). While it exists: the cycle skips (checked **after** taking the lock, then `BPP_PRACE_SERWISOWE_OK=1` is exported so a marker set mid-cycle can't strand its `make run`); every make target outside `PRACE_SERWISOWE_DOZWOLONE` (top of `Makefile`) refuses at parse time (`BPP_PRACE_SERWISOWE_OK=1` overrides); iplweb-hosts' `bpp-start.service` doesn't start the stack at boot. A new target that can start containers needs nothing; one that can't and must work during maintenance goes on the allowlist. Detail: `docs/rozwoj/pulapki-wdrozenia.md#prace-serwisowe`.

## Resource Limits

All services (except `backup-runner` and `rclone` — **two** deliberate exceptions) have `*_MEM_LIMIT`/`*_CPU_LIMIT` env vars, sized for an **8 GB host** by default. `backup-runner` (docker:cli orchestrator) delegates heavy steps via `docker exec`, so they count against the *target* containers' limits; `rclone` stays uncapped because an OOM-kill mid-`copy` turns a slow backup into no backup (rationale in the YAML comment in `docker-compose.backup.yml`). `make configure-resources` detects host RAM/CPU and proposes a proportional split. RAM limit is **hard** (OOM kill), CPU is **soft** (throttling). Full table + tuning: `docs/konfiguracja/limity-zasobow.md`.

## Optional Feature Flags

**`ZGLOS_CAPTCHA_ENABLED`** (`1`) + **`ALTCHA_HMAC_KEY`** (64-hex): ALTCHA proof-of-work captcha on the **public** (anonymous-only) publication-submission form. Both are written by the `_ensure_var` self-heal in `scripts/ensure-config-files.sh` — the single place; `init-configs.sh` calls that script, so fresh installs are covered too (do **not** add a second copy to the `.env` heredoc). **Order is load-bearing: key first, flag second** — a flag without a real key is worthless (Django falls back to a public sentinel → forgeable challenges). The flag is written **independently** of whether the key was just generated: installs that already got the key alone (since PR #19) would never light up if the two were coupled. Never rotate an existing key on a later `make up` — it invalidates challenges held by open forms. Operator opt-out is `ZGLOS_CAPTCHA_ENABLED=0`; `_ensure_var` never overwrites a non-empty value, so it survives. No Compose change needed: both reach Django via the wholesale `env_file`. Needs a BPP image ≥ `202607.1398`; older images ignore both. Premium option `GROBID_MODEL_PRELOAD=1` (`$BPP_CONFIGS_DIR/.env`) mounts `grobid/grobid-preload.yaml` (only `modelPreload: true` differs — keep the two files in sync) via `${GROBID_MODEL_PRELOAD:+-preload}` (any non-empty value enables it) and `configure-resources` then counts `grobid:5120`; measured ~3.1 GB after start, ~3.4 GB working, first PDF ~7 s instead of ~40 s. Operator doc: `docs/konfiguracja/architektura.md`.

**`DJANGO_BPP_FIELD_ENCRYPTION_KEY`** (Fernet key: 32 random bytes, URL-safe base64, 44 chars incl. trailing `=`): encrypts integration secrets stored in the BPP database (PBN tokens, Clarivate/DSpace passwords, ORCID secret). Written by `_ensure_secret` in `scripts/ensure-config-files.sh` (single place; covers fresh installs via `init-configs.sh`) as `openssl rand -base64 32 | tr '+/' '-_'` — no host Python. **Never rotate or overwrite an existing value** — data encrypted with it becomes unreadable (operators must re-enter tokens). A legacy `DSPACE_CREDENTIALS_KEY` in `.env` must be kept (BPP uses it as a read fallback). Reaches Django via the wholesale `env_file`, no Compose change. Operator doc + backup warning: `docs/konfiguracja/architektura.md`.

**OIDC / Keycloak account binding** — `DJANGO_BPP_OIDC_GRACE_BIND` + `DJANGO_BPP_OIDC_TRUSTED_EMAIL_DOMAINS` (CSV) + `DJANGO_BPP_OIDC_GRACE_BIND_PRIVILEGED`, all off by default, all with a `DJANGO_BPP_OIDC_<SKROT>_…` variant that wins over the bare one. **Symptom that identifies this situation:** Keycloak login completes end-to-end (302 → 302 → 200, **no 403 — the WAF is not involved**) but the user stays logged out, and `appserver` logs `OIDC: konto z tym adresem już istnieje — połącz je z SSO przez profil` plus an AXES failure on `/oidc/callback/`. Cause: BPP matches identities by `(issuer, sub)`, never by e-mail (matching by e-mail = account takeover), so pre-SSO accounts have no binding yet. The built-in remedy (profile → „Połącz konto z SSO") requires a **local password**, so it is a dead end on pure-SSO installs — that's what these flags are for. Trust comes from the **domain list**, not `email_verified`: LDAP realms put the institutional address in `mail` and a private one in `email`, and `email_verified` describes the latter. **Anti-fixes — do NOT:** clear the account's e-mail to dodge the collision (creates a second empty account, orphans the real one with its permissions/PBN token/linked `Autor`); make the backend match users by e-mail again; or set `GRACE_BIND_PRIVILEGED` without a domain list (it's a deliberate no-op — the list is the only gate protecting admin accounts). No Compose change needed: all three reach Django via the wholesale `env_file`. Needs a BPP image with `iplweb/bpp#753`; older images ignore them. Premium option `GROBID_MODEL_PRELOAD=1` (`$BPP_CONFIGS_DIR/.env`) mounts `grobid/grobid-preload.yaml` (only `modelPreload: true` differs — keep the two files in sync) via `${GROBID_MODEL_PRELOAD:+-preload}` (any non-empty value enables it) and `configure-resources` then counts `grobid:5120`; measured ~3.1 GB after start, ~3.4 GB working, first PDF ~7 s instead of ~40 s. Operator doc: `docs/konfiguracja/architektura.md`.

**Operator-variable registry** — `scripts/config-registry.tsv` (lib: `scripts/lib-config-registry.sh`, driver: `scripts/configure.sh`) is the single list of `.env` vars only the operator can decide: admin e-mail, SSL mode/LE e-mail, Slack, Rollbar, Google, backup dir/retention/rclone remote, Freshdesk widgets (`DJANGO_BPP_FRESHDESK_WIDGET_ID`/`_ID_ANON`/`_JWT_SECRET`, iplweb/bpp#868), AI search (`BPP_AI_*`, off by default, key alone does not enable it). It feeds `init-configs` (`--init`), `make up`/`up-quick`/`refresh` (`ask-missing-config` = `--missing`), `make configure` (group menu), `make config-check` + `make doctor` item 7 (`--check`) and the table in `docs/konfiguracja/zmienne.md` (`make docs-config-table`; staleness fails `test_configure_registry`). **A new ask-the-operator var = one TSV row + `make docs-config-table`** — no `ensure_env_var`, no migration; it still needs a default where it's read (Compose/Django), because autoupdate/CI never answer. Vars with their own logic (hostnames, DB, PG versions, `ADMINS`) stay in `init-configs.sh`. **The decision is the var's PRESENCE in `.env`, not its value:** an empty answer writes `VAR=` (= disabled) and is never asked again. **Anti-fixes — do NOT:** (1) change the check to "non-empty" — every `make up` would nag operators who deliberately said no; (2) write `--missing` answers one by one — EOF/timeout must leave `.env` untouched ("no answer" is not a decision); (3) let it prompt when `BPP_SKIP_HEALTH_GATE`/`BPP_NO_CONFIG_PROMPT` is set — screen gives autoupdate a pseudo-TTY, a prompt would hang the cycle while it holds the lock (a new non-interactive `make up` caller must set one); (4) read registry rows with `IFS=$'\t'` — tab is whitespace-IFS, two tabs collapse and an empty DOMYSLNA shifts every column (rows come out `\037`-separated); (5) read rows from stdin inside the prompt loop — stdin carries the answers (rows go through fd 3); (6) relax the `$`/`#`/quote ban — `.env` is also `-include`d by the Makefile. Operator doc: `docs/konfiguracja/zmienne.md`.

**html2docx fallback** — optional **HTTP sidecar** (`docker-compose.application.yml`, `profiles: ['html2docx']`), off by default. HTML→DOCX export normally uses pandoc from the appserver image; the sidecar is for hosts where pandoc core-dumps (VMWare ESX). Enabling is **two** opt-ins in **two different** `.env` files: `COMPOSE_PROFILES=html2docx` in the **repo-local** `.env` (starts the container) + `DJANGO_BPP_HTML2DOCX_URL=http://html2docx:3030/convert` in `$BPP_CONFIGS_DIR/.env` (points Django at it). Missing URL = soft degradation, not a crash. No published port, **no `docker.sock`** — removing the socket from `appserver` (which used to `docker run` the converter) was the whole point of the change. Image pinned by `HTML2DOCX_VERSION`, independent of `DOCKER_VERSION`. The old flag `DJANGO_BPP_ENABLE_HTML2DOCX_IMAGE` is **dead** — nothing reads it; `init-configs` deliberately neither writes nor strips it (harmless in old `.env`). Premium option `GROBID_MODEL_PRELOAD=1` (`$BPP_CONFIGS_DIR/.env`) mounts `grobid/grobid-preload.yaml` (only `modelPreload: true` differs — keep the two files in sync) via `${GROBID_MODEL_PRELOAD:+-preload}` (any non-empty value enables it) and `configure-resources` then counts `grobid:5120`; measured ~3.1 GB after start, ~3.4 GB working, first PDF ~7 s instead of ~40 s. Operator doc: `docs/konfiguracja/architektura.md`.

**GROBID (PDF metadata)** — optional sidecar `grobid` (`docker-compose.application.yml`, `profiles: ['grobid']`), off by default; same two-`.env` opt-in as html2docx: `COMPOSE_PROFILES=grobid` in the repo-local `.env` + `DJANGO_BPP_GROBID_URL=http://grobid:8070` in `$BPP_CONFIGS_DIR/.env` (missing URL = feature hidden in BPP). **Memory-heavy: steady ~3.4 GB** (CRF models in native memory, outside the Java heap — hence the small `-Xmx512m`); hard cap `GROBID_MEM_LIMIT=4g`, OOM at 2–3 GB. `configure-resources` adds `grobid:4096` to `FIXED_MEM` only when `grobid` is in `COMPOSE_PROFILES` (env or repo `.env`, read with sed, not sourced). `grobid/grobid.yaml` (mounted ro) = image default with `modelPreload: false`, `concurrency: 1`, `poolMaxWait: 30` — keep it identical to `docker/grobid/grobid.yaml` in the bpp repo. Image `grobid/grobid:${GROBID_VERSION:-0.9.1-crf}`; never `-full` (~15 GB, GPU). No published port. Premium option `GROBID_MODEL_PRELOAD=1` (`$BPP_CONFIGS_DIR/.env`) mounts `grobid/grobid-preload.yaml` (only `modelPreload: true` differs — keep the two files in sync) via `${GROBID_MODEL_PRELOAD:+-preload}` (any non-empty value enables it) and `configure-resources` then counts `grobid:5120`; measured ~3.1 GB after start, ~3.4 GB working, first PDF ~7 s instead of ~40 s. Operator doc: `docs/konfiguracja/architektura.md`.

**Mailpit (test servers)** — optional `mailpit` (`profiles: ['mailpit']`), off by default; `COMPOSE_PROFILES=mailpit` in the repo-local `.env` + `EMAIL_URL=smtp://mailpit:1025` (and every `EMAIL_URL_<SKROT>`) in `$BPP_CONFIGS_DIR/.env`. Catches all BPP mail; never on production. `BPP_MAILPIT_WYJATKI` = recipients that still get real mail. **Never set `MP_SMTP_RELAY_HOST` without a recipient list** — an empty `MP_SMTP_RELAY_ALLOWED_RECIPIENTS` lets the panel release mail to anyone. Detail: `docs/eksploatacja/mailpit.md`.

## Backwards Compatibility and `.env` Migrations — CRITICAL

A new `bpp-deploy` version **must** run on the **old** `$BPP_CONFIGS_DIR/.env` without manual editing. Production updates via `git pull && make up` — every required manual step is a potential outage. Full contract + code patterns: `docs/rozwoj/backwards-compatibility.md`.

**Mandatory two-layer protection** when renaming/adding/changing variables:

1. **Fallback in the reader** — Makefile/scripts accept the old name (`ifdef OLD_VAR; NEW_VAR := $(OLD_VAR); endif`). Works immediately after `git pull`, no user action.
2. **Migration in `scripts/init-configs.sh`** — detect old name and rename in `.env` preserving value, using the stable helpers `env_has_var`, `get_env_var`, `set_env_var` (not custom `grep`/`sed`).

New variables added must have a Compose default (`${VAR:-default}`), ideally a two-tier fallback like `${NEW:-${OLD:-default}}`.

**Don't**: add a new required var without Compose default + migration; remove an old var without migration even if "no one should use it"; assume the user reads release notes and edits `.env` manually; break compatibility in half a release (always add new name + fallback + migration first; remove old name only years later).

## Release Process

Calendar versioning `YYYY.MM.DD[.N]`. `make release` (`scripts/release.sh`): compute next version → `sed` README badge → commit `release: $VERSION` → tag → push `main --tags`. Working tree must be clean (except README). No `CHANGELOG.md` — history is `git log --grep='^release:'`. Detail: `docs/eksploatacja/wydanie.md`.

## Safety

- `make up` (hence `make run`) ends with `docker system prune -af` **after** the stack is healthy (`--wait`) — the optional `html2docx` sidecar, when its profile is on, is already **up** at that point, so its image counts as in-use and survives the prune. No `--volumes` → named data volumes are safe; but `-af` removes **all** unused images host-wide (incl. non-BPP). Use `make up-quick` on shared/dev hosts to skip it. Don't "fix" this by adding `--volumes`.
- `make up` ends with a **read-only health gate** (`scripts/post-deploy-check.sh`, hooked into the `up` recipe → `run` inherits it; `up-quick` does NOT). Flags compose services that are `unhealthy`/`restarting` (NOT `exited` — that would false-positive on the one-shot `webserver-init` and on-demand `certbot`/`workerserver-status`). All OK → `✓` + exit 0; problem + **TTY** → prompt `[s]`hell/`[d]`octor + exit 1; problem + **non-TTY** (CI/cron/`| tee`) → exit 1, no prompt. **Fail-open** on the checker's own errors (can't `cd`, no compose) → exit 0, never blocks a deploy. Read-only by design — does NOT send mail/ntfy/Rollbar (those stay opt-in in `make doctor`). Gates on container state, not log-error greps (too noisy). **CRITICAL for internal callers:** any script invoking `make up` non-interactively under `set -e` (currently `scripts/upgrade-postgres.sh` before its `make migrate`, and `scripts/restore.sh`) MUST `export BPP_SKIP_HEALTH_GATE=1` first — `scripts/autoupdate.sh` does the same for its unattended `make run` (the gate's prompt would otherwise block the auto-update loop under screen's pseudo-TTY) — else a transient post-`--wait` flap makes the gate `exit 1` (aborting the script mid-sequence) or, under a no-human PTY (`ssh -t`/Ansible), the prompt blocks (mitigated by a 30s `read -t` timeout). A new `make up` caller → set the same env. Tests: `make test-post-deploy-check` (mocks docker/make; like `test-doctor`, not yet in CI's `tests/test_makefile.sh`).
- Always `make db-backup` before major changes
- Use `make` targets instead of raw `docker compose` (they handle dependencies)
- Verify environment-specific config (database markers, backup settings) before destructive operations
- `make help` is the source of truth for available targets
- **This repo is PUBLIC. Never put real deployment identifiers in anything that lands on GitHub** — commit messages, code comments, docs, PR/issue titles and bodies, review comments: no customer hostnames or domains, institution names tied to an incident, SSH host aliases, internal IPs, container IDs, tokens. Describe the situation generically ("na instalacji produkcyjnej"). Don't even quote a real hostname as an example of what not to write. Before `git commit` / `gh pr create` / `gh issue create`, check the diff and the message for hostnames. A pushed commit stays reachable by SHA even after a force-push, so the only real fix is not publishing it.

## Documentation maintenance (for agents)

- Operator how-tos go in `docs/`; install/first-run goes in `README.md` (synced pair with `docs/instalacja/`); agent steering stays here.
- Use the **`docs-sync` skill** before editing docs — it has the change→files checklist.
- After editing docs, run `mkdocs build --strict` (catches broken links / nav gaps). The `docs.yml` workflow runs the same on push to `main`.
