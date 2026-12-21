;; Read-only capture, Classic Reform 2 i.MX8MQ, 7.3.8-mnt-reform-arm64.
;; /sys/class/power_supply was EMPTY. spi1.0 had no driver symlink.
;; No battery reading can be obtained until reform2_lpc binds.
(("sys/bus/spi/devices/spi1.0/modalias" "spi:lpc11u24")
 ("sys/bus/spi/devices/spi1.0/of_node/compatible" "mntre,lpc11u24")
 ("sys/class/input/event0/device/capabilities/sw" "0")
 ("sys/class/input/event0/device/capabilities/key" "1000000000007 ff9f207ac14057ff febeffdfffefffff fffffffffffffffe")
 ("sys/class/input/event1/device/capabilities/sw" "0")
 ("sys/class/input/event1/device/capabilities/key" "300000000 3800000000 e000000000000 0")
 ("sys/class/input/event2/device/capabilities/sw" "0")
 ("sys/class/input/event2/device/capabilities/key" "1f0000 0 0 0 0")
 ("sys/power/state" "freeze mem disk")
 ("sys/power/mem_sleep" "s2idle [deep]")
 ("sys/power/disk" "[shutdown] reboot suspend test_resume")
 ("sys/power/resume" "0:0")
 ("sys/power/resume_offset" "0")
 ("proc/swaps" "/dev/zram0 partition 1048572 0 100"))
