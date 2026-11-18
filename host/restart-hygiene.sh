#!/usr/bin/env bash
#
# restart-hygiene.sh: stop the operating system from restarting your node
# behind your back, and stop a brute-force flood from latching sshd failed.
#
#   ./host/restart-hygiene.sh plan            what apply would change
#   sudo ./host/restart-hygiene.sh apply      install (idempotent)
#   sudo ./host/restart-hygiene.sh revert     undo every apply, newest first
#   ./host/restart-hygiene.sh status          grade the RESOLVED state
#
# Options (or the same keys in --env-file FILE):
#   --unit NAME      the node's systemd unit (NODE_UNIT=), added to the
#                    needrestart exemption as an exact match. Repeatable. The
#                    built-in patterns already cover units named hl-* and hlsup*.
#                    Prefer NODE_UNIT in an env file: a unit named after the
#                    supervisor on our own command line is the argv trap.
#   --env-file FILE  KEY=VALUE facts file; see lib/hlnt.sh.
#
# Debian/Ubuntu. Read every section before applying: this deliberately stops
# automatic security updates, and you take on the job of applying them on
# purpose. Nothing here restarts anything: drop-ins take effect on
# daemon-reload, masks stop a FUTURE trigger, and sshd's MainPID is compared
# before and after to prove it.
#
# WHY
# ---
# An unplanned node restart is not a blip. If the node is far enough behind the
# chain when it is restarted, it discards local state and takes a full state
# bootstrap from a peer. We measured one such event at ~1 GB on the wire, 1,534
# retries, and 3 hours 45 minutes of the node being useless, triggered by a
# routine library upgrade about 30 seconds after the daily apt timer fired.
# Nothing in the node's own supervision can see this coming: apt owns that
# restart, not your monitoring.
#
# Four mechanisms, four fixes:
#   1. needrestart auto-restarts daemons after a library upgrade: exempt the node.
#   2. the apt timers fire the upgrade: MASK them (a postinst re-enables a merely
#      disabled timer and you never notice; a mask is a symlink to /dev/null that
#      `systemctl enable` cannot overwrite). unattended-upgrades.service too.
#   3. APT::Periodic keys at 0, so even a hand-started apt-daily does nothing.
#   4. sshd's start rate limit, on the service AND on ssh.socket (the socket has
#      its own limiter, default 10 s / 5 starts, that a service drop-in does not
#      cover).
#
# Every check reads the RESOLVED state, not file presence: systemd's own
# properties for masks and start limits, `apt-config dump` for apt keys, and a
# perl load of the needrestart fragment proving it merges and covers the unit.
# The recurring failure in this class of change is a file that is present and
# inert: a drop-in in the wrong directory, a fragment shadowed by a later file,
# a timer a postinst quietly re-enabled.

set -euo pipefail
# Relative on purpose: child commands then carry the path the operator typed,
# never an absolute path that may contain the node's program name (this
# repository's own name does). See lib/hlnt.sh, argv_guard.
HERE="$(dirname "${BASH_SOURCE[0]}")"
# shellcheck source=lib/hlnt.sh
. "$HERE/../lib/hlnt.sh"

TOOL=restart-hygiene
NR_DIR="/etc/needrestart"
NR_CONF="$NR_DIR/conf.d/90-hlnt.conf"
APT_CONF="/etc/apt/apt.conf.d/99-hlnt-no-auto-updates"
# The names the first version installed under. Installed names now carry no
# program name (see lib/hlnt.sh); apply migrates them, revert restores them.
LEGACY_FILES=("$NR_DIR/conf.d/90-${HLNT_NODE_NAME}.conf" "/etc/apt/apt.conf.d/99-${HLNT_NODE_NAME}-no-auto-updates")
APT_KEYS=(Update-Package-Lists Download-Upgradeable-Packages Unattended-Upgrade)
MASK_UNITS=(apt-daily.timer apt-daily-upgrade.timer unattended-upgrades.service)
SSH_DROPIN_NAME="99-no-start-limit.conf"

UNITS=()
VERB=""
while [ $# -gt 0 ]; do
  case "$1" in
    --unit) shift; warn_if_carries_name "${1:?--unit needs a name}" "--unit"; UNITS+=("$1") ;;
    --env-file) shift; hlnt_load_env "${1:?--env-file needs a path}" ;;
    -h|--help) sed -n '2,52p' "$0"; exit 0 ;;
    *) v="$(hlnt_verb "$1")" || die 2 "unknown argument: $1 (verbs: plan apply revert status)"; VERB="$v" ;;
  esac
  shift
