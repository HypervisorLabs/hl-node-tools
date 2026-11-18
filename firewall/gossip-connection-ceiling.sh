#!/usr/bin/env bash
#
# gossip-connection-ceiling.sh: a GLOBAL concurrent-connection ceiling in front
# of the node's gossip listener (TCP/4001), kept at position 1 and re-placed at
# every boot.
#
#   ./firewall/gossip-connection-ceiling.sh plan          show what apply would do
#   sudo ./firewall/gossip-connection-ceiling.sh apply    install + boot unit
#   sudo ./firewall/gossip-connection-ceiling.sh revert   take it back out
#   sudo ./firewall/gossip-connection-ceiling.sh status   rules, position, counters
#
# Options (or the same keys in --env-file FILE):
#   --port N          gossip port (GOSSIP_PORT, default 4001)
#   --ceiling N       concurrent inbound connections allowed (GOSSIP_CONN_CEILING,
#                     default 24; see "how to choose it" below)
#   --chains "LIST"   chains to guard (CEILING_CHAINS, default INPUT):
#                       INPUT        node on the host network
#                       FORWARD      node in a network namespace, DNAT'd in
#                       DOCKER-USER  node in a Docker container with a published
#                                    port (matched on the ORIGINAL destination
#                                    port, so a remapped port still matches)
#   --forward         shorthand for --chains "INPUT FORWARD" (older flag)
#   --no-boot-unit    do not install hlnt-gossip-ceiling.service
#
# The older flags still work: --dry-run (plan), --apply, --status, --remove.
# Every verb needs root except plan, which still reads iptables and so usually
# needs it too. iptables only; ceiling.nft is the nftables form.
#
# WHAT CHANGED FROM THE FIRST VERSION, AND WHY
# --------------------------------------------
# * apply PURGES every global (mask 0) connlimit rule on the port, not only an
#   exact copy of the current one. An exact-match delete left a ceiling from an
#   older value sitting in the chain, where the first (lower) ceiling wins and a
#   change of value silently does nothing.
# * status grades the rule's POSITION, not its presence. A ceiling below an
#   accept rule for the port is evaluated for nobody who can reach the node,
#   and passes every existence check. We shipped exactly that: a firewall
#   script re-inserted its own allowlist jump at position 1 on every start and
#   demoted the ceiling below it.
# * apply installs a boot unit that re-places the rule at position 1 after the
#   other firewall tools (netfilter-persistent, ufw, firewalld, docker) have
#   built their chains. Without it the ceiling is gone after a reboot.
# * Purge-then-insert leaves a sub-millisecond window with no ceiling. That is
#   the safe direction: an absent ceiling fails OPEN (peers are admitted). Never
#   invert it into insert-then-purge.
#
# THE PROBLEM THIS SOLVES
# -----------------------
# The gossip listener's accept queue is finite and, in at least one widely used
# implementation, it is 128 — a Rust `TcpListener::bind()` takes no backlog
# argument and uses the standard library default. Raising net.core.somaxconn does
# NOT raise it: we confirmed somaxconn at 4096 while `ss -ltn` still reported
# Send-Q 128 on the listener. While the node is bootstrapping it is not calling
# accept() at all, so that queue fills and every further inbound connection —
# including from the peers you actually want — is dropped by the kernel.
#
# We measured ~3,700 connections admitted over time pinning a 128-deep queue at
# 129/128 on a box that was trying to bootstrap. The node could not be reached by
# anyone, and nothing in its logs said so.
#
# 🔴 A RATE LIMIT CANNOT FIX THIS. A per-source rate limit (hashlimit, recent,
# nft limit) bounds the ARRIVAL RATE and bounds nothing at all about how many
# connections are simultaneously outstanding. A box admitting 6 new connections
# per hour per source still ends up with thousands of live sockets. The accept
# queue is a CONCURRENCY resource and has to be guarded by a CONCURRENCY rule.
# That is what `connlimit` is.
#
# WHY --connlimit-mask 0
# ----------------------
# connlimit normally counts connections per source address (mask 32). `--mask 0`
# collapses every source into one bucket, i.e. ONE GLOBAL CEILING. That is the
# point: we are protecting a queue with a fixed number of slots, not being fair
# between peers. A per-source limit of N with 200 sources still overruns a
# 128-slot queue.
#
# WHY REJECT --reject-with tcp-reset AND NEVER DROP
# -------------------------------------------------
# A shed peer must fail FAST. Peers admit each other inside a short handshake
# deadline (a few seconds). A silent DROP makes the peer sit there until that
# deadline expires; a TCP reset makes it give up immediately and try elsewhere.
#
# 🔴🔴 NEVER INSTALL A BLANKET REJECT/DROP ON 4001 — not even "just while I
# restart". Your upstream peers probe YOUR 4001 before they will keep serving
# YOU. Blackholing the port does not restrict who may consume from you; it
# restricts who is willing to keep feeding you, and the peers that survive are
# the ones you least need. We reproduced the exact wedge we were trying to repair
# this way. If you must scaffold a rule to prove a hook point is on-path, install
# it, watch the counters climb, swap it for this ceiling, and only THEN restart.
#
# 🔴 LEAVE TCP/4002 COMPLETELY ALONE. A peer you have never met dials your 4002
# as part of admitting you, inside a hard deadline that starts at TCP accept.
# Any rule there — even a rate limit — silently breaks admission for every NEW
# peer while every existing peer keeps working, which is the hardest class of
# fault to notice.
#
# NAMESPACES: if your node runs inside a network namespace with its traffic
# DNAT'd in from the host, host-side inbound traverses FORWARD and never the
# host's INPUT. Use --forward in that case (it installs into both chains). A
# namespace has its OWN netfilter tables, so a rule inside the namespace's INPUT
# does cover the node — before declaring a guard missing, check which namespace's
# table you are reading.

