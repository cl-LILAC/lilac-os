(:lilac-boot 1 :timeout 2 :known-good "os-world-001"
 :trial ("os-world-002" "c0ffee001234abcd" 1)
 :entries (
  (:os "os-world-001" :subvol "@snapshots/os-world-001"
   :kernel "/EFI/lilac/images/linux.efi" :initrd "/EFI/lilac/images/system.img"
   :cmdline "console=ttyS0,115200n8 quiet root=PARTUUID=aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee rootfstype=btrfs rw init=/usr/local/bin/cl-init")
  (:os "os-world-002" :subvol "@snapshots/os-world-002"
   :kernel "/EFI/lilac/images/linux.efi" :initrd "/EFI/lilac/images/system.img"
   :cmdline "console=ttyS0,115200n8 quiet root=PARTUUID=aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee rootfstype=btrfs rw init=/usr/local/bin/cl-init")
  (:recovery
   :kernel "/EFI/lilac/images/linux.efi" :initrd "/EFI/lilac/images/rescue.img"
   :cmdline "console=ttyS0,115200n8 quiet lilac.recovery=1")))
