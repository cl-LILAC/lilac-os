# lilac-hostd Consolidated Host Daemon Protocol (v0)

`lilac-hostd` is an ordinary supervised `lilac-os` daemon running **above** PID 1 (`lilac-init`). Instead of giving PID 1 or unprivileged desktop sessions direct root capabilities for hardware/subsystem plumbing, `lilac-hostd` consolidates privileged host operations behind pluggable domain providers (`linux-network-provider` and `btrfs-snapshot-provider` by default, extensible to audio, Bluetooth, and input without changing the wire transport).

- **Default socket:** `/run/lilac/hostd.sock` (mode `0666` so unprivileged desktop users and `lilac-ctl` can reach the daemon)
- **Readiness:** Writes `ready\n` to `$LILAC_NOTIFY_FD` (`s6`-style via `lilac-spawn --notify-fifo`) after binding `/run/lilac/hostd.sock` and running `provider-start` on registered providers.
- **Safety invariants:**
  - Newline-delimited pure-data s-expressions (`*read-eval*` strictly `NIL`).
  - Both server and client reject reader macros (`#`, `#1=` cyclic/shared data, `#.`, `#S`, `#()`, `'`, `` ` ``, `,`, `;`), package-qualified symbols (`pkg:sym`), nesting deeper than 64, tokens longer than 1024 characters, and trailing data.
  - 64 KiB maximum request line length; 64 maximum concurrent clients; 1 MiB default client response cap.
  - Strict interface name validation (`1..15` ASCII `[A-Za-z0-9._:-]`, no `..`, no `/`, no whitespace, no leading `-`), strict IPv4/IPv6/CIDR/domain validation, and strict OS snapshot ID validation (`1..64` ASCII `[A-Za-z0-9._-]`, not `.`, no `..`, no `/`) before any syscall or subprocess.
  - Zero shell execution (`/bin/sh` is never invoked; `ip`, `dhcpcd`/`dhclient`/`udhcpc`, `mount`/`umount`, and `btrfs` are executed directly with argument vectors).

## Framing & Envelopes

Request (one UTF-8 line terminated by `\n`):

```lisp
(:id 1 :op :net-links :args nil)
```

Success reply:

```lisp
(:id 1 :ok t :result (...))
```

Error reply:

```lisp
(:id 1 :ok nil :error (:type :invalid-args :message "..."))
```

Standard error `:type` keywords: `:invalid-args`, `:provider-not-found`, `:unknown-op`, `:malformed-request`, `:parse-error`, `:line-too-long`, `:too-many-clients`, `:operation-failed`.

## Canonical Domain Shapes

### Host Provider (`os-host-provider-info`)

```lisp
(:name :linux-network
 :domain :network
 :capabilities (:network-links :network-routes :network-dns :network-control :network-dhcp)
 :healthy-p t
 :details (:sys-net-dir "/sys/class/net" :sys-net-present-p t :ip-binary "/usr/bin/ip" ...))
```

### Network Link (`os-network-link`)

```lisp
(:name "eth0"
 :operstate :up
 :mac "52:54:00:12:34:56"
 :mtu 1500
 :ipv4-addresses ("10.0.2.15/24")
 :ipv6-addresses ("fe80::5054:ff:fe12:3456/64")
 :flags (:up :broadcast :running :multicast))
```

### Network Route (`os-network-route`)

```lisp
(:destination "default"
 :gateway "10.0.2.2"
 :device "eth0"
 :protocol "dhcp"
 :metric 100
 :scope nil)
```

### DNS Configuration (`os-dns-config`)

```lisp
(:nameservers ("1.1.1.1" "8.8.8.8")
 :search-domains ("lilac.lan")
 :source "/etc/resolv.conf")
```

### DHCP Result

```lisp
(:interface "eth0"
 :ok t
 :client "dhcpcd"
 :ipv4-addresses ("10.0.2.15/24")
 :nameservers ("10.0.2.3"))
```

### OS Snapshot (`os-snapshot`)

```lisp
(:id "os-002"
 :subvol "@snapshots/os-002"
 :status :trial
 :active-p t
 :known-good-p nil
 :trial-p t
 :unhealthy-p nil
 :pinned-p nil
 :description "Kernel upgrade candidate"
 :created-at 3985000000
 :metadata nil)
```

`status` is `:trial`, `:unhealthy`, `:known-good`, or `:available` (in that order of precedence) and must agree with the boolean flags.

### OS Rollback Result

```lisp
(:slot :os
 :from "os-002"
 :to "os-001"
 :rolled-back t)
```

## Wire Operations

| Op | Args | Result |
| :--- | :--- | :--- |
| `:ping` | `nil` | `(:pong t :protocol-version 0 :pid N :uptime-seconds S :providers (:linux-network ...))` |
| `:list-providers` | `nil` | List of host provider plists with live health status. |
| `:net-links` | `nil` | List of network link plists sorted by interface name. |
| `:net-routes` | `nil` | List of network route plists from the kernel routing table. |
| `:net-dns` | `nil` | Active DNS configuration plist. |
| `:net-up` | `(:name "eth0")` | Updated network link plist after bringing interface up. |
| `:net-down` | `(:name "eth0")` | Updated network link plist after bringing interface down. |
| `:net-dhcp` | `(:name "eth0")` | DHCP result plist after bringing link up and acquiring a lease. |
| `:net-set-dns` | `(:nameservers ("1.1.1.1") :search-domains ("lan"))` | Updated DNS configuration plist after atomic `resolv.conf` replacement. |
| `:net-status` | `nil` | Combined snapshot `(:links (...) :routes (...) :dns (...))`. |
| `:os-list` | `nil` | List of `os-snapshot` plists sorted by creation time and ID. |
| `:os-create` | `(:id "os-002" :description "..." :source-subvol nil :pinned nil)` | Newly created writable btrfs `os-snapshot` plist (`@snapshots/<id>`). |
| `:os-delete` | `(:id "os-002")` | `(:deleted t :id "os-002")` after deleting subvolume & descriptor (refuses active, known-good, trial, pinned, or `@root`). |
| `:os-activate` | `(:id "os-002" :trial t :max-trial-boots 2)` | Updated `os-snapshot` plist after staging next-boot activation in `state.sexp`. |
| `:os-confirm` | `nil` | Updated `os-snapshot` plist after promoting the active OS snapshot to `:known-good`. |
| `:os-rollback` | `(:id nil)` | `(:slot :os :from "..." :to "..." :rolled-back t)` staging rollback to known-good (or explicit `:id`). |
| `:os-prune` | `(:keep 5)` | List of deleted snapshot ID strings (always keeps active, known-good, trial, pinned, `@root`, plus newest `keep` remaining). |
| `:shutdown` | `nil` | `(:accepted t :action :shutdown)` |

## CLI Usage

```sh
lilac-hostd --serve [--socket /run/lilac/hostd.sock] [--no-auto-dhcp] [--resolv-conf /etc/resolv.conf] [--network-config /etc/lilac/network.sexp] [--os-generations-dir /var/lib/lilac/os-generations]
lilac-hostd --ctl /run/lilac/hostd.sock ping
lilac-hostd --ctl /run/lilac/hostd.sock links
lilac-hostd --ctl /run/lilac/hostd.sock snapshots
lilac-hostd --ctl /run/lilac/hostd.sock '(:op :net-up :args (:name "eth0"))'
lilac-hostd --ctl /run/lilac/hostd.sock '(:op :os-create :args (:id "os-002" :description "Pre-upgrade"))'
```
