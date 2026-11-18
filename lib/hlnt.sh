# shellcheck shell=bash
# shellcheck disable=SC2034  # variables are read by the scripts that source this
#
# lib/hlnt.sh: the shared contract of every host script in this repository.
# Sourced, never run.
#
# THE INTERFACE. Every host script takes one verb:
#
#   plan     print exactly what `apply` would change. Reads only: no file, no
#            firewall rule, no sysctl, no unit is touched. Exit 0.
#   apply    make the change. Idempotent: on a box already in the wanted state
#            it changes nothing and takes no backup. Backs up every file it is
#            about to replace or remove first.
#   revert   undo every `apply` that has not been reverted yet, newest first,
#            from the backups `apply` took. A box that was never applied is a
#            no-op.
#   status   read the LIVE state back and grade it. Exit 0 = in the wanted
#            state, 1 = not. Never needs root unless the script says so.
#
# Exit codes: 0 ok, 1 not in the wanted state / apply did not verify,
# 2 usage error, 3 refused for safety (the message says why and what to do),
# 64 refused by the argv guard (see below).
#
# INPUT. Flags, or KEY=VALUE lines from `--env-file FILE` (parsed, never
# sourced; only the keys listed in HLNT_ENV_KEYS are read), processed left to
# right so a later flag overrides an earlier env file. Nothing secret is ever
# taken on a command line.
#
# BACKUPS live under $HLNT_STATE_DIR/<tool>/<UTC stamp>/ (default
# /var/lib/hlnt), never next to the file they back up: apt and systemd read
# whole directories, and a stray `foo.bak` beside a drop-in is read too (apt
# prints a warning for it on every invocation, forever).
#
# TESTING. HLNT_ROOT prefixes every filesystem path this library hands out
# (`p /etc/x` is "$HLNT_ROOT/etc/x"). The test harness points it at a scratch
# directory and puts fake systemctl/iptables/sysctl/tc on PATH. It is a test
# hook: leave it unset on a real box.

HLNT_ROOT="${HLNT_ROOT:-}"
HLNT_STATE_DIR="${HLNT_STATE_DIR:-/var/lib/hlnt}"
# Relative, like each script's HERE: see argv_guard.
HLNT_LIB_DIR="$(dirname "${BASH_SOURCE[0]}")"
HLNT_REPO_DIR="$HLNT_LIB_DIR/.."

# Neutral install locations for anything a unit runs at boot or on a timer.
# 🔴 Not /usr/local/lib/hl-node-tools: that path contains the node's program
# name, and a boot-time oneshot or a 10-minute timer started by such a path is
# exactly the process the node's startup /proc scan panics on (see README).
HLNT_LIBEXEC="/usr/local/libexec/hlnt"
HLNT_ETC="/etc/hlnt"
HLNT_UNIT_DIR="/etc/systemd/system"

# The keys --env-file may set. One facts file can serve every script: each
# script ignores the keys it does not use.
HLNT_ENV_KEYS=" NODE_UNIT NODE_USER NODE_HOME VISOR_PATH DATA_DIR GOSSIP_PORT \
GOSSIP_CONN_CEILING CEILING_CHAINS NIC RETENTION_CONFIG STATE_DIR EXEC_ARGS SYSLOG_ID "

# The two program names, assembled at runtime so this file never carries them
# as a literal a grep or a scanner would trip over.
HLNT_VISOR_NAME="hl-""visor"
HLNT_NODE_NAME="hl-""node"

if [ -t 1 ]; then
  _c_ok=$'\033[32m'; _c_warn=$'\033[33m'; _c_fail=$'\033[31m'; _c_dim=$'\033[90m'; _c_run=$'\033[36m'; _c_off=$'\033[0m'
else
  _c_ok=; _c_warn=; _c_fail=; _c_dim=; _c_run=; _c_off=
fi
ok()    { printf '%sOK  %s %s\n' "$_c_ok" "$_c_off" "$*"; }
todo()  { printf '%sTODO%s %s\n' "$_c_warn" "$_c_off" "$*"; }
warn()  { printf '%sWARN%s %s\n' "$_c_warn" "$_c_off" "$*" >&2; }
fail()  { printf '%sFAIL%s %s\n' "$_c_fail" "$_c_off" "$*"; }
say()   { printf '     %s\n' "$*"; }
would() { printf '%swould%s %s\n' "$_c_dim" "$_c_off" "$*"; }
ran()   { printf '%s  $%s %s\n' "$_c_run" "$_c_off" "$*"; }
die()   { printf '%sFAIL%s %s\n' "$_c_fail" "$_c_off" "$2" >&2; exit "$1"; }
hdr()   { printf '\n== %s ==\n' "$*"; }

