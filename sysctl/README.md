# Kernel network tuning

```bash
./network-tuning.sh plan            # see exactly what would change
sudo ./network-tuning.sh apply      # apply (idempotent)
./network-tuning.sh status          # grade the live values; read-only, no root
sudo ./network-tuning.sh revert     # put every value back as it was before apply
```

Run them from the repository root by a relative path (`./sysctl/network-tuning.sh`)
or from this directory; see the top-level README for why not by an absolute path.
`apply.sh` is the old entry point and still works (`--dry-run` maps to `plan`).

`99-zz-hlnt-network.conf` is the whole sysctl configuration, and every line in it
carries its own rationale. Read it — it is the documentation.

Options: `--nic IFACE` (default: the interface carrying the default route),
`--no-qdisc` to leave the NIC's qdisc alone, `--env-file FILE` (`NIC=`).

## Four things worth knowing before you apply it

**The filename prefix is load-bearing.** `/etc/sysctl.d/*.conf` is applied in
lexical order and the last assignment to a key wins. A file that sorts after
yours silently reverts your tuning on the next `sysctl --system` or reboot, and
until then the live value looks correct. `99-zz-` sorts after essentially
everything; `verify.sh` re-checks that nothing sorts after it. Keep all the keys
in this one file — splitting "tuning" and "the big window" across two files is
what creates the trap. (The first version installed this file as
`99-zz-hl-node-network.conf`; `apply` migrates it and `revert` restores it.)

**BBR is a kernel module.** If `tcp_bbr` is not loaded, the
`tcp_congestion_control = bbr` line is silently ignored and you stay on cubic
with no error anywhere. `apply` loads it and persists it in
`/etc/modules-load.d/`. Always read the value back.

**`default_qdisc = fq` does not change the qdisc your NIC already has.** It only
applies to qdiscs created after the sysctl lands. On common cloud images an
earlier drop-in (`10-bufferbloat.conf`) sets fq_codel and the NIC is brought up
with it before any `99-` file is read, so the NIC stays on fq_codel (or
pfifo_fast) while `sysctl net.core.default_qdisc` reads fq. BBR relies on fq for
pacing. `apply` therefore puts fq on the NIC's **root** qdisc with
`tc qdisc replace` (live-safe: established connections survive it), installs
`hlnt-qdisc-fq@<nic>.service` to do the same at every boot, and `verify.sh`
grades the NIC itself. A multiqueue NIC gets an `mq` root with fq on every tx
queue; a single fq there would serialise all its queues.

**`somaxconn` raises a ceiling, not a listener's backlog.** A server that calls
`listen()` with a hardcoded 128 stays at 128 forever. Read the `Send-Q` column of
`ss -ltn` on the listening socket to see the real depth. `verify.sh` prints it
(`PORTS="4001 4002 3001"` by default; `GOSSIP_PORT` moves the first). The real
protection for a shallow accept queue is the connection ceiling in
[`../firewall/`](../firewall/).

## Applying it to an existing box

`apply` is safe to re-run. It does not restart anything, and the settings take
effect immediately on new connections. Existing connections keep the buffer sizes
they negotiated, so a long-lived peer connection will not benefit until it
reconnects — which is fine, and is not a reason to bounce the node.

## Undoing it

`revert` restores every file `apply` replaced, writes the sysctl values recorded
before `apply` back into the running kernel, removes the boot unit and hands the
NIC back to the kernel's default qdisc (which, with the restored
`default_qdisc`, is what the box booted with). `tcp_bbr` stays loaded; nothing
selects it once the value is restored. Backups are under
`/var/lib/hlnt/network-tuning/`.
