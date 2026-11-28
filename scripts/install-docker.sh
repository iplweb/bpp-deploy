#!/usr/bin/env bash
#
# Instalacja Dockera na hoscie.
# Wywolywane przez: make install-docker
#
#   Linux (Debian/Ubuntu) - docker-ce z oficjalnego repozytorium apt.
#   Linux (Fedora) - docker-ce z oficjalnego repozytorium dnf.
#   Linux (openSUSE Leap/Tumbleweed) - pakiety dystrybucji (Docker nie
#     publikuje paczek dla openSUSE).
#   Windows (Git Bash/MSYS2/Cygwin) - Docker Desktop przez winget.
#
# Plik celowo bez polskich znakow diakrytycznych: pod Windows konsola Git
# Basha potrafi pracowac na stronie kodowej innej niz UTF-8 i komunikaty
# rozsypuja sie na krzaki.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"

# is_windows_shell() - detekcja Git Bash / MSYS2 / Cygwin (cygpath w PATH albo
# uname MINGW*/MSYS*/CYGWIN*). Wspoldzielona z init-configs; biblioteka jest
# bezpieczna do source'owania (zero side-effectow) i pokryta testami
# `make test-config-path`.
# shellcheck source=scripts/lib-config-path.sh
. "$REPO_DIR/scripts/lib-config-path.sh"

# --- Windows: Docker Desktop przez winget ---
#
# Ta galaz MUSI stac PRZED sprawdzeniem roota i przed podbiciem uprawnien:
# pod Git Bash `id -u` nigdy nie zwraca 0 (Windows nie ma uid 0), a `sudo`
# w ogole nie istnieje - skrypt konczylby sie wiec komunikatem o sudo,
# ktorego nie da sie spelnic. Instalator Dockera sam prosi o UAC.
if is_windows_shell; then
    if ! winget --version >/dev/null 2>&1; then
        cat >&2 <<'EOF'

=== Brak wingeta (Instalator aplikacji) ===

Docker Desktop instalujemy przez winget, ktorego na tym systemie nie ma.
Zainstaluj lub zaktualizuj "Instalator aplikacji" ze Sklepu Microsoft:

    https://apps.microsoft.com/detail/9nblggh4nns1?hl=pl-PL&gl=PL

Potem otworz SWIEZE okno Git Basha i powtorz: make install-docker

Alternatywa bez wingeta - pobierz instalator recznie:

    https://www.docker.com/products/docker-desktop/

EOF
        exit 1
    fi

    echo "Instaluje Docker Desktop przez winget..."

    # --source winget jest konieczne: bez niego winget przeszukuje takze
    # Sklep Microsoft (zrodlo msstore) i zamiast instalowac przerywa
    # pytaniem o wybor zrodla albo o akceptacje regulaminu Sklepu.
    winget install -e --id Docker.DockerDesktop --source winget

    echo ""
    echo "Docker Desktop zainstalowany."
    echo "Uruchom go z menu Start i poczekaj, az ikona wieloryba w zasobniku"
    echo "systemowym przestanie sie animowac. Pierwsze uruchomienie moze wlaczyc"
    echo "WSL2 i poprosic o restart komputera."
    exit 0
fi

# --- Linux: podbicie uprawnien ---
#
# Wywolanie sudo siedzi tutaj, a nie w mk/remote.mk, bo pod Git Bash sudo nie
# istnieje i target `make install-docker` wywracalby sie, zanim galaz
# windowsowa powyzej doszlaby do glosu.
if [ "$(id -u)" -ne 0 ]; then
    if command -v sudo >/dev/null 2>&1; then
        exec sudo -- bash "$REPO_DIR/scripts/install-docker.sh" "$@"
    fi
    echo "Ten skrypt musi byc uruchomiony jako root (uzyj sudo)." >&2
    exit 1
fi

# Nadpisywalne wylacznie na potrzeby testow (tests/test_makefile.sh).
OS_RELEASE_FILE="${BPP_OS_RELEASE_FILE:-/etc/os-release}"

if [ ! -r "$OS_RELEASE_FILE" ]; then
    echo "Brak $OS_RELEASE_FILE - nieobslugiwana dystrybucja." >&2
    exit 1
fi

# shellcheck disable=SC1090,SC1091
. "$OS_RELEASE_FILE"

# Wypisuje te z podanych pakietow RPM, ktore sa zainstalowane.
installed_rpms() {
    local pkg
    for pkg in "$@"; do
        if rpm -q "$pkg" >/dev/null 2>&1; then
            printf '%s\n' "$pkg"
        fi
    done
}

# Pakiety rpm (inaczej niz deb) nie wlaczaja uslugi same. Na koniec sprawdzamy,
# ze demon odpowiada i ze jest plugin `docker compose`.
start_docker() {
    systemctl enable --now docker
    docker info >/dev/null
    docker compose version
}

