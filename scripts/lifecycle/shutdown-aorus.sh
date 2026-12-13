#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

usage() {
    printf 'Usage: bash %s [--execute [--poweroff]]\n' "${0##*/}"
    printf 'Run on Aorus. With no options, only preview. Shutdown wait: SHUTDOWN_TIMEOUT_SECONDS (default 180 per group).\n'
}

execute=false
poweroff=false
for option in "$@"; do
    case "$option" in
        --execute) execute=true ;;
        --poweroff) poweroff=true ;;
        --help|-h) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done

if "$poweroff" && ! "$execute"; then
    printf '--poweroff requires --execute.\n' >&2
    exit 2
fi

shutdown_timeout=${SHUTDOWN_TIMEOUT_SECONDS:-180}
if [[ ! $shutdown_timeout =~ ^[1-9][0-9]*$ ]]; then
    printf 'SHUTDOWN_TIMEOUT_SECONDS must be a positive integer.\n' >&2
    exit 2
fi

workers=(oblk-k8s-worker-node-1 oblk-k8s-worker-node-2)
remaining=(oblk-k8s-control-plane oblk-prod-mariadb)
expected=("${workers[@]}" "${remaining[@]}")
virsh_system() { timeout 15s virsh -c qemu:///system "$@"; }

if [[ $(hostname -s) != aorus-lab-machine ]] ||
    ! ip -o -4 address show dev br0 | grep -Fq '192.168.100.250/24'; then
    printf 'Refusing to run: expected Aorus (aorus-lab-machine, 192.168.100.250/24 on br0).\n' >&2
    exit 1
fi

virsh_system list --all
for vm in "${expected[@]}"; do
    state=$(virsh_system domstate "$vm")
    case "$state" in
        'running'|'shut off'|'in shutdown') ;;
        *) printf 'Unexpected state for %s: %s\n' "$vm" "$state" >&2; exit 1 ;;
    esac
done

if ! "$execute"; then
    printf 'Preview: stop both workers, wait, then stop the control plane and database VM. Host stays on unless --poweroff is requested with --execute.\n'
    exit 0
fi

if "$poweroff"; then
    active=$(virsh_system list --name)
    while IFS= read -r vm; do
        [[ -z $vm ]] && continue
        if ! printf '%s\n' "${expected[@]}" | grep -Fxq "$vm"; then
            printf 'Unexpected active VM: %s. No shutdown requested.\n' "$vm" >&2
            exit 1
        fi
    done <<< "$active"
    sudo -v
fi

stop_group() {
    local vm state deadline=$((SECONDS + shutdown_timeout)) all_stopped
    for vm in "$@"; do
        state=$(virsh_system domstate "$vm")
        case "$state" in
            running)
                printf 'Requesting graceful shutdown of %s\n' "$vm"
                virsh_system shutdown "$vm"
                ;;
            'shut off'|'in shutdown') ;;
            *) printf 'Unexpected state for %s: %s\n' "$vm" "$state" >&2; return 1 ;;
        esac
    done

    while (( SECONDS < deadline )); do
        all_stopped=true
        for vm in "$@"; do
            state=$(virsh_system domstate "$vm")
            [[ $state == 'shut off' ]] || all_stopped=false
        done
        if "$all_stopped"; then return 0; fi
        sleep 3
    done
    printf 'Timed out waiting for: %s. Host remains on; no forced shutdown performed.\n' "$*" >&2
    virsh_system list --all >&2
    return 1
}

stop_group "${workers[@]}"
stop_group "${remaining[@]}"
for vm in "${expected[@]}"; do
    if [[ $(virsh_system domstate "$vm") != 'shut off' ]]; then
        printf '%s is no longer shut off; leaving the host on.\n' "$vm" >&2
        exit 1
    fi
done
printf 'All four expected VMs are shut off.\n'

if "$poweroff"; then
    active=$(virsh_system list --name)
    if [[ -n $active ]]; then
        printf 'Other VMs are active; leaving the host on:\n%s\n' "$active" >&2
        exit 1
    fi
    sudo -n systemctl poweroff
fi
