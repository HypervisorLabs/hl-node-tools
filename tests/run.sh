#!/usr/bin/env bash
# tests/run.sh: everything CI or a contributor should run before a change.
#
#   cd <repo> && bash tests/run.sh
#
#   1. shellcheck on every shell script (the upgrade kit at warning level: its
#      remaining notes are informational and predate this runner);
#   2. tests/test_host_scripts.sh: plan/apply/revert/status of every host
#      script against a fake root (no root, nothing on this machine changes);
#   3. the upgrade kit's Python tests.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2
rc=0

if command -v shellcheck >/dev/null 2>&1; then
  echo "== shellcheck"
  shellcheck -x lib/hlnt.sh sysctl/*.sh firewall/*.sh host/*.sh disk/*.sh systemd/*.sh \
    tests/test_host_scripts.sh tests/run.sh tests/host/bin/* || rc=1
  shellcheck -x -S warning upgrade/*.sh upgrade/lib/common.sh || rc=1
else
  echo "== shellcheck not installed: SKIPPED (apt install shellcheck)"; rc=1
fi

echo "== host scripts"
bash tests/test_host_scripts.sh || rc=1

echo "== upgrade kit"
python3 -m unittest discover -s tests -q || rc=1

[ "$rc" -eq 0 ] && echo "ALL GREEN" || echo "FAILURES above"
exit "$rc"
