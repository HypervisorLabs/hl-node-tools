#!/usr/bin/env bash
#
# apply.sh: kept so existing configuration management and docs keep working.
# The tool is now network-tuning.sh, with plan/apply/revert/status verbs.
#
#   ./apply.sh --dry-run     same as: ./network-tuning.sh plan
#   sudo ./apply.sh          same as: sudo ./network-tuning.sh apply
#
# Any other argument is passed through (for example --nic IFACE, --no-qdisc).

set -euo pipefail
# Relative on purpose: child commands then carry the path the operator typed,
# never an absolute path that may contain the node's program name (this
# repository's own name does). See lib/hlnt.sh, argv_guard.
HERE="$(dirname "${BASH_SOURCE[0]}")"

verb=apply
args=()
for arg in "$@"; do
  case "$arg" in
    --dry-run|-n) verb=plan ;;
    -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
    *) args+=("$arg") ;;
  esac
done
# Not `exec`: bash turns an exec path absolute, which can carry the program name.
"$HERE/network-tuning.sh" "$verb" ${args[@]+"${args[@]}"}