set -euo pipefail
# Relative on purpose: child commands then carry the path the operator typed,
# never an absolute path that may contain the node's program name (this
# repository's own name does). See lib/hlnt.sh, argv_guard.
HERE="$(dirname "${BASH_SOURCE[0]}")"
# shellcheck source=lib/hlnt.sh
. "$HERE/../lib/hlnt.sh"

TOOL=gossip-ceiling
COMMENT="hlnt-gossip-ceiling"
LEGACY_COMMENT="${HLNT_NODE_NAME} gossip concurrency ceiling"   # rules from the first version
ENV_DST="$HLNT_ETC/gossip-ceiling.env"
UNIT_NAME="hlnt-gossip-ceiling.service"

# HOW TO CHOOSE THE CEILING: comfortably BELOW the listener's real accept-queue
# depth (the Send-Q column of `ss -ltn` on the listening socket, NOT somaxconn)
# and comfortably ABOVE the number of peers you expect, counting that one peer
# may hold several connections. With a 128-slot queue and a couple of dozen
# real peers, 24 leaves the queue ~5x headroom. Read the real depth first.
GOSSIP_PORT="${GOSSIP_PORT:-4001}"
GOSSIP_CONN_CEILING="${GOSSIP_CONN_CEILING:-24}"
CEILING_CHAINS="${CEILING_CHAINS:-INPUT}"
BOOT_UNIT=1
VERB=""

while [ $# -gt 0 ]; do
  case "$1" in
    --port) shift; GOSSIP_PORT="${1:?--port needs a number}" ;;
    --ceiling) shift; GOSSIP_CONN_CEILING="${1:?--ceiling needs a number}" ;;
    --chains) shift; CEILING_CHAINS="${1:?--chains needs a list}" ;;
    --forward) CEILING_CHAINS="INPUT FORWARD" ;;
    --no-boot-unit) BOOT_UNIT=0 ;;
    --env-file) shift; hlnt_load_env "${1:?--env-file needs a path}" ;;
    reassert) VERB=reassert ;;
    -h|--help) sed -n '2,46p' "$0"; exit 0 ;;
    *) v="$(hlnt_verb "$1")" || die 2 "unknown argument: $1 (verbs: plan apply revert status)"; VERB="$v" ;;
  esac
  shift
done
# The first version defaulted to a status report with no argument; keep that.
[ -n "$VERB" ] || VERB=status
argv_guard

case "$GOSSIP_PORT" in ''|*[!0-9]*) die 2 "port must be a number, got '$GOSSIP_PORT'" ;; esac
case "$GOSSIP_CONN_CEILING" in ''|*[!0-9]*) die 2 "ceiling must be a number, got '$GOSSIP_CONN_CEILING'" ;; esac
[ "$GOSSIP_CONN_CEILING" -ge 4 ] || die 3 "a ceiling below 4 would shed your own upstreams; got $GOSSIP_CONN_CEILING"
[ "$GOSSIP_PORT" != 4002 ] || die 3 "refusing to put a ceiling on 4002: new peers dial it to admit you (see header)"
for c in $CEILING_CHAINS; do
  case "$c" in INPUT|FORWARD|DOCKER-USER) ;; *) die 2 "unsupported chain '$c' (INPUT, FORWARD, DOCKER-USER)" ;; esac
