locals {
  kubernetes_nodes = {
    oblk-k8s-control-plane = {
      ip_address = "192.168.100.206"
      vcpu       = 2
      memory_mib = 4096
      disk_gib   = 40
    }
    oblk-k8s-worker-node-1 = {
      ip_address = "192.168.100.207"
      vcpu       = 4
      memory_mib = 10240
      disk_gib   = 100
    }
    oblk-k8s-worker-node-2 = {
      ip_address = "192.168.100.208"
      vcpu       = 4
      memory_mib = 8192
      disk_gib   = 100
    }
  }
}

# Create a base volume owned exclusively by OBLK from the host's cloud image.
resource "libvirt_volume" "ubuntu_base" {
  name   = "oblk-ubuntu-24.04-base.qcow2"
  pool   = "default"
  source = "/var/lib/libvirt/images/noble-server-cloudimg-amd64.img"
  format = "qcow2"

  lifecycle {
    prevent_destroy = true
  }
}

module "kubernetes_node" {
  source   = "../../modules/libvirt-vm"
  for_each = local.kubernetes_nodes

  hostname       = each.key
  node           = each.value
  base_volume_id = libvirt_volume.ubuntu_base.id
  ssh_public_key = var.ssh_public_key
}

module "mariadb" {
  source = "../../modules/libvirt-vm"

  hostname = "oblk-prod-mariadb"
  node = {
    ip_address = "192.168.100.201"
    vcpu       = 2
    memory_mib = 2048
    disk_gib   = 40
  }
  base_volume_id = libvirt_volume.ubuntu_base.id
  ssh_public_key = var.ssh_public_key
  qemu_agent     = true
}

output "kubernetes_node_addresses" {
  value = { for hostname, node in local.kubernetes_nodes : hostname => node.ip_address }
}
