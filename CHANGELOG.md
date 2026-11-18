# Changelog

## Unreleased

### One interface for every host script

Every host script now takes `plan | apply | revert | status`, with the same exit
codes, the same `--env-file` facts file and the same backup store
(`/var/lib/hlnt/<tool>/<stamp>/`). `plan` only reads; `apply` is idempotent and
backs up before it changes anything; `revert` undoes every apply newest first;
`status` grades the live state. Shared code is in `lib/hlnt.sh`. The old flags
and entry points (`sysctl/apply.sh`, `host/apply-restart-hygiene.sh`,
`--dry-run`, `--apply`, `--status`, `--remove`) keep working.

### sysctl

- New `sysctl/network-tuning.sh`. **Puts fq on the NIC's root qdisc**, now and at
  every boot (`hlnt-qdisc-fq@<nic>.service`). `default_qdisc = fq` alone leaves a
  NIC that was brought up with fq_codel or pfifo_fast unchanged, and BBR then has
  no pacing. Multiqueue NICs get `mq` with fq per tx queue.
- `verify.sh` grades the root qdisc. The old check passed on a box whose sysctl
  read fq while the NIC ran fq_codel.
- `revert`: restores the files, writes the recorded sysctl values back into the
  running kernel, removes the boot unit and returns the NIC to the kernel default.
- The drop-in is now `99-zz-hlnt-network.conf`; `apply` migrates
  `99-zz-hl-node-network.conf`.

### firewall

- `apply` purges every global (mask 0) connlimit rule on the port before it
  inserts its own, so a change of value no longer leaves the old, lower ceiling
  in force. Someone else's purged rule is restored by `revert`; per-source
  limits are reported and left alone.
- `status` grades the rule's **position** (must be rule 1), not its presence.
- `hlnt-gossip-ceiling.service` re-places the rule at position 1 at every boot,
  after netfilter-persistent, ufw, firewalld and docker. Without it the rule was
  gone after a reboot.
- `DOCKER-USER` chain support, matched on the conntrack original destination
  port. `--chains`, `--port`, `--ceiling`. Refuses port 4002 and ceilings below 4.
- The rule comment is now `hlnt-gossip-ceiling`; rules with the old comment are
  recognised and replaced.

### host

- New `host/restart-hygiene.sh`. Clears the start rate limit on `ssh.socket` as
  well as the service: the socket has its own limiter.
- Grades the **resolved** state: systemd `LoadState` and `StartLimit*`,
  `apt-config dump`, and a perl load of the needrestart fragment proving it
  merges and covers the node's unit.
- `--unit` / `NODE_UNIT` adds the node's unit to the needrestart exemption as an
  exact match, instead of relying on the `^hl-` pattern alone.
- `revert` unmasks the units it masked, re-enables those that were enabled, and
  restores the files. Backups never land inside `apt.conf.d`.
- Installed names are now `90-hlnt.conf` and `99-hlnt-no-auto-updates`; `apply`
  migrates the old names.

### disk

- `prune-node-data.sh`: `keep=<N>` rules for snapshot directories (newest by
  numeric file name); a rule also covers the `_streaming` and `_by_block`
  variants; **age-gated** empty-directory cleanup (empty and older than the
  rule, never younger than 1 hour: an ungated sweep crashed a node); refuses
  rules into live database, checkpoint and state directories; reports large
  directories no rule covers; `status` verb. More streams in
  `retention.example.conf`.
- New `disk/prune-timer.sh`: installs `hlnt-prune.service` + `.timer`, running
  the pruner as the node's user with writes confined to the data directory.

### systemd

- New `systemd/install-supervisor-unit.sh`: renders and installs the unit with a
  backup and an undo; never starts it; refuses to replace a unit it did not
  write, to install while a supervisor runs under another unit, and to revert a
  running unit. Defaults to `hlsup.service` and journal tag `hlsup`.
- The example is now `supervisor.service.example`, with `@VISOR_PATH@`,
  `@EXEC_ARGS@`, `@SYSLOG_ID@` and `@NODE_GROUP@` placeholders.
- **`ReadWritePaths` is the whole home**, not `<home>/hl`: under
  `ProtectSystem=strict` the supervisor could not replace the node binary.

### The argv trap, everywhere

- Every host script refuses to run from a path containing the node's or the
  supervisor's program name (this repository's own name contains one), as the
  upgrade kit already did. Run them by a relative path, or clone under a neutral
  directory name.
- Scripts pass relative paths to the commands they start, and everything they
  install (files, units, the libexec copies that boot units and timers run) has
  a neutral `hlnt` name, so no process they start carries a program name.
- The test that the program names never appear literally in code now covers the
  host scripts too.

### Tests

- `tests/run.sh`: shellcheck, then `tests/test_host_scripts.sh` (every verb of
  every host script against a fake root with fake `systemctl`, `iptables`,
  `sysctl` and `tc`; proves `plan` writes nothing and `revert` restores the box
  exactly), then the upgrade kit's Python tests.
