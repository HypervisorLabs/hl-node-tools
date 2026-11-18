# Host hygiene

```bash
./restart-hygiene.sh plan               # what apply would change
sudo ./restart-hygiene.sh apply
./restart-hygiene.sh status             # one TODO line per gap; exit 0 when clean
sudo ./restart-hygiene.sh revert        # unmask, re-enable what was enabled, restore files
```

`--unit NAME` (or `NODE_UNIT=` in `--env-file`) adds your node's unit to the
needrestart exemption as an exact match; the built-in patterns cover units named
`hl-*` and `hlsup*`. `apply-restart-hygiene.sh` is the old entry point and still
works (`--status` default, `--apply`).

Debian/Ubuntu. Stops the operating system from restarting your node behind your
back, and stops a brute-force flood from permanently locking you out of your own
box.

An unplanned node restart is not a blip: a node restarted while far enough behind
discards state and takes a full bootstrap — ~1 GB on the wire, 1,534 retries and
3h45m blind, in the event we measured. It was caused by a routine glibc upgrade
about 30 seconds after the daily apt timer fired. No amount of care inside the
node can see that coming, because apt owns that restart.

The script covers four things, each with its rationale inline:

1. A `needrestart` exemption, so a library upgrade does not auto-restart the
   node. (Merged as a single key — assigning the whole hash would discard the
   distro defaults and let `needrestart` bounce dbus, which is worse than doing
   nothing.)
2. **Masking** — not disabling — the apt timers. A postinst re-enables a disabled
   timer on the next upgrade and you will never notice; a mask is a symlink to
   `/dev/null` that `enable` cannot overwrite.
3. Zeroing the `APT::Periodic` keys, so even a manually started `apt-daily` is a
   no-op.
4. Clearing systemd's start rate limit on `sshd`, on `ssh.service` **and**
   `ssh.socket`: the socket has its own limiter (10 s / 5 starts by default)
   that a service drop-in does not cover. An openssh upgrade restarting into a
   live brute-force flood trips the limiter; systemd then removes the unit's
   `RuntimeDirectory`, every later `sshd -t` exits 255, and
   `RestartPreventExitStatus=255` latches the unit permanently failed. Cost us a
   box for 13 hours.

Every check reads the **resolved** state, never file presence: systemd's own
`LoadState` and `StartLimit*` properties, `apt-config dump` for the apt keys, and
a perl load of the needrestart fragment that proves it *merges* (a fragment that
assigns `override_rc` would discard the distro's own exemptions) and that your
unit actually matches a pattern set to 0. The recurring failure here is a file
that is present and inert.

Backups go to `/var/lib/hlnt/restart-hygiene/`, never into `apt.conf.d`: apt
reads every file there and warns about a stray `.bak` on every run. The first
version's file names (`90-hl-node.conf`, `99-hl-node-no-auto-updates`) are
migrated to `90-hlnt.conf` / `99-hlnt-no-auto-updates` by `apply` and restored
by `revert`.

## The trade-off, stated plainly

**You are now responsible for patching.** The exempted processes keep running
against upgraded-out library files until you deliberately restart them, and
automatic security updates are off. Audit what is owed a restart — restarting
nothing — with:

```bash
sudo needrestart -b -r l
```

and pick your own window. The point is that *you* choose the moment, not that
the box never gets patched.

The script restarts nothing, by design; it compares sshd's MainPID before and
after to prove it.
