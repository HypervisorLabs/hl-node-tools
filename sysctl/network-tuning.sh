#!/usr/bin/env bash
#
# network-tuning.sh: install, grade and undo the node's kernel network tuning.
#
#   ./sysctl/network-tuning.sh plan            show what apply would change
#   sudo ./sysctl/network-tuning.sh apply      install (idempotent)
#   sudo ./sysctl/network-tuning.sh revert     put every value back as it was
#   ./sysctl/network-tuning.sh status          grade the live values (no root)
#
# Options (or the same keys in --env-file FILE):
#   --nic IFACE      NIC whose root qdisc gets fq (NIC=). Default: the interface
#                    carrying the default route.
#   --no-qdisc       leave the NIC's root qdisc alone.
#   --env-file FILE  KEY=VALUE facts file; see lib/hlnt.sh.
#
# What apply does, in order: loads and persists tcp_bbr, installs
# 99-zz-hlnt-network.conf (migrating the first version's file name), re-runs `sysctl --system`, puts fq on the NIC's
# ROOT qdisc now and at every boot (hlnt-qdisc-fq@<nic>.service), then grades
# the result. It restarts nothing; the settings apply to new connections.
#
# WHY THE ROOT QDISC STEP. `net.core.default_qdisc = fq` only applies to qdiscs
# created AFTER the sysctl lands. On common cloud images an earlier drop-in
# (10-bufferbloat.conf) sets fq_codel and the NIC is brought up with it before
# any 99-* file is read, so the NIC silently stays on fq_codel (or pfifo_fast)
# while `sysctl net.core.default_qdisc` reads fq. We measured exactly that on a
# production box: default_qdisc=fq, BBR in use, root qdisc fq_codel. BBR relies
# on fq for pacing; without it the connection to a peer ~240 ms away on a lossy
# path burst-lost and was dropped about 25 times in 15 minutes. A sysctl-only
# check passes on that box.
# `tc qdisc replace` is live-safe: established TCP connections survive it.
# Single-queue NIC: root fq. Multiqueue NIC: mq root with fq on every tx queue
# (one fq on a multiqueue NIC would serialise all its tx queues).
#
# REVERT restores the files apply replaced, writes the sysctl values recorded
# before apply back into the running kernel, removes the boot unit and hands
# the NIC back to the kernel's default qdisc (`tc qdisc del ... root`), which
# with the restored default_qdisc is what the box booted with. tcp_bbr stays
# loaded (harmless; nothing selects it once the value is restored).

set -euo pipefail
# Relative on purpose: child commands then carry the path the operator typed,
# never an absolute path that may contain the node's program name (this
# repository's own name does). See lib/hlnt.sh, argv_guard.
HERE="$(dirname "${BASH_SOURCE[0]}")"
# shellcheck source=lib/hlnt.sh
. "$HERE/../lib/hlnt.sh"

TOOL=network-tuning
CONF_NAME="99-zz-hlnt-network.conf"
# The name the first version installed under. Installed names now carry no
# program name (see lib/hlnt.sh); apply migrates the old file, revert restores it.
LEGACY_CONF="/etc/sysctl.d/99-zz-${HLNT_NODE_NAME}-network.conf"
CONF_SRC="$HERE/$CONF_NAME"
CONF_DST="/etc/sysctl.d/$CONF_NAME"
BBR_CONF="/etc/modules-load.d/bbr.conf"
UNIT_TEMPLATE="hlnt-qdisc-fq@.service"

# Every key the .conf sets. Recorded before apply so revert can restore them.
KEYS=(
  net.core.rmem_max net.core.wmem_max net.ipv4.tcp_rmem net.ipv4.tcp_wmem
  net.ipv4.tcp_congestion_control net.core.default_qdisc
  net.core.somaxconn net.ipv4.tcp_max_syn_backlog net.core.netdev_max_backlog
  net.ipv4.tcp_keepalive_time net.ipv4.tcp_keepalive_intvl net.ipv4.tcp_keepalive_probes
)

