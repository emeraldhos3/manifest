#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
set -Eeuo pipefail

SCRIPT_DIR=$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")
source "$SCRIPT_DIR/common.sh"

usage() {
    cat <<'EOF'
Синхронизация RisingOS seventeen-qpr2 + emerald. Не запускает riseup или сборку.
  sync-sources.sh [--checkout PATH] [--branch BRANCH] [--jobs N] [--min-free-gib N]
                  [--full-history] [--force-sync] [--switch-manifest] [--dry-run]

По умолчанию: ~/evox, shallow checkout, до 8 sync workers с учётом RAM,
один checkout worker. Минимум свободного места: 200 GiB для нового дерева,
20 GiB для повторной синхронизации. Можно задать свой порог.
--switch-manifest разрешает repo init поверх checkout с другим manifest URL.
Изменённые local manifests и uncommitted source-файлы не удаляются.
EOF
}

private_access() {
    local ssh_command=${GIT_SSH_COMMAND:-'ssh -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=15'}
    if ! env GIT_SSH_COMMAND="$ssh_command" git ls-remote --exit-code \
        ssh://git@github.com/emeraldhos3/vendor_xiaomi_emerald.git \
        HEAD >/dev/null; then
        die 'Нет SSH read-доступа к private vendor. Настрой ключ и known_hosts для build user; исходники не синхронизировались.'
    fi
}

main() {
    DRY_RUN=0
    local checkout="$HOME/evox" jobs= min_free= full_history=0 force_sync=0 switch_manifest=0
    local manifest_url=https://github.com/emeraldhos3/manifest.git branch=rising-seventeen-qpr2
    while (( $# )); do
        case "$1" in
            --checkout) (( $# >= 2 )) || die 'После --checkout нужен PATH'; checkout=$2; shift 2 ;;
            --branch) (( $# >= 2 )) || die 'После --branch нужна ветка'; branch=$2; shift 2 ;;
            --jobs) (( $# >= 2 )) || die 'После --jobs нужно число'; jobs=$2; shift 2 ;;
            --min-free-gib) (( $# >= 2 )) || die 'После --min-free-gib нужно число'; min_free=$2; shift 2 ;;
            --full-history) full_history=1; shift ;;
            --force-sync) force_sync=1; shift ;;
            --switch-manifest) switch_manifest=1; shift ;;
            --dry-run) DRY_RUN=1; shift ;;
            -h|--help) usage; return ;;
            *) die "Неизвестный аргумент: $1" ;;
        esac
    done
    [[ -z $jobs ]] || positive_integer "$jobs" || die '--jobs должен быть положительным числом'
    [[ -z $min_free || $min_free =~ ^[0-9]+$ ]] || die '--min-free-gib должен быть целым числом >= 0'
    local memory_kib cpus checkout_jobs net_jobs new_checkout=1 fs free_bytes
    memory_kib=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
    cpus=$(nproc)
    if [[ -n $jobs ]]; then
        checkout_jobs=$jobs
        net_jobs=$jobs
    else
        jobs=$(auto_sync_jobs "$cpus" "$memory_kib")
        net_jobs=$(( jobs < 4 ? jobs : 4 ))
        checkout_jobs=$(( cpus < 16 ? cpus : 16 ))
    fi
    [[ ! -f $checkout/.repo/manifest.xml ]] || new_checkout=0
    [[ -n $min_free ]] || { if (( new_checkout )); then min_free=200; else min_free=20; fi; }
    TASK_NAME='синхронизация исходников RisingOS/emerald'
    LOG_FILE="${XDG_STATE_HOME:-$HOME/.local/state}/emeraldhos3/sync-$(date -u '+%Y%m%dT%H%M%SZ').log"
    start_log
    log "Manifest: $manifest_url ($branch); checkout: $checkout; sync workers: $jobs"
    if (( ! DRY_RUN )); then
        (( EUID != 0 )) || die 'Синхронизируй от сборочного пользователя, не root'
        [[ $(uname -m) == x86_64 ]] || die 'Нужна система x86_64'
        # Also work via sudo -u USER -H /absolute/path/evox-sync, whose PATH may
        # not have been initialized by a login profile.
        if ! command -v repo >/dev/null 2>&1 && [[ -x $HOME/.local/bin/repo ]]; then
            export PATH="$HOME/.local/bin:$PATH"
        fi
        local command
        for command in repo git git-lfs flock findmnt sha256sum python3; do require_command "$command"; done
        [[ -n $(git config --get user.name || true) && -n $(git config --get user.email || true) ]] || \
            die 'Для repo init задай git user.name и user.email (prepare-server.sh делает это при отсутствии настроек)'
        private_access
        mkdir -p -- "$checkout"
        checkout=$(realpath -- "$checkout")
        cd -- "$checkout"
        exec 9>.emerald-sync.lock
        flock -n 9 || die 'Другой sync-sources.sh уже работает в этом checkout'
        fs=$(findmnt -n -o FSTYPE --target "$checkout")
        log "Файловая система: $fs (wiki рекомендует ext4)"
        case "$fs" in vfat|exfat|ntfs|ntfs3|fuseblk) die 'Нужна Linux case-sensitive файловая система' ;; esac
        local probe
        probe=$(mktemp -d "$checkout/.emerald-case.XXXXXX")
        touch "$probe/lower"
        if [[ -e $probe/LOWER ]]; then
            rm -rf -- "$probe"
            die 'Checkout находится на case-insensitive файловой системе'
        fi
        rm -rf -- "$probe"
        free_bytes=$(df -PB1 -- "$checkout" | awk 'NR==2 {print $4}')
        (( free_bytes / 1073741824 >= min_free )) || die "Свободно меньше $min_free GiB; можно изменить --min-free-gib"
        if [[ -d .repo/manifests.git ]]; then
            local current_url
            current_url=$(git --git-dir=.repo/manifests.git config --get remote.origin.url || true)
            if [[ ${current_url%.git} != ${manifest_url%.git} ]] && (( ! switch_manifest )); then
                die "У checkout другой manifest URL: $current_url. Для осознанной смены используй --switch-manifest"
            fi
        fi
        # An old additive local manifest duplicates the projects now integrated
        # into our main manifest. Report it; never remove user files automatically.
        if [[ -d .repo/local_manifests ]]; then
            python3 - <<'PY'
