#!/usr/bin/env bash
set -euo pipefail

usage() {
    printf 'Usage: bash %s [--smoke-test]\n' "${0##*/}"
    printf 'Run from WSL/Linux. Override AORUS_SSH, OBLK_SSH_KEY, or STARTUP_TIMEOUT_SECONDS as needed.\n'
    printf -- '--smoke-test temporarily creates a DNS test pod in the default namespace.\n'
}

smoke=false
case "${1:-}" in
    '') ;;
    --smoke-test) smoke=true ;;
    --help|-h) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
esac
if (( $# > 1 )); then usage >&2; exit 2; fi

aorus=${AORUS_SSH:-daniel@192.168.100.250}
key=${OBLK_SSH_KEY:-"$HOME/.ssh/oblk_ed25519"}
startup_timeout=${STARTUP_TIMEOUT_SECONDS:-600}
if [[ ! $startup_timeout =~ ^[1-9][0-9]*$ || ! -r $key ]]; then
    printf 'Set a positive STARTUP_TIMEOUT_SECONDS and an accessible OBLK_SSH_KEY.\n' >&2
    exit 2
fi

ssh_options=(-o StrictHostKeyChecking=yes -o ConnectTimeout=5)
guest_options=("${ssh_options[@]}" -o BatchMode=yes -o IdentitiesOnly=yes -i "$key")
deadline=$((SECONDS + startup_timeout))
guest() {
    local limit=$((deadline - SECONDS))
    (( limit > 0 )) || return 124
    if (( limit > 15 )); then limit=15; fi
    timeout "${limit}s" ssh -n "${guest_options[@]}" "$@"
}

wait_for() {
    local label=$1 output='' status=0 remaining
    shift
    printf 'Checking %s...\n' "$label"
    while (( SECONDS < deadline )); do
        if output=$("$@" 2>&1); then
            printf 'Ready: %s\n' "$label"
            if [[ -n $output ]]; then printf '%s\n' "$output"; fi
            return 0
        else
            status=$?
        fi
        remaining=$((deadline - SECONDS))
        if (( remaining <= 0 )); then break; fi
        printf 'Waiting for %s (%ss left; last exit %s):\n%s\n' \
            "$label" "$remaining" "$status" "${output:-No diagnostic output.}" >&2
        sleep "$((remaining < 5 ? remaining : 5))"
    done
    printf 'Timed out waiting for %s:\n%s\n' "$label" \
        "${output:-No diagnostic output.}" >&2
    return 1
}

printf 'Opening SSH to Aorus at %s. If prompted, type the host password and press Enter (typing is hidden).\n' "$aorus"
# Send the same progress reporter to the host so it can print live checks after login.
if {
    declare -f wait_for
    cat <<'HOST_CHECK'
set -euo pipefail
deadline=$((SECONDS + $1))
v() { timeout 5s virsh -c qemu:///system "$@"; }

expect_line() {
    local expected=$1 output
    shift
    output=$("$@") || return
    printf '%s\n' "$output"
    grep -Fxq -- "$expected" <<< "$output"
}

check_bridge() {
    local output
    output=$(ip -o -4 address show dev br0) || return
    printf '%s\n' "${output:-br0 has no IPv4 address.}"
    grep -Fq ' 192.168.100.250/24' <<< "$output"
}

check_default_pool() {
    local output
    output=$(v pool-info default) || return
    printf '%s\n' "$output"
    awk '$1 == "State:" { sub(/\r$/, "", $2); running = ($2 == "running") }
         END { exit !running }' <<< "$output"
}

printf 'SSH connected to Aorus. Starting host checks.\n'
wait_for 'Aorus bridge br0 at 192.168.100.250/24' check_bridge
wait_for 'Aorus clock synchronization' expect_line yes \
    timeout 5s timedatectl show --property=NTPSynchronized --value
wait_for 'libvirt default storage pool to be running' check_default_pool
for vm in oblk-k8s-control-plane oblk-k8s-worker-node-1 oblk-k8s-worker-node-2 oblk-prod-mariadb; do
    wait_for "$vm to be running" expect_line running v domstate "$vm"
done
wait_for 'MariaDB QEMU guest agent' v qemu-agent-command oblk-prod-mariadb \
    --timeout 3 '{"execute":"guest-ping"}'
printf 'Aorus boot time (UTC): %s\n' "$(TZ=UTC uptime -s)"
HOST_CHECK
} | timeout --foreground "${startup_timeout}s" ssh -T "${ssh_options[@]}" "$aorus" \
    "LC_ALL=C bash -s -- $startup_timeout"; then
    printf 'Aorus host checks passed. Starting guest checks from the workstation.\n'
else
    status=$?
    case "$status" in
        124) printf 'Aorus SSH/checks exceeded %ss. If SSH never connected, check the login prompt above.\n' "$startup_timeout" >&2 ;;
        255) printf 'Aorus SSH failed. See the SSH error above.\n' >&2 ;;
        *) printf 'Aorus host checks failed. See the last check above.\n' >&2 ;;
    esac
    exit "$status"
fi

kube() {
    guest daniel@192.168.100.206 sudo -n kubectl \
        --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=5s "$@"
}

wait_for 'database guest SSH and cloud-init' guest daniel@192.168.100.201 \
    'status=$(cloud-init status); rc=$?; printf "%s\n" "$status"; test "$rc" -eq 0 && test "$status" = "status: done"'
wait_for 'database guest clock synchronization' guest daniel@192.168.100.201 \
    'value=$(timedatectl show --property=NTPSynchronized --value) && printf "NTPSynchronized=%s\n" "$value" && test "$value" = yes'
wait_for 'worker 1 SSH' guest daniel@192.168.100.207 hostname
wait_for 'worker 2 SSH' guest daniel@192.168.100.208 hostname
wait_for 'Kubernetes API readiness' kube get --raw=/readyz
wait_for 'all three Kubernetes nodes to be Ready' kube wait --for=condition=Ready --timeout=0s \
    node/oblk-k8s-control-plane node/oblk-k8s-worker-node-1 node/oblk-k8s-worker-node-2
wait_for 'Calico node rollout' kube -n kube-system rollout status daemonset/calico-node --timeout=1s
wait_for 'Calico controller rollout' kube -n kube-system rollout status deployment/calico-kube-controllers --timeout=1s
wait_for 'CoreDNS rollout' kube -n kube-system rollout status deployment/coredns --timeout=1s
printf 'Foundation ready %ss after the checker started (not time since power-on).\n' "$SECONDS"

if "$smoke"; then
    timeout 160s ssh -T "${guest_options[@]}" daniel@192.168.100.206 'bash -s' <<'SMOKE_TEST'
set -euo pipefail
k() { sudo -n kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=10s -n default "$@"; }
pod="oblk-dns-check-$(date +%s)-$RANDOM"
printf 'Starting DNS smoke-test pod %s (the first run may need to pull BusyBox).\n' "$pod"
k run "$pod" --image=busybox:1.36.1 --restart=Never \
    --overrides='{"spec":{"activeDeadlineSeconds":120}}' \
    --command -- nslookup kubernetes.default.svc.cluster.local
trap 'k delete pod "$pod" --ignore-not-found --wait=false' EXIT
printf 'Waiting for the DNS test to succeed (up to 90 seconds).\n'
if ! k --request-timeout=95s wait --for=jsonpath='{.status.phase}'=Succeeded --timeout=90s "pod/$pod"; then
    k describe pod "$pod" >&2 || true
    k logs "$pod" >&2 || true
    exit 1
fi
k logs "$pod"
SMOKE_TEST
fi
