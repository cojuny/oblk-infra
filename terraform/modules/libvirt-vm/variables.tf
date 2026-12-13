variable "hostname" {
  type = string
}

variable "node" {
  type = object({
    ip_address = string
    vcpu       = number
    memory_mib = number
    disk_gib   = number
  })
}

variable "base_volume_id" {
  type = string
}

variable "ssh_public_key" {
  type = string
}
