#!/usr/bin/env bash
#
# prune-timer.sh: run prune-node-data.sh every 10 minutes as the node's user.
#
#   ./disk/prune-timer.sh plan --user U            what apply would install
#   sudo ./disk/prune-timer.sh apply --user U      install and start the timer
#   sudo ./disk/prune-timer.sh revert              stop and remove it
#   ./disk/prune-timer.sh status                   timer state and last run
#
# Options (or the same keys in --env-file FILE):
#   --user U          the node's user (NODE_USER=). Required for plan/apply.
#                     Never root: the pruner deletes only the node's own files.
#   --data-dir DIR    the node's data directory (DATA_DIR=, default <home of
#                     U>/hl/data)
#   --config FILE     rule file to install as /etc/hlnt/retention.conf on the
#                     FIRST install (default retention.example.conf). An
#                     existing /etc/hlnt/retention.conf is the operator's and is
#                     never overwritten; edit it in place.
#   --env-file FILE   KEY=VALUE facts file; see lib/hlnt.sh.
#
# Installs (all under neutral names; see README "the argv trap"):
#   /usr/local/libexec/hlnt/disk/prune-node-data.sh  + lib/hlnt.sh
#   /etc/hlnt/retention.conf     the rules (first install only)
#   /etc/hlnt/prune.env          DATA_DIR and RETENTION_CONFIG for the service
#   hlnt-prune.service / .timer  User=U, writes only under DATA_DIR
#
# Before you arm it: run `./disk/prune-node-data.sh plan` as the node's user, on
# the real rules, on the real box, and read the counts. Then apply this.

set -euo pipefail
# Relative on purpose: child commands then carry the path the operator typed,
# never an absolute path that may contain the node's program name (this
# repository's own name does). See lib/hlnt.sh, argv_guard.
HERE="$(dirname "${BASH_SOURCE[0]}")"
# shellcheck source=lib/hlnt.sh
. "$HERE/../lib/hlnt.sh"

TOOL=prune-timer
CONF_DST="$HLNT_ETC/retention.conf"
ENV_DST="$HLNT_ETC/prune.env"
SERVICE="hlnt-prune.service"
TIMER="hlnt-prune.timer"
CONF_SRC="$HERE/retention.example.conf"
NODE_USER="${NODE_USER:-}"
DATA_DIR="${DATA_DIR:-}"
VERB=""

while [ $# -gt 0 ]; do
  case "$1" in
    --user) shift; NODE_USER="${1:?--user needs a name}" ;;
    --data-dir) shift; DATA_DIR="${1:?--data-dir needs a path}" ;;
    --config) shift; CONF_SRC="${1:?--config needs a path}" ;;
    --env-file) shift; hlnt_load_env "${1:?--env-file needs a path}" ;;
    -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
    *) v="$(hlnt_verb "$1")" || die 2 "unknown argument: $1 (verbs: plan apply revert status)"; VERB="$v" ;;
  esac
  shift
done
[ -n "$VERB" ] || die 2 "usage: $0 {plan|apply|revert|status} --user U [--data-dir DIR] [--config FILE]"
argv_guard

resolve() {
  [ -n "$NODE_USER" ] || die 2 "--user (or NODE_USER) is required"
  [ "$NODE_USER" != root ] || die 3 "refusing to run the pruner as root; give the node's own user"
  local home
  home="$(getent passwd "$NODE_USER" | cut -d: -f6)" || true
  [ -n "$home" ] || die 1 "no such user: $NODE_USER"
  [ -n "$DATA_DIR" ] || DATA_DIR="$home/hl/data"
  # shellcheck disable=SC2088  # matching a literal "~/" from a facts file
  case "$DATA_DIR" in "~/"*) DATA_DIR="$home/${DATA_DIR#\~/}" ;; esac
  case "$DATA_DIR" in /?*) ;; *) die 3 "data dir must be an absolute path, got '$DATA_DIR'" ;; esac
  [ -r "$CONF_SRC" ] || die 1 "rule file not readable: $CONF_SRC"
}

env_text() {
  printf '# Installed by hl-node-tools disk/prune-timer.sh; read by %s.\n' "$SERVICE"
  printf 'DATA_DIR=%s\nRETENTION_CONFIG=%s\n' "$DATA_DIR" "$CONF_DST"
}

service_text() {
  cat <<UNIT
# Installed by hl-node-tools disk/prune-timer.sh. Remove with its revert verb.
[Unit]
Description=Prune node output files by retention rule

[Service]
Type=oneshot
User=$NODE_USER
ExecStart=$HLNT_LIBEXEC/disk/prune-node-data.sh apply --env-file $ENV_DST
# Deletes only under the data directory; everything else is read-only to it.
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=read-only
ReadWritePaths=$DATA_DIR
# Yield to the node: pruning can wait, the node cannot.
Nice=10
IOSchedulingClass=idle
UNIT
}

timer_text() {
  cat <<UNIT
# Installed by hl-node-tools disk/prune-timer.sh. Remove with its revert verb.
[Unit]
Description=Prune node output files every 10 minutes

[Timer]
OnBootSec=5min
OnUnitActiveSec=10min
# Keeps every box you run from firing at the same instant.
RandomizedDelaySec=60

[Install]
WantedBy=timers.target
UNIT
}