# p PATH: the real path of an absolute PATH (HLNT_ROOT-prefixed under test).
p() { printf '%s%s' "$HLNT_ROOT" "$1"; }

# hlnt_verb ARG: normalise the verb, mapping the flags this repository used
# before the four-verb interface so existing cron lines and docs keep working.
hlnt_verb() {
  case "$1" in
    plan|--plan|--dry-run|-n) echo plan ;;
    apply|--apply)            echo apply ;;
    revert|--revert|--remove|uninstall) echo revert ;;
    status|--status|--check|verify) echo status ;;
    *) return 1 ;;
  esac
}

# hlnt_load_env FILE: read KEY=VALUE lines. Comments and blank lines are
# skipped; one level of surrounding quotes is stripped; any key not in
# HLNT_ENV_KEYS is ignored with a warning. Never `source`d: a facts file must
# not be able to run code as root.
hlnt_load_env() {
  local f="$1" line key val
  [ -r "$f" ] || die 2 "env file not readable: $f"
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line#"${line%%[![:space:]]*}"}"
    case "$line" in ''|'#'*) continue ;; esac
    case "$line" in
      [A-Z_]*=*) ;;
      *) warn "env file $f: ignoring malformed line"; continue ;;
    esac
    key="${line%%=*}"; val="${line#*=}"
    case "$val" in
      \"*\") val="${val#\"}"; val="${val%\"}" ;;
      \'*\') val="${val#\'}"; val="${val%\'}" ;;
    esac
    case "$HLNT_ENV_KEYS" in
      *" $key "*) printf -v "$key" '%s' "$val" ;;
      *) warn "env file $f: ignoring unknown key $key" ;;
    esac
  done < "$f"
  if [ -n "${STATE_DIR:-}" ]; then HLNT_STATE_DIR="$STATE_DIR"; fi
}

need_root() {
  [ "$(id -u)" -eq 0 ] || die 3 "this verb changes the box and must run as root: sudo $0 $*"
}

# argv_guard: refuse to run when this script was started by a path that
# contains the node's or the supervisor's program name. This repository is
# called hl-node-tools, so `/opt/hl-node-tools/x.sh` is such a path. Run the
# scripts by a relative path from the repository root, or from the neutral
# copies the boot/timer units install under /usr/local/libexec/hlnt.
argv_guard() {
  local me
  me="$(tr '\0' ' ' <"/proc/$$/cmdline" 2>/dev/null || true)"
  case "$me" in
    *"$HLNT_VISOR_NAME"*|*"$HLNT_NODE_NAME"*)
      echo "refusing to run: this process's command line contains the node's program name:" >&2
      echo "  $me" >&2
      echo "The node panics at startup if any other process carries that name in its argv." >&2
      echo "Run it by a relative path from the repository root (cd <repo> && ./$(basename "$(dirname "$0")")/$(basename "$0") ...)," >&2
      echo "or vendor the repository under a neutral directory name." >&2
      exit 64 ;;
  esac
}

# warn_if_carries_name VALUE WHAT: a unit name or path given on our own command
# line puts it in our argv for as long as we run. Short, but not zero.
warn_if_carries_name() {
  case "$1" in
    *"$HLNT_VISOR_NAME"*|*"$HLNT_NODE_NAME"*)
      warn "$2 contains the node's program name; prefer passing it in --env-file so it never appears on a command line" ;;
  esac
}

# ---------------------------------------------------------------------------
# Backups
# ---------------------------------------------------------------------------
# One backup = one directory per apply that changed something:
#   <state>/<tool>/<stamp>/files.tsv   "present<TAB>/abs/path" | "absent<TAB>/abs/path"
#   <state>/<tool>/<stamp>/files/...   copies of every "present" path
#   <state>/<tool>/<stamp>/meta/...    tool-specific facts (prior sysctl values,
#                                      prior timer states, purged rules)
# Reverting renames the directory to <stamp>.reverted, so it is kept as a record
# and never replayed twice.
HLNT_BACKUP=""

hlnt_backup_begin() {
  local tool="$1" stamp
  stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  HLNT_BACKUP="$(p "$HLNT_STATE_DIR")/$tool/$stamp"
  # Two applies inside one second: keep both.
  while [ -e "$HLNT_BACKUP" ]; do HLNT_BACKUP="${HLNT_BACKUP}x"; done
  mkdir -p "$HLNT_BACKUP/files" "$HLNT_BACKUP/meta"
  chmod 0700 "$(p "$HLNT_STATE_DIR")" 2>/dev/null || true
  : > "$HLNT_BACKUP/files.tsv"
  ran "backup -> $HLNT_BACKUP"
}

