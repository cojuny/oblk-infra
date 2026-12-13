# OBLK infrastructure

The first deployment provisions the three Aorus Kubernetes VMs and bootstraps
Kubernetes 1.36.8 with kubeadm, containerd, and Calico 3.33.0.

| Node | Address | vCPU | RAM | Virtual disk |
| --- | --- | ---: | ---: | ---: |
| `oblk-k8s-control-plane` | `192.168.100.206` | 2 | 4 GiB | 40 GiB |
| `oblk-k8s-worker-node-1` | `192.168.100.207` | 4 | 10 GiB | 100 GiB |
| `oblk-k8s-worker-node-2` | `192.168.100.208` | 4 | 8 GiB | 100 GiB |

The workers are labeled `oblk.io/workload=platform` and
`oblk.io/workload=application`. The control plane keeps its kubeadm taint.
MariaDB, CI, persistent storage, ingress, and GitOps come in later phases.

## 1. Plan the VMs on Aorus

Run Terraform 1.14 from the new checkout on Aorus as `daniel`. The host already
has libvirt, `br0` on the wired LAN, and the Ubuntu cloud image in the `default`
storage pool. Confirm that `.206`–`.208` are excluded from router DHCP and have
no other owners, that the LAN can reach the package and image registries, and
that `10.244.0.0/16` (pods) and `10.96.0.0/12` (services) do not overlap any
routed networks. The Calico manifest uses BGP and IP-in-IP: allow TCP 179 and IP
protocol 4 between the nodes, plus the usual [kubeadm ports] within their
documented scope. Keep SSH and the API on trusted management networks.

[kubeadm ports]: https://kubernetes.io/docs/reference/networking/ports-and-protocols/

OBLK uses its own local state at
`~/oblk-terraform/homelab/aorus/terraform.tfstate`. It creates its own base
volume, `oblk-ubuntu-24.04-base.qcow2`, from the Ubuntu source image at
`/var/lib/libvirt/images/noble-server-cloudimg-amd64.img`. The original FPRP
state and its base volume are separate. Keep OBLK's state backups and plans
private and out of Git.

```bash
cd ~/oblk-terraform/homelab/aorus
umask 077
terraform init -reconfigure
```

`-reconfigure` resets the checkout's cached backend settings without moving or
copying state. On the first run, it is normal for `terraform state list` to
report that no state file was found. Terraform writes the new state on apply.
If the OBLK base volume or guests already exist, reconcile them with OBLK's
state before proceeding.

From WSL, copy your OBLK **public** key to Aorus if you haven't already:

```bash
scp ~/.ssh/oblk_ed25519.pub daniel@192.168.100.250:~/oblk_ed25519.pub
```

On Aorus, pass the public key's contents to Terraform:

```bash
export TF_VAR_ssh_public_key="$(cat "$HOME/oblk_ed25519.pub")"
terraform plan -out=oblk-cluster.tfplan
```

Review `terraform show oblk-cluster.tfplan`. The first plan should propose
**10 additions, 0 changes, 0 deletions**: the OBLK base volume, three VMs,
three guest disks, and three cloud-init ISOs. Use only this new plan; the
earlier `cluster.tfplan` targets the FPRP-backed setup.

```bash
terraform apply oblk-cluster.tfplan
virsh -c qemu:///system list --all
```

## 2. Bootstrap Kubernetes from a Linux Ansible controller

Use the checkout under a Linux or WSL filesystem, or explicitly set
`ANSIBLE_CONFIG` as shown below if using a Windows-mounted checkout. Ansible
uses `~/.ssh/oblk_ed25519` from the controller, as set in `ansible.cfg`. This
private key stays on the workstation. The guest account uses SSH keys and
cloud-init configures sudo for automation.

The old guests used some of the same IPs. On Aorus, attach to each guest's
boot console with `virsh -c qemu:///system console <node-name>` and record
the SSH host key fingerprint printed by cloud-init. If you miss the output,
retrieve the public host key using the QEMU guest agent on Aorus. Establish
trust in `known_hosts` for each IP and replace stale entries only after
verifying the new fingerprints; the inventory keeps host-key checking enabled.
Before running Ansible, follow the [manual SSH checks for both workers](https://github.com/cojuny/oblk-doc/blob/main/milestones/01-kvm-and-kubernetes.md#connect-to-each-worker-manually).

```bash
cd oblk-infra/ansible
export ANSIBLE_CONFIG="$PWD/ansible.cfg"
ansible-inventory --graph
ansible-playbook playbooks/kubernetes.yml --syntax-check
ansible-playbook playbooks/kubernetes.yml
```

The playbook prepares all nodes, initializes the control plane, installs
Calico, generates short-lived join tokens for new workers, and waits for all
three nodes plus Calico and CoreDNS to become ready. The API uses
`192.168.100.206:6443`; its certificate also includes `k8s.lab.internal` if
you add that name to internal DNS. The admin kubeconfig stays on the control
plane at `/etc/kubernetes/admin.conf`.

```bash
ssh -i ~/.ssh/oblk_ed25519 daniel@192.168.100.206 \
  'sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf get nodes -o wide'
ssh -i ~/.ssh/oblk_ed25519 daniel@192.168.100.206 \
  'sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf get pods -n kube-system -o wide'
```

Rerunning the playbook leaves initialized nodes joined. If kubeadm fails
mid-initialization, check its output and `sudo journalctl -u kubelet -b`;
the playbook does not reset or wipe any node. Kubernetes upgrades require
their own kubeadm procedure rather than changing package versions and
rerunning bootstrap.
