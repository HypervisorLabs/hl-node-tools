#!/usr/bin/env bash
#
# prune-node-data.sh: retention pruner for a Hyperliquid node's output files.
#
#   ./disk/prune-node-data.sh plan       report what would be deleted (default)
#   ./disk/prune-node-data.sh apply      delete it
#   ./disk/prune-node-data.sh status     disk use, rules, and directories no rule covers
#   ./disk/prune-node-data.sh revert     refused: deleted files are gone. To stop
#                                        pruning, revert the timer (prune-timer.sh).
#
# Options (or the same keys in --env-file FILE):
#   --data-dir DIR   the node's data directory (DATA_DIR=, default ~/hl/data)
#   --config FILE    rule file (RETENTION_CONFIG=, default retention.example.conf
#                    next to this script)
#   --env-file FILE  KEY=VALUE facts file; see lib/hlnt.sh.
# The older flags --dry-run and --apply still work.
#
# Run it as the NODE'S user, never as root: it only needs to delete the node's
# own files, and a pruner running as root is one bad path away from anything.
# prune-timer.sh installs a systemd timer that does exactly that.
#
# WHY YOU NEED THIS
# -----------------
# Every `--write-*` flag on the node writes a continuous stream of files under
# the data directory, and nothing deletes them. The raw book-diff stream alone is
# multiple GB per hour on mainnet; a full flag set fills a large disk in days. A
# full disk does not degrade the node, it stops it, and stopping a node that is
# behind can cost a full state bootstrap to recover.
#
# We sized one stream's retention from a throughput estimate, the real feed came
# in at roughly double, and the box hit 82% root usage before anyone noticed.
# Measure your own rates with `du -sh` over an hour before choosing numbers.
#
# RULES (see retention.example.conf):
#   <subdir>  <hours>     delete files older than <hours> (minimum 1)
#   <subdir>  keep=<N>    keep the newest N files by their numeric file name and
#                         delete the rest (snapshot directories named by height;
#                         minimum 2)
# A rule for `node_fills` also covers `node_fills_streaming` and
# `node_fills_by_block`, the names the node uses under other output flags, so a
# flag change cannot quietly leave a stream unpruned.
#
# 🔴 SAFETY: deletes FILES, plus directories that are empty AND old (see
# below); only under the data directory; only under a configured rule; never
# inside an excluded directory; never inside a directory the node runs live
# (databases, checkpoints, its own state). Refuses a relative or root data dir.
#
# 🔴 EMPTY DIRECTORIES ARE REMOVED ONLY WHEN OLD. An ungated empty-directory
# sweep CRASHES THE NODE. The node creates the dated directory for the coming
# hour EAGERLY and writes its first file LAZILY; we measured a sweep deleting a
# just-created, still-empty hourly directory, after which the node's create of
# its first file failed (the parent was gone), the node panicked and its
# restart then needed a bootstrap. "Empty" is a normal state of a directory in
# use. A directory is removed only when it is empty and older than the rule's
# retention, and never younger than 1 hour (well above the widest gap we saw
# between create and first write, ~19 minutes). Deleting a directory's files
# bumps its mtime, so a just-emptied directory survives to a later run: correct,
# not a leak.

set -euo pipefail
# Relative on purpose: child commands then carry the path the operator typed,
# never an absolute path that may contain the node's program name (this
# repository's own name does). See lib/hlnt.sh, argv_guard.
HERE="$(dirname "${BASH_SOURCE[0]}")"
# shellcheck source=lib/hlnt.sh
. "$HERE/../lib/hlnt.sh"

DATA_DIR="${DATA_DIR:-${HL_DATA_DIR:-$HOME/hl/data}}"
RETENTION_CONFIG="${RETENTION_CONFIG:-${HL_RETENTION_CONFIG:-$HERE/retention.example.conf}}"
VERB=plan

# Never touched, whatever a pattern says: logs and small state you will want
# when something goes wrong.
EXCLUDES=(node_logs visor_child_stderr rate_limited_ips log crit_msg_stats tcp_traffic
          tcp_lz4_stats tokio_spawn_forever_metrics visor_abci_states periodic_abci_state_statuses)
# Directories the node itself runs live. Age-based deletion inside a live
# database or a checkpoint is data loss followed by a full re-sync, so a rule
# that resolves into one of these is refused.
NODE_OWNED_RE='(^|/)(hyperliquid_data|db_hub[^/]*|evm_db_hub[^/]*|[^/]*checkpoint[^/]*|visor_abci_states)(/|$)'
# A directory no rule covers is reported once it is at least this big.
REPORT_MIN_BYTES="${REPORT_MIN_BYTES:-104857600}"
WARN_PCT="${WARN_PCT:-85}"

while [ $# -gt 0 ]; do
  case "$1" in
    --config) shift; RETENTION_CONFIG="${1:?--config needs a path}" ;;
    --data-dir) shift; DATA_DIR="${1:?--data-dir needs a path}" ;;
    --env-file) shift; hlnt_load_env "${1:?--env-file needs a path}" ;;
    -h|--help) sed -n '2,58p' "$0"; exit 0 ;;
    *) v="$(hlnt_verb "$1")" || die 2 "unknown argument: $1 (verbs: plan apply status revert)"; VERB="$v" ;;
  esac
  shift
