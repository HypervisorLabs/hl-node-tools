# Firewall

```bash
sudo ./gossip-connection-ceiling.sh plan
sudo ./gossip-connection-ceiling.sh apply     # rule at position 1 + boot unit
sudo ./gossip-connection-ceiling.sh status    # position, counters, real queue depth
sudo ./gossip-connection-ceiling.sh revert
```

Options: `--port` (`GOSSIP_PORT`, 4001), `--ceiling` (`GOSSIP_CONN_CEILING`, 24),
`--chains "INPUT FORWARD DOCKER-USER"` (`CEILING_CHAINS`, default `INPUT`),
`--no-boot-unit`, `--env-file FILE`. The old `--dry-run`, `--apply`, `--status`,
`--remove` and `--forward` flags still work.

| where the node runs | chain |
|---|---|
| on the host network | `INPUT` |
| in a network namespace, traffic DNAT'd in from the host | `FORWARD` (host-side inbound never reaches the host's `INPUT`) |
| in a Docker container with a published port | `DOCKER-USER`, matched on the **original** destination port (conntrack), so `-p 4001:<other>` still matches |

A **global concurrent-connection ceiling** on TCP/4001, the node's gossip port.
`ceiling.nft` is the same rule for nftables. The full reasoning is in the header
of `gossip-connection-ceiling.sh`; the three things to take away:

1. **A rate limit does not protect an accept queue.** The queue is small (128 in
   at least one common implementation) and `somaxconn` does not raise it. A
   per-source rate limit bounds arrivals and bounds *nothing* about how many
   connections are simultaneously outstanding — ~3,700 connections admitted over
   time, all within the rate limit, pinned a 128-slot queue on a box that was
   bootstrapping and therefore not calling `accept()`.
2. **Reject with a TCP reset, never DROP.** A shed peer must fail fast rather
   than sit on your port until its admission deadline expires.
3. **Never blanket-block the port, and never touch TCP/4002.** Your upstreams
   probe your gossip port before they will keep serving *you*; blackholing it
   costs you your feeds, not your load. And a peer you have never met dials 4002
   to admit you, inside a hard deadline — any rule there breaks admission for
   every new peer while existing peers keep working, which is close to
   undetectable.

## Position matters, and it will be undone

The rule must be **first** in the chain. Anything above it that accepts traffic
to the port — an allowlist jump, a blanket trusted-subnet accept — means the
ceiling is evaluated for nobody who can actually reach you. It still shows up in
`iptables -S` and passes any existence check while protecting nothing. We shipped
exactly that: another firewall script re-inserted its own jump at position 1 on
every start and quietly demoted the ceiling below it.

Anything that rebuilds your chains (a firewall unit, `ufw reload`, fail2ban,
docker) will demote it again. So:

- `status` grades the rule's **position** (rule 1), not its presence, and fails
  when anything sits above it;
- `apply` installs `hlnt-gossip-ceiling.service`, which re-places the rule at
  position 1 at every boot, ordered after netfilter-persistent, ufw, firewalld
  and docker; without it the rule is simply gone after a reboot;
- `apply` purges **every** global (mask 0) connlimit rule on the port before it
  inserts its own. An exact-match delete would leave a ceiling from an older
  value in the chain, where the first, lower one wins and a change of value
  silently does nothing. Someone else's purged rule is recorded and `revert`
  puts it back; a per-source connlimit is reported and left alone.

After `ufw reload` or a docker restart, run `status`; if it fails, `apply`
again (or restart the boot unit). Confirm the counters actually climb.

Purge-then-insert leaves a sub-millisecond window with no ceiling. That is the
safe direction: an absent ceiling fails open, admitting peers.
