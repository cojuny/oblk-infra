terraform {
  required_providers {
    libvirt = {
      source = "dmacvicar/libvirt"
    }
  }
}

resource "libvirt_volume" "disk" {
  name           = "${var.hostname}.qcow2"
  pool           = "default"
  base_volume_id = var.base_volume_id
  size           = var.node.disk_gib * 1024 * 1024 * 1024
}

resource "libvirt_cloudinit_disk" "seed" {
  name = "${var.hostname}-cloudinit.iso"
  pool = "default"

  user_data = templatefile("${path.module}/cloud-init.tpl", {
    hostname       = var.hostname
    ssh_public_key = jsonencode(trimspace(var.ssh_public_key))
  })
  meta_data = templatefile("${path.module}/meta-data.tpl", {
    hostname = var.hostname
  })
  network_config = templatefile("${path.module}/network-config.tpl", {
    ip_address = var.node.ip_address
  })
}

resource "libvirt_domain" "vm" {
  name       = var.hostname
  vcpu       = var.node.vcpu
  memory     = var.node.memory_mib
  autostart  = true
  cloudinit  = libvirt_cloudinit_disk.seed.id
  qemu_agent = var.qemu_agent

  # Calico's amd64 images need x86-64-v2 features hidden by qemu64.
  cpu {
    mode = "host-passthrough"
  }

  disk {
    volume_id = libvirt_volume.disk.id
  }

  network_interface {
    bridge = "br0"
  }

  console {
    type        = "pty"
    target_type = "serial"
    target_port = "0"
  }
}
