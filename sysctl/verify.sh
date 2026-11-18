#!/usr/bin/env bash
#
# verify.sh — read the LIVE kernel values back and grade them.
#
# Read-only. Changes nothing, needs no root. Exit 0 = all green, 1 = at least
# one setting is not what a tuned node box should have.
#
# Why a separate verifier at all: every setting in this directory has a silent
# failure mode. BBR without its module is ignored. A window ceiling is reverted
# by a later drop-in on the next reboot. somaxconn looks raised while the actual
# listener is still at 128. "I applied the config" is not evidence; the live
# value is.

set -uo pipefail   # deliberately NOT -e: we want every check to run and report,
                   # not to abort at the first red line.

# Relative on purpose: child commands then carry the path the operator typed,
# never an absolute path that may contain the node's program name (this
# repository's own name does). See lib/hlnt.sh, argv_guard.
HERE="$(dirname "${BASH_SOURCE[0]}")"
# shellcheck source=lib/hlnt.sh
. "$HERE/../lib/hlnt.sh"

CONF_NAME="99-zz-hlnt-network.conf"
FAILED=0
# NIC whose root qdisc is graded (default: the default-route interface);
# DO_QDISC=0 skips that check. PORTS: listeners shown in the backlog check.
NIC="${NIC:-$(default_nic || true)}"
DO_QDISC="${DO_QDISC:-1}"
PORTS="${PORTS:-${GOSSIP_PORT:-4001} 4002 3001}"

if [ -t 1 ]; then _g=$'\033[32m'; _r=$'\033[31m'; _o=$'\033[0m'; else _g=; _r=; _o=; fi
pass() { printf '%sPASS%s %-34s %s\n' "$_g" "$_o" "$1" "$2"; }
fail() { printf '%sFAIL%s %-34s %s\n' "$_r" "$_o" "$1" "$2"; FAILED=1; }
info() { printf '     %-34s %s\n' "$1" "$2"; }

# check <key> <test> <expected-description>
#   test is an arithmetic or string condition evaluated against $v.
check_ge() {
  local key="$1" want="$2" v
  v="$(sysctl -n "$key" 2>/dev/null || echo '')"
  if [ -z "$v" ]; then fail "$key" "unset"; return; fi
  # Multi-value keys (tcp_rmem/tcp_wmem): grade the LAST field, the maximum.
  local last; last="$(echo "$v" | awk '{print $NF}')"
  if [ "$last" -ge "$want" ] 2>/dev/null; then
    pass "$key" "$v"
  else
    fail "$key" "$v  (want max >= $want)"
  fi
}

check_eq() {
  local key="$1" want="$2" v
  v="$(sysctl -n "$key" 2>/dev/null || echo '')"
  if [ "$v" = "$want" ]; then pass "$key" "$v"; else fail "$key" "${v:-<unset>}  (want $want)"; fi
}

printf '== live kernel values ==\n'

# 16 MiB is the floor for a node that only consumes gossip. 32 MiB is required
# on any box that pushes a multi-GB transfer to a peer >100 ms away — see the
# .conf. We grade against the 16 MiB floor so a consumer-only box passes.
check_ge net.core.rmem_max 16777216
check_ge net.core.wmem_max 16777216
check_ge net.ipv4.tcp_rmem 16777216
check_ge net.ipv4.tcp_wmem 16777216

check_eq net.ipv4.tcp_congestion_control bbr
check_eq net.core.default_qdisc fq

check_ge net.core.somaxconn 4096
check_ge net.ipv4.tcp_max_syn_backlog 4096
check_ge net.core.netdev_max_backlog 5000

check_eq net.ipv4.tcp_keepalive_time 300
check_ge net.ipv4.tcp_keepalive_probes 3

printf '\n== module ==\n'
# A tcp_congestion_control of bbr with tcp_bbr unavailable cannot happen (the
# write would have been rejected), but the reverse — available now, not
# persisted, gone after reboot — happens constantly.
if grep -qw bbr "$(p /proc/sys/net/ipv4/tcp_available_congestion_control)"; then
  pass "tcp_bbr available" "yes"
else
  fail "tcp_bbr available" "no — tcp_congestion_control=bbr is being ignored"
