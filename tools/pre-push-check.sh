#!/usr/bin/env bash
# Run every tests/test_*.py like CI does. Install: ln -sf ../../tools/pre-push-check.sh .git/hooks/pre-push
set -u
cd "$(git rev-parse --show-toplevel)"
# Git exports these to hooks; tests that build fixture repos would otherwise commit into this one.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR GIT_PREFIX
failed=()
for t in tests/test_*.py; do
    timeout 180 python3 "$t" </dev/null >/tmp/pre-push.out 2>&1 || { failed+=("$t"); tail -5 /tmp/pre-push.out; }
done
((${#failed[@]})) && { printf 'FAILED: %s\n' "${failed[@]}" >&2; exit 1; }
echo "all tests passed"
