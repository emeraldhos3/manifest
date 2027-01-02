#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
set -Eeuo pipefail

SCRIPT_DIR=$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")
source "$SCRIPT_DIR/common.sh"

CUDA_PATTERNS=(
    '*cuda*' '*cublas*' '*cufft*' '*cufile*' '*curand*' '*cusolver*'
    '*cusparse*' '*gds-tools*' '*npp*' '*nvjpeg*' 'nsight*' '*nvvm*'
    '*cudnn*' '*tensorrt*'
)
BUILD_PACKAGES=(
    bc bison build-essential ca-certificates ccache curl file flex fontconfig
    g++-multilib gcc-multilib git git-lfs gnupg gperf jq
    libc6-dev-i386 libelf-dev libgl1-mesa-dev liblz4-tool libncurses-dev
    libssl-dev libx11-dev libxml2 libxml2-utils lib32ncurses-dev lib32z1-dev
    lz4 lzop maven openssh-client openssl patch pkg-config pngcrush
    python3 python3-pip python3-venv python-is-python3 rsync
    schedtool screen squashfs-tools tmux unzip util-linux wget
    x11proto-core-dev xsltproc zip zlib1g-dev
)

# Official git-repo v2.71, pinned to an immutable upstream commit. Noble does not
# provide a repo package in main/universe. Validate bytes before installing it.
REPO_LAUNCHER_URL='https://gerrit.googlesource.com/git-repo/+/338ddb7d83ea35d5aef94d3c5d95c74fa3845780/repo?format=TEXT'
REPO_LAUNCHER_SHA256=05f571deafd6ed6da0d20fa707dde29aa5624dbf35553d697a40dbdd4c8d178a

usage() {
    cat <<'EOF'
Подготовка выделенного Ubuntu 24.04 x86_64 сервера для RisingOS seventeen-qpr2.
Удаляет CUDA, snapd и его данные; NVIDIA-драйверы — если GPU не обнаружен.
Обновляет систему и устанавливает зависимости. Исходники/сборку не запускает.

  prepare-server.sh [--build-user USER] [--ccache-size 50G]
                    [--keep-nvidia | --purge-nvidia] [--dry-run]

Без --build-user используется вызвавший sudo пользователь; при запуске от root
напрямую создаётся/используется builder. Новому пользователю пароль/SSH не задаются.
--dry-run только печатает план: не меняет систему и не требует Ubuntu/root.
EOF
}

