#!/usr/bin/env bash
# test_host_scripts.sh: plan/apply/revert/status for every host script, against
# a fake root (HLNT_ROOT) and fake systemctl/iptables/sysctl/tc on PATH. No root,
# no network, and nothing on this machine is changed.
#
#   cd <repo> && bash tests/test_host_scripts.sh
#
# What it proves, per script:
#   - `plan` writes nothing: the fake root is made read-only for the run, its
#     checksum is compared before and after, and no mutating fake command may
#     appear in the call log;
#   - `apply` reaches the wanted state and `status` then exits 0;
#   - a second `apply` changes nothing and takes no second backup;
#   - `revert` puts every file and value back (the fake root compares equal to
#     its pre-apply snapshot) and `status` exits non-zero again;
#   - script-specific traps from the header comments (ceiling purge and
#     position, root qdisc vs default_qdisc, merge-safe needrestart, empty-dir
#     age gate, node-owned directories refused, argv guard).
#
# Run from the repository root by a RELATIVE path: the scripts' argv guard
# refuses an absolute path containing this repository's name.

set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2

PASS=0; FAIL=0
ok()  { printf 'PASS %s\n' "$*"; PASS=$((PASS + 1)); }
bad() { printf 'FAIL %s\n' "$*"; FAIL=$((FAIL + 1)); }
section() { printf '\n--- %s\n' "$*"; }
check() { local what="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$what"; else bad "$what"; fi; }

TMP="$(mktemp -d)"
trap 'chmod -R u+w "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT
export PATH="$PWD/tests/host/bin:$PATH"
LOG="$TMP/last.log"

# fresh_root: an empty-ish box. Sets HLNT_ROOT and FAKE.
fresh_root() {
  chmod -R u+w "$TMP" 2>/dev/null
  rm -rf "$TMP/root" "$TMP/fake"
  export HLNT_ROOT="$TMP/root" FAKE="$TMP/fake"
  mkdir -p "$HLNT_ROOT"/etc/sysctl.d "$HLNT_ROOT"/usr/lib/sysctl.d "$HLNT_ROOT"/etc/modules-load.d \
           "$HLNT_ROOT"/etc/systemd/system "$HLNT_ROOT"/lib/systemd/system "$HLNT_ROOT"/etc/apt/apt.conf.d \
           "$HLNT_ROOT"/etc/needrestart/conf.d "$HLNT_ROOT"/proc/sys/net/ipv4 \
           "$HLNT_ROOT"/sys/class/net/eth0/queues/tx-0 "$FAKE"/sysctl "$FAKE"/tc "$FAKE"/ipt "$FAKE"/systemd
  : > "$FAKE/calls"
  echo "reno cubic" > "$HLNT_ROOT/proc/sys/net/ipv4/tcp_available_congestion_control"
  # A cloud image: fq_codel from an early drop-in, and the NIC came up with it.
  printf 'net.core.default_qdisc = fq_codel\n' > "$HLNT_ROOT/usr/lib/sysctl.d/10-bufferbloat.conf"
  local kv
  for kv in net.core.rmem_max=212992 net.core.wmem_max=212992 "net.ipv4.tcp_rmem=4096 131072 6291456" \
            "net.ipv4.tcp_wmem=4096 16384 4194304" net.ipv4.tcp_congestion_control=cubic net.core.default_qdisc=fq_codel \
            net.core.somaxconn=4096 net.ipv4.tcp_max_syn_backlog=512 net.core.netdev_max_backlog=1000 \
            net.ipv4.tcp_keepalive_time=7200 net.ipv4.tcp_keepalive_intvl=75 net.ipv4.tcp_keepalive_probes=9; do
    printf '%s\n' "${kv#*=}" > "$FAKE/sysctl/${kv%%=*}"
  done
  printf 'qdisc fq_codel 0: root refcnt 2\n' > "$FAKE/tc/eth0"
  : > "$FAKE/ipt/INPUT"; : > "$FAKE/ipt/FORWARD"
  for u in apt-daily.timer apt-daily-upgrade.timer unattended-upgrades.service ssh.service ssh.socket; do
    : > "$HLNT_ROOT/lib/systemd/system/$u"
  done
  for u in apt-daily.timer apt-daily-upgrade.timer; do : > "$FAKE/systemd/$u.enabled"; : > "$FAKE/systemd/$u.active"; done
}

