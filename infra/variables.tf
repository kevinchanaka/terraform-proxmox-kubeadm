variable "bootstrap_token" {
  type        = string
  sensitive   = true
  description = "Bootstrap token for kubeadm (set via TF_VAR_bootstrap_token)"

  validation {
    condition     = can(regex("^[a-z0-9]{6}[.][a-z0-9]{16}$", var.bootstrap_token))
    error_message = "Bootstrap token must look like abcdef.0123456789abcdef."
  }
}

variable "bootstrap_token_ttl" {
  type        = string
  default     = "2h"
  description = "TTL for the kubeadm init bootstrap token: <N>m or <N>h (default 2h); 0 means never expires. Only applied by kubeadm init — changing it on an existing cluster requires minting a new token (preferred) or replacing the primary control-plane node."

  validation {
    condition     = var.bootstrap_token_ttl == "0" || can(regex("^[0-9]+[mh]$", var.bootstrap_token_ttl))
    error_message = "bootstrap_token_ttl must be a whole number of minutes or hours (e.g. 30m, 24h), or 0."
  }
}

variable "certificate_key" {
  type        = string
  sensitive   = true
  description = "Hex-encoded 32-byte AES key used by kubeadm to encrypt/decrypt control-plane certificates for HA joins (set via TF_VAR_certificate_key, e.g. openssl rand -hex 32). Required when more than one control plane node is configured."

  validation {
    condition     = var.certificate_key == "" || can(regex("^[0-9a-f]{64}$", var.certificate_key))
    error_message = "certificate_key must be 64 lowercase hex characters (openssl rand -hex 32)."
  }
}

variable "proxmox_endpoint" {
  type        = string
  description = "Proxmox VE API endpoint, e.g. https://pve.example.com:8006/"
}

variable "pve_node" {
  type        = string
  default     = "pve"
  description = "Proxmox node to create the VMs on."
}

variable "datastore_id" {
  type        = string
  default     = "local-lvm"
  description = "Datastore used for VM disks and the cloud-init drive."
}

variable "control_plane_endpoint" {
  type        = string
  default     = null
  description = "DNS name (or IP) that can be used to access all the control plane nodes. Required for high-availability."
}

variable "control_plane_template_id" {
  type        = number
  description = "Default VM template ID for control plane. Used when a node does not specify its own template_id."
}

variable "worker_template_id" {
  type        = number
  description = "Default VM template ID for worker nodes. Used when a node does not specify its own template_id."
}

variable "control_plane_data_vm" {
  type = object({
    name = string
    id   = number
  })
  description = "Data VM that owns the control plane persistent disks (etcd + PKI)."
}

variable "control_plane_nodes" {
  type = list(object({
    name                 = string
    id                   = number
    ip_address           = string
    memory               = number
    cpu_cores            = number
    disk_size            = number
    persistent_disk_size = optional(number, 10)
    template_id          = optional(number)
    gateway              = optional(string)
  }))
  description = "Control plane node definitions. The first entry runs kubeadm init (primary-control); the rest join as secondary control-plane nodes."

  validation {
    condition     = length(var.control_plane_nodes) >= 1
    error_message = "At least one control plane node is required."
  }

  validation {
    condition     = alltrue([for n in var.control_plane_nodes : can(cidrhost(n.ip_address, 1))])
    error_message = "Each control plane node ip_address must be valid CIDR notation, e.g. 192.168.50.27/24."
  }
}

variable "worker_nodes" {
  type = list(object({
    name        = string
    id          = number
    ip_address  = string
    memory      = number
    cpu_cores   = number
    disk_size   = number
    template_id = optional(number)
    gateway     = optional(string)
  }))
  default     = []
  description = "Worker node definitions"

  validation {
    condition     = alltrue([for n in var.worker_nodes : can(cidrhost(n.ip_address, 1))])
    error_message = "Each worker node ip_address must be valid CIDR notation, e.g. 192.168.50.28/24."
  }
}
