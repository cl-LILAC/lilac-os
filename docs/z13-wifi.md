# Z13 Wi-Fi missing after reboot

**A desktop rollback changes the next login. An OS rollback changes the
Btrfs root after the kernel has started.** Both reuse the EFI system
partition (ESP). Neither guarantees a power reset of the Wi-Fi card.

The 2026-12-18 Z13 check verified the desktop-only `gen-009` download
while `gen-008` ran on `os-epoch-008`. The Epoch host kit had updated
tools and policy without changing Linux or the ESP. The failing boot's
PCI ID, kernel and package history still need confirmation.

## Offline repair kit

Build with `make z13-wifi-kit`. Copy `build/z13-wifi.sh` and
`build/z13-wifi.sh.sha256` to USB. On the **installed Z13**, open VT2,
change to the folder containing the files and run each step separately.
The script includes the patched helper and uses the kernel from the
mounted OS. It does not fetch packages or change desktop or OS selections.

1. **Inspect.** Check the checksum and run the read-only diagnostics.

   ```sh
   sha256sum -c z13-wifi.sh.sha256
   doas bash -p z13-wifi.sh --check
   ```

   Stop on a checksum error. If the kernel matches and the default archive
   contains zero early wireless modules, try a cold start before staging.
   Check the causes below for missing firmware or a blocked radio.

2. **Stage.** Avoid pacman updates and OS switches until the trial ends.

   ```sh
   doas bash -p z13-wifi.sh --stage
   ```

   Staging checks the root, OS selection, ESP and stock hook. It requires
   a single installed kernel. It creates a separate kernel and module
   archive under `/efi/lilac/wifi-recovery` and a menu entry. It saves the
   original entry and helper under `/var/lib/lilac-wifi-recovery`.
   The existing default and previous entries stay in place.

3. **Test.** Save work and power off fully. Start the Z13 and select
   **LILAC Wi-Fi trial** in the boot menu. If it fails, restart and select
   the original LILAC OS entry. The trial never becomes the default on its own.

4. **Keep or undo.** Only after verifying Wi-Fi connects, run
   `doas bash -p z13-wifi.sh --confirm` from the trial. It verifies the
   boot marker, kernel, files and presence of a managed Wi-Fi interface,
   installs the fixed helper and points `lilac.conf` to the tested files.
   **LILAC before Wi-Fi repair** remains available in the boot menu.
   To cancel or revert, run `doas bash -p z13-wifi.sh --undo` from the
   same OS clone and restart. The undo check rejects intervening boot
   file or kernel changes. Keep the kit until the next regular update.

## Five console commands

On VT2 (Ctrl+Alt+F2), run each line separately. Save the output before
rebooting. **Only run line 5 for a missing interface with matching kernel
modules and an otherwise unused adapter.** Replace `mt7925e` with the
driver from line 2. Skip it if the driver is unclear or the radio is blocked.

```sh
lilac-ctl world status; findmnt -no FSROOT /; uname -r; ls /usr/lib/modules
lspci -nnk -d ::0280; ip -br link; iw dev; rfkill; timeout 5 iwctl device list
doas dmesg | grep -Ei 'mt79|mt76|iwl|firmware|cfg80211|wlan|rfkill|D3cold|invalid module|unknown symbol' | tail -60
doas sh -c 'grep "^version " /efi/loader/entries/lilac*.conf; bsdtar -tf /efi/lilac/$(uname -r)/kernel-modules.initrd | grep -E "/(mt792[15]e|iwlwifi)\.ko"'
doas sh -c 'm=mt7925e; modinfo -n "$m" && modprobe -r "$m" && modprobe "$m" && sleep 3 && iw dev'
```

Use `FSROOT` for the running clone and `lilac-ctl os list` for the next boot.
The command line can still say `@root`. In `lspci`, “Kernel modules” lists candidates and “Kernel driver
in use” shows binding. The image maps `14c3:7925` to `mt7925e`,
`14c3:7922` to `mt7921e` and `8086:2725` to `iwlwifi`. Never force
removal. On line 4, a healthy archive should yield only boot entry versions.
If the archive cannot be read, check the ESP mount.

## Ranked causes and recovery