# snapshot: content hash of the fake root and fake kernel state, minus the
# backup store (which apply is supposed to grow) and the call log.
snapshot_list() {
  (cd "$TMP" && find root fake -path root/var -prune -o -path root/proc -prune -o -path fake/calls -prune -o -type f -print0 \
     | LC_ALL=C sort -z | xargs -0 sha256sum; \
   find root -path root/var -prune -o -print | LC_ALL=C sort)
}
snapshot() {
  snapshot_list > "$TMP/snap.${1:-tmp}" 2>/dev/null || true
  snapshot_list | sha256sum | cut -c1-16
}
# restored: the box equals the snapshot taken as PRE (by `PRE="$(snapshot pre)"`).
# On a mismatch the differing lines are printed, so a failure says what leaked.
restored() {
  if [ "$(snapshot post)" = "$PRE" ]; then return 0; fi
  diff "$TMP/snap.pre" "$TMP/snap.post" | sed 's/^/       /' | head -8 >&2
  return 1
}

MUTATING='^(systemctl (mask|unmask|enable|disable|start|stop|daemon-reload|restart)|iptables -(I|D|A)|sysctl (--system|-w|-q)|tc qdisc (replace|del)|modprobe)'

# plan_is_readonly NAME CMD...: run a plan with the fake root read-only.
plan_is_readonly() {
  local name="$1"; shift
  local before after rc
  before="$(snapshot)"; : > "$FAKE/calls"
  chmod -R a-w "$HLNT_ROOT"
  "$@" > "$LOG" 2>&1; rc=$?
  chmod -R u+w "$HLNT_ROOT"
  after="$(snapshot)"
  check "$name: plan exits 0" [ "$rc" -eq 0 ]
  check "$name: plan wrote nothing" [ "$before" = "$after" ]
  if grep -Eq "$MUTATING" "$FAKE/calls"; then bad "$name: plan ran a mutating command: $(grep -E "$MUTATING" "$FAKE/calls" | head -1)"
  else ok "$name: plan ran no mutating command"; fi
}

runs() { "$@" > "$LOG" 2>&1; }
backups() { find "$HLNT_ROOT/var/lib/hlnt/$1" -mindepth 1 -maxdepth 1 -type d ! -name '*.reverted' 2>/dev/null | wc -l; }

# ---------------------------------------------------------------------------
section "argv guard"
fresh_root
"$PWD/sysctl/network-tuning.sh" plan > "$LOG" 2>&1; rc=$?
case "$PWD" in
  *hl-node*|*hl-visor*) check "absolute path carrying the program name is refused (exit 64)" [ "$rc" -eq 64 ] ;;
  *) ok "argv guard: checkout path carries no program name; skipped" ;;
esac

