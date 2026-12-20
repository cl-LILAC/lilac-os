# LILAC console splash

Run this from the root of the LILAC OS checkout with SBCL on Linux.

```sh
make demo-splash
```

The demo replays service startup, then opens a simulated login. Press Enter to
skip the replay. Use a made-up username and test password. The password
“fail” shows a rejection. Any other test password shows the launch animation
and exits. The demo never contacts PAM, greetd, hostd or PID 1.

| Key | Action |
| --- | --- |
| F2 or Esc during startup | Toggle the live boot log. Return to the splash to continue. |
| Enter | Advance from username to password, then sign in |
| Tab, Shift+Tab, Up, Down | Move between fields |
| Left, Right | Change the session from any login field |
| Ctrl+U | Erase the focused field |
| F9, F10, F11 | Request reboot, poweroff or suspend. Enter confirms and Esc cancels. |
| Esc at login | Clear the form, cancel a PAM challenge or exit the demo |
| Ctrl+C | Leave the console program |

## Running the greeter

- **LILAC OS** stages the executable in desktop and hardware images. The
  unprivileged VT1 service runs `lilac-splash --vt1` while udev coldplugs
  devices. The screen samples service state and the recent log ring through
  the existing PID 1 client. Login waits for seatd and lilac-hostd. Hostd
  verifies credentials through PAM and manages the session. The console
  releases the terminal and waits for the seat to become free after logout.
  The old `lilac-ctl greeter --seat seat0 --vt 1 --loop` remains available.
- **Generix Desktop** leaves the command unset so hostd can resolve the
  authenticated user's World. Epoch shows the public desktop selection.
  OS shows the running Btrfs snapshot or root subvolume when discoverable.
  A dash means no reading is available. Selecting a named public desktop
  starts its installed executable for this session only. It leaves both
  generation ledgers unchanged. Hostd redirects compositor stdin to
  `/dev/null`. On hardware use Ctrl+Alt+F2 for the separate recovery TTY.
- **Additional login targets (`/etc/lilac/sessions.d/*.sexp`)** let an
  installed alternate environment (such as Cadrlet) appear alongside
  Generix Desktop in the session picker. Each pure-data file holds a
  single plist `(:name "Cadrlet" :command ("/usr/local/bin/cadrlet-session"))`,
  parsed with `*read-eval*` disabled and a strict readtable, and is listed
  only when the absolute executable path exists and is executable.
- **greetd** can launch `/usr/local/bin/lilac-splash --greeter` with
  `GREETD_SOCK` set. There is no implicit demo fallback. Set `LILAC_SESSION`
  to a desktop launcher executable if `/opt/generix/generix-desktop` is
  unsuitable. Glish or `/bin/sh -l` is the other session choice. The
  [greetd IPC](https://man.archlinux.org/man/greetd-ipc.7.en) client
  handles additional secret and visible prompts on the same socket.
- **Power requests** use the existing supervisor and hostd authorization
  checks. The stock unprivileged greeter cannot reboot, power off or suspend
  the machine. It reports a denial after confirmation. No new permission is
  granted by the image manifests.

The renderer supports truecolor, 256 colors and the Linux VT palette.
`--16` limits colors and `--ascii` restricts glyphs. Use at least 80×24
to see the complete layout. The clock, Wi-Fi link state and battery reading
refresh every five seconds. The login animation runs at five frames per second
when idle and sends only changed cells.

## Build and verification

```sh
make build-splash
build/lilac-splash --preview --16 --ascii
make preview-splash
make test-splash
```

Preview generation writes `build/boot-splash.svg`, `build/login.svg` and
`build/login-vt.svg` from the same cell grid as the terminal. The plates use
sample telemetry. `make test` also runs the splash checks, including a
mock Unix socket and a real pseudo-terminal. After building a desktop image,
`make smoke-qemu-desktop` exercises the full VT1 login and logout path.
