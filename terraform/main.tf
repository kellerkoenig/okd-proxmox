# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 The okd-proxmox Authors
#
# VMs for an OKD cluster installed with the agent-based installer.
#
# The ISO carries the Ignition configs, so no snippets, fw_cfg or `qm set
# --args` are needed: an API token without root@pam and without SSH access to
# the Proxmox nodes is enough.

# ISOs are uploaded by okd-pve before every apply (the provider's upload ends
# after 20 minutes, whatever timeout_upload says); VMs refer to them by file
# id. States of okd-pve <= 0.1.5 hold the uploads as resources: forget them
# without deleting the files, okd-pve deletes them once they are detached.
removed {
  from = proxmox_virtual_environment_file.iso
  lifecycle {
    destroy = false
  }
}

resource "proxmox_virtual_environment_vm" "node" {
  for_each = var.nodes

  name        = each.key
  node_name   = each.value.host
  vm_id       = each.value.vmid
  pool_id     = var.pool_id
  description = "OKD cluster ${var.cluster_name}, roles: ${join(", ", each.value.roles)}. Managed by okd-pve."
  tags        = var.tags ? sort(distinct(concat(["okd", "okd-pve", var.cluster_name], each.value.roles))) : null

  bios          = var.bios
  machine       = var.machine
  scsi_hardware = "virtio-scsi-single"
  on_boot       = true
  started       = true

  # Never reboot cluster nodes because of a config change (e.g. ISO detach).
  reboot_after_update = false
  stop_on_destroy     = true

  # Disk first: the empty disk falls through to the ISO on first boot, and
  # after the installer has written the disk the node boots from it, even if
  # the ISO is still attached.
  boot_order = each.value.iso == "" ? ["scsi0"] : ["scsi0", "ide2"]

  # SCOS starts qemu-guest-agent as soon as the agent port exists. The IPs are
  # static and known, so the provider does not wait for the agent to report
  # them (that would block every refresh while a node installs).
  agent {
    enabled = var.guest_agent
    wait_for_ip {
      disabled = true
    }
  }

  cpu {
    sockets = 1
    cores   = each.value.cpu
    type    = var.cpu_type
    flags   = length(var.cpu_flags) > 0 ? var.cpu_flags : null
  }

  # No ballooning: OKD nodes must see fixed memory.
  memory {
    dedicated = each.value.memory_mib
    floating  = 0
  }

  dynamic "efi_disk" {
    for_each = var.bios == "ovmf" ? [1] : []
    content {
      datastore_id      = var.efi_storage
      type              = "4m"
      pre_enrolled_keys = false
    }
  }

  # Boot disk. iothread + discard + no write cache: etcd is latency
  # sensitive, a misconfigured disk causes sporadic leader elections.
  disk {
    interface    = "scsi0"
    datastore_id = var.vm_storage
    size         = each.value.disk_gib
    file_format  = "raw"
    iothread     = true
    discard      = "on"
    ssd          = true
    cache        = "none"
    serial       = each.value.boot_serial
  }

  # Raw data disks for software-defined storage (LSO/ODF/Ceph). The stable
  # serial makes them appear as /dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_<serial>.
  dynamic "disk" {
    for_each = { for i, d in each.value.data_disks : i => d }
    content {
      interface    = "scsi${disk.key + 1}"
      datastore_id = disk.value.storage
      size         = disk.value.size_gib
      file_format  = "raw"
      iothread     = true
      discard      = "on"
      ssd          = true
      cache        = "none"
      serial       = disk.value.serial
    }
  }

  cdrom {
    interface = "ide2"
    file_id   = each.value.iso == "" ? "none" : "${var.iso_storage}:iso/${var.isos[each.value.iso].file_name}"
  }

  network_device {
    bridge      = var.bridge
    model       = "virtio"
    mac_address = each.value.mac
    vlan_id     = var.vlan_id > 0 ? var.vlan_id : null
    firewall    = false
  }

  # Serial console for boot diagnostics: qm terminal <vmid>.
  serial_device {
    device = "socket"
  }

  operating_system {
    type = "l26"
  }

  lifecycle {
    ignore_changes = [
      # Proxmox may report extra tags set by admins.
      description,
      # The configured host is where the VM is created. Proxmox may move it
      # later (live migration, HA); the provider reads the new node, and a
      # changed node_name would destroy and recreate the VM.
      node_name,
    ]
  }
}

# The HA manager restarts a VM on another node when its node fails. It is
# destroyed before its VM (dependency), so destroy and node remove keep
# working unchanged. The provider renamed the resource type (the long name goes
# away in provider 1.0); states of okd-pve <= 0.1.7 are moved, not recreated.
moved {
  from = proxmox_virtual_environment_haresource.node
  to   = proxmox_haresource.node
}

resource "proxmox_haresource" "node" {
  for_each = var.ha.enabled ? var.nodes : {}

  resource_id  = "vm:${proxmox_virtual_environment_vm.node[each.key].vm_id}"
  state        = "started"
  max_restart  = var.ha.max_restart
  max_relocate = var.ha.max_relocate
  comment      = "OKD cluster ${var.cluster_name}. Managed by okd-pve."
}
