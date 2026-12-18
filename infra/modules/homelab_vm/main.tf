resource "proxmox_virtual_environment_vm" "this" {
  vm_id     = var.id
  name      = var.name
  node_name = var.pve_node

  # Provider operation timeouts in seconds (15 minutes).
  timeout_clone   = 900
  timeout_create  = 900
  timeout_migrate = 900 # provider uses timeout_migrate as the update timeout

  clone {
    vm_id = var.template_id
    full  = true
  }

  cpu {
    cores = var.cpu_cores
    type  = "x86-64-v2-AES"
  }

  memory {
    dedicated = var.memory
  }

  scsi_hardware = "virtio-scsi-pci"

  operating_system {
    type = "l26"
  }

  agent {
    enabled = var.qemu_agent_enabled
    timeout = "10m"
    trim    = true
  }

  started = true
  on_boot = false

  disk {
    interface    = "scsi0"
    datastore_id = var.datastore_id
    size         = var.disk_size
  }

  dynamic "disk" {
    for_each = var.attached_disks
    content {
      # scsi0 is the cloned root disk; attach existing disks from scsi1 up.
      interface         = "scsi${disk.key + 1}"
      datastore_id      = disk.value.datastore_id
      path_in_datastore = disk.value.path_in_datastore
      file_format       = disk.value.file_format
      size              = disk.value.size
    }
  }

  dynamic "smbios" {
    for_each = var.smbios != null ? [var.smbios] : []
    content {
      family       = smbios.value.family
      manufacturer = smbios.value.manufacturer
      product      = smbios.value.product
      serial       = smbios.value.serial
      sku          = smbios.value.sku
      uuid         = smbios.value.uuid
      version      = smbios.value.version
    }
  }

  initialization {
    datastore_id = var.datastore_id
    interface    = "ide2"

    ip_config {
      ipv4 {
        address = var.ip_address
        gateway = var.gateway != null ? var.gateway : cidrhost(var.ip_address, 1)
      }
    }

    user_account {
      username = var.username != null ? var.username : null
      keys     = [trimspace(file(var.ssh_public_key_file))]
    }

    upgrade = false
  }

  network_device {
    bridge = "vmbr0"
    model  = "virtio"
  }

  serial_device {
    device = "socket"
  }

  vga {
    type = "serial0"
  }
}
