#!/bin/bash
# Usage: tests/pve-ui-patch.sh pvemanagerlib.js...
# Checks the web UI patch helper against unmodified copies of the file.
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
helper=$here/pve-ui-patch
[ $# -gt 0 ] || { echo "usage: $0 pvemanagerlib.js..." >&2; exit 2; }
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
failed=0
check() { if eval "$2"; then :; else echo "FAIL $name: $1"; failed=1; fi; }
sums() { echo "$(md5sum < "$1" | cut -d' ' -f1)  usr/share/pve-manager/js/pvemanagerlib.js" > "$work/md5sums"; }
run() { "$helper" "$1" "$f" "$work/md5sums" > "$work/out" 2>&1; }

for original in "$@"; do
    name=$original
    dir=$work/case; rm -rf "$dir"; mkdir "$dir"; f=$dir/pvemanagerlib.js
    install -m 0644 "$original" "$f"; sums "$original"
    if grep -q 'plugins/storage/plugin' "$original"; then generated=1; else generated=0; fi

    check "apply succeeds" 'run apply'
    check "no warning on a matching file" '! grep -qi warning "$work/out"'
    check "dashboard fix is present" 'grep -q moosefsCapacityEndpoints "$f"'
    check "our dialog is only used without generated ones" '[ "$(grep -c "PVE.storage.MooseFSInputPanel" "$f")" = $((1 - generated)) ]'
    check "result is valid JavaScript" '! command -v node >/dev/null || node --check "$f"'
    check "mode is kept" '[ "$(stat -c %a "$f")" = 644 ]'
    cp "$f" "$work/applied"
    check "second apply changes nothing" 'run apply && cmp -s "$work/applied" "$f"'
    check "revert restores the exact original" 'run revert && cmp -s "$original" "$f"'
    check "second revert changes nothing" 'run revert && cmp -s "$original" "$f"'

    # Files patched by earlier versions always have our dialog.
    patch --force --silent --fuzz=0 --no-backup-if-mismatch "$f" "$here/pve-moosefs.patch" >/dev/null
    check "a file patched by v0.1.11 is updated" 'run apply && cmp -s "$work/applied" "$f"'
    check "without a stale-file warning" '! grep -qi warning "$work/out"'

    # A UI file from another pve-manager, as left by older plugin versions.
    echo "00000000000000000000000000000000  usr/share/pve-manager/js/pvemanagerlib.js" > "$work/md5sums"
    check "a stale file is reported" 'run apply; grep -q "reinstall pve-manager" "$work/out"'
    check "a stale file still gets the fixes" 'cmp -s "$work/applied" "$f"'

    # Upstream changed the code around the dashboard fix.
    install -m 0644 "$original" "$f"; sums "$original"
    sed -i 's/let countedStorage = {},/let countedStorages = {},/' "$f"; cp "$f" "$work/changed"
    check "a mismatch is an error" '! run apply'
    check "a mismatch warns" 'grep -qi "warning.*dashboard" "$work/out"'
    check "a mismatch never adds part of the dashboard fix" '! grep -q moosefsCapacityEndpoints "$f"'
    check "a mismatch can be reverted exactly" 'run revert && cmp -s "$work/changed" "$f"'

    check "no stray files" '[ "$(ls -A "$dir")" = pvemanagerlib.js ]'
done

name="missing target"
f=$work/none/pvemanagerlib.js
check "is not an error" 'run apply && run revert'

[ $failed = 0 ] && echo "PASS $# file(s)"
exit $failed