done
argv_guard

log() { printf '[prune] %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2; }

if [ "$VERB" = revert ]; then
  die 3 "nothing to revert: deleted files cannot be restored. To stop pruning: sudo ./disk/prune-timer.sh revert"
fi

# A data dir given as ~/... in a facts file.
# shellcheck disable=SC2088  # matching a literal "~/" from a facts file
case "$DATA_DIR" in "~/"*) DATA_DIR="$HOME/${DATA_DIR#\~/}" ;; esac
case "$DATA_DIR" in
  /*) : ;;
  *)  die 3 "data dir must be an absolute path, got '$DATA_DIR'" ;;
esac
DATA_DIR="${DATA_DIR%/}"
[ -n "$DATA_DIR" ] && [ "$DATA_DIR" != "/" ] || die 3 "refusing to operate on /"
[ -d "$DATA_DIR" ]     || die 1 "data dir does not exist: $DATA_DIR"
[ -r "$RETENTION_CONFIG" ] || die 1 "config not readable: $RETENTION_CONFIG"
if [ "$VERB" = apply ] && [ "$(id -u)" -eq 0 ]; then
  warn "running as root: prefer the node's user (prune-timer.sh sets that up)"
fi

human() { awk -v b="$1" 'BEGIN { split("B KiB MiB GiB TiB", u, " "); i = 1; while (b >= 1024 && i < 5) { b /= 1024; i++ } printf "%.2f %s", b, u[i] }'; }

prune_args=()
for ex in "${EXCLUDES[@]}"; do prune_args+=(-path "$DATA_DIR/$ex" -prune -o); done

# targets PATTERN: the existing directories a rule covers.
targets() {
  local pat="$1" c
  for c in "$pat" "${pat}_streaming" "${pat}_by_block"; do
    case "$pat" in */*) [ "$c" = "$pat" ] || continue ;; esac
    [ -d "$DATA_DIR/$c" ] && printf '%s\n' "$c"
  done
  return 0
}

# parse the rule file into RULES=("pattern<TAB>kind<TAB>value")
RULES=()
BAD_RULES=0
while read -r pattern spec _rest; do
  [ -z "${pattern:-}" ] && continue
  [ "${pattern#\#}" != "$pattern" ] && continue
  case "$pattern" in
    /*|*..*) log "SKIP $pattern: must be a relative path inside the data dir"; BAD_RULES=1; continue ;;
  esac
  if printf '%s\n' "$pattern" | grep -Eq "$NODE_OWNED_RE"; then
    log "SKIP $pattern: a directory the node runs live (database, checkpoint or state); never pruned by age"
    BAD_RULES=1; continue
  fi
  case "$spec" in
    keep=*)
      n="${spec#keep=}"
      case "$n" in ''|*[!0-9]*) log "SKIP malformed rule: '$pattern $spec'"; BAD_RULES=1; continue ;; esac
      [ "$n" -ge 2 ] || { log "SKIP $pattern: keep must be >= 2 (got $n); the newest file may be the one being written"; BAD_RULES=1; continue; }
      RULES+=("$pattern"$'\t'"keep"$'\t'"$n") ;;
    ''|*[!0-9]*) log "SKIP malformed rule: '$pattern ${spec:-}'"; BAD_RULES=1 ;;
    *)
      # 0 hours would mean "delete the file the node is writing right now".
      [ "$spec" -ge 1 ] || { log "SKIP $pattern: retention must be >= 1 hour (got $spec)"; BAD_RULES=1; continue; }
      RULES+=("$pattern"$'\t'"age"$'\t'"$spec") ;;
  esac
done < "$RETENTION_CONFIG"

total_files=0
total_bytes=0
total_dirs=0

delete_file() { if [ "$VERB" = apply ]; then rm -f -- "$1"; fi; }

# prune_age TARGET HOURS
prune_age() {
  local target="$1" hours="$2" minutes count=0 bytes=0 sz f dirmin dcount=0
  minutes=$((hours * 60))
  while IFS=$'\t' read -r -d '' sz f; do
    count=$((count + 1)); bytes=$((bytes + sz))
    delete_file "$f"
  done < <(find "$DATA_DIR/$target" "${prune_args[@]}" -type f -mmin "+$minutes" -printf '%s\t%p\0' 2>/dev/null)
  dirmin=$minutes; [ "$dirmin" -ge 60 ] || dirmin=60
  prune_empty_dirs "$target" "$dirmin" dcount
  report "$target" "$count" "$bytes" "older than ${hours}h" "$dcount"
}

# prune_keep TARGET N: newest N by numeric basename (a height), across subdirs.
# Sort on the BASENAME, never on a fixed path field: a field number is right
# only at one install depth, and at another depth it sorted on a constant, so
# the slice handed to rm was arbitrary and could include the newest snapshot.
prune_keep() {
  local target="$1" keep="$2" files=() n drop i sz count=0 bytes=0 dcount=0
  mapfile -t files < <(
    find "$DATA_DIR/$target" "${prune_args[@]}" -type f -print 2>/dev/null \
      | while IFS= read -r f; do b="${f##*/}"; b="${b%%.*}"; case "$b" in ''|*[!0-9]*) continue ;; esac; printf '%s\t%s\n' "$b" "$f"; done \
      | sort -n -k1,1 | cut -f2-
  )
  n=${#files[@]}
  if [ "$n" -gt "$keep" ]; then
    drop=$((n - keep))
    for ((i = 0; i < drop; i++)); do
      sz="$(stat -c %s "${files[$i]}" 2>/dev/null || echo 0)"
      count=$((count + 1)); bytes=$((bytes + sz))
      delete_file "${files[$i]}"
    done
  fi
  prune_empty_dirs "$target" 1440 dcount
  report "$target" "$count" "$bytes" "keeping newest $keep of $n" "$dcount"
}