# ---------------------------------------------------------------------------
section "sysctl/network-tuning.sh"
fresh_root
plan_is_readonly network-tuning ./sysctl/network-tuning.sh plan
check "plan lists the root qdisc step" grep -q "root qdisc" "$LOG"
PRE="$(snapshot pre)"
check "status before apply exits non-zero" bash -c '! ./sysctl/network-tuning.sh status >/dev/null 2>&1'
runs ./sysctl/network-tuning.sh apply; rc=$?
check "apply exits 0" [ "$rc" -eq 0 ]
check "default_qdisc is fq" [ "$(cat "$FAKE/sysctl/net.core.default_qdisc")" = fq ]
check "congestion control is bbr" [ "$(cat "$FAKE/sysctl/net.ipv4.tcp_congestion_control")" = bbr ]
check "eth0 ROOT qdisc is fq (not just default_qdisc)" grep -q '^qdisc fq .* root' "$FAKE/tc/eth0"
check "boot unit template installed" [ -f "$HLNT_ROOT/etc/systemd/system/hlnt-qdisc-fq@.service" ]
check "boot unit runs a neutral path" grep -q '^ExecStart=/usr/local/libexec/hlnt/sysctl/network-tuning.sh pin-qdisc %i' "$HLNT_ROOT/etc/systemd/system/hlnt-qdisc-fq@.service"
check "boot unit enabled for eth0" [ -e "$FAKE/systemd/hlnt-qdisc-fq@eth0.service.enabled" ]
check "status after apply exits 0" ./sysctl/network-tuning.sh status
runs ./sysctl/network-tuning.sh apply
check "second apply changes nothing" grep -q "already applied" "$LOG"
check "second apply takes no second backup" [ "$(backups network-tuning)" -eq 1 ]
runs ./sysctl/network-tuning.sh revert; rc=$?
check "revert exits 0" [ "$rc" -eq 0 ]
if restored; then ok "revert restores files and kernel values exactly"; else bad "revert restores files and kernel values exactly"; fi
check "status after revert exits non-zero" bash -c '! ./sysctl/network-tuning.sh status >/dev/null 2>&1'
runs ./sysctl/network-tuning.sh revert
check "second revert is a no-op" grep -q "nothing to revert" "$LOG"

# The false pass the old verify.sh gave: every sysctl right, root qdisc wrong.
fresh_root
runs ./sysctl/network-tuning.sh apply --no-qdisc
printf 'qdisc fq_codel 0: root refcnt 2\n' > "$FAKE/tc/eth0"
check "verify.sh FAILS when only default_qdisc is fq" bash -c '! ./sysctl/verify.sh >/dev/null 2>&1'
# Multiqueue NIC: mq root with fq on every tx queue.
fresh_root
mkdir -p "$HLNT_ROOT"/sys/class/net/eth0/queues/tx-{1,2,3}
runs ./sysctl/network-tuning.sh apply
check "multiqueue: mq root + 4 fq children" [ "$(grep -c '^qdisc fq 0: parent 1:' "$FAKE/tc/eth0")" -eq 4 ]
check "multiqueue: status passes" ./sysctl/verify.sh
# A later-sorting drop-in is reported.
fresh_root
printf 'net.core.wmem_max = 4194304\n' > "$HLNT_ROOT/etc/sysctl.d/99-zzz-other.conf"
./sysctl/network-tuning.sh plan > "$LOG" 2>&1
check "a drop-in sorting after ours is reported" grep -q "sorts AFTER" "$LOG"
# Legacy entry point.
fresh_root
runs ./sysctl/apply.sh --dry-run
check "apply.sh --dry-run maps to plan" grep -q "plan only" "$LOG"

