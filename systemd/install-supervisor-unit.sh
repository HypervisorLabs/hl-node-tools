#!/usr/bin/env bash
#
# install-supervisor-unit.sh: render supervisor.service.example into a
# real unit, with a backup and an undo.
#
#   ./systemd/install-supervisor-unit.sh plan --user U         show the unit and what changes
#   sudo ./systemd/install-supervisor-unit.sh apply --user U   install it (does NOT start it)
#   sudo ./systemd/install-supervisor-unit.sh revert           remove it (refused while running)
#   ./systemd/install-supervisor-unit.sh status                grade the installed unit
#
# Options (or the same keys in --env-file FILE):
#   --unit NAME        unit name (NODE_UNIT=, default hlsup.service). Pick one
#                      without the supervisor's or node's program name: every
#                      `systemctl` call with it puts it on a command line.
#   --user U           the node's user (NODE_USER=); required for plan/apply
#   --home DIR         the node's home (NODE_HOME=, default U's home)
#   --visor PATH       supervisor binary (VISOR_PATH=, default <home>/ + its
#                      usual file name). Prefer the env file: a path ending in
#                      the program name on our own command line is the argv trap.
#   --exec-args "..."  arguments (EXEC_ARGS=, default "run-non-validator --serve-info")
#   --syslog-id ID     journal tag (SYSLOG_ID=, default hlsup); read logs with
#                      `journalctl -t <ID>`, which carries no program name
#   --force            replace a unit file this script did not write (it is
#                      backed up first), or revert while the unit is running
#   --env-file FILE    KEY=VALUE facts file; see lib/hlnt.sh.
#
# Apply installs the file and runs daemon-reload. It never enables or starts the
# unit: the first start of a node is yours to make, and it prints the command.
# It refuses when a supervisor process is already running under another unit
# (or none), because a second unit would start a second node on the same data.

set -euo pipefail
# Relative on purpose: child commands then carry the path the operator typed,
# never an absolute path that may contain the node's program name (this
# repository's own name does). See lib/hlnt.sh, argv_guard.
HERE="$(dirname "${BASH_SOURCE[0]}")"
# shellcheck source=lib/hlnt.sh
. "$HERE/../lib/hlnt.sh"

TOOL=supervisor-unit
TEMPLATE="$HERE/supervisor.service.example"
MARKER="# Installed by hl-node-tools systemd/install-supervisor-unit.sh. Remove with its revert verb."
NODE_UNIT="${NODE_UNIT:-hlsup.service}"
NODE_USER="${NODE_USER:-}"
NODE_HOME="${NODE_HOME:-}"
VISOR_PATH="${VISOR_PATH:-}"
EXEC_ARGS="${EXEC_ARGS:-run-non-validator --serve-info}"
SYSLOG_ID="${SYSLOG_ID:-hlsup}"
FORCE=0
VERB=""

while [ $# -gt 0 ]; do
  case "$1" in
    --unit) shift; NODE_UNIT="${1:?--unit needs a name}"; warn_if_carries_name "$NODE_UNIT" "--unit" ;;
    --user) shift; NODE_USER="${1:?--user needs a name}" ;;
    --home) shift; NODE_HOME="${1:?--home needs a path}" ;;
    --visor) shift; VISOR_PATH="${1:?--visor needs a path}"; warn_if_carries_name "$VISOR_PATH" "--visor" ;;
    --exec-args) shift; EXEC_ARGS="${1:?--exec-args needs a value}" ;;
    --syslog-id) shift; SYSLOG_ID="${1:?--syslog-id needs a value}" ;;
    --force) FORCE=1 ;;
    --env-file) shift; hlnt_load_env "${1:?--env-file needs a path}" ;;
    -h|--help) sed -n '2,32p' "$0"; exit 0 ;;
    *) v="$(hlnt_verb "$1")" || die 2 "unknown argument: $1 (verbs: plan apply revert status)"; VERB="$v" ;;
  esac
  shift
done
[ -n "$VERB" ] || die 2 "usage: $0 {plan|apply|revert|status} --user U [--unit NAME] [--home DIR]"
argv_guard

case "$NODE_UNIT" in *.service) ;; *) NODE_UNIT="$NODE_UNIT.service" ;; esac
case "$NODE_UNIT" in *[!A-Za-z0-9@._:-]*|.service) die 2 "not a unit name: '$NODE_UNIT'" ;; esac
case "$SYSLOG_ID" in ''|*[!A-Za-z0-9._-]*) die 2 "not a syslog identifier: '$SYSLOG_ID'" ;; esac
case "$SYSLOG_ID" in *"$HLNT_VISOR_NAME"*|*"$HLNT_NODE_NAME"*) die 3 "the syslog identifier must not contain the node's program name: that is the tag you will tail" ;; esac
case "$EXEC_ARGS" in *$'\n'*|*'%'*|*'$'*) die 2 "--exec-args must be one line without % or \$ (systemd would expand them)" ;; esac
DST="$HLNT_UNIT_DIR/$NODE_UNIT"