# prune_empty_dirs TARGET MIN_AGE_MINUTES OUTVAR: empty AND old only (header).
prune_empty_dirs() {
  local target="$1" mins="$2" d c=0
  while IFS= read -r -d '' d; do
    c=$((c + 1))
    if [ "$VERB" = apply ]; then rmdir -- "$d" 2>/dev/null || true; fi
  done < <(find "$DATA_DIR/$target" -mindepth 1 "${prune_args[@]}" -type d -empty -mmin "+$mins" -print0 2>/dev/null)
  printf -v "$3" '%s' "$c"
}

report() {
  local target="$1" count="$2" bytes="$3" why="$4" dirs="$5"
  if [ "$count" -gt 0 ] || [ "$dirs" -gt 0 ]; then
    log "$(printf '%-34s %-7s %6d files %12s  %3d empty dirs  (%s)' "$target" \
      "$([ "$VERB" = apply ] && echo deleted || echo would)" "$count" "$(human "$bytes")" "$dirs" "$why")"
  fi
  total_files=$((total_files + count)); total_bytes=$((total_bytes + bytes)); total_dirs=$((total_dirs + dirs))
}

# Directories at the top of the data dir that no rule covers and that are big
# enough to matter. A new --write-* flag is a new stream: if nobody adds a rule
# for it, it grows until the disk is full.
report_unmanaged() {
  local d name covered r pat sz found=0
  for d in "$DATA_DIR"/*/; do
    [ -d "$d" ] || continue
    name="$(basename "$d")"
    case " ${EXCLUDES[*]} " in *" $name "*) continue ;; esac
    printf '%s\n' "$name" | grep -Eq "$NODE_OWNED_RE" && continue
    covered=0
    for r in ${RULES[@]+"${RULES[@]}"}; do
      pat="${r%%$'\t'*}"; pat="${pat%%/*}"
      case "$name" in "$pat"|"${pat}_streaming"|"${pat}_by_block") covered=1; break ;; esac
    done
    [ "$covered" -eq 1 ] && continue
    sz="$(du -sb "$d" 2>/dev/null | awk '{print $1}')"
    if [ "${sz:-0}" -ge "$REPORT_MIN_BYTES" ]; then
      log "NO RULE covers $name ($(human "$sz")); add one to $RETENTION_CONFIG or it grows forever"
      found=1
    fi
  done
  return "$found"
}

disk_line() {
  df -P "$DATA_DIR" | awk 'NR==2 {gsub("%", "", $5); print $5, $6}'
}

log "data dir : $DATA_DIR"
log "config   : $RETENTION_CONFIG"
log "verb     : $VERB"

if [ "$VERB" = status ]; then
  rc=0
  read -r pct mnt < <(disk_line)
  log "filesystem $mnt: ${pct}% used"
  [ "$pct" -lt "$WARN_PCT" ] || { log "WARN: ${pct}% used is at or above ${WARN_PCT}%"; rc=1; }
  [ "$BAD_RULES" -eq 0 ] || { log "WARN: the rule file has rules that were skipped (see above)"; rc=1; }
  for r in ${RULES[@]+"${RULES[@]}"}; do
    IFS=$'\t' read -r pat kind val <<<"$r"
    t="$(targets "$pat" | paste -sd ' ' -)"
    log "$(printf 'rule %-34s %-5s %-6s -> %s' "$pat" "$kind" "$val" "${t:-<no such directory>}")"
  done
  report_unmanaged || true
  exit "$rc"
fi

for r in ${RULES[@]+"${RULES[@]}"}; do
  IFS=$'\t' read -r pat kind val <<<"$r"
  t_any=0
  while IFS= read -r t; do
    [ -n "$t" ] || continue
    t_any=1
    case "$kind" in
      age) prune_age "$t" "$val" ;;
      keep) prune_keep "$t" "$val" ;;
    esac
  done < <(targets "$pat")
  [ "$t_any" -eq 1 ] || log "skip $pat (no such directory)"
done

log "total: $total_files files, $(human "$total_bytes"), $total_dirs empty dirs"
report_unmanaged || true
read -r pct mnt < <(disk_line)
log "filesystem $mnt: ${pct}% used"
[ "$VERB" = plan ] && log "PLAN: nothing was deleted (run: apply)"
exit 0