import pathlib, sys, xml.etree.ElementTree as ET
owned = {'device/xiaomi/emerald', 'device/xiaomi/emerald-kernel',
         'vendor/xiaomi/emerald', 'hardware/mediatek', 'device/mediatek/sepolicy_vndr'}
for p in pathlib.Path('.repo/local_manifests').glob('*.xml'):
    root = ET.parse(p).getroot()
    duplicates = [e.get('path', e.get('name')) for e in root.findall('project')
                  if e.get('path', e.get('name')) in owned]
    if duplicates:
        sys.exit(f'{p}: projects already supplied by main manifest: {duplicates}; '
                 'review/move this old local manifest before retrying')
PY
        fi
    fi
    local -a init_args=(init -u "$manifest_url" -b "$branch" --git-lfs --no-clone-bundle)
    (( full_history )) || init_args+=(--depth=1)
    # Allow multi-threaded Git pack indexing and bounded window memory without
    # modifying global user config.
    local config_count=${GIT_CONFIG_COUNT:-0}
    [[ $config_count =~ ^[0-9]+$ ]] || die 'Некорректный GIT_CONFIG_COUNT'
    local -a git_env=(env GIT_TERMINAL_PROMPT=0
        "GIT_CONFIG_COUNT=$((config_count + 2))"
        "GIT_CONFIG_KEY_${config_count}=pack.threads" "GIT_CONFIG_VALUE_${config_count}=16"
        "GIT_CONFIG_KEY_$((config_count + 1))=pack.windowMemory" "GIT_CONFIG_VALUE_$((config_count + 1))=512m")
    run "${git_env[@]}" repo "${init_args[@]}"
    local -a sync_cmd=("${git_env[@]}" repo sync -c -j "$jobs" --jobs-network "$net_jobs" --jobs-checkout "$checkout_jobs"
        --no-clone-bundle --no-tags --retry-fetches=5)
    (( ! force_sync )) || sync_cmd+=(--force-sync)
    if (( ! DRY_RUN )) && [[ -t 3 ]] && command -v script >/dev/null 2>&1; then
        local sync_cmd_str
        printf -v sync_cmd_str '%q ' "${sync_cmd[@]}"
        script -q -e -a -c "$sync_cmd_str" "$LOG_FILE" >&3 2>&3
    else
        run "${sync_cmd[@]}"
    fi
    if (( ! DRY_RUN )); then
        [[ -f vendor/xiaomi/emerald/verify.sh ]] || die 'Vendor snapshot не появился после sync'
        ./device/xiaomi/emerald/build/apply-patches.sh
        ./vendor/xiaomi/emerald/verify.sh
        repo manifest -r -o .repo/emerald-manifest.lock.xml
        log "Зафиксированный manifest: $checkout/.repo/emerald-manifest.lock.xml"
    else
        log "После sync: $checkout/vendor/xiaomi/emerald/verify.sh и repo manifest -r"
    fi
    log 'Синхронизация завершена. Lunch/сборка автоматически не запускались.'
    printf '\nСледующие команды — только на build server:\n'
    printf '  cd %q\n' "$checkout"
    printf '  source "$HOME/.config/emeraldhos3/env.sh"\n'
    printf '  source build/envsetup.sh\n  riseup emerald userdebug\n  rise b\n'
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