done
command -v iptables >/dev/null 2>&1 || die 1 "iptables not found. ceiling.nft in this directory is the nftables form."

# The rule, minus the chain. DOCKER-USER sees packets after Docker's DNAT, so
# the destination port there is the CONTAINER's; matching the conntrack
# original destination port keeps the rule right when -p maps 4001 elsewhere.
rule_args() {
  local chain="$1"
  if [ "$chain" = DOCKER-USER ]; then
    printf '%s\n' -p tcp --syn -m conntrack --ctorigdstport "$GOSSIP_PORT" --ctdir ORIGINAL
  else
    printf '%s\n' -p tcp --syn --dport "$GOSSIP_PORT"
  fi
  printf '%s\n' -m connlimit --connlimit-above "$GOSSIP_CONN_CEILING" --connlimit-mask 0 \
    -m comment --comment "$COMMENT" -j REJECT --reject-with tcp-reset
}

# chain_rules CHAIN: the chain's rules as `iptables -S` prints them, numbered
# from 1 (line 1 of -S is the -P/-N line, not a rule: getting that wrong is how
# "position 1" grades as 2).
chain_rules() { iptables -S "$1" 2>/dev/null | tail -n +2 | nl -ba -w1 -s$'\t'; }
chain_exists() { iptables -S "$1" >/dev/null 2>&1; }

# classify LINE: ours | global (someone else's mask-0 ceiling on the port) |
# other-connlimit (a per-source limit on the port: reported, left alone) | -
classify() {
  local r="$1"
  case "$r" in
    *"$COMMENT"*|*"$LEGACY_COMMENT"*) echo ours; return ;;
  esac
  if printf '%s\n' "$r" | grep -Eq -- "--(dport|ctorigdstport) $GOSSIP_PORT( |\$)" \
     && printf '%s\n' "$r" | grep -q -- '-m connlimit'; then
    if printf '%s\n' "$r" | grep -q -- '--connlimit-mask 0'; then echo global; else echo other-connlimit; fi
    return
  fi
  echo -
}

# chain_ok CHAIN: exactly one ceiling, ours, at rule 1, with the wanted value.
chain_ok() {
  local chain="$1" n r k first="" count=0
  while IFS=$'\t' read -r n r; do
    k="$(classify "$r")"
    case "$k" in ours|global)
      count=$((count + 1))
      [ -n "$first" ] || first="$n:$k:$r" ;;
    esac
  done < <(chain_rules "$chain")
  [ "$count" -eq 1 ] || return 1
  case "$first" in
    "1:ours:"*"--connlimit-above $GOSSIP_CONN_CEILING "*) return 0 ;;
  esac
  return 1
}

env_text() {
  printf '# Installed by hl-node-tools firewall/gossip-connection-ceiling.sh; read by %s at boot.\n' "$UNIT_NAME"
  printf 'GOSSIP_PORT=%s\nGOSSIP_CONN_CEILING=%s\nCEILING_CHAINS="%s"\n' "$GOSSIP_PORT" "$GOSSIP_CONN_CEILING" "$CEILING_CHAINS"
}

unit_text() {
  cat <<UNIT
# Installed by hl-node-tools firewall/gossip-connection-ceiling.sh. Remove with its revert verb.
# Re-places the gossip connection ceiling at position 1 after the other
# firewall tools have built their chains, and fails if it cannot.
[Unit]
Description=Gossip port connection ceiling (position 1)
Wants=network-online.target
After=network-online.target netfilter-persistent.service ufw.service firewalld.service docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$HLNT_LIBEXEC/firewall/gossip-connection-ceiling.sh reassert --env-file $ENV_DST

[Install]
WantedBy=multi-user.target
UNIT
}