1. **Device stuck across warm reboots** leads if only the desktop changed.
   If modules match but the device reports repeated MCU timeouts, `-110`
   or `hardware init failed`, save work and shut down with
   `doas lilac-ctl power poweroff`. Disconnect peripherals and AC, then
   cold-start the same OS. A rollback cannot force a [PCI power-on reset](https://docs.kernel.org/power/pci.html).
   If necessary, follow [ASUS's EC reset instructions](https://www.asus.com/support/faq/1050239/)
   with AC **connected** for that separate procedure.
2. **Early Wi-Fi probe without firmware** moves to first if a kernel or
   CPU microcode transaction ran the old sync hook. Look for early firmware
   errors (`-2`), the driver in line 4 and recovery on line 5. Even a
   same-kernel sync replaces the shared archive.
3. **ESP kernel and root modules differ.** Treat a missing release directory
   or incompatible module version as decisive. A storage driver from the
   initrd can still mount an older root. Use the boot menu's previous entry
   for one boot **only if its version matches that root's module tree**.
   Otherwise select a root with modules for the current kernel or use live
   media. Never symlink one kernel's modules into another release.
4. **Missing or incompatible firmware on disk.** If the same file still
   fails after reprobe, check the exact requested name under
   `/usr/lib/firmware`, including compressed files. Check the relevant
   package with `pacman -Qk linux-firmware-mediatek` or
   `pacman -Qk linux-firmware-intel`. Restore missing files from a matching
   cached package. [Arch's firmware metapackage](https://archlinux.org/packages/core/any/linux-firmware/)
   depends on both. The December 15 image contained both at `20261124-1`.
   Switching clones helps only if their firmware differs.
5. **Coldplug, rfkill or iwd.** If the module exists but no driver binds
   and no probe appears in the log, check udev and module blacklists. The
   [manifest](../image/hardware/mkosi.extra/etc/lilac/services.lisp)
   signals readiness even if trigger or settle fails. If a radio already
   exists, check this branch first. Clear a soft block with
   `doas rfkill unblock wifi`, a hard block with the hardware/airplane
   control. If only `iwctl` is empty, try `doas lilac-ctl service restart iwd`.
   Preserve saved networks. `/etc/iwd` and `/var/lib/iwd` follow the OS
   root. LILAC starts no [systemd-rfkill restore service](https://www.freedesktop.org/software/systemd/man/latest/systemd-rfkill.service.html).
   [iwd handles DHCP](../image/hardware/mkosi.extra/etc/iwd/main.conf)
   and dhcpcd excludes `wl*`. The `8e14cc4` PATH fix concerns DNS after association.

## What the kernel hook changes

Check shared `/var/log/pacman.log` for `90-lilac-kernel-sync.hook`.
The [05 hook](../scripts/lilac-pre-upgrade-snapshot) added in `f875ea0`
attempts a Btrfs snapshot before the transaction. The [90 hook](../image/hardware/mkosi.extra/etc/pacman.d/hooks/90-lilac-kernel-sync.hook)
writes to the ESP after kernel or microcode installs/upgrades. A firmware-only
update skips it. Only a kernel version change saves `lilac-previous.conf`.
[Both entries](BOOTLOADER_RFC.md#two-independent-rollback-mechanisms)
share microcode, the base initrd and the OS ledger.

The [hardware profile](../image/hardware/mkosi.conf) leaves Wi-Fi to udev.
The [sync helper](../scripts/lilac-sync-kernel) from `89074f2` instead
walked all of `drivers/net`. The early initrd matches present modules
against PCI aliases before it selects a root. [Firmware lookup](https://docs.kernel.org/driver-api/firmware/direct-fs-lookup.html)
can fail there. [MT7925 initialization](https://codebrowser.dev/linux/linux/drivers/net/wireless/mediatek/mt76/mt7925/init.c.html)
can then stop before radio registration. Loading an already resident
module again need not retry that probe.

Replaying the December 15 image's `7.3.8-arch1-1` tree produced 203
wireless modules and zero firmware files with the old helper. The fix
retained all 579 original image modules and included zero wireless modules.
The rebuilt archive booted in QEMU and iwd recognized a simulated radio.

Use the [offline repair kit](#offline-repair-kit) to try the fix. After
confirmation, use `--check` to inspect the new default. Line 4 above
still inspects the original versioned archive kept for fallback.