VERB=""; NIC="${NIC:-}"; DO_QDISC=1
while [ $# -gt 0 ]; do
  case "$1" in
    --nic) shift; NIC="${1:?--nic needs an interface}" ;;
    --no-qdisc) DO_QDISC=0 ;;
    --env-file) shift; hlnt_load_env "${1:?--env-file needs a path}" ;;
    pin-qdisc) VERB=pin-qdisc; shift; NIC="${1:?pin-qdisc needs an interface}" ;;
    -h|--help) sed -n '2,40p' "$0"; exit 0 ;;
    *) v="$(hlnt_verb "$1")" || die 2 "unknown argument: $1 (verbs: plan apply revert status)"; VERB="$v" ;;
  esac
  shift
done
[ -n "$VERB" ] || die 2 "usage: $0 {plan|apply|revert|status} [--nic IFACE] [--no-qdisc] [--env-file FILE]"
argv_guard
[ -f "$CONF_SRC" ] || die 1 "missing $CONF_SRC"
[ -n "$NIC" ] || NIC="$(default_nic || true)"
if [ "$DO_QDISC" -eq 1 ] && [ -z "$NIC" ] && [ "$VERB" != revert ]; then
  warn "no default-route interface found; skipping the root qdisc step (pass --nic)"
  DO_QDISC=0
fi
UNIT="hlnt-qdisc-fq@${NIC}.service"

sysval() { sysctl -n "$1" 2>/dev/null | tr -s '[:space:]' ' ' | sed 's/ $//'; }

# The value the .conf wants for KEY (whitespace-normalised), empty if unset.
want_val() {
  awk -F= -v k="$1" '{
      key=$1; gsub(/[[:space:]]/, "", key)
      if (key == k && $0 !~ /^[[:space:]]*#/) { v=$2; gsub(/^[[:space:]]+|[[:space:]]+$/, "", v); gsub(/[[:space:]]+/, " ", v); val=v }
    } END { print val }' "$CONF_SRC"
}

tx_queues() {
  local n
  n="$(find "$(p "/sys/class/net/$1/queues")" -maxdepth 1 -name 'tx-*' 2>/dev/null | wc -l)"
  [ "$n" -ge 1 ] 2>/dev/null || n=1
  echo "$n"
}

# qdisc_is_fq NIC: 0 when the root is fq, or mq with fq on every child.
qdisc_is_fq() {
  local out root
  out="$(tc qdisc show dev "$1" 2>/dev/null)" || return 1
  root="$(printf '%s\n' "$out" | awk '/ root( |$)/{print $2; exit}')"
  case "$root" in
    fq) return 0 ;;
    mq) printf '%s\n' "$out" | awk '!/ root( |$)/ && /^qdisc/ {n++; if ($2 != "fq") bad=1} END {exit (n == 0 || bad)}' ;;
    *) return 1 ;;
  esac
}

pin_qdisc() {
  local nic="$1" n i
  n="$(tx_queues "$nic")"
  if [ "$n" -gt 1 ]; then
    tc qdisc replace dev "$nic" root handle 1: mq
    i=1
    while [ "$i" -le "$n" ]; do
      tc qdisc replace dev "$nic" parent "1:$(printf '%x' "$i")" fq
      i=$((i + 1))
    done
  else
    tc qdisc replace dev "$nic" root fq
  fi
}

unit_text() {
  cat <<UNIT
# Installed by hl-node-tools sysctl/network-tuning.sh. Remove with its revert verb.
# Puts fq on the NIC's ROOT qdisc at boot: default_qdisc=fq alone does not
# change a qdisc the NIC was brought up with. See sysctl/README.md.
[Unit]
Description=Pin %i root qdisc to fq (BBR pacing)
Wants=network-online.target
After=network-online.target systemd-sysctl.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$HLNT_LIBEXEC/sysctl/network-tuning.sh pin-qdisc %i

[Install]
WantedBy=multi-user.target
UNIT
}