# purge_and_place CHAIN [BACKUP_META]: delete every ceiling on the port (ours,
# at any value, and anyone's mask-0 one), highest rule number first so the
# numbers below stay valid, then insert ours at 1. Someone else's purged rules
# are recorded so revert can put them back.
purge_and_place() {
  local chain="$1" meta="${2:-}" n r k nums=() spec
  while IFS=$'\t' read -r n r; do
    k="$(classify "$r")"
    case "$k" in
      ours) nums+=("$n") ;;
      global) nums+=("$n"); [ -z "$meta" ] || printf '%s\n' "$r" >> "$meta/purged-$chain" ;;
      other-connlimit) warn "$chain rule $n is a per-source connlimit on $GOSSIP_PORT; left alone: $r" ;;
    esac
  done < <(chain_rules "$chain")
  local i
  for ((i = ${#nums[@]} - 1; i >= 0; i--)); do
    ran "iptables -D $chain ${nums[$i]}"; iptables -D "$chain" "${nums[$i]}"
  done
  mapfile -t spec < <(rule_args "$chain")
  ran "iptables -I $chain 1 ${spec[*]}"
  iptables -I "$chain" 1 "${spec[@]}"
}

print_head() {
  say "first 3 rules of $1:"
  chain_rules "$1" | head -3 | sed 's/^/       /'
}

grade_chain() {
  local chain="$1" n r k first="" count=0
  if ! chain_exists "$chain"; then fail "$chain: chain does not exist"; return 1; fi
  while IFS=$'\t' read -r n r; do
    k="$(classify "$r")"
    case "$k" in ours|global) count=$((count + 1)); [ -n "$first" ] || first="$n" ;; esac
  done < <(chain_rules "$chain")
  print_head "$chain"
  if [ "$count" -eq 0 ]; then fail "$chain: no connection ceiling on $GOSSIP_PORT"; return 1; fi
  if [ "$first" != 1 ]; then fail "$chain: the ceiling is rule $first, not rule 1; anything above it that accepts the port bypasses it"; return 1; fi
  if ! chain_ok "$chain"; then fail "$chain: ceiling at rule 1 but not exactly one at --connlimit-above $GOSSIP_CONN_CEILING (re-run apply)"; return 1; fi
  ok "$chain: ceiling at rule 1 (--connlimit-above $GOSSIP_CONN_CEILING, mask 0, tcp-reset)"
}

CHANGES=()
compute_changes() {
  local c tmp
  CHANGES=()
  for c in $CEILING_CHAINS; do
    chain_exists "$c" || { CHANGES+=("!chain $c does not exist (is Docker running?)"); continue; }
    chain_ok "$c" || CHANGES+=("$c: purge every ceiling on $GOSSIP_PORT, insert ours at rule 1 (--connlimit-above $GOSSIP_CONN_CEILING)")
  done
  if [ "$BOOT_UNIT" -eq 1 ]; then
    tmp="$(mktemp)"
    env_text > "$tmp"; same_content "$tmp" "$ENV_DST" || CHANGES+=("write $ENV_DST")
    unit_text > "$tmp"; same_content "$tmp" "$HLNT_UNIT_DIR/$UNIT_NAME" \
      && same_content "$HERE/gossip-connection-ceiling.sh" "$HLNT_LIBEXEC/firewall/gossip-connection-ceiling.sh" \
      || CHANGES+=("install boot unit $UNIT_NAME")
    rm -f "$tmp"
    [ "$(systemctl is-enabled "$UNIT_NAME" 2>/dev/null || true)" = enabled ] || CHANGES+=("enable $UNIT_NAME")
  fi
}

do_plan() {
  compute_changes
  hdr "plan: gossip connection ceiling on $GOSSIP_PORT ($CEILING_CHAINS)"
  if [ "${#CHANGES[@]}" -eq 0 ]; then ok "nothing to change"; return 0; fi
  local c; for c in "${CHANGES[@]}"; do
    case "$c" in '!'*) fail "${c#!}" ;; *) would "$c" ;; esac
  done
  say "plan only: nothing was changed"
}

do_apply() {
  need_root apply
  compute_changes
  hdr "apply: gossip connection ceiling on $GOSSIP_PORT ($CEILING_CHAINS)"
  local c
  for c in "${CHANGES[@]}"; do case "$c" in '!'*) die 3 "${c#!}" ;; esac; done
  if [ "${#CHANGES[@]}" -eq 0 ]; then ok "already applied; nothing changed"; do_status; return $?; fi
  hlnt_backup_begin "$TOOL"
  printf '%s\n' "$CEILING_CHAINS" > "$HLNT_BACKUP/meta/chains"
  for c in $CEILING_CHAINS; do
    iptables -S "$c" > "$HLNT_BACKUP/meta/before-$c.rules" 2>/dev/null || true
    chain_ok "$c" || purge_and_place "$c" "$HLNT_BACKUP/meta"
  done
  if [ "$BOOT_UNIT" -eq 1 ]; then
    [ "$(systemctl is-enabled "$UNIT_NAME" 2>/dev/null || true)" = enabled ] && : > "$HLNT_BACKUP/meta/unit-was-enabled"
    install_self firewall/gossip-connection-ceiling.sh
    env_text | write_file "$ENV_DST" 0644 || true
    unit_text | write_file "$HLNT_UNIT_DIR/$UNIT_NAME" 0644 || true
    ran "systemctl daemon-reload"; systemctl daemon-reload
    ran "systemctl enable $UNIT_NAME"; systemctl enable "$UNIT_NAME" >/dev/null 2>&1
  else
    say "no boot unit: the rule is gone after a reboot unless something else re-places it"
  fi
  do_status
}