install_fedora() {
    local old_pkgs

    echo "Instaluje Docker dla Fedora ${VERSION_ID:-}..."

    # Lista z dokumentacji Dockera + dzisiejsze pakiety Fedory (moby-engine
    # i spolka), z ktorymi docker-ce i containerd.io maja konflikt.
    old_pkgs=$(installed_rpms \
        docker docker-client docker-client-latest docker-common docker-latest \
        docker-latest-logrotate docker-logrotate docker-selinux \
        docker-engine-selinux docker-engine \
        moby-engine docker-cli docker-compose docker-buildx podman-docker \
        containerd runc)
    if [ -n "$old_pkgs" ]; then
        # shellcheck disable=SC2086
        dnf remove -y $old_pkgs
    fi

    # `config-manager` to plugin dnf5, w minimalnych instalacjach go nie ma.
    dnf install -y dnf5-plugins
    # --overwrite: bez tego ponowne uruchomienie konczy sie bledem, ze plik istnieje.
    dnf config-manager addrepo --overwrite \
        --from-repofile=https://download.docker.com/linux/fedora/docker-ce.repo
    dnf install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
}

# Kody 102 i 103 znacza u zyppera "udalo sie, ale zalecany restart systemu /
# samego zyppera" - pod `set -e` przerwalyby udana instalacje.
run_zypper() {
    local rc=0
    zypper --non-interactive "$@" || rc=$?
    case "$rc" in
        0|102|103) return 0 ;;
        *) return "$rc" ;;
    esac
}

install_opensuse() {
    local old_pkgs

    echo "Instaluje Docker dla ${PRETTY_NAME:-$ID}..."

    # Oba pakiety "udaja" dockera (Provides: docker) i maja z nim konflikt.
    old_pkgs=$(installed_rpms docker-stable docker-stable-buildx podman-docker)
    if [ -n "$old_pkgs" ]; then
        # shellcheck disable=SC2086
        run_zypper remove $old_pkgs
    fi

    run_zypper refresh
    # docker-compose i docker-buildx to tutaj pluginy CLI dockera
    # (/usr/lib/docker/cli-plugins), czyli `docker compose` i `docker buildx`.
    run_zypper install docker docker-compose docker-buildx
}

# openSUSE dostarcza /etc/docker/daemon.json z "selinux-enabled": true. Przy
# aktywnym SELinuksie kontenery nie maja wtedy dostepu do katalogow i socketu
# Dockera montowanych z hosta, a na nich stoi BPP. Ustawienia bezpieczenstwa
# hosta nie zmieniamy po cichu - decyzja nalezy do administratora.
warn_if_selinux() {
    case "$(docker info --format '{{.SecurityOptions}}')" in
        *name=selinux*) ;;
        *) return 0 ;;
    esac
    cat >&2 <<'EOF'

UWAGA: Docker dziala z wlaczona izolacja SELinux. BPP montuje do kontenerow
katalogi z hosta i socket Dockera - SELinux moze zablokowac do nich dostep
("Permission denied" w logach kontenerow). Wylaczenie tej izolacji
w kontenerach (tak dziala Docker domyslnie na innych dystrybucjach;
SELinux na hoscie pozostaje wlaczony):

    sudo sed -i 's/"selinux-enabled": true/"selinux-enabled": false/' /etc/docker/daemon.json
    sudo systemctl restart docker

EOF
}

# Tylko dokladne ID, bez ID_LIKE: RHEL i Rocky maja ID_LIKE=fedora, a MicroOS
# ID_LIKE=opensuse - te polecenia tam nie zadzialaja.
case "${ID:-}" in
    debian)
        DOCKER_REPO_URL="https://download.docker.com/linux/debian"
        ;;
    ubuntu)
        DOCKER_REPO_URL="https://download.docker.com/linux/ubuntu"
        ;;
    fedora)
        # Silverblue, Kinoite, CoreOS: tez ID=fedora, ale bez `dnf install`.
        case "${VARIANT_ID:-}" in
            silverblue|kinoite|sericea|onyx|cosmic-atomic|coreos|iot)
                echo "Nieobslugiwany wariant Fedory: ${VARIANT_ID} (system niemodyfikowalny, bez dnf install)." >&2
                exit 1
                ;;
        esac
        install_fedora
        start_docker
        echo "Docker zainstalowany pomyslnie."
        exit 0
        ;;
    opensuse-leap|opensuse-tumbleweed)
        install_opensuse
        start_docker
        warn_if_selinux
        echo "Docker zainstalowany pomyslnie."
        exit 0
        ;;
    *)
        echo "Nieobslugiwana dystrybucja: ${ID:-nieznana}. Skrypt wspiera Debian, Ubuntu, Fedora i openSUSE (Leap, Tumbleweed)." >&2
        exit 1
        ;;
esac

if [ -z "${VERSION_CODENAME:-}" ]; then
    echo "Brak VERSION_CODENAME w /etc/os-release - nie mozna ustalic wydania dystrybucji." >&2
    exit 1
fi

echo "Instaluje Docker dla ${ID} ${VERSION_CODENAME}..."

# Usuwa stare pakiety jezeli sa zainstalowane.
OLD_PKGS=$(dpkg --get-selections docker.io docker-compose docker-doc podman-docker containerd runc 2>/dev/null | cut -f1 || true)
if [ -n "$OLD_PKGS" ]; then
    # shellcheck disable=SC2086
    apt remove -y $OLD_PKGS || true
fi

apt update
apt install -y ca-certificates curl

install -m 0755 -d /etc/apt/keyrings
curl -fsSL "${DOCKER_REPO_URL}/gpg" -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc

cat > /etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: ${DOCKER_REPO_URL}
Suites: ${VERSION_CODENAME}
Components: stable
Signed-By: /etc/apt/keyrings/docker.asc
EOF

apt update
apt install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

echo "Docker zainstalowany pomyslnie."
