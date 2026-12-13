variable "ssh_public_key" {
  description = "Public SSH key for the daniel account on the Kubernetes VMs."
  type        = string
  sensitive   = true

  validation {
    condition     = can(regex("^(ssh-(ed25519|rsa)|ecdsa-sha2-nistp(256|384|521)) [A-Za-z0-9+/=]+( [^\r\n]*)?$", trimspace(var.ssh_public_key)))
    error_message = "Pass one OpenSSH public key, such as the contents of oblk_ed25519.pub."
  }
}
