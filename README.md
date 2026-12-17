<p align="center">
  <img src=".github/assets/hl-node-tools-readme-banner-1600x440.png" width="100%" alt="hl-node-tools: tune the host your node runs on. Plan, apply, revert.">
</p>

<p align="center">
  <a href="LICENSE"><img src=".github/assets/badge-oss-mit.svg" height="26" alt="License: MIT, open source"></a>
  <a href="#one-interface-plan-apply-revert-status"><img src=".github/assets/badge-node-verbs.svg" height="26" alt="Interface: plan, apply, revert, status"></a>
</p>

# hl-node-tools

Host tuning and operations scripts for running a **Hyperliquid node** (`hl-visor`
/ `hl-node`) on your own box.

Nothing here talks to the node's RPC, parses its data, or needs any software
beyond a shell and Python 3. It is the layer *underneath* the node: kernel
network settings, systemd unit shape, a connection ceiling in front of the gossip
port, disk retention, and the handful of operating-system behaviours that will
restart your node at the worst possible moment if you let them.

Every value in here traces to something we measured on production nodes
(bare-metal servers with high-clock desktop-class CPUs), and every setting carries a per-line
comment explaining what it does and why. Where we got something wrong first,
that is written down too — the wrong turns are usually more useful than the
final number.

> Not affiliated with Hyperliquid. No warranty. Read a script before you run it;
> several of them are one flag away from deleting files or changing your
> firewall.

## Tools