resolve() {
  [ -n "$NODE_USER" ] || die 2 "--user (or NODE_USER) is required"
  local pw
  pw="$(getent passwd "$NODE_USER")" || die 1 "no such user: $NODE_USER"
  [ -n "$NODE_HOME" ] || NODE_HOME="$(printf '%s' "$pw" | cut -d: -f6)"
  NODE_HOME="${NODE_HOME%/}"
  case "$NODE_HOME" in /?*) ;; *) die 3 "home must be an absolute path, got '$NODE_HOME'" ;; esac
  NODE_GROUP="$(id -gn "$NODE_USER" 2>/dev/null || echo "$NODE_USER")"
  [ -n "$VISOR_PATH" ] || VISOR_PATH="$NODE_HOME/$HLNT_VISOR_NAME"
  case "$VISOR_PATH" in /?*) ;; *) die 3 "visor path must be absolute, got '$VISOR_PATH'" ;; esac
}

# Placeholders are substituted in directive lines only; the template's comments
# keep their @NAMES@ so they still read as documentation.
render() {
  printf '%s\n' "$MARKER"
  awk -v u="$NODE_USER" -v g="$NODE_GROUP" -v h="$NODE_HOME" -v v="$VISOR_PATH" -v a="$EXEC_ARGS" -v s="$SYSLOG_ID" '
    function sub_all(str, from, to,   out, i) {
      out = ""
      while ((i = index(str, from)) > 0) { out = out substr(str, 1, i - 1) to; str = substr(str, i + length(from)) }
      return out str
    }
    /^[[:space:]]*#/ || /^[[:space:]]*$/ { print; next }
    {
      line = $0
      line = sub_all(line, "@NODE_USER@", u); line = sub_all(line, "@NODE_GROUP@", g)
      line = sub_all(line, "@NODE_HOME@", h); line = sub_all(line, "@VISOR_PATH@", v)
      line = sub_all(line, "@EXEC_ARGS@", a); line = sub_all(line, "@SYSLOG_ID@", s)
      print line
    }' "$TEMPLATE"
}

is_ours() { head -1 "$(p "$DST")" 2>/dev/null | grep -qxF "$MARKER"; }

# Supervisor processes and the unit each runs under (from its cgroup), read
# from /proc: nothing is spawned with the program name in its argv.
running_supervisors() {
  local d c cg unit
  for d in "$(p /proc)"/[0-9]*; do
    c=""
    read -r c 2>/dev/null < "$d/comm" || continue
    [ "$c" = "$HLNT_VISOR_NAME" ] || continue
    cg="$(tail -n1 "$d/cgroup" 2>/dev/null)"; unit="${cg##*/}"
    case "$cg" in
      # A supervisor inside a container runs on the container's own
      # filesystem and data, not this unit's: report it, never count it as a
      # second node on the same data (smoke on a host running one node under
      # systemd and one in Docker, 2026-11-18).
      */docker-*.scope|*/docker/*|*/libpod-*|*/cri-containerd-*|*/crio-*|*/lxc.payload.*|*/machine.slice/*)
        unit="(container: $(printf '%s' "$unit" | sed -E 's/^(docker|libpod|cri-containerd|crio)-//; s/\.scope$//' | cut -c1-12))" ;;
      *) case "$unit" in *.service) ;; *) unit="(no unit: tmux, nohup or a shell)" ;; esac ;;
    esac
    printf '%s %s\n' "${d##*/}" "$unit"
  done
  return 0
}

# Host supervisors under any other unit (or none). Containerised ones are
# listed by running_supervisors but are not conflicts.
conflicting_supervisors() { running_supervisors | awk -v u="$NODE_UNIT" '$2 != u && $2 != "(container:"'; }
container_supervisors() { running_supervisors | awk '$2 == "(container:"'; }

do_plan() {
  resolve
  hdr "plan: $NODE_UNIT for $NODE_USER ($NODE_HOME)"
  local tmp; tmp="$(mktemp)"; render > "$tmp"
  local others; others="$(conflicting_supervisors)"
  if [ -n "$others" ]; then fail "a supervisor is already running elsewhere: $others (apply will refuse)"; fi
  local boxed; boxed="$(container_supervisors)"
  if [ -n "$boxed" ]; then say "supervisor(s) in a container, not counted: ${boxed//$'\n'/; }"; fi
  if same_content "$tmp" "$DST"; then ok "nothing to change"; rm -f "$tmp"; return 0; fi
  if [ -e "$(p "$DST")" ] && ! is_ours; then
    would "REPLACE $DST, which this script did not write (needs --force; the old file is backed up)"
  elif [ -e "$(p "$DST")" ]; then
    would "update $DST"; diff -u "$(p "$DST")" "$tmp" | sed 's/^/       /' || true
  else
    would "install $DST:"; sed 's/^/       /' "$tmp" | grep -v '^       #' | grep -v '^       $'
  fi
  would "systemctl daemon-reload (the unit is not enabled or started)"
  rm -f "$tmp"
  say "plan only: nothing was changed"
}