done
[ -n "$VERB" ] || die 2 "usage: $0 {plan|apply|revert|status} [--unit NAME] [--env-file FILE]"
[ -z "${NODE_UNIT:-}" ] || UNITS+=("$NODE_UNIT")
argv_guard
for u in ${UNITS[@]+"${UNITS[@]}"}; do
  case "$u" in *[!A-Za-z0-9@._:-]*|'') die 2 "not a unit name: '$u'" ;; esac
done

# A vendor unit file on DISK. Once masked, systemctl reports "masked" for a unit
# that never existed too, so systemctl alone cannot tell "we did this" from
# "nothing here".
unit_on_disk() { [ -e "$(p "/lib/systemd/system/$1")" ] || [ -e "$(p "/usr/lib/systemd/system/$1")" ]; }
load_state() { systemctl show -p LoadState --value "$1" 2>/dev/null || echo '?'; }

ssh_units() {
  if unit_on_disk ssh.service; then echo ssh.service
  elif unit_on_disk sshd.service; then echo sshd.service; fi
  if unit_on_disk ssh.socket; then echo ssh.socket; fi
}

nr_text() {
  local u
  cat <<'CONF'
# Installed by hl-node-tools host/restart-hygiene.sh. Remove with its revert verb.
# Never let needrestart auto-restart the node or its sidecars after a library
# upgrade. MERGE individual keys: never assign %nrconf or override_rc wholesale.
# needrestart.conf defines override_rc (dbus, display managers, ...) and only
# then reads conf.d/, so an assignment here would discard the distro defaults
# and let needrestart bounce dbus, which is worse than doing nothing.
# The trade-off: these processes keep running against upgraded-out libraries
# until you restart them. Audit what is owed a restart:  sudo needrestart -b -r l
$nrconf{override_rc}->{qr(^hl-)} = 0;
$nrconf{override_rc}->{qr(^hlsup)} = 0;
CONF
  for u in ${UNITS[@]+"${UNITS[@]}"}; do
    # shellcheck disable=SC2016  # perl source, not shell
    printf '$nrconf{override_rc}->{qr(^\\Q%s\\E$)} = 0;\n' "$u"
  done
  printf '1;\n'
}

apt_text() {
  cat <<'CONF'
// Installed by hlnt host/restart-hygiene.sh. Remove with its revert verb.
// The apt half of a belt-and-braces policy: the timers are MASKED separately.
APT::Periodic::Update-Package-Lists "0";
APT::Periodic::Download-Upgradeable-Packages "0";
APT::Periodic::Unattended-Upgrade "0";
CONF
}

ssh_text() {
  cat <<'CONF'
# Installed by hl-node-tools host/restart-hygiene.sh. Remove with its revert verb.
# Remove systemd's start rate limit. An openssh upgrade that restarts ssh into a
# brute-force flood trips the limiter; systemd then removes /run/sshd, every
# later `sshd -t` pre-start check exits 255, and RestartPreventExitStatus=255
# latches the unit permanently failed. That cost us remote access to a box for
# 13 hours. The flood is survivable; the latch is not.
[Unit]
StartLimitIntervalSec=0
StartLimitBurst=0
CONF
}

# nr_verify FILE: the fragment loads, MERGES (a sentinel key survives), adds at
# least one override, and every unit we were told about matches a pattern set
# to 0. A fragment that parses and covers nothing passes a syntax check.
nr_verify() {
  command -v perl >/dev/null 2>&1 || { warn "perl not found; needrestart fragment not validated"; return 0; }
  # shellcheck disable=SC2016  # perl code, not shell
  perl -e '
    use strict; use warnings; use File::Spec;
    our %nrconf; $nrconf{override_rc} = { qr(^__hlnt_sentinel__) => 0 };
    my $abs = File::Spec->rel2abs(shift @ARGV);
    my $r = do $abs; die "parse error: $@\n" if $@; die "read error: $!\n" if !defined $r && $!;
    my @keys = keys %{$nrconf{override_rc}};
    die "CLOBBER: the fragment assigns override_rc instead of merging into it\n" unless grep { "$_" =~ /__hlnt_sentinel__/ } @keys;
    my @own = grep { "$_" !~ /__hlnt_sentinel__/ } @keys;
    die "EMPTY: the fragment adds no overrides\n" unless @own;
    for my $u (@ARGV) {
      my ($m) = grep { $u =~ $_ } @own;
      die "NOT COVERED: $u matches no pattern\n" unless defined $m;
      die "WOULD STILL RESTART: $u matches $m but its value is not 0\n" unless $nrconf{override_rc}{$m} == 0;
    }
  ' "$1" hlsup.service ${UNITS[@]+"${UNITS[@]}"}
}