Every host script takes the same four verbs, described [below](#one-interface-plan-apply-revert-status):
`plan`, `apply`, `revert`, `status`.

| Path | What it is | Run it when |
|---|---|---|
| [`sysctl/network-tuning.sh`](sysctl/) | Kernel network tuning: BBR + fq, 32 MiB socket-buffer ceilings, fast keepalive, deeper backlogs (every line commented in `99-zz-hlnt-network.conf`), **and fq on the NIC's root qdisc**, now and at every boot. Loads and persists the BBR module, warns about any drop-in that would override it. | On every node box, before it starts pulling blocks. |
| [`sysctl/verify.sh`](sysctl/verify.sh) | Reads the **live** values back and grades them, including the NIC's root qdisc. Read-only, no root. | In monitoring, after a reboot, or any time you want evidence rather than intent. |
| [`systemd/install-supervisor-unit.sh`](systemd/) | Renders and installs a commented unit for the node supervisor (`supervisor.service.example`): restart policy, `LimitNOFILE`, the per-UID `LimitNPROC` trap, OOM protection, sandboxing that still lets the supervisor upgrade the node. Never starts it; refuses if a supervisor already runs elsewhere. | Standing up a node as a service. |
| [`systemd/10-local-overrides.conf.example`](systemd/) | Drop-in template, including the "list directives append, they do not replace" trap. | Per-box overrides you do not want a unit update to eat. |
| [`systemd/safe-log-tail.py`](systemd/safe-log-tail.py) | Tails a unit's journal **without the unit name in argv** — see the self-scan trap below. | If you cannot set a neutral `SyslogIdentifier=`. |
| [`firewall/gossip-connection-ceiling.sh`](firewall/) | Global concurrent-connection ceiling on TCP/4001 (iptables), graded by **position**, re-placed at boot; `INPUT`, `FORWARD` (namespaces) or `DOCKER-USER` (containers). | On any node that is reachable from the open internet. |
| [`firewall/ceiling.nft`](firewall/ceiling.nft) | Same rule in nftables. | If you run nftables. |
| [`disk/prune-node-data.sh`](disk/) | Retention pruner for the node's `--write-*` output: age rules, keep-newest-N for snapshots, age-gated empty-directory cleanup, a report of big directories no rule covers. **Plan by default.** | On any node with write flags enabled. Which is most of them. |
| [`disk/prune-timer.sh`](disk/) | Runs the pruner every 10 minutes as the node's user, from a systemd timer. | Once the pruner's plan reads right on your box. |
| [`upgrade/preflight.sh`](upgrade/) | Grades a node box PASS/WARN/FAIL for surviving the next hardfork: supervisor present and current, release current (gpg + metadata hash verified), lag, freeze status, disk, restart hygiene. Read-only, `--json`. | Before every network upgrade, and in monitoring. |
| [`upgrade/fork-watch.sh`](upgrade/) | Every 30 s, classifies the node against a fork from its own files (`FORK_PENDING`, `BEHIND_AT_FREEZE`, `FROZEN_OLD_VERSION`, `RESTART_LOOP`, `RECOVERED`...). node_exporter metrics, webhook, opt-in auto-recover. | Always, from the timer in `upgrade/systemd/`. |
| [`upgrade/recover.sh`](upgrade/) | Installs the current signed release (and supervisor) into the supervisor's layout and restarts the unit once; guides a state reset. **Dry run by default.** | When a node missed a fork or is stuck at the freeze height. |
| [`host/restart-hygiene.sh`](host/) | Stops apt/needrestart from restarting your node, and stops a brute-force flood from permanently latching sshd (service **and** socket). Debian/Ubuntu. | Once, on a new box. |

## Quick start on a fresh node box

Clone it under a directory name **without** `hl-node` or `hl-visor` in it, and
run everything by a relative path from inside it. The scripts refuse to run
from a path that contains either name; [the trap below](#-the-trap-that-will-bite-you-first)
explains why.

```bash
git clone <this repo> /opt/hlnt && cd /opt/hlnt

./sysctl/network-tuning.sh plan          # read it
sudo ./sysctl/network-tuning.sh apply
./sysctl/network-tuning.sh status

./host/restart-hygiene.sh plan
sudo ./host/restart-hygiene.sh apply

sudo ./firewall/gossip-connection-ceiling.sh plan
sudo ./firewall/gossip-connection-ceiling.sh apply

sudo -u <node-user> ./disk/prune-node-data.sh plan
sudo ./disk/prune-timer.sh apply --user <node-user>
```

## One interface: plan, apply, revert, status

| verb | does | root |
|---|---|---|
| `plan` | Prints exactly what `apply` would change. Reads only: the tests run it on a read-only root and fail on any write. | usually no |
| `apply` | Makes the change. Idempotent: a box already in the wanted state is left alone and no backup is taken. Every file it replaces or removes is backed up first. | yes |
| `revert` | Undoes every `apply` not yet reverted, newest first, from those backups: files, sysctl values, timer states, firewall rules. A box never applied is a no-op. | yes |
| `status` | Reads the **live** state back and grades it. Exit 0 = in the wanted state, 1 = not. | depends |

- Exit codes: 0 ok, 1 not in the wanted state, 2 usage, 3 refused for safety
  (the message says what to do), 64 refused by the argv guard.
- Input: flags, or `--env-file FILE` with `KEY=VALUE` lines (`NODE_UNIT`,
  `NODE_USER`, `NODE_HOME`, `VISOR_PATH`, `DATA_DIR`, `GOSSIP_PORT`,
  `GOSSIP_CONN_CEILING`, `CEILING_CHAINS`, `NIC`, `RETENTION_CONFIG`,
  `STATE_DIR`, `EXEC_ARGS`, `SYSLOG_ID`). The file is parsed, never sourced.
  One facts file can serve every script.
- Backups: `/var/lib/hlnt/<tool>/<UTC stamp>/` (or `STATE_DIR`), never next to
  the file backed up.
- Installed names carry no program name: `/etc/hlnt/`,
  `/usr/local/libexec/hlnt/`, units `hlnt-*`. Files the first version installed
  under other names are migrated by `apply` and restored by `revert`.
- Nothing restarts the node. A step that would need a restart says so and stops.
- The older flags (`--dry-run`, `--apply`, `--status`, `--remove`) and entry
  points (`sysctl/apply.sh`, `host/apply-restart-hygiene.sh`) still work.

Tests: `bash tests/run.sh` (shellcheck, then every verb of every host script
against a fake root with fake `systemctl`/`iptables`/`sysctl`/`tc`, then the
upgrade kit's tests). No root needed and nothing on the machine is changed.

## What these numbers are based on

All figures below were measured on production Hyperliquid nodes — bare-metal
servers with high-clock desktop-class CPUs, plus some rented virtual machines.
They are reported here in generic terms. Your
rates will differ; the *shape* of each result is what transfers.

**The TCP send window is the single highest-leverage setting.** Sending a 5.2 GB
bulk transfer to a peer roughly 250 ms away failed at 12–14 MB/s on every
attempt, because the **sending** box's `tcp_wmem` maximum was 4 MB. Raising the
send window to 32 MiB made the same transfer complete in 93 s at a ~65 MB/s peak.
Nothing else changed. Throughput on one TCP connection is bounded by
`window / RTT`; 4 MiB over 250 ms is about 16 MB/s no matter how much bandwidth
you have paid for. A second operator hit and fixed the same thing independently
on the receiving end. **The effective window is the minimum of the two ends**, so
tuning one side can fix nothing.

**We initially "ruled out buffers" by checking the receiver only.** The sender's
4 MB send window went unexamined for weeks while we looked elsewhere. Check both
directions on both ends.

**BBR is for stability, not for distance.** A ~245 ms bulk path with BBR and
16 MiB buffers on *both* ends moved 400 MB in 55.3 s — 7 MB/s, statistically
identical to the same path untuned. Bandwidth-delay-product and loss set that
number; congestion control does not. If a bulk copy over a long path is slow,
the fix is a closer source. BBR still earns its place: it holds connections
together under loss far better than cubic, which is what you want from a gossip
peer 200 ms away.

**A rate limit does not protect an accept queue.** The gossip listener's accept
queue is small and fixed — 128 in at least one common implementation, and
`net.core.somaxconn` does **not** raise it (we confirmed somaxconn at 4096 while
`ss -ltn` still showed Send-Q 128). Roughly 3,700 connections admitted over time,
each perfectly within a per-source rate limit, pinned that queue at 129/128 on a
box that was bootstrapping and therefore not calling `accept()` at all. The queue
is a *concurrency* resource and needs a *concurrency* rule. See `firewall/`.

**Never blanket-block the gossip port.** Your upstream peers probe your port
before they will keep serving you. A blanket DROP does not restrict who may
consume from you, it restricts who is willing to keep feeding you — and it
reproduces the exact wedge you were trying to repair.

**`default_qdisc = fq` does not put fq on your NIC.** It applies only to qdiscs
created after the sysctl lands. On common cloud images an earlier drop-in sets
fq_codel and the NIC is brought up with it first, so `sysctl` reads fq while the
NIC runs fq_codel. We measured that on a production box with BBR in use: the
connection to a peer ~240 ms away on a lossy path burst-lost and was dropped
about 25 times in 15 minutes. BBR needs fq for pacing. `network-tuning.sh` puts fq on the root qdisc
and `verify.sh` grades the NIC, not the sysctl.

**Sysctl drop-in order is a real bug, not a style point.** `/etc/sysctl.d/*.conf`
is applied in lexical order and the last write wins. We carried a 32 MiB window
in a `90-` file that was silently reverted to 16 MiB by a `99-` file on every
`sysctl --system`; the live value read 32 MiB only because someone had applied it
by hand afterwards. That box was one reboot from being quietly wrong for months.
Hence the `99-zz-` filename here, and hence `verify.sh` checking for anything
that sorts after it.

**An unplanned restart is expensive.** A node restarted while far enough behind
discards state and takes a full bootstrap: ~1 GB on the wire, 1,534 retries, and
3h45m blind in the case we measured. It was caused by a routine glibc upgrade,
30 seconds after the daily apt timer fired. See `host/`.

**Disk fills faster than you estimate.** One output stream sized from a
17–26 GB/h estimate measured 30–41 GB/h at a market open; five hours of it
reached 130 GB and took the root filesystem to 82%. Measure, do not estimate.

## 🔴 The trap that will bite you first

**The node scans `/proc` at startup and panics if any other running process has
its program name in argv.** It is looking for a stale copy of itself. That means

```bash
journalctl -u hl-visor -f      # ← this is such a process
pgrep -af hl-visor             # ← and this
systemctl restart hl-visor     # ← and this
```

A terminal left following the logs will make the node panic and restart-loop the
next time it starts, and the logs you are watching will tell you nothing useful
about why. We burned six spurious crash-loops learning it.

The cheapest fix is one line in the unit:

```ini
SyslogIdentifier=hlsup
```

then tail by identifier — `journalctl -t hlsup -f` — whose argv contains no
forbidden literal. `systemd/safe-log-tail.py` is the alternative if you cannot
change the unit. Details in [`systemd/README.md`](systemd/).

## Once the host is tuned: finding peers

These tools make the box ready to peer. Choosing who to peer with is the next
step, and the same team publishes three things for it:

- **The network map:** [hypervisor.gg/network](https://hypervisor.gg/network)
  draws the public gossip network live, as a globe or as a tier view (distance
  from the sentries). How to read it:
  [docs/network-map](https://hypervisor.gg/docs/network-map).
- **The Peer API and its clients:**
  [HypervisorLabs/hl-peers](https://github.com/HypervisorLabs/hl-peers) queries
  that same graph (tier-1 peers, peers in a country that serve the mempool,
  peers that are not full) in Elixir, TypeScript, Rust or Python, and writes a
  validated `override_gossip_config.json` for your node. Anonymous use works
  without a key. Docs: [docs/peer-api](https://hypervisor.gg/docs/peer-api/overview).
- **Relay peering, our paid service:** if you would rather not depend on
  whoever happens to have a free slot, connect your node to our relays instead:
  [hypervisor.gg/peering](https://hypervisor.gg/peering).

Run the tuning above before you peer with anyone, us included: the send-window
result applies to every peer, not just ours.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Short version: a number without a
measurement behind it does not go in.

## License

MIT — see [LICENSE](LICENSE).
