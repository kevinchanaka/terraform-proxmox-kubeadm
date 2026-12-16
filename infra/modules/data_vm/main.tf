resource "proxmox_virtual_environment_vm" "this" {
  vm_id     = var.id
  name      = var.name
  node_name = var.pve_node

  started = false
  on_boot = false

  scsi_hardware = "virtio-scsi-pci"

  dynamic "disk" {
    for_each = var.disks
    content {
      interface    = "scsi${disk.key}"
      size         = disk.value.size
      datastore_id = var.datastore_id
    }
  }
}


## TEST CASES
# Build cluster with 1 CP and 2 workers
# Test CP and worker upgrade
# Build cluster with 2 CP and 2 workers
# Test CP and worker upgrade