apt_value() {
  apt-config dump 2>/dev/null | sed -n "s/^APT::Periodic::$1 \"\\(.*\\)\";\$/\\1/p" | tail -1
}

limit_cleared() {
  local iv burst
  iv="$(systemctl show -p StartLimitIntervalUSec --value "$1" 2>/dev/null || true)"
  burst="$(systemctl show -p StartLimitBurst --value "$1" 2>/dev/null || true)"
  case "$iv" in 0|infinity) return 0 ;; esac
  [ "$burst" = 0 ]
}

CHANGES=()
compute_changes() {
  local tmp u
  CHANGES=()
  tmp="$(mktemp)"
  if [ -d "$(p "$NR_DIR")" ]; then
    nr_text > "$tmp"; same_content "$tmp" "$NR_CONF" || CHANGES+=("nr|write $NR_CONF (exempts ^hl-, ^hlsup${UNITS[*]:+, ${UNITS[*]}})")
  fi
  for u in "${MASK_UNITS[@]}"; do
    unit_on_disk "$u" || continue
    [ "$(load_state "$u")" = masked ] || CHANGES+=("mask|mask $u")
  done
  if command -v apt-config >/dev/null 2>&1; then
    apt_text > "$tmp"; same_content "$tmp" "$APT_CONF" || CHANGES+=("apt|write $APT_CONF")
  fi
  ssh_text > "$tmp"
  for u in $(ssh_units); do
    same_content "$tmp" "/etc/systemd/system/$u.d/$SSH_DROPIN_NAME" || CHANGES+=("ssh|write /etc/systemd/system/$u.d/$SSH_DROPIN_NAME")
  done
  for u in "${LEGACY_FILES[@]}"; do
    [ ! -e "$(p "$u")" ] || CHANGES+=("legacy|remove $u (the first version's name; backed up)")
  done
  rm -f "$tmp"
}

do_plan() {
  compute_changes
  hdr "plan: restart hygiene"
  if [ "${#CHANGES[@]}" -eq 0 ]; then ok "nothing to change"; return 0; fi
  local c; for c in "${CHANGES[@]}"; do would "${c#*|}"; done
  say "plan only: nothing was changed"
}

do_apply() {
  need_root apply
  compute_changes
  hdr "apply: restart hygiene"
  if [ "${#CHANGES[@]}" -eq 0 ]; then ok "already applied; nothing changed"; do_status; return $?; fi
  local tmp u ssh_pid_before ssh_pid_after
  ssh_pid_before="$(systemctl show -p MainPID --value ssh.service 2>/dev/null || true)"
  hlnt_backup_begin "$TOOL"
  for u in "${MASK_UNITS[@]}"; do
    unit_on_disk "$u" || continue
    printf '%s %s\n' "$u" "$(systemctl is-enabled "$u" 2>/dev/null || true)" >> "$HLNT_BACKUP/meta/units-before"
  done
  tmp="$(mktemp)"

  if [ -d "$(p "$NR_DIR")" ]; then
    nr_text > "$tmp"
    nr_verify "$tmp" >/dev/null || die 1 "the generated needrestart fragment did not validate"
    install_file "$tmp" "$NR_CONF" 0644 || true
  else
    say "needrestart not installed: no exemption needed"
  fi

  # Mask first, then stop: stopping an unmasked timer leaves a window in which a
  # postinst could start it again. Stopping a TIMER signals no daemon. The
  # unattended-upgrades service is masked but NOT stopped: killing a run that is
  # genuinely in flight is how you get a half-configured package set.
  for u in "${MASK_UNITS[@]}"; do
    unit_on_disk "$u" || continue
    [ "$(load_state "$u")" = masked ] && continue
    ran "systemctl mask $u"; systemctl mask "$u" >/dev/null 2>&1 || warn "mask $u returned non-zero"
    case "$u" in *.timer) systemctl stop "$u" >/dev/null 2>&1 || true ;; esac
  done

  if command -v apt-config >/dev/null 2>&1; then
    apt_text > "$tmp"
    # A broken apt.conf.d file breaks EVERY apt invocation: parse it first.
    apt-config -c "$tmp" dump APT::Periodic >/dev/null 2>&1 || die 1 "apt refused to parse the generated fragment"
    install_file "$tmp" "$APT_CONF" 0644 || true
  fi

  ssh_text > "$tmp"
  for u in $(ssh_units); do
    install_file "$tmp" "/etc/systemd/system/$u.d/$SSH_DROPIN_NAME" 0644 || true
  done
  rm -f "$tmp"
  for u in "${LEGACY_FILES[@]}"; do
    if [ -e "$(p "$u")" ]; then hlnt_backup_file "$u"; rm -f "$(p "$u")"; ran "removed $u (migrated)"; fi
  done
  ran "systemctl daemon-reload (nothing is restarted)"; systemctl daemon-reload

  ssh_pid_after="$(systemctl show -p MainPID --value ssh.service 2>/dev/null || true)"
  if [ -n "$ssh_pid_before" ] && [ "$ssh_pid_before" != 0 ] && [ "$ssh_pid_before" != "$ssh_pid_after" ]; then
    warn "sshd MainPID changed $ssh_pid_before -> $ssh_pid_after (this script did not restart it)"
  fi
  warn "this box no longer patches itself: apply updates in a window you choose (audit with: sudo needrestart -b -r l)"
  do_status
}