# hlnt_backup_file ABS: record ABS's current content (or its absence) once per
# backup. ABS is the logical path; HLNT_ROOT is applied here.
hlnt_backup_file() {
  local abs="$1" real
  real="$(p "$abs")"
  [ -n "$HLNT_BACKUP" ] || die 1 "internal: hlnt_backup_file before hlnt_backup_begin"
  if awk -F'\t' -v a="$abs" '$2==a{f=1} END{exit !f}' "$HLNT_BACKUP/files.tsv"; then return 0; fi
  if [ -e "$real" ] || [ -L "$real" ]; then
    mkdir -p "$HLNT_BACKUP/files$(dirname "$abs")"
    cp -a "$real" "$HLNT_BACKUP/files$abs"
    printf 'present\t%s\n' "$abs" >> "$HLNT_BACKUP/files.tsv"
  else
    printf 'absent\t%s\n' "$abs" >> "$HLNT_BACKUP/files.tsv"
    # Directories apply is about to create for it, so revert can remove them
    # again (only if still empty).
    local d
    d="$(dirname "$abs")"
    while [ "$d" != / ] && [ ! -e "$(p "$d")" ]; do
      awk -F'\t' -v a="$d" '$2==a{f=1} END{exit !f}' "$HLNT_BACKUP/files.tsv" \
        || printf 'absentdir\t%s\n' "$d" >> "$HLNT_BACKUP/files.tsv"
      d="$(dirname "$d")"
    done
  fi
}

# hlnt_backups_desc TOOL: unreverted backup dirs, newest first.
hlnt_backups_desc() {
  local d
  d="$(p "$HLNT_STATE_DIR")/$1"
  [ -d "$d" ] || return 0
  find "$d" -mindepth 1 -maxdepth 1 -type d ! -name '*.reverted' -printf '%f\n' 2>/dev/null \
    | LC_ALL=C sort -r | while IFS= read -r b; do printf '%s/%s\n' "$d" "$b"; done
}

# hlnt_restore_files BACKUP_DIR: put every recorded path back as it was.
hlnt_restore_files() {
  local b="$1" state abs real
  while IFS=$'\t' read -r state abs; do
    [ -n "$abs" ] || continue
    real="$(p "$abs")"
    case "$state" in
      present)
        mkdir -p "$(dirname "$real")"
        rm -f "$real"
        cp -a "$b/files$abs" "$real"
        ran "restored $abs" ;;
      absent)
        if [ -e "$real" ] || [ -L "$real" ]; then rm -f "$real"; ran "removed $abs (it did not exist before apply)"; fi ;;
    esac
  done < "$b/files.tsv"
  # Deepest first; rmdir leaves any directory something else has written into.
  awk -F'\t' '$1=="absentdir"{print length($2) "\t" $2}' "$b/files.tsv" | sort -rn | cut -f2- \
    | while IFS= read -r abs; do rmdir "$(p "$abs")" 2>/dev/null || true; done
}

hlnt_backup_done() { mv "$1" "$1.reverted"; }

# install_file SRC ABS_DST MODE: back up, then install. No-op when identical.
# Returns 0 if it changed something, 1 if the file was already identical.
install_file() {
  local src="$1" abs="$2" mode="${3:-0644}" real
  real="$(p "$abs")"
  if [ -f "$real" ] && cmp -s "$src" "$real"; then return 1; fi
  hlnt_backup_file "$abs"
  mkdir -p "$(dirname "$real")"
  install -m "$mode" "$src" "$real"
  ran "install $abs"
  return 0
}

# write_file ABS MODE <<content: same as install_file, from stdin.
write_file() {
  local abs="$1" mode="${2:-0644}" tmp rc=0
  tmp="$(mktemp)"
  cat > "$tmp"
  install_file "$tmp" "$abs" "$mode" || rc=$?
  rm -f "$tmp"
  return "$rc"
}

# same_content SRC ABS: 0 if ABS exists and equals SRC.
same_content() { [ -f "$(p "$2")" ] && cmp -s "$1" "$(p "$2")"; }

# default_nic: the interface carrying the default IPv4 route.
default_nic() {
  ip -o -4 route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}'
}

# install_self REL_SCRIPT: copy one script of this repo and the shared library
# to the neutral libexec path, so a unit can run it at boot or on a timer by a
# path that carries no program name. Prints the installed path.
install_self() {
  local rel="$1"
  install_file "$HLNT_REPO_DIR/lib/hlnt.sh" "$HLNT_LIBEXEC/lib/hlnt.sh" 0755 >/dev/null || true
  install_file "$HLNT_REPO_DIR/$rel" "$HLNT_LIBEXEC/$rel" 0755 >/dev/null || true
}