# Report any drop-in that sorts after ours and sets one of our keys: it wins
# on the next `sysctl --system` or reboot. Reported, never deleted: it may be
# there on purpose.
precedence_check() {
  local key_re="" k f base found=0
  for k in "${KEYS[@]}"; do key_re="${key_re}|${k//./\\.}"; done
  key_re="${key_re#|}"
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    base="$(basename "$f")"
    [ "$base" = "$CONF_NAME" ] && continue
    if [ "$(printf '%s\n%s\n' "$base" "$CONF_NAME" | LC_ALL=C sort | tail -1)" = "$base" ]; then
      warn "${f#"$HLNT_ROOT"} sorts AFTER $CONF_NAME and sets one of its keys; it WILL override this tuning"
      found=1
    fi
  done < <(grep -lE "^[[:space:]]*(${key_re})[[:space:]]*=" \
             "$(p /etc/sysctl.conf)" "$(p /etc/sysctl.d)"/*.conf "$(p /usr/lib/sysctl.d)"/*.conf 2>/dev/null || true)
  return "$found"
}

# ---- what would change ------------------------------------------------------
CHANGES=()
compute_changes() {
  local k w v
  CHANGES=()
  grep -qw bbr "$(p /proc/sys/net/ipv4/tcp_available_congestion_control)" 2>/dev/null \
    || CHANGES+=("load the tcp_bbr module")
  grep -qx tcp_bbr "$(p "$BBR_CONF")" 2>/dev/null \
    || CHANGES+=("persist tcp_bbr in $BBR_CONF")
  same_content "$CONF_SRC" "$CONF_DST" \
    || CHANGES+=("install $CONF_DST")
  [ ! -e "$(p "$LEGACY_CONF")" ] || CHANGES+=("remove $LEGACY_CONF (the first version's name; backed up)")
  for k in "${KEYS[@]}"; do
    w="$(want_val "$k")"; v="$(sysval "$k")"
    [ -z "$w" ] || [ "$w" = "$v" ] || CHANGES+=("set $k: ${v:-<unset>} -> $w")
  done
  if [ "$DO_QDISC" -eq 1 ]; then
    local tmp; tmp="$(mktemp)"; unit_text > "$tmp"
    same_content "$tmp" "$HLNT_UNIT_DIR/$UNIT_TEMPLATE" \
      && same_content "$HERE/network-tuning.sh" "$HLNT_LIBEXEC/sysctl/network-tuning.sh" \
      || CHANGES+=("install boot unit $UNIT_TEMPLATE (runs $HLNT_LIBEXEC/sysctl/network-tuning.sh)")
    rm -f "$tmp"
    [ "$(systemctl is-enabled "$UNIT" 2>/dev/null || true)" = enabled ] \
      || CHANGES+=("enable $UNIT")
    qdisc_is_fq "$NIC" \
      || CHANGES+=("put fq on $NIC's root qdisc ($(tx_queues "$NIC") tx queue(s)); now: $(tc qdisc show dev "$NIC" 2>/dev/null | awk '/ root( |$)/{print $2}')")
  fi
}

do_plan() {
  compute_changes
  hdr "plan: network tuning"
  if [ "${#CHANGES[@]}" -eq 0 ]; then ok "nothing to change"; return 0; fi
  local c; for c in "${CHANGES[@]}"; do would "$c"; done
  precedence_check || true
  say "plan only: nothing was changed"
}

do_apply() {
  need_root apply
  compute_changes
  hdr "apply: network tuning"
  if [ "${#CHANGES[@]}" -eq 0 ]; then ok "already applied; nothing changed"; do_status; return $?; fi
  hlnt_backup_begin "$TOOL"
  local k
  for k in "${KEYS[@]}"; do printf '%s=%s\n' "$k" "$(sysval "$k")"; done > "$HLNT_BACKUP/meta/sysctl-before"
  if [ "$DO_QDISC" -eq 1 ]; then
    printf '%s\n' "$NIC" > "$HLNT_BACKUP/meta/nic"
    tc qdisc show dev "$NIC" > "$HLNT_BACKUP/meta/qdisc-before" 2>/dev/null || true
    qdisc_is_fq "$NIC" && : > "$HLNT_BACKUP/meta/qdisc-was-fq"
    [ "$(systemctl is-enabled "$UNIT" 2>/dev/null || true)" = enabled ] && : > "$HLNT_BACKUP/meta/unit-was-enabled"
  fi

  # BBR first: if the module is missing when systemd-sysctl reads the file, the
  # congestion-control line is rejected and the box stays on cubic, silently.
  if ! grep -qw bbr "$(p /proc/sys/net/ipv4/tcp_available_congestion_control)" 2>/dev/null; then
    ran "modprobe tcp_bbr"; modprobe tcp_bbr
  fi
  grep -qx tcp_bbr "$(p "$BBR_CONF")" 2>/dev/null || printf 'tcp_bbr\n' | write_file "$BBR_CONF" 0644 || true
  install_file "$CONF_SRC" "$CONF_DST" 0644 || true
  if [ -e "$(p "$LEGACY_CONF")" ]; then
    hlnt_backup_file "$LEGACY_CONF"; rm -f "$(p "$LEGACY_CONF")"; ran "removed $LEGACY_CONF (migrated)"
  fi
  precedence_check || true
  # The same code path a reboot takes: if another file clobbers ours, it does so
  # here, in front of you.
  ran "sysctl --system"; sysctl --system >/dev/null

  if [ "$DO_QDISC" -eq 1 ]; then
    install_self sysctl/network-tuning.sh
    unit_text | write_file "$HLNT_UNIT_DIR/$UNIT_TEMPLATE" 0644 || true
    ran "systemctl daemon-reload"; systemctl daemon-reload
    ran "systemctl enable $UNIT"; systemctl enable "$UNIT" >/dev/null 2>&1
    if ! qdisc_is_fq "$NIC"; then ran "pin fq on $NIC"; pin_qdisc "$NIC"; fi
  fi
  do_status
}

do_revert() {
  need_root revert
  hdr "revert: network tuning"
  local b any=0 k v nic
  while IFS= read -r b; do
    [ -n "$b" ] || continue
    any=1
    say "reverting $(basename "$b")"
    nic="$(cat "$b/meta/nic" 2>/dev/null || true)"
    if [ -n "$nic" ] && [ ! -e "$b/meta/unit-was-enabled" ]; then
      ran "systemctl disable hlnt-qdisc-fq@$nic.service"
      systemctl disable "hlnt-qdisc-fq@$nic.service" >/dev/null 2>&1 || true
    fi
    hlnt_restore_files "$b"
    ran "systemctl daemon-reload"; systemctl daemon-reload || true
    # Removing the file does not change the running kernel: write the recorded
    # values back.
    if [ -f "$b/meta/sysctl-before" ]; then
      while IFS='=' read -r k v; do
        [ -n "$k" ] && [ -n "$v" ] || continue
        ran "sysctl -w $k=$v"; sysctl -q -w "$k=$v" || warn "could not restore $k"
      done < "$b/meta/sysctl-before"
    fi
    if [ -n "$nic" ] && [ ! -e "$b/meta/qdisc-was-fq" ]; then
      ran "tc qdisc del dev $nic root (kernel default qdisc again)"
      tc qdisc del dev "$nic" root 2>/dev/null || true
    fi
    hlnt_backup_done "$b"
  done < <(hlnt_backups_desc "$TOOL")
  if [ "$any" -eq 0 ]; then ok "nothing to revert (no unreverted apply recorded under $HLNT_STATE_DIR/$TOOL)"; return 0; fi
  ok "reverted"
}

do_status() {
  local rc=0
  NIC="$NIC" DO_QDISC="$DO_QDISC" "$HERE/verify.sh" || rc=$?
  return "$rc"
}

case "$VERB" in
  plan) do_plan ;;
  apply) do_apply ;;
  revert) do_revert ;;
  status) do_status ;;
  pin-qdisc) need_root pin-qdisc; pin_qdisc "$NIC"; tc qdisc show dev "$NIC" ;;
esac