do_revert() {
  need_root revert
  hdr "revert: restart hygiene"
  local b any=0 u state
  while IFS= read -r b; do
    [ -n "$b" ] || continue
    any=1
    say "reverting $(basename "$b")"
    if [ -f "$b/meta/units-before" ]; then
      while read -r u state; do
        [ -n "$u" ] || continue
        [ "$state" = masked ] && continue
        ran "systemctl unmask $u"; systemctl unmask "$u" >/dev/null 2>&1 || true
        if [ "$state" = enabled ]; then
          ran "systemctl enable $u"; systemctl enable "$u" >/dev/null 2>&1 || warn "could not re-enable $u"
          case "$u" in *.timer) systemctl start "$u" >/dev/null 2>&1 || true ;; esac
        fi
      done < "$b/meta/units-before"
    fi
    hlnt_restore_files "$b"
    hlnt_backup_done "$b"
  done < <(hlnt_backups_desc "$TOOL")
  if [ "$any" -eq 0 ]; then ok "nothing to revert"; return 0; fi
  ran "systemctl daemon-reload"; systemctl daemon-reload || true
  warn "apt and needrestart can restart this box's services unattended again"
  ok "reverted"
}

# status prints one TODO line per gap (upgrade/preflight.sh reads them).
do_status() {
  local rc=0 u v k tmp
  hdr "status: restart hygiene"
  if [ ! -d "$(p "$NR_DIR")" ]; then
    ok "needrestart not installed: nothing can auto-restart after a library upgrade"
  elif [ ! -f "$(p "$NR_CONF")" ]; then
    todo "needrestart exemption missing ($NR_CONF)"; rc=1
  elif ! v="$(nr_verify "$(p "$NR_CONF")" 2>&1)"; then
    todo "needrestart exemption invalid: $v"; rc=1
  else
    tmp="$(mktemp)"; nr_text > "$tmp"
    if same_content "$tmp" "$NR_CONF"; then ok "needrestart exemption valid, merge-safe, covers hlsup*${UNITS[*]:+ ${UNITS[*]}}"
    else todo "needrestart exemption valid but differs from the wanted one (re-run apply)"; rc=1; fi
    rm -f "$tmp"
  fi
  for u in "${MASK_UNITS[@]}"; do
    if ! unit_on_disk "$u"; then say "$u: not present on this host"; continue; fi
    v="$(load_state "$u")"
    if [ "$v" = masked ]; then ok "$u: masked"; else todo "$u: not masked (LoadState=$v)"; rc=1; fi
  done
  if command -v apt-config >/dev/null 2>&1; then
    for k in "${APT_KEYS[@]}"; do
      v="$(apt_value "$k")"
      if [ "$v" = 0 ]; then ok "APT::Periodic::$k = 0"; else todo "APT::Periodic::$k = ${v:-<unset>} (want 0)"; rc=1; fi
    done
  else
    say "apt-config not found: not a Debian-family box, apt checks skipped"
  fi
  for u in $(ssh_units); do
    if limit_cleared "$u"; then ok "$u: start rate limit cleared"
    else todo "$u: start rate limit active (drop-in /etc/systemd/system/$u.d/$SSH_DROPIN_NAME missing or not loaded)"; rc=1; fi
  done
  return "$rc"
}

case "$VERB" in
  plan) do_plan ;;
  apply) do_apply ;;
  revert) do_revert ;;
  status) do_status ;;
esac