# ---------------------------------------------------------------------------
section "firewall/gossip-connection-ceiling.sh"
fresh_root
plan_is_readonly ceiling ./firewall/gossip-connection-ceiling.sh plan
PRE="$(snapshot pre)"
runs ./firewall/gossip-connection-ceiling.sh apply; rc=$?
check "apply exits 0" [ "$rc" -eq 0 ]
check "ceiling is rule 1 of INPUT" bash -c "head -1 '$FAKE/ipt/INPUT' | grep -q 'connlimit-above 24 .*hlnt-gossip-ceiling'"
check "boot unit installed and enabled" [ -e "$FAKE/systemd/hlnt-gossip-ceiling.service.enabled" ]
check "boot env file carries the values" grep -q '^GOSSIP_CONN_CEILING=24' "$HLNT_ROOT/etc/hlnt/gossip-ceiling.env"
check "status exits 0" ./firewall/gossip-connection-ceiling.sh status
runs ./firewall/gossip-connection-ceiling.sh apply
check "second apply changes nothing" grep -q "already applied" "$LOG"
check "exactly one ceiling after two applies" [ "$(grep -c connlimit "$FAKE/ipt/INPUT")" -eq 1 ]
# Demotion: something inserts an accept above us.
iptables -I INPUT 1 -p tcp --dport 4001 -j ACCEPT
check "status FAILS when the ceiling is demoted to rule 2" bash -c '! ./firewall/gossip-connection-ceiling.sh status >/dev/null 2>&1'
runs ./firewall/gossip-connection-ceiling.sh reassert
check "reassert puts it back at rule 1" bash -c "head -1 '$FAKE/ipt/INPUT' | grep -q hlnt-gossip-ceiling"
iptables -D INPUT 2
# Value change: the old ceiling must be purged, not left below the new one.
runs ./firewall/gossip-connection-ceiling.sh apply --ceiling 32
check "value change leaves exactly one ceiling" [ "$(grep -c connlimit "$FAKE/ipt/INPUT")" -eq 1 ]
check "and it is the new value" grep -q 'connlimit-above 32 ' "$FAKE/ipt/INPUT"
runs ./firewall/gossip-connection-ceiling.sh revert --ceiling 32; rc=$?
check "revert exits 0" [ "$rc" -eq 0 ]
if restored; then ok "revert restores the box exactly"; else bad "revert restores the box exactly"; fi
# Someone else's global ceiling and the first version's rule get purged; a
# per-source limit is left alone; revert gives the foreign global one back.
fresh_root
iptables -A INPUT -p tcp --syn --dport 4001 -m connlimit --connlimit-above 50 --connlimit-mask 0 -j REJECT --reject-with tcp-reset
iptables -A INPUT -p tcp --syn --dport 4001 -m connlimit --connlimit-above 24 --connlimit-mask 0 -m comment --comment "hl-node gossip concurrency ceiling" -j REJECT --reject-with tcp-reset
iptables -A INPUT -p tcp --syn --dport 4001 -m connlimit --connlimit-above 4 --connlimit-mask 32 -j REJECT
PRE="$(snapshot pre)"
runs ./firewall/gossip-connection-ceiling.sh apply
check "foreign + legacy global ceilings purged, ours at rule 1" bash -c "[ \$(grep -c 'connlimit-mask 0' '$FAKE/ipt/INPUT') -eq 1 ] && head -1 '$FAKE/ipt/INPUT' | grep -q hlnt-gossip-ceiling"
check "per-source connlimit left alone" grep -q 'connlimit-mask 32' "$FAKE/ipt/INPUT"
runs ./firewall/gossip-connection-ceiling.sh revert
check "revert restores the foreign global ceiling" grep -q 'connlimit-above 50 ' "$FAKE/ipt/INPUT"
check "revert removes ours" bash -c "! grep -q hlnt-gossip-ceiling '$FAKE/ipt/INPUT'"
# DOCKER-USER variant.
fresh_root
check "DOCKER-USER apply refused when the chain is missing" bash -c '! ./firewall/gossip-connection-ceiling.sh apply --chains DOCKER-USER >/dev/null 2>&1'
: > "$FAKE/ipt/DOCKER-USER"
runs ./firewall/gossip-connection-ceiling.sh apply --chains DOCKER-USER
check "DOCKER-USER rule matches the original destination port" grep -q -- '--ctorigdstport 4001 ' "$FAKE/ipt/DOCKER-USER"
check "DOCKER-USER status passes" ./firewall/gossip-connection-ceiling.sh status --chains DOCKER-USER
check "4002 is refused" bash -c '! ./firewall/gossip-connection-ceiling.sh plan --port 4002 >/dev/null 2>&1'