purge_packages() {
    local -a packages=()
    local installed
    if (( DRY_RUN )); then
        run apt-get --purge remove -y --allow-change-held-packages "$@"
        return
    fi
    installed=$(dpkg-query -W -f='${binary:Package}\t${db:Status-Status}\n')
    mapfile -t packages < <(match_packages "$@" <<< "$installed")
    if (( ${#packages[@]} )); then
        run apt-get -o DPkg::Lock::Timeout=300 --purge remove -y --allow-change-held-packages "${packages[@]}"
    else
        log "Совпадающих установленных пакетов нет: $*"
    fi
}

has_nvidia_gpu() {
    local file vendor node
    for file in /sys/bus/pci/devices/*/vendor; do
        [[ -r $file ]] || continue
        read -r vendor < "$file"
        [[ $vendor == 0x10de ]] && return 0
    done
    for node in /dev/nvidia[0-9]*; do
        [[ -c $node ]] && return 0
    done
    return 1
}

cleanup_cuda() {
    log '1/6: удаление CUDA/cuDNN/TensorRT/Nsight'
    purge_packages "${CUDA_PATTERNS[@]}"
    if [[ $NVIDIA_MODE == purge ]] || { [[ $NVIDIA_MODE == auto ]] && ! has_nvidia_gpu; }; then
        log 'Удаление NVIDIA-драйверов'
        purge_packages '*nvidia*'
    else
        log 'NVIDIA-драйверы: отдельное удаление не запрошено/обнаружен GPU'
    fi
    log '2/6: остатки CUDA в /usr/local и системных конфигурациях'
    local -a leftovers=(/usr/local/cuda*)
    (( ${#leftovers[@]} == 0 )) || run rm -rf -- "${leftovers[@]}"
    leftovers=(/etc/ld.so.conf.d/cuda*.conf /etc/apt/sources.list.d/cuda*.list
               /etc/apt/sources.list.d/cuda*.sources)
    (( ${#leftovers[@]} == 0 )) || run rm -f -- "${leftovers[@]}"
    run ldconfig
}

cleanup_snap() {
    log '4/6: удаление snapd и snap-данных'
    local unit mountpoint
    if (( DRY_RUN )); then
        run systemctl stop snapd.service snapd.socket
    elif [[ -d /run/systemd/system ]]; then
        for unit in snapd.service snapd.socket; do
            if systemctl cat "$unit" >/dev/null 2>&1; then
                run systemctl stop "$unit"
            fi
        done
    fi
    purge_packages snapd
    if (( ! DRY_RUN )); then
        # Apt normally unmounts snaps itself. Handle remaining snap squashfs
        # mounts before deleting directories; never force/lazy-unmount other FSes.
        while IFS= read -r mountpoint; do
            case "$mountpoint" in
                /snap|/snap/*|/var/lib/snapd/snap|/var/lib/snapd/snap/*)
                    run umount -- "$mountpoint" ;;
            esac
        done < <(findmnt -rn -t squashfs -o TARGET | sort -r || true)
    fi
    run rm -rf -- "$INVOKER_HOME/snap" "$BUILD_HOME/snap" /snap /var/snap /var/lib/snapd
}

install_repo_launcher() {
    local destination=$1 uid=$2 gid=$3 bootstrap
    bootstrap=$(mktemp -d)
    if curl --fail --location --retry 3 --connect-timeout 20 --max-time 180 \
        "$REPO_LAUNCHER_URL" -o "$bootstrap/repo.base64" && \
        base64 --decode "$bootstrap/repo.base64" > "$bootstrap/repo" && \
        printf '%s  %s\n' "$REPO_LAUNCHER_SHA256" "$bootstrap/repo" | sha256sum --check --status; then
        install -o "$uid" -g "$gid" -m 0755 "$bootstrap/repo" "$destination"
        rm -rf -- "$bootstrap"
        log 'Официальный repo launcher 2.71 установлен; SHA-256 проверен'
    else
        rm -rf -- "$bootstrap"
        die 'Не удалось скачать/проверить официальный repo launcher'
    fi
}

configure_zram() {
    log 'Настройка 32G zstd zram'
    if (( DRY_RUN )); then
        run apt-get -o DPkg::Lock::Timeout=300 install -y --no-install-recommends "linux-modules-extra-$(uname -r)"
        log 'Настроить /usr/local/sbin/emeraldhos3-zram (32G zstd), sysctl vm.page-cluster=0 и emeraldhos3-zram.service'
        return
    fi
    if ! modinfo zram >/dev/null 2>&1; then
        local extra_pkg="linux-modules-extra-$(uname -r)"
        if apt-cache show "$extra_pkg" >/dev/null 2>&1; then
            run apt-get -o DPkg::Lock::Timeout=300 install -y --no-install-recommends "$extra_pkg"
        fi
    fi
    cat > /usr/local/sbin/emeraldhos3-zram <<'EOF'
#!/bin/bash
set -euo pipefail
modprobe zram num_devices=1
if swapon --show=NAME --noheadings | grep -qx '/dev/zram0'; then
    exit 0
fi
echo 1 > /sys/block/zram0/reset 2>/dev/null || true
echo zstd > /sys/block/zram0/comp_algorithm
echo 34359738368 > /sys/block/zram0/disksize
mkswap /dev/zram0
swapon -p 100 /dev/zram0
EOF
    chmod 0755 /usr/local/sbin/emeraldhos3-zram
    cat > /etc/sysctl.d/99-emeraldhos3-zram.conf <<'EOF'
vm.swappiness=100
vm.page-cluster=0
EOF
    sysctl --system >/dev/null
    cat > /etc/systemd/system/emeraldhos3-zram.service <<'EOF'
[Unit]
Description=Configure 32G zstd zram swap
After=local-fs.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/emeraldhos3-zram
ExecStop=/sbin/swapoff /dev/zram0

[Install]
WantedBy=multi-user.target
EOF
    if [[ -d /run/systemd/system ]]; then
        systemctl daemon-reload
        systemctl enable --now emeraldhos3-zram.service
    fi
}

configure_nsjail() {
    log 'Настройка userns для nsjail (Soong sandbox)'
    if (( DRY_RUN )); then
        log 'Записать kernel.apparmor_restrict_unprivileged_userns=0 в /etc/sysctl.d/99-emeraldhos3-nsjail.conf'
        return
    fi
    cat > /etc/sysctl.d/99-emeraldhos3-nsjail.conf <<'EOF'
# Allow Soong's nsjail build sandbox on Ubuntu 24.04.
kernel.apparmor_restrict_unprivileged_userns=0
EOF
    sysctl --system >/dev/null
}

configure_user() {
    log "6/6: окружение пользователя $BUILD_USER"
    if ! id "$BUILD_USER" >/dev/null 2>&1; then
        run useradd --create-home --shell /bin/bash "$BUILD_USER"
    fi
    if (( DRY_RUN )); then
        log "Настроить ccache ($CCACHE_SIZE), Git, официальный repo 2.71 и ~/.config/emeraldhos3/env.sh"
        log "Установить скрипты в $BUILD_HOME/.local/share/emeraldhos3/scripts"
        return
    fi
    local uid gid name email
    uid=$(id -u "$BUILD_USER"); gid=$(id -g "$BUILD_USER")
    (( uid != 0 )) || die 'Сборочный пользователь не должен иметь UID 0'
    install -d -o "$uid" -g "$gid" -m 0755 \
        "$BUILD_HOME/.local" "$BUILD_HOME/.local/bin" \
        "$BUILD_HOME/.local/share" "$BUILD_HOME/.local/share/emeraldhos3" \
        "$BUILD_HOME/.local/share/emeraldhos3/scripts" \
        "$BUILD_HOME/.local/state" "$BUILD_HOME/.local/state/emeraldhos3" \
        "$BUILD_HOME/.config" "$BUILD_HOME/.config/emeraldhos3" \
        "$BUILD_HOME/.cache" "$BUILD_HOME/.cache/ccache"
    install_repo_launcher "$BUILD_HOME/.local/bin/repo" "$uid" "$gid"
    local script destination
    for script in prepare-server.sh sync-sources.sh common.sh; do
        destination="$BUILD_HOME/.local/share/emeraldhos3/scripts/$script"
        if [[ $(readlink -f -- "$SCRIPT_DIR/$script") != "$(readlink -m -- "$destination")" ]]; then
            install -o "$uid" -g "$gid" -m 0755 "$SCRIPT_DIR/$script" "$destination"
        fi
    done
    ln -sfn -- "$BUILD_HOME/.local/share/emeraldhos3/scripts/sync-sources.sh" \
        "$BUILD_HOME/.local/bin/evox-sync"
    chown -h "$uid:$gid" "$BUILD_HOME/.local/bin/evox-sync"
    {
        printf '# Managed by emeraldhos3/manifest; AOSP selects its prebuilt JDK.\n'
        printf 'export USE_CCACHE=1\nexport CCACHE_EXEC=/usr/bin/ccache\nexport CCACHE_COMPRESS=1\n'
        printf 'export CCACHE_DIR=%q\n' "$BUILD_HOME/.cache/ccache"
        printf 'export PATH="$HOME/.local/bin:$PATH"\n'
    } > "$BUILD_HOME/.config/emeraldhos3/env.sh"
    chown "$uid:$gid" "$BUILD_HOME/.config/emeraldhos3/env.sh"
    local profile line='[ ! -r "$HOME/.config/emeraldhos3/env.sh" ] || . "$HOME/.config/emeraldhos3/env.sh"'
    for profile in .profile .bashrc; do
        touch "$BUILD_HOME/$profile"
        if ! grep -Fqx -- "$line" "$BUILD_HOME/$profile"; then
            printf '\n%s\n' "$line" >> "$BUILD_HOME/$profile"
        fi
        chown "$uid:$gid" "$BUILD_HOME/$profile"
    done
    (
        cd "$BUILD_HOME"
        runuser -u "$BUILD_USER" -- env CCACHE_DIR="$BUILD_HOME/.cache/ccache" ccache --max-size "$CCACHE_SIZE"
        # Do not replace an existing personal identity. Defaults are local builder
        # metadata for repo init, not an assertion about the user's identity.
        name=$(runuser -u "$BUILD_USER" -- git config --global --get user.name || true)
        email=$(runuser -u "$BUILD_USER" -- git config --global --get user.email || true)
        [[ -n $name ]] || runuser -u "$BUILD_USER" -- git config --global user.name 'emeraldhos3 Builder'
        [[ -n $email ]] || runuser -u "$BUILD_USER" -- git config --global user.email 'builder@localhost'
        runuser -u "$BUILD_USER" -- git lfs install --skip-repo
    )
    command -v git ccache python3
    [[ -x $BUILD_HOME/.local/bin/repo ]] || die 'repo launcher не установлен'
    git lfs version
    python3 --version
}

main() {
    DRY_RUN=0; BUILD_USER=; CCACHE_SIZE=50G; NVIDIA_MODE=auto
    local -a original_args=("$@")
    while (( $# )); do
        case "$1" in
            --build-user) (( $# >= 2 )) || die 'После --build-user нужен USER'; BUILD_USER=$2; shift 2 ;;
            --ccache-size) (( $# >= 2 )) || die 'После --ccache-size нужен размер'; CCACHE_SIZE=$2; shift 2 ;;
            --keep-nvidia) NVIDIA_MODE=keep; shift ;;
            --purge-nvidia) NVIDIA_MODE=purge; shift ;;
            --dry-run) DRY_RUN=1; shift ;;
            -h|--help) usage; return ;;
            *) die "Неизвестный аргумент: $1" ;;
        esac
    done
    [[ $CCACHE_SIZE =~ ^[1-9][0-9]*[GMT]$ ]] || die 'Размер ccache: например 50G'
    if [[ -z $BUILD_USER ]]; then
        if [[ -n ${SUDO_USER:-} && $SUDO_USER != root ]]; then BUILD_USER=$SUDO_USER
        elif (( EUID != 0 )); then BUILD_USER=$(id -un)
        else BUILD_USER=builder; fi
    fi
    [[ $BUILD_USER =~ ^[a-z_][a-z0-9_-]*$ && $BUILD_USER != root ]] || die 'Некорректный сборочный USER'
    local account
    account=$(getent passwd "$BUILD_USER" || true)
    BUILD_HOME=$(cut -d: -f6 <<< "$account")
    [[ -n $BUILD_HOME ]] || BUILD_HOME="/home/$BUILD_USER"
    [[ $BUILD_HOME == /* && $BUILD_HOME != / ]] || die 'Некорректный home сборочного пользователя'
    INVOKER_HOME=$(getent passwd "${SUDO_USER:-$(id -un)}" | cut -d: -f6)
    [[ $INVOKER_HOME == /* && $INVOKER_HOME != / ]] || die 'Некорректный home вызывающего пользователя'
    if (( ! DRY_RUN )); then
        # Restrict destructive system operations to the distribution documented.
        local ID VERSION_ID
        source /etc/os-release
        [[ $ID == ubuntu && ${VERSION_ID:-} == 24.04 ]] || die 'Поддерживается Ubuntu 24.04; система не изменена'
        [[ $(uname -m) == x86_64 ]] || die 'Нужен сервер x86_64'
        if (( EUID != 0 )); then
            require_command sudo
            exec sudo -- "$SCRIPT_DIR/prepare-server.sh" "${original_args[@]}" --build-user "$BUILD_USER"
        fi
        exec 9>/run/lock/emeraldhos3-prepare.lock
        flock -n 9 || die 'Другой prepare-server.sh уже работает'
    fi
    shopt -s nullglob
    TASK_NAME='подготовка окружения EvoX'
    LOG_FILE="/var/log/emeraldhos3/prepare-$(date -u '+%Y%m%dT%H%M%SZ').log"
    start_log
    log "Ubuntu 24.04 x86_64; build user: $BUILD_USER; home: $BUILD_HOME"
    export DEBIAN_FRONTEND=noninteractive
    cleanup_cuda
    log '3/6: осиротевшие зависимости и apt cache'
    run apt-get -o DPkg::Lock::Timeout=300 autoremove --purge -y
    run apt-get clean
    cleanup_snap
    log '5/6: обновление Ubuntu и установка зависимостей'
    run apt-get -o DPkg::Lock::Timeout=300 update
    run apt-get -o DPkg::Lock::Timeout=300 install -y --no-install-recommends software-properties-common
    if (( DRY_RUN )) || ! apt-cache policy | grep -q 'c=universe'; then
        run add-apt-repository --yes --no-update universe
        run apt-get -o DPkg::Lock::Timeout=300 update
    else
        log 'Репозиторий universe уже подключён'
    fi
    run apt-get -o DPkg::Lock::Timeout=300 -o Dpkg::Options::=--force-confold full-upgrade -y
    run apt-get -o DPkg::Lock::Timeout=300 install -y --no-install-recommends "${BUILD_PACKAGES[@]}"
    run apt-get -o DPkg::Lock::Timeout=300 autoremove --purge -y
    run apt-get clean
    configure_zram
    configure_nsjail
    configure_user
    log "Следующий шаг: от $BUILD_USER запустить $BUILD_HOME/.local/bin/evox-sync --checkout $BUILD_HOME/evox"
    if [[ -f /var/run/reboot-required ]]; then
        log 'Ubuntu требует перезагрузку. Автоматически НЕ перезагружаем сервер.'
    fi
    log 'SSH-доступ к приватному vendor настраивается один раз; ключи/токены не создавались.'
    if (( ! DRY_RUN )); then free -h; df -h "$BUILD_HOME"; fi
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