CHANGES=()
compute_changes() {
  local tmp
  CHANGES=()
  tmp="$(mktemp)"
  same_content "$HERE/prune-node-data.sh" "$HLNT_LIBEXEC/disk/prune-node-data.sh" \
    && same_content "$HLNT_REPO_DIR/lib/hlnt.sh" "$HLNT_LIBEXEC/lib/hlnt.sh" \
    || CHANGES+=("install the pruner under $HLNT_LIBEXEC")
  [ -e "$(p "$CONF_DST")" ] || CHANGES+=("install rules $CONF_DST from $CONF_SRC")
  env_text > "$tmp"; same_content "$tmp" "$ENV_DST" || CHANGES+=("write $ENV_DST (DATA_DIR=$DATA_DIR)")
  service_text > "$tmp"; same_content "$tmp" "$HLNT_UNIT_DIR/$SERVICE" || CHANGES+=("install $SERVICE (User=$NODE_USER)")
  timer_text > "$tmp"; same_content "$tmp" "$HLNT_UNIT_DIR/$TIMER" || CHANGES+=("install $TIMER")
  [ "$(systemctl is-enabled "$TIMER" 2>/dev/null || true)" = enabled ] || CHANGES+=("enable and start $TIMER")
  rm -f "$tmp"
}

do_plan() {
  resolve
  compute_changes
  hdr "plan: prune timer for $NODE_USER ($DATA_DIR)"
  if [ "${#CHANGES[@]}" -eq 0 ]; then ok "nothing to change"; return 0; fi
  local c; for c in "${CHANGES[@]}"; do would "$c"; done
  say "plan only: nothing was changed. Dry-run the rules first:"
  say "  sudo -u $NODE_USER ./disk/prune-node-data.sh plan --data-dir $DATA_DIR --config $CONF_SRC"
}

do_apply() {
  need_root apply
  resolve
  [ -d "$DATA_DIR" ] || die 1 "data dir does not exist: $DATA_DIR"
  compute_changes
  hdr "apply: prune timer for $NODE_USER ($DATA_DIR)"
  if [ "${#CHANGES[@]}" -eq 0 ]; then ok "already applied; nothing changed"; do_status; return $?; fi
  hlnt_backup_begin "$TOOL"
  [ "$(systemctl is-enabled "$TIMER" 2>/dev/null || true)" = enabled ] && : > "$HLNT_BACKUP/meta/timer-was-enabled"
  install_self disk/prune-node-data.sh
  if [ ! -e "$(p "$CONF_DST")" ]; then install_file "$CONF_SRC" "$CONF_DST" 0644 || true; fi
  env_text | write_file "$ENV_DST" 0644 || true
  service_text | write_file "$HLNT_UNIT_DIR/$SERVICE" 0644 || true
  timer_text | write_file "$HLNT_UNIT_DIR/$TIMER" 0644 || true
  ran "systemctl daemon-reload"; systemctl daemon-reload
  ran "systemctl enable --now $TIMER"; systemctl enable --now "$TIMER" >/dev/null 2>&1
  do_status
}

do_revert() {
  need_root revert
  hdr "revert: prune timer"
  local b any=0
  while IFS= read -r b; do
    [ -n "$b" ] || continue
    any=1
    say "reverting $(basename "$b")"
    if [ ! -e "$b/meta/timer-was-enabled" ]; then
      ran "systemctl disable --now $TIMER"; systemctl disable --now "$TIMER" >/dev/null 2>&1 || true
      # Enabling the timer fires a run at once (OnBootSec has passed). Stop a
      # run still in progress before its unit file goes, or it is left running
      # as a "not-found" unit (smoke 2026-11-18).
      ran "systemctl stop $SERVICE"; systemctl stop "$SERVICE" >/dev/null 2>&1 || true
    fi
    # The rules file may have been edited since apply: keep that copy.
    if [ -f "$(p "$CONF_DST")" ]; then cp -a "$(p "$CONF_DST")" "$b/meta/retention.conf.at-revert"; fi
    hlnt_restore_files "$b"
    hlnt_backup_done "$b"
  done < <(hlnt_backups_desc "$TOOL")
  if [ "$any" -eq 0 ]; then ok "nothing to revert"; return 0; fi
  ran "systemctl daemon-reload"; systemctl daemon-reload || true
  ok "reverted (the rules as they were at revert are kept in the backup's meta/ directory)"
}

do_status() {
  local rc=0 en act res
  hdr "status: prune timer"
  en="$(systemctl is-enabled "$TIMER" 2>/dev/null || true)"
  act="$(systemctl is-active "$TIMER" 2>/dev/null || true)"
  if [ "$en" = enabled ] && [ "$act" = active ]; then ok "$TIMER enabled and active"
  else fail "$TIMER: enabled=${en:-?} active=${act:-?}"; rc=1; fi
  # Check the SERVICE, not the timer: a timer that fired says nothing about
  # whether the run it started did anything useful.
  res="$(systemctl show -p Result --value "$SERVICE" 2>/dev/null || true)"
  case "$res" in
    success|'') say "$SERVICE last result: ${res:-never run}" ;;
    *) fail "$SERVICE last result: $res (journalctl -u $SERVICE -n 50)"; rc=1 ;;
  esac
  if [ -e "$(p "$CONF_DST")" ]; then say "rules: $CONF_DST"; else fail "rules file $CONF_DST missing"; rc=1; fi
  return "$rc"
}

case "$VERB" in
  plan) do_plan ;;
  apply) do_apply ;;
  revert) do_revert ;;
  status) do_status ;;
esac
