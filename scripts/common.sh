#!/bin/bash
# SPDX-License-Identifier: Apache-2.0

log() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }
die() { printf 'Ошибка: %s\n' "$*" >&2; exit 1; }
require_command() { command -v "$1" >/dev/null 2>&1 || die "Не найдена команда $1"; }
positive_integer() { [[ $1 =~ ^[1-9][0-9]*$ ]]; }

run() {
    if (( DRY_RUN )); then
        printf '  +'; printf ' %q' "$@"; printf '\n'
    else
        "$@"
    fi
}

# The original stdout remains available for the terminal bell, even with tee.
start_log() {
    exec 3>&1
    EMERALD_TEE_PID=
    if (( ! DRY_RUN )); then
        mkdir -p -- "$(dirname -- "$LOG_FILE")"
        exec > >(tee -a -- "$LOG_FILE") 2>&1
        EMERALD_TEE_PID=$!
        log "Лог: $LOG_FILE"
    fi
    trap 'log "Ошибка в строке $LINENO"' ERR
    trap finish_notification EXIT
}

finish_notification() {
    local result=$?
    trap - EXIT ERR
    if (( result == 0 )); then
        log "ГОТОВО: $TASK_NAME"
        printf '\a' >&3 || true
    else
        log "ОШИБКА: $TASK_NAME (код $result)"
        printf '\a\a\a' >&3 || true
    fi
    if [[ -n ${EMERALD_TEE_PID:-} ]]; then
        exec 1>&3 2>&3
        wait "$EMERALD_TEE_PID" || true
    fi
    exit "$result"
}

# Match literal package names against the requested shell patterns. Only packages
# actually installed are passed to apt, so an absent wildcard does not break apt.
match_packages() {
    local package status base pattern
    while IFS=$'\t' read -r package status; do
        [[ $status == installed || $status == config-files ]] || continue
        base=${package%%:*}
        for pattern in "$@"; do
            if [[ $base == $pattern ]]; then
                printf '%s\n' "$package"
                break
            fi
        done
    done
}

auto_sync_jobs() {
    local cpus=$1 memory_kib=$2 jobs
    jobs=$(( memory_kib / 4194304 ))
    (( jobs > 0 )) || jobs=1
    (( jobs <= cpus )) || jobs=$cpus
    (( jobs <= 8 )) || jobs=8
    printf '%s\n' "$jobs"
}
