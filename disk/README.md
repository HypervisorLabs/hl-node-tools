# Disk retention

A Hyperliquid node with `--write-*` flags enabled writes continuously and deletes
nothing. On mainnet the raw book-diff stream alone is multiple GB per hour. The
disk fills in days, and a full disk stops the node — which, if the node is
behind, can cost a full state bootstrap to get back.

- `prune-node-data.sh` — the pruner. `plan` (the default) reports, `apply`
  deletes, `status` shows disk use, which directory each rule resolves to, and
  every large directory no rule covers. `revert` is refused: deleted files are
  gone. Run it as the node's user.
- `prune-timer.sh` — installs a systemd timer that runs the pruner every 10
  minutes as the node's user (`plan | apply | revert | status`).
- `retention.example.conf` — the rule file. Read its comments before picking
  numbers: measure your own throughput, and make sure retention outlives whatever
  consumes the files.

## Rules

```
<subdirectory>  <hours>     delete files older than <hours> (minimum 1)
<subdirectory>  keep=<N>    keep the newest N files by numeric name (minimum 2)
```

- A rule for `node_fills` also covers `node_fills_streaming` and
  `node_fills_by_block`, the names the node uses under other output flags.
- `keep=` is for snapshot directories named by block height. It sorts on the
  **file name**, never a path field: a field number is right at one install
  depth only, and at another it sorted on a constant and handed an arbitrary
  slice (including the newest snapshot) to `rm`.
- A rule that resolves into a directory the node runs live (its databases,
  checkpoints or state) is refused: age-based deletion there is data loss
  followed by a re-sync.
- Logs and small state directories (`node_logs`, `visor_child_stderr`, ...) are
  never touched.

## 🔴 Empty directories: removed only when old

An ungated empty-directory sweep **crashes the node**. The node creates the dated
directory for the coming hour eagerly and writes its first file lazily. We
measured a sweep deleting a just-created, still-empty hourly directory; the
node's create of its first file then failed because the parent was gone, the
node panicked, and its restart needed a bootstrap. So a directory is removed only
when it is empty **and** older than the rule's retention, and never younger than
1 hour (the widest create-to-first-write gap we saw was ~19 minutes). Deleting a
directory's files bumps its mtime, so a just-emptied directory survives to a
later run. That is correct, not a leak.

## Running it on a timer

```bash
sudo -u <node-user> ./disk/prune-node-data.sh plan --data-dir /home/<node-user>/hl/data --config my-rules.conf
sudo ./disk/prune-timer.sh plan  --user <node-user> --config my-rules.conf
sudo ./disk/prune-timer.sh apply --user <node-user> --config my-rules.conf
./disk/prune-timer.sh status
```

`apply` installs the pruner under `/usr/local/libexec/hlnt/`, the rules as
`/etc/hlnt/retention.conf` (first install only: after that the file is yours and
is never overwritten; edit it in place), `/etc/hlnt/prune.env`, and
`hlnt-prune.service` + `hlnt-prune.timer`. The service runs as the node's user,
can write only under the data directory, and yields CPU and I/O to the node.

Check the **service**, not the timer: a timer that fired says nothing about
whether the run did anything useful. `status` reads the service's last result;
the service's journal has the per-rule counts.

`revert` stops and removes the timer, the service and the installed files. The
rules file as it was at revert is kept in the backup directory.

## Before you arm it

Run `plan` first, on the real config, on the real box. Every code path except the
`rm` itself runs identically, so it is a faithful rehearsal. Read the file counts
and sizes it reports and make sure you recognise them.
