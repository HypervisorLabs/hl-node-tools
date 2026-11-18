#!/usr/bin/env bash
#
# apply-restart-hygiene.sh: kept so existing docs, cron lines and
# upgrade/preflight.sh keep working. The tool is now restart-hygiene.sh, with
# plan/apply/revert/status verbs.
#
#   ./apply-restart-hygiene.sh --status     same as: ./restart-hygiene.sh status (default)
#   sudo ./apply-restart-hygiene.sh --apply same as: sudo ./restart-hygiene.sh apply
#
# Any other argument is passed through (for example --unit NAME, --env-file FILE).

set -euo pipefail
# Relative on purpose: child commands then carry the path the operator typed,
# never an absolute path that may contain the node's program name (this
# repository's own name does). See lib/hlnt.sh, argv_guard.
HERE="$(dirname "${BASH_SOURCE[0]}")"

verb=status
args=()
for arg in "$@"; do
  case "$arg" in
    --apply) verb=apply ;;
    --status) verb=status ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) args+=("$arg") ;;
  esac
done
# Not `exec`: bash turns an exec path absolute, which can carry the program name.
"$HERE/restart-hygiene.sh" "$verb" ${args[@]+"${args[@]}"}