# ---------------------------------------------------------------------------
section "host/restart-hygiene.sh"
fresh_root
printf 'NODE_UNIT=noded.service\n' > "$TMP/node.env"
plan_is_readonly hygiene ./host/restart-hygiene.sh plan --env-file "$TMP/node.env"
PRE="$(snapshot pre)"
check "status before apply exits non-zero" bash -c '! ./host/restart-hygiene.sh status >/dev/null 2>&1'
./host/apply-restart-hygiene.sh --status > "$LOG" 2>&1
check "status prints TODO lines (upgrade/preflight.sh reads them)" grep -q '^TODO' "$LOG"
runs ./host/restart-hygiene.sh apply --env-file "$TMP/node.env"; rc=$?
check "apply exits 0" [ "$rc" -eq 0 ]
check "apt timers masked" [ -e "$FAKE/systemd/apt-daily.timer.masked" ] && [ -e "$FAKE/systemd/apt-daily-upgrade.timer.masked" ]
check "ssh.socket drop-in installed (own rate limiter)" [ -f "$HLNT_ROOT/etc/systemd/system/ssh.socket.d/99-no-start-limit.conf" ]
check "needrestart exemption covers the named unit exactly" grep -qF 'qr(^\Qnoded.service\E$)' "$HLNT_ROOT/etc/needrestart/conf.d/90-hlnt.conf"
check "status after apply exits 0" ./host/restart-hygiene.sh status --env-file "$TMP/node.env"
runs ./host/restart-hygiene.sh apply --env-file "$TMP/node.env"
check "second apply changes nothing" grep -q "already applied" "$LOG"
runs ./host/restart-hygiene.sh revert; rc=$?
check "revert exits 0" [ "$rc" -eq 0 ]
if restored; then ok "revert restores the box exactly (timers unmasked + re-enabled)"; else bad "revert restores the box exactly (timers unmasked + re-enabled)"; fi
# A clobbering needrestart fragment must fail status.
fresh_root
# shellcheck disable=SC2016  # perl source
printf '$nrconf{override_rc} = { qr(^hl-) => 0 };\n1;\n' > "$HLNT_ROOT/etc/needrestart/conf.d/90-hlnt.conf"
./host/restart-hygiene.sh status > "$LOG" 2>&1
check "a fragment that ASSIGNS override_rc is flagged" grep -q 'CLOBBER' "$LOG"
# An operator's own file is backed up, not lost, and comes back on revert.
fresh_root
printf '# operator file\n' > "$HLNT_ROOT/etc/apt/apt.conf.d/99-hlnt-no-auto-updates"
runs ./host/restart-hygiene.sh apply
runs ./host/restart-hygiene.sh revert
check "operator file restored on revert" grep -q 'operator file' "$HLNT_ROOT/etc/apt/apt.conf.d/99-hlnt-no-auto-updates"
# A box the first version set up: its files are migrated, and come back on revert.
fresh_root
LEG_NR="$HLNT_ROOT/etc/needrestart/conf.d/90-hl-""node.conf"
# shellcheck disable=SC2016  # perl source
printf '$nrconf{override_rc}->{qr(^hl-)} = 0;\n1;\n' > "$LEG_NR"
PRE="$(snapshot pre)"
runs ./host/restart-hygiene.sh apply
check "first-version needrestart file migrated" bash -c "[ ! -e '$LEG_NR' ] && [ -f '$HLNT_ROOT/etc/needrestart/conf.d/90-hlnt.conf' ]"
runs ./host/restart-hygiene.sh revert
if restored; then ok "revert brings the first-version file back"; else bad "revert brings the first-version file back"; fi

