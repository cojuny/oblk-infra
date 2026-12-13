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

variable "qemu_agent" {
  description = "Expose the QEMU guest-agent channel to the VM."
  type        = bool
  default     = false
}