# reassert: what the boot unit runs. No backup, no files: just the rule.
do_reassert() {
  need_root reassert
  local c rc=0
  for c in $CEILING_CHAINS; do
    if ! chain_exists "$c"; then fail "$c does not exist"; rc=1; continue; fi
    chain_ok "$c" || purge_and_place "$c"
    grade_chain "$c" || rc=1
  done
  return "$rc"
}

do_revert() {
  need_root revert
  hdr "revert: gossip connection ceiling"
  local b any=0 c n r k nums i specs
  while IFS= read -r b; do
    [ -n "$b" ] || continue
    any=1
    say "reverting $(basename "$b")"
    if [ ! -e "$b/meta/unit-was-enabled" ] && [ -f "$(p "$HLNT_UNIT_DIR/$UNIT_NAME")" ]; then
      ran "systemctl disable $UNIT_NAME"; systemctl disable "$UNIT_NAME" >/dev/null 2>&1 || true
    fi
    for c in $(cat "$b/meta/chains" 2>/dev/null || echo "$CEILING_CHAINS"); do
      chain_exists "$c" || continue
      nums=()
      while IFS=$'\t' read -r n r; do
        [ "$(classify "$r")" = ours ] && nums+=("$n")
      done < <(chain_rules "$c")
      for ((i = ${#nums[@]} - 1; i >= 0; i--)); do
        ran "iptables -D $c ${nums[$i]}"; iptables -D "$c" "${nums[$i]}"
      done
      # Put back anyone else's ceiling that apply purged, in its old order.
      if [ -s "$b/meta/purged-$c" ]; then
        mapfile -t specs < <(tac "$b/meta/purged-$c")
        for r in "${specs[@]}"; do
          ran "iptables -I $c 1 ${r#-A "$c" }"
          # shellcheck disable=SC2086  # an -S line is a word list with no quoted spaces
          iptables -I "$c" 1 ${r#-A "$c" } || warn "could not restore: $r"
        done
      fi
    done
    hlnt_restore_files "$b"
    ran "systemctl daemon-reload"; systemctl daemon-reload || true
    hlnt_backup_done "$b"
  done < <(hlnt_backups_desc "$TOOL")
  # A box that ran the first version has rules but no backup: remove them too.
  for c in $CEILING_CHAINS; do
    chain_exists "$c" || continue
    nums=()
    while IFS=$'\t' read -r n r; do [ "$(classify "$r")" = ours ] && nums+=("$n"); done < <(chain_rules "$c")
    for ((i = ${#nums[@]} - 1; i >= 0; i--)); do
      any=1; ran "iptables -D $c ${nums[$i]}"; iptables -D "$c" "${nums[$i]}"
    done
  done
  if [ "$any" -eq 0 ]; then ok "nothing to revert"; else ok "reverted"; fi
}

do_status() {
  local c rc=0
  hdr "status: gossip connection ceiling on $GOSSIP_PORT"
  if [ "$(id -u)" -ne 0 ]; then warn "not root: iptables may refuse to list rules"; fi
  for c in $CEILING_CHAINS; do grade_chain "$c" || rc=1; done
  for c in $CEILING_CHAINS; do
    chain_exists "$c" || continue
    say "counters ($c): $(iptables -L "$c" -v -n -x 2>/dev/null | awk -v t="$COMMENT" 'index($0, t) {print $1 " packets rejected"; exit}')"
  done
  if [ "$BOOT_UNIT" -eq 1 ]; then
    if [ "$(systemctl is-enabled "$UNIT_NAME" 2>/dev/null || true)" = enabled ]; then
      ok "$UNIT_NAME enabled (re-places the rule at boot)"
    else
      fail "$UNIT_NAME not enabled: the ceiling will be gone after a reboot"; rc=1
    fi
  fi
  say "listener accept queue (Send-Q is the real depth):"
  ss -ltn 2>/dev/null | awk -v p=":$GOSSIP_PORT" 'NR==1 || $4 ~ p"$" {print "       " $0}' || true
  return "$rc"
}

case "$VERB" in
  plan) do_plan ;;
  apply) do_apply ;;
  revert) do_revert ;;
  status) do_status ;;
  reassert) do_reassert ;;
esac