# ---------------------------------------------------------------------------
section "disk/prune-node-data.sh"
fresh_root
D="$TMP/data"; rm -rf "$D"; mkdir -p "$D"
mk() { mkdir -p "$(dirname "$D/$1")"; head -c "${3:-1000}" /dev/zero > "$D/$1"; touch -d "$2" "$D/$1"; }
mk node_fills/hourly/20260101/1 "3 days ago"
mk node_fills/hourly/20260101/2 "10 minutes ago"
mk node_fills_by_block/hourly/20260101/1 "3 days ago"
mk node_trades/hourly/20260101/1 "5 hours ago"
mkdir -p "$D/node_trades/hourly/20260102"; touch -d "10 minutes ago" "$D/node_trades/hourly/20260102"   # empty, YOUNG: must stay
mkdir -p "$D/node_trades/hourly/20251231"; touch -d "2 days ago" "$D/node_trades/hourly/20251231"       # empty, OLD: may go
for h in 100 200 300 400; do mk "periodic_abci_states/20260101/$h.rmp" "1 hour ago"; done
mk node_logs/old.log "30 days ago"
mk mystery_stream/hourly/x "1 hour ago" 2000000
cat > "$TMP/rules.conf" <<'EOF'
node_fills            24
node_trades           4
periodic_abci_states  keep=2
db_hub/Exchange       1
node_logs             1
EOF
BEFORE="$(find "$D" | sort | sha256sum)"
REPORT_MIN_BYTES=1000000 ./disk/prune-node-data.sh plan --data-dir "$D" --config "$TMP/rules.conf" > "$LOG" 2>&1; rc=$?
check "plan exits 0" [ "$rc" -eq 0 ]
check "plan deletes nothing" [ "$(find "$D" | sort | sha256sum)" = "$BEFORE" ]
check "a rule into a live database dir is refused" grep -q 'SKIP db_hub/Exchange' "$LOG"
check "plan reports the uncovered big directory" grep -q 'NO RULE covers mystery_stream' "$LOG"
runs ./disk/prune-node-data.sh apply --data-dir "$D" --config "$TMP/rules.conf"
check "old file deleted" [ ! -e "$D/node_fills/hourly/20260101/1" ]
check "young file kept" [ -e "$D/node_fills/hourly/20260101/2" ]
check "rule covers the _by_block variant" [ ! -e "$D/node_fills_by_block/hourly/20260101/1" ]
check "empty YOUNG dated dir kept (the node may be about to write into it)" [ -d "$D/node_trades/hourly/20260102" ]
check "empty OLD dated dir removed" [ ! -d "$D/node_trades/hourly/20251231" ]
check "keep=2 keeps the two highest heights" bash -c "[ -e '$D/periodic_abci_states/20260101/400.rmp' ] && [ -e '$D/periodic_abci_states/20260101/300.rmp' ] && [ ! -e '$D/periodic_abci_states/20260101/200.rmp' ]"
check "excluded node_logs untouched" [ -e "$D/node_logs/old.log" ]
check "revert is refused with exit 3" bash -c "./disk/prune-node-data.sh revert --data-dir '$D' >/dev/null 2>&1; [ \$? -eq 3 ]"
check "relative data dir refused" bash -c '! ./disk/prune-node-data.sh plan --data-dir relative/path >/dev/null 2>&1'

section "disk/prune-timer.sh"
fresh_root
# The pruner refuses root; under sudo (a real box smoke) use another account.
ME="$(id -un)"; [ "$ME" != root ] || ME="$(getent passwd 65534 | cut -d: -f1)"
FAKE_UID=1000 ./disk/prune-timer.sh plan --user root > "$LOG" 2>&1; rc=$?
check "the pruner never runs as root" [ "$rc" -eq 3 ]
plan_is_readonly prune-timer ./disk/prune-timer.sh plan --user "$ME" --data-dir "$D"
PRE="$(snapshot pre)"
runs ./disk/prune-timer.sh apply --user "$ME" --data-dir "$D"; rc=$?
check "apply exits 0" [ "$rc" -eq 0 ]
check "service runs as the node user" grep -q "^User=$ME\$" "$HLNT_ROOT/etc/systemd/system/hlnt-prune.service"
check "service writes only under the data dir" grep -q "^ReadWritePaths=$D\$" "$HLNT_ROOT/etc/systemd/system/hlnt-prune.service"
check "timer enabled" [ -e "$FAKE/systemd/hlnt-prune.timer.enabled" ]
echo "# edited by the operator" >> "$HLNT_ROOT/etc/hlnt/retention.conf"
runs ./disk/prune-timer.sh apply --user "$ME" --data-dir "$D"
check "an edited rules file is never overwritten" grep -q 'edited by the operator' "$HLNT_ROOT/etc/hlnt/retention.conf"
runs ./disk/prune-timer.sh revert; rc=$?
check "revert exits 0" [ "$rc" -eq 0 ]
if restored; then ok "revert restores the box exactly"; else bad "revert restores the box exactly"; fi
check "the edited rules are kept in the backup" bash -c "grep -rq 'edited by the operator' '$HLNT_ROOT/var/lib/hlnt/prune-timer'"