fi
if grep -rqx tcp_bbr "$(p /etc/modules-load.d)/" 2>/dev/null; then
  pass "tcp_bbr persisted" "/etc/modules-load.d"
else
  fail "tcp_bbr persisted" "not in /etc/modules-load.d — will be lost on reboot"
fi

printf '\n== drop-in precedence ==\n'
# The trap this whole directory exists to prevent: a file sorting AFTER ours
# re-defines a key, so the live value is right today and wrong after the next
# `sysctl --system` or reboot. This check is the only thing that catches a box
# whose runtime is correct only because someone applied a file by hand.
later=""
for f in "$(p /etc/sysctl.conf)" "$(p /etc/sysctl.d)"/*.conf "$(p /usr/lib/sysctl.d)"/*.conf; do
  [ -r "$f" ] || continue
  base="$(basename "$f")"
  [ "$base" = "$CONF_NAME" ] && continue
  grep -qE '^[[:space:]]*net\.(core\.(r|w)mem_max|ipv4\.tcp_(r|w)mem|ipv4\.tcp_congestion_control)[[:space:]]*=' "$f" || continue
  if [ "$(printf '%s\n%s\n' "$base" "$CONF_NAME" | LC_ALL=C sort | tail -1)" = "$base" ]; then
    later="$later $f"
  else
    info "$f" "also sets a window key, sorts before us (harmless)"
  fi
done
if [ -n "$later" ]; then
  for f in $later; do fail "$f" "sorts AFTER $CONF_NAME — will override on next sysctl --system"; done
else
  pass "precedence" "nothing sorts after $CONF_NAME for the window keys"
fi

printf '\n== root qdisc ==\n'
# default_qdisc=fq says nothing about the qdisc a NIC was brought up with: an
# earlier drop-in (fq_codel on many cloud images) wins for any NIC that existed
# before our file was read. Grade the NIC itself. Without fq, BBR has no pacing.
if [ "$DO_QDISC" != 1 ]; then
  info "root qdisc" "not checked (DO_QDISC=0)"
elif [ -z "$NIC" ]; then
  info "root qdisc" "no default-route interface found; set NIC="
elif ! command -v tc >/dev/null 2>&1; then
  fail "root qdisc" "tc not installed; cannot grade $NIC"
else
  qd="$(tc qdisc show dev "$NIC" 2>/dev/null)"
  root="$(printf '%s\n' "$qd" | awk '/ root( |$)/{print $2; exit}')"
  kids="$(printf '%s\n' "$qd" | awk '!/ root( |$)/ && /^qdisc/ {print $2}' | sort | uniq -c | awk '{printf "%s%sx%s", sep, $1, $2; sep=","}')"
  if [ "$root" = fq ]; then
    pass "$NIC root qdisc" "fq"
  elif [ "$root" = mq ] && [ -n "$kids" ] && ! printf '%s\n' "$qd" | awk '!/ root( |$)/ && /^qdisc/ && $2 != "fq" {bad=1} END {exit !bad}'; then
    pass "$NIC root qdisc" "mq with fq on every tx queue ($kids)"
  else
    fail "$NIC root qdisc" "${root:-?}${kids:+ ($kids)}; want fq (fix: sudo ./sysctl/network-tuning.sh apply)"
  fi
fi

printf '\n== listener reality check (informational) ==\n'
# somaxconn is a CEILING. What a listener actually got is its own listen(2)
# backlog, visible as Send-Q on a LISTEN socket. A server using a stdlib bind()
# that hardcodes 128 stays at 128 no matter what somaxconn says. This is not a
# pass/fail — it is the number people assume they raised and did not.
if command -v ss >/dev/null 2>&1; then
  port_re="$(printf '%s' "$PORTS" | tr -s ' ' '|')"
  ss -ltn 2>/dev/null | awk -v re=":(${port_re})\$" 'NR==1 || $4 ~ re {printf "     %s\n", $0}'
  info "note" "Send-Q on a LISTEN row is the real accept-queue depth, not somaxconn"
else
  info "ss" "not installed — skipping"
fi

printf '\n'
if [ "$FAILED" -eq 0 ]; then
  printf '%sAll checks passed.%s\n' "$_g" "$_o"
else
  printf '%sOne or more checks failed — see FAIL lines above.%s\n' "$_r" "$_o"
fi
exit "$FAILED"