do_apply() {
  need_root apply
  resolve
  hdr "apply: $NODE_UNIT"
  local tmp others
  others="$(conflicting_supervisors)"
  if [ -n "$others" ] && [ "$FORCE" -eq 0 ]; then
    die 3 "a supervisor is already running: $others. A second unit would start a second node on the same data. Stop it first, or adopt it under its own unit."
  fi
  [ -x "$VISOR_PATH" ] || warn "$VISOR_PATH is not an executable file yet; the unit will fail until it is"
  tmp="$(mktemp)"; render > "$tmp"
  if same_content "$tmp" "$DST"; then ok "already installed; nothing changed"; rm -f "$tmp"; do_status; return $?; fi
  if [ -e "$(p "$DST")" ] && ! is_ours && [ "$FORCE" -eq 0 ]; then
    rm -f "$tmp"; die 3 "$DST exists and was not written by this script. Re-run with --force to replace it (it is backed up first)."
  fi
  hlnt_backup_begin "$TOOL"
  printf '%s\n' "$NODE_UNIT" > "$HLNT_BACKUP/meta/unit"
  install_file "$tmp" "$DST" 0644 || true
  rm -f "$tmp"
  ran "systemctl daemon-reload"; systemctl daemon-reload
  say "installed, not started. When you are ready:  sudo systemctl enable --now $NODE_UNIT"
  say "logs without the argv trap:  journalctl -t $SYSLOG_ID -f"
  do_status
}

do_revert() {
  need_root revert
  hdr "revert: supervisor unit"
  local b any=0 unit
  while IFS= read -r b; do
    [ -n "$b" ] || continue
    unit="$(cat "$b/meta/unit" 2>/dev/null || echo "$NODE_UNIT")"
    if [ "$(systemctl is-active "$unit" 2>/dev/null || true)" = active ] && [ "$FORCE" -eq 0 ]; then
      die 3 "$unit is running. Stop it first (sudo systemctl stop $unit), or pass --force to remove the file anyway."
    fi
    any=1
    say "reverting $(basename "$b") ($unit)"
    if [ "$(systemctl is-enabled "$unit" 2>/dev/null || true)" = enabled ]; then
      ran "systemctl disable $unit"; systemctl disable "$unit" >/dev/null 2>&1 || true
    fi
    hlnt_restore_files "$b"
    hlnt_backup_done "$b"
  done < <(hlnt_backups_desc "$TOOL")
  if [ "$any" -eq 0 ]; then ok "nothing to revert"; return 0; fi
  ran "systemctl daemon-reload"; systemctl daemon-reload || true
  ok "reverted"
}

do_status() {
  local rc=0 load act ufs
  hdr "status: $NODE_UNIT"
  if [ ! -e "$(p "$DST")" ]; then fail "$DST not installed"; return 1; fi
  if is_ours; then ok "$DST installed by this script"; else say "$DST was not written by this script"; fi
  if grep -v '^[[:space:]]*#' "$(p "$DST")" | grep -q '@[A-Z_]*@'; then
    fail "$DST still has @PLACEHOLDERS@ in its directives"; rc=1
  fi
  if grep -q '^ReadWritePaths=.*/hl$' "$(p "$DST")"; then
    fail "ReadWritePaths covers only <home>/hl: the supervisor cannot replace the node binary in the home (set it to the home)"; rc=1
  fi
  if ! grep -q '^SyslogIdentifier=' "$(p "$DST")"; then
    warn "no SyslogIdentifier: tailing this unit's journal by name is the argv trap (see README)"
  fi
  load="$(systemctl show -p LoadState --value "$NODE_UNIT" 2>/dev/null || true)"
  act="$(systemctl is-active "$NODE_UNIT" 2>/dev/null || true)"
  ufs="$(systemctl is-enabled "$NODE_UNIT" 2>/dev/null || true)"
  say "LoadState=${load:-?} active=${act:-?} enabled=${ufs:-?}"
  [ "$load" = loaded ] || [ -z "$load" ] || { fail "systemd did not load $NODE_UNIT"; rc=1; }
  return "$rc"
}

case "$VERB" in
  plan) do_plan ;;
  apply) do_apply ;;
  revert) do_revert ;;
  status) do_status ;;
esac