# ---------------------------------------------------------------------------
section "systemd/install-supervisor-unit.sh"
fresh_root
ME="$(id -un)"; MYHOME="$TMP/home"; mkdir -p "$MYHOME"
plan_is_readonly supervisor-unit ./systemd/install-supervisor-unit.sh plan --user "$ME" --home "$MYHOME"
PRE="$(snapshot pre)"
runs ./systemd/install-supervisor-unit.sh apply --user "$ME" --home "$MYHOME"; rc=$?
U="$HLNT_ROOT/etc/systemd/system/hlsup.service"
check "apply exits 0" [ "$rc" -eq 0 ]
check "default unit name carries no program name" [ -f "$U" ]
check "no placeholders left in directives" bash -c "! grep -v '^#' '$U' | grep -q '@[A-Z_]*@'"
check "ReadWritePaths is the whole home" grep -qx "ReadWritePaths=$MYHOME" "$U"
check "neutral syslog identifier" grep -qx 'SyslogIdentifier=hlsup' "$U"
check "the unit is not enabled or started" [ ! -e "$FAKE/systemd/hlsup.service.enabled" ]
check "status exits 0" ./systemd/install-supervisor-unit.sh status
mkdir -p "$HLNT_ROOT/proc/4242"; printf '%s\n' "hl-""visor" > "$HLNT_ROOT/proc/4242/comm"
echo "0::/system.slice/docker-d4bbf535d232446f9cea2dee7f5904c1.scope" > "$HLNT_ROOT/proc/4242/cgroup"
check "a supervisor in a Docker container is not a conflict" bash -c "./systemd/install-supervisor-unit.sh plan --user '$ME' --home '$MYHOME' | grep -q 'in a container, not counted' && ! ./systemd/install-supervisor-unit.sh plan --user '$ME' --home '$MYHOME' | grep -q 'already running elsewhere'"
echo "0::/user.slice/user-1000.slice/session-3.scope" > "$HLNT_ROOT/proc/4242/cgroup"
check "a supervisor under no unit is still a conflict" bash -c "./systemd/install-supervisor-unit.sh plan --user '$ME' --home '$MYHOME' | grep -q 'already running elsewhere: 4242 (no unit'"
rm -rf "$HLNT_ROOT/proc/4242"
printf 'operator unit\n' > "$HLNT_ROOT/etc/systemd/system/other.service"
check "a unit this script did not write is not replaced without --force" bash -c "./systemd/install-supervisor-unit.sh apply --user '$ME' --home '$MYHOME' --unit other.service >/dev/null 2>&1; [ \$? -eq 3 ]"
rm -f "$HLNT_ROOT/etc/systemd/system/other.service"
: > "$FAKE/systemd/hlsup.service.active"
check "revert refused while the unit runs" bash -c "./systemd/install-supervisor-unit.sh revert >/dev/null 2>&1; [ \$? -eq 3 ]"
rm -f "$FAKE/systemd/hlsup.service.active"
runs ./systemd/install-supervisor-unit.sh revert; rc=$?
check "revert exits 0" [ "$rc" -eq 0 ]
if restored; then ok "revert restores the box exactly"; else bad "revert restores the box exactly"; fi
check "a syslog id with the program name is refused" bash -c "! ./systemd/install-supervisor-unit.sh plan --user '$ME' --syslog-id 'hl-''visor' >/dev/null 2>&1"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
