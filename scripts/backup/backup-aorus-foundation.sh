#!/usr/bin/env bash
set -euo pipefail
umask 077

usage() {
    printf 'Usage: bash %s BACKUP_DIRECTORY\n' "${0##*/}"
    printf 'Run from a trusted Linux/WSL workstation, using a directory outside Aorus and outside Git.\n'
}

if [[ ${1:-} == --help || ${1:-} == -h ]]; then usage; exit 0; fi
if (( $# != 1 )) || [[ ! -d ${1:-} ]]; then usage >&2; exit 2; fi
destination=$(cd -- "$1" && pwd -P)
aorus=${AORUS_SSH:-daniel@192.168.100.250}
key=${OBLK_SSH_KEY:-"$HOME/.ssh/oblk_ed25519"}
if [[ ! -r $key ]]; then
    printf 'Cannot read the OBLK guest SSH key: %s\n' "$key" >&2
    exit 2
fi
for command in ssh tar gpg timeout; do command -v "$command" >/dev/null; done

stage=$(mktemp -d "$HOME/.oblk-backup.XXXXXXXX")
encrypted=
cleanup() {
    rm -f -- "$stage/aorus.tar.gz" "$stage/control-plane.tar.gz" "$stage/recovery.tar.gz"
    rmdir -- "$stage"
    if [[ -n $encrypted ]]; then rm -f -- "$encrypted"; fi
}
trap cleanup EXIT

ssh_options=(-T -o StrictHostKeyChecking=yes -o ConnectTimeout=5)
printf 'Collecting local Terraform state and persistent VM definitions from Aorus.\n'
timeout --foreground 90s ssh "${ssh_options[@]}" "$aorus" 'bash -s' > "$stage/aorus.tar.gz" <<'HOST_BACKUP'
set -euo pipefail
umask 077
state="$HOME/oblk-terraform/homelab/aorus/terraform.tfstate"
test -s "$state"
stage=$(mktemp -d)
vms=(oblk-k8s-control-plane oblk-k8s-worker-node-1 oblk-k8s-worker-node-2 oblk-prod-mariadb)
cleanup() {
    local vm
    for vm in "${vms[@]}"; do rm -f -- "$stage/$vm.xml"; done
    rm -f -- "$stage/terraform.tfstate"
    rmdir -- "$stage"
}
trap cleanup EXIT

cp -- "$state" "$stage/terraform.tfstate"
for vm in "${vms[@]}"; do
    virsh -c qemu:///system dumpxml --inactive "$vm" > "$stage/$vm.xml"
done
if ! cmp -s -- "$state" "$stage/terraform.tfstate"; then
    printf 'Terraform state changed during collection. Retry when no Terraform operations are running.\n' >&2
    exit 1
fi
tar -czf - -C "$stage" .
HOST_BACKUP
tar -tzf "$stage/aorus.tar.gz" >/dev/null

printf 'Creating an authenticated etcd snapshot and collecting Kubernetes recovery files.\n'
timeout 240s ssh "${ssh_options[@]}" -o BatchMode=yes -o IdentitiesOnly=yes -i "$key" \
    daniel@192.168.100.206 'sudo -n bash -s' > "$stage/control-plane.tar.gz" <<'CLUSTER_BACKUP'
set -euo pipefail
umask 077
k() { kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=90s -n kube-system "$@"; }
stage=$(mktemp -d /var/lib/etcd/.oblk-backup.XXXXXXXX)
snapshot="$stage/etcd.snapshot"
cleanup() { rm -f -- "$snapshot" "$snapshot.part"; rmdir -- "$stage"; }
trap cleanup EXIT

pod="etcd-$(hostname -s)"
# kubeadm mounts the host's /var/lib/etcd at the same path in the static pod.
k exec "$pod" -- etcdctl \
    --endpoints=https://127.0.0.1:2379 \
    --cacert=/etc/kubernetes/pki/etcd/ca.crt \
    --cert=/etc/kubernetes/pki/etcd/healthcheck-client.crt \
    --key=/etc/kubernetes/pki/etcd/healthcheck-client.key \
    snapshot save "$snapshot" >&2
k exec "$pod" -- etcdutl snapshot status "$snapshot" -w table >&2
tar -czf - -C "$stage" etcd.snapshot -C / etc/kubernetes
CLUSTER_BACKUP
tar -tzf "$stage/control-plane.tar.gz" >/dev/null

tar -czf "$stage/recovery.tar.gz" -C "$stage" aorus.tar.gz control-plane.tar.gz
encrypted=$(mktemp -- "$destination/.oblk-foundation.XXXXXXXX")
name="oblk-foundation-$(date -u +%Y%m%dT%H%M%SZ)-${encrypted##*.}.tar.gz.gpg"
printf 'Encrypting the recovery archive. Enter a backup passphrase when prompted.\n'
gpg --yes --symmetric --cipher-algo AES256 --no-symkey-cache \
    --output "$encrypted" "$stage/recovery.tar.gz"
test -s "$encrypted"
mv -n -- "$encrypted" "$destination/$name"
if [[ -e $encrypted ]]; then
    printf 'Archive already exists: %s\n' "$destination/$name" >&2
    exit 1
fi
printf 'Encrypted foundation backup: %s\n' "$destination/$name"
