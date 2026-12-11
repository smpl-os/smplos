#!/usr/bin/env bash
# Run every tests/test_*.py like CI does. Install: ln -sf ../../tools/pre-push-check.sh .git/hooks/pre-push
set -u
cd "$(git rev-parse --show-toplevel)"
failed=()
for t in tests/test_*.py; do
    timeout 180 python3 "$t" >/tmp/pre-push.out 2>&1 || { failed+=("$t"); tail -5 /tmp/pre-push.out; }
done
((${#failed[@]})) && { printf 'FAILED: %s\n' "${failed[@]}" >&2; exit 1; }
echo "all tests passed"